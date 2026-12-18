import AppKit
import DremCore
import Foundation

@MainActor
final class AgentMonitor: ObservableObject {
    @Published private(set) var snapshot = AgentSnapshot.empty
    @Published private(set) var errorMessage: String?
    @Published private(set) var isRefreshing = false

    // Each run owns fresh caches. Comparing the actor identity also rejects
    // late results after a quick hide and resume, even if revisions overlap.
    private var engine: LiveActivityEngine?
    private var discovery: Task<LiveActivityState, Error>?
    private let home: URL
    private var appliedRevision: UInt64 = 0
    private var recoveryTask: Task<Void, Never>?
    private var livenessTask: Task<Void, Never>?
    private var eventTask: Task<Void, Never>?
    private var watcher: FileSystemEventWatcher?
    private var processSources: [Int32: DispatchSourceProcess] = [:]
    private var processStarts: [Int32: Date] = [:]
    private var wakeObserver: NSObjectProtocol?
    private var pendingPaths = Set<String>()
    private var refreshPending = false

    init(startAutomatically: Bool = true, hiddenMode: Bool = false,
         home: URL = FileManager.default.homeDirectoryForCurrentUser) {
        self.home = home
        guard !hiddenMode else { return }
        engine = LiveActivityEngine(homeDirectory: home)
        if startAutomatically { start() }
    }

    deinit {
        discovery?.cancel()
        recoveryTask?.cancel()
        livenessTask?.cancel()
        eventTask?.cancel()
        if let wakeObserver { NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver) }
        watcher?.stop()
        processSources.values.forEach { $0.cancel() }
    }

    func setHiddenMode(_ hidden: Bool) {
        if !hidden {
            guard engine == nil else { return }
            engine = LiveActivityEngine(homeDirectory: home)
            start()
            return
        }

        engine = nil
        discovery?.cancel()
        discovery = nil
        recoveryTask?.cancel()
        livenessTask?.cancel()
        eventTask?.cancel()
        recoveryTask = nil
        livenessTask = nil
        eventTask = nil
        if let wakeObserver { NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver) }
        wakeObserver = nil
        watcher?.stop()
        watcher = nil
        processSources.values.forEach { $0.cancel() }
        processSources.removeAll()
        processStarts.removeAll()
        pendingPaths.removeAll()
        appliedRevision = 0
        refreshPending = false
        isRefreshing = false
        errorMessage = nil
        snapshot = .empty
    }

    private func start() {
        guard let engine else { return }
        startFileWatcher(engine)
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard self?.engine === engine else { return }
                await self?.refresh()
            }
        }

        recoveryTask = Task { [weak self] in
            guard !Task.isCancelled else { return }
            await self?.refresh()
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 300_000_000_000)
                guard !Task.isCancelled else { break }
                await self?.refresh()
            }
        }

        livenessTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 15_000_000_000)
                guard !Task.isCancelled else { break }
                await self?.removeExitedProcesses()
            }
        }
    }

    func refresh() async {
        guard let engine, !Task.isCancelled else { return }
        if isRefreshing {
            refreshPending = true
            return
        }
        isRefreshing = true
        repeat {
            refreshPending = false
            do {
                let task = Task { try await engine.reconcile() }
                discovery = task
                let state = try await task.value
                guard self.engine === engine else { return }
                apply(state)
                errorMessage = nil
            } catch {
                guard self.engine === engine else { return }
                errorMessage = error.localizedDescription
            }
            discovery = nil
        } while refreshPending

        isRefreshing = false
    }

    private func startFileWatcher(_ engine: LiveActivityEngine) {
        let hookStore = HookStateStore(homeDirectory: home)
        let hookDirectory = hookStore.directoryURL
        try? FileManager.default.createDirectory(
            at: hookDirectory,
            withIntermediateDirectories: true
        )

        let candidates = hookStore.observedDirectoryURLs.map(\.path) + [
            home.appendingPathComponent(".codex", isDirectory: true).path,
            home.appendingPathComponent(".claude", isDirectory: true).path
        ]
        // Watch the nearest existing parent as well when an agent has not yet
        // created its directories; event routing filters unrelated home writes.
        let paths = Array(Set(candidates.map { path in
            var url = URL(fileURLWithPath: path)
            while !FileManager.default.fileExists(atPath: url.path), url.path != "/" {
                url.deleteLastPathComponent()
            }
            return url.path
        }))

        let eventPaths = ActivityEventPaths(homeDirectory: home)
        let watcher = FileSystemEventWatcher(paths: paths) { [weak self] paths in
            let paths = paths.filter(eventPaths.contains)
            guard !paths.isEmpty else { return }
            Task { @MainActor [weak self] in
                guard self?.engine === engine else { return }
                self?.enqueue(paths: paths)
            }
        }
        if !watcher.start() {
            errorMessage = "Не удалось включить событийное наблюдение"
        }
        self.watcher = watcher
    }

    private func enqueue(paths: [String]) {
        pendingPaths.formUnion(paths)
        guard !pendingPaths.isEmpty, eventTask == nil else { return }
        eventTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 100_000_000)
            guard !Task.isCancelled else { return }
            self?.eventTask = nil
            await self?.consumePendingEvents()
        }
    }

    private func consumePendingEvents() async {
        let paths = Array(pendingPaths)
        pendingPaths.removeAll(keepingCapacity: true)
        guard let engine, !paths.isEmpty else { return }

        let state = await engine.handleFileEvents(paths)
        guard self.engine === engine else { return }
        if state.needsProcessReconciliation {
            await reconcileBeforeRelease(state)
        } else {
            apply(state, changedPaths: Set(paths))
        }
    }

    func apply(_ state: LiveActivityState, changedPaths: Set<String>? = nil) {
        guard engine != nil, state.revision > appliedRevision else { return }
        appliedRevision = state.revision
        if snapshot.capturedAt == .distantPast || snapshot.statuses != state.snapshot.statuses {
            snapshot = state.snapshot
        }
        watcher?.setTrackedFiles(state.transcriptPaths + state.goalDatabasePaths, changedPaths: changedPaths)
        syncProcessSources(with: state.processIDs, starts: state.processStarts)
    }

    private func syncProcessSources(with processIDs: [Int32], starts: [Int32: Date]) {
        guard let engine else { return }
        let wanted = Set(processIDs)

        let obsolete = processSources.keys.filter { !wanted.contains($0) || processStarts[$0] != starts[$0] }
        processStarts = starts
        for processID in obsolete {
            processSources.removeValue(forKey: processID)?.cancel()
        }

        for processID in wanted where processSources[processID] == nil {
            let source = DispatchSource.makeProcessSource(
                identifier: processID,
                eventMask: .exit,
                queue: .main
            )
            let start = starts[processID]
            source.setEventHandler { [weak self] in
                Task { @MainActor [weak self] in
                    guard let self, self.engine === engine else { return }
                    guard self.processStarts[processID] == start else { return }
                    await self.handleExit(processID, startedAt: start)
                }
            }
            processSources[processID] = source
            source.resume()
        }
    }

    private func handleExit(_ pid: Int32, startedAt: Date?) async {
        guard let engine else { return }
        let state = await engine.processExited(pid, startedAt: startedAt)
        guard self.engine === engine else { return }
        await reconcileBeforeRelease(state)
    }

    // A parent can finish in the same event batch that starts a child.
    // Confirm the last transition to idle before releasing the assertions.
    private func reconcileBeforeRelease(_ state: LiveActivityState) async {
        guard state.needsProcessReconciliation else { apply(state); return }
        if !snapshot.hasWorkingAgent || state.snapshot.hasWorkingAgent { apply(state) }
        if isRefreshing {
            refreshPending = true
            return
        }
        guard let engine else { return }
        await refresh()
        guard self.engine === engine else { return }
        apply(state) // Only used on scan failure. A newer revision already won on success.
    }

    private func removeExitedProcesses() async {
        guard let engine else { return }
        let exitedProcessIDs = processSources.keys.filter {
            !ProcessLiveness.isAlive($0)
        }

        for processID in exitedProcessIDs {
            await handleExit(processID, startedAt: processStarts[processID])
            guard self.engine === engine else { return }
        }

        let state = await engine.watchdog()
        guard self.engine === engine else { return }
        await reconcileBeforeRelease(state)
    }
}
