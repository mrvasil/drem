import Foundation

public struct LiveActivityState: Sendable {
    public let revision: UInt64
    public let snapshot: AgentSnapshot
    public let processIDs: [Int32]
    public let transcriptPaths: [String]
    public let goalDatabasePaths: [String]
    public let needsProcessReconciliation: Bool
    public internal(set) var processStarts: [Int32: Date] = [:]
}

public actor LiveActivityEngine {
    private struct SessionKey: Hashable {
        let kind: AgentKind
        let id: String
    }

    private struct TrackedSession {
        let activity: AgentSessionActivity
        let transcriptPath: String
    }

    private let homeDirectory: URL
    private let hookStore: HookStateStore
    private let hookCache: HookStateCache
    private let eventPaths: ActivityEventPaths
    private let now: @Sendable () -> Date
    private var discoveryGeneration: UInt64 = 0
    private var revision: UInt64 = 0
    private var lastState: LiveActivityState?
    private let uptime: @Sendable () -> TimeInterval
    private struct ProgressLease {
        let evidenceAt: Date
        let deadline: TimeInterval
    }
    private var progressLeases: [SessionKey: ProgressLease] = [:]
    private var unavailableProcessIDs = Set<Int32>()
    private var goalFingerprints: [FileFingerprint?] = []
    private let incrementalScanner: IncrementalTranscriptScanner
    private let goalRegistry: CodexGoalRegistry
    private struct RuntimeCheck {
        let evidence: AgentSessionActivity
        let status: CodexRuntime.Status
        let firstSeen: Date
        let processStart: Date
    }
    private var daemonEvidence: [String: AgentSessionActivity] = [:]
    private var runtimeChecks: [String: RuntimeCheck] = [:]
    private var nextRuntimeCheck: TimeInterval = 0
    private var processes: [DetectedAgentProcess] = []
    private var bindings: [AgentKind: SessionProcessIndex] = [:]
    private var transcriptSessions: [SessionKey: TrackedSession] = [:]
    private var knownHookSessions = Set<SessionKey>()
    private var boundHookFiles = Set<String>()
    private var boundHooks: [HookStateRecord] = []
    private var sharedHostIDs = Set<Int32>()
    private var hookProcessIDs: [SessionKey: Int32] = [:]
    private var activeCodexGoals: [String: Date] = [:]

    public init(homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
                now: @escaping @Sendable () -> Date = { Date() },
                uptime: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        self.homeDirectory = homeDirectory
        hookStore = HookStateStore(homeDirectory: homeDirectory)
        hookCache = HookStateCache(store: hookStore)
        eventPaths = ActivityEventPaths(homeDirectory: homeDirectory)
        self.now = now
        self.uptime = uptime
        incrementalScanner = IncrementalTranscriptScanner()
        goalRegistry = CodexGoalRegistry(homeDirectory: homeDirectory)
    }

    public func bootstrap() async throws -> LiveActivityState {
        try await reconcile()
    }

    public func reconcile() async throws -> LiveActivityState {
        try Task.checkCancellation()
        discoveryGeneration &+= 1
        let generation = discoveryGeneration
        let detected = try await Task.detached(priority: .utility) { try ProcessScanner().scan() }.value
        try Task.checkCancellation()
        // A newer reconciliation supersedes a slower discovery.
        if generation != discoveryGeneration, let lastState { return lastState }
        let live = detected.filter { process in
            guard let started = process.startedAt else { return ProcessLiveness.isAlive(process.id) }
            return ProcessLiveness.startTime(process.id) == started
        }
        let state = reconcile(processes: live)
        return await checkRuntime(state, discovery: true)
    }

    public func watchdog() async -> LiveActivityState {
        let state = recheckTrackedTranscripts(validateProcesses: true)
        return await checkRuntime(state, discovery: false)
    }

    private func checkRuntime(_ state: LiveActivityState, discovery: Bool) async -> LiveActivityState {
        let elapsed = uptime()
        guard !Task.isCancelled, elapsed >= nextRuntimeCheck, !daemonEvidence.isEmpty,
              let daemon = processes.first(where: { $0.isManagedDaemon }),
              let started = daemon.startedAt else { return state }
        let now = now()
        let candidates = daemonEvidence.values.filter { session in
            session.processID == daemon.id && (discovery || runtimeChecks[session.id]?.status.type == "active"
                || (session.state == .working && now.timeIntervalSince(session.updatedAt) >= 30))
        }.sorted { $0.updatedAt > $1.updatedAt }
        guard !candidates.isEmpty else { return state }
        nextRuntimeCheck = elapsed + 60
        let home = homeDirectory
        let ids = candidates.map(\.id)
        let replies = await Task.detached(priority: .utility) {
            CodexRuntime.read(home: home, pid: daemon.id, ids: ids)
        }.value
        // A reply belongs only to the exact process and evidence we asked about.
        guard processes.contains(where: { $0.id == daemon.id && $0.startedAt == started }),
              ProcessLiveness.canMakeProgress(daemon.id, startedAt: started) else { return lastState ?? state }
        var changed = false
        for session in candidates where daemonEvidence[session.id] == session {
            guard let status = replies[session.id], ["active", "idle", "systemError"].contains(status.type) else { continue }
            let previous = runtimeChecks[session.id]
            let firstSeen = status.type == "active" && previous?.status.type == "active"
                ? previous?.firstSeen ?? now : now
            runtimeChecks[session.id] = RuntimeCheck(evidence: session, status: status, firstSeen: firstSeen,
                                                     processStart: started)
            changed = true
        }
        let current = lastState ?? state
        return changed ? makeState(needsProcessReconciliation: current.needsProcessReconciliation) : current
    }

    public func reconcile(processes: [DetectedAgentProcess]) -> LiveActivityState {
        discoveryGeneration &+= 1
        let processes = ClaudeSessionRegistry(homeDirectory: homeDirectory).applying(to: processes)
        self.processes = processes
        rebuildBindings()
        // Closing a chat releases its transcript while the host PID stays alive.
        sharedHostIDs = Set(processes.filter(\.isSharedCodexHost).map(\.id))
        hookProcessIDs.removeAll(keepingCapacity: true)
        unavailableProcessIDs = Set(processes.filter { $0.state.hasPrefix("T") || $0.state.hasPrefix("Z") }.map(\.id))
        hookCache.refresh()
        let hookRecords = hookCache.records
        refreshActiveCodexGoals()
        let transcriptRecords = ActivityLogScanner(homeDirectory: homeDirectory, scanner: incrementalScanner)
            .scanTranscriptRecords(processes: processes, hooks: hookRecords)

        transcriptSessions = Dictionary(
            uniqueKeysWithValues: transcriptRecords.map { record in
                let session = record.session
                return (
                    SessionKey(kind: session.kind, id: session.id),
                    TrackedSession(
                        activity: session,
                        transcriptPath: record.transcriptPath
                    )
                )
            }
        )
        incrementalScanner.retain(paths: Set(transcriptSessions.values.map(\.transcriptPath)))
        knownHookSessions = Set(hookRecords.map {
            SessionKey(kind: $0.kind, id: $0.sessionID)
        })
        refreshHookProcessLinks(records: hookRecords)

        return makeState(needsProcessReconciliation: false)
    }

    public func handleFileEvents(_ paths: [String]) -> LiveActivityState {
        let paths = paths.filter(eventPaths.contains)
        if paths.isEmpty, let lastState { return lastState }
        let rootEvent = paths.contains(where: eventPaths.requiresDiscovery)
        var hookFiles = Set(paths.filter(hookCache.containsEventPath))
        var discoverHooks = rootEvent
        for path in paths where transcriptKind(for: path) != nil {
            // The matching PreCompact hook may arrive before its own FSEvent.
            guard let key = transcriptSessions.first(where: { $0.value.transcriptPath == path })?.key else {
                discoverHooks = true
                break
            }
            hookFiles.formUnion(hookStore.observedFiles(kind: key.kind, sessionID: key.id))
        }
        let hooksChanged = discoverHooks
            ? hookCache.recheck(boundFiles: boundHookFiles.union(hookFiles))
            : hookCache.refresh(files: hookFiles)
        let hookRecords = hookCache.records
        var needsReconciliation = rootEvent || ClaudeSessionRegistry(homeDirectory: homeDirectory)
            .needsDiscovery(for: paths, processes: processes)

        if rootEvent || paths.contains(where: goalRegistry.containsEventPath) {
            refreshActiveCodexGoals()
        }

        var bindingsChanged = false
        for path in Set(paths) {
            guard let kind = transcriptKind(for: path) else { continue }
            let url = URL(fileURLWithPath: path)
            let old = transcriptSessions.first { $0.value.transcriptPath == path }?.key
            if updateTranscript(url, kind: kind, previousKey: old) {
                bindingsChanged = true
                needsReconciliation = true
            }
        }

        if hooksChanged {
            let hookKeys = Set(hookRecords.map { SessionKey(kind: $0.kind, id: $0.sessionID) })
            if !hookKeys.isSubset(of: knownHookSessions) { needsReconciliation = true }
            knownHookSessions = hookKeys
        }
        if hooksChanged || bindingsChanged { refreshHookProcessLinks(records: hookRecords) }

        if hooksChanged {
            let now = now()
            needsReconciliation = needsReconciliation || hookRecords.contains {
                now.timeIntervalSince($0.updatedAt) < 5
                    && hookProcessIDs[SessionKey(kind: $0.kind, id: $0.sessionID)] == nil
            }
        }

        return makeState(needsProcessReconciliation: needsReconciliation)
    }

    public func recheckWorkingTranscripts() -> LiveActivityState {
        recheckTrackedTranscripts()
    }

    /// Recheck only already-bound transcript files, including idle sessions so
    /// a missed task-start event is repaired as well as a missed task completion.
    public func recheckTrackedTranscripts(validateProcesses: Bool = false) -> LiveActivityState {
        if validateProcesses {
            unavailableProcessIDs = Set(processes.filter { process in
                !ProcessLiveness.canMakeProgress(process.id, startedAt: process.startedAt)
            }.map(\.id))
            var updated = processes
            var changed = false
            for (index, process) in processes.enumerated() where process.isSharedCodexHost {
                guard !unavailableProcessIDs.contains(process.id),
                      let paths = ProcessScanner.transcriptPaths(for: process.id),
                      paths != Set(process.openTranscriptPaths),
                      ProcessLiveness.canMakeProgress(process.id, startedAt: process.startedAt) else { continue }
                updated[index].openTranscriptPaths = paths.sorted()
                changed = true
            }
            if changed { return reconcile(processes: updated) }
        }
        let hooksChanged = hookCache.recheck(boundFiles: boundHookFiles)
        refreshActiveCodexGoals()
        let trackedSessions = transcriptSessions
        let hookRecords = hookCache.records
        var needsDiscovery = false
        if hooksChanged {
            refreshHookProcessLinks(records: hookRecords)
            let current = Set(hookRecords.map { SessionKey(kind: $0.kind, id: $0.sessionID) })
            needsDiscovery = current.subtracting(knownHookSessions).contains { key in
                !hasMatchingProcess(kind: key.kind, processID: hookProcessIDs[key])
            }
            knownHookSessions = current
        }

        for (key, tracked) in trackedSessions {
            let url = URL(fileURLWithPath: tracked.transcriptPath)
            if updateTranscript(url, kind: key.kind, previousKey: key) { needsDiscovery = true }
        }
        // An open file can be empty when it is first discovered.
        let knownPaths = Set(trackedSessions.values.map(\.transcriptPath))
        for path in Set(processes.flatMap(\.openTranscriptPaths)).subtracting(knownPaths) {
            if let kind = transcriptKind(for: path),
               updateTranscript(URL(fileURLWithPath: path), kind: kind, previousKey: nil) {
                needsDiscovery = true
            }
        }
        if needsDiscovery { refreshHookProcessLinks(records: hookRecords) }
        return makeState(needsProcessReconciliation: needsDiscovery)
    }

    /// Watchdog and event delivery must make the same decision for a rewritten file.
    private func updateTranscript(_ url: URL, kind: AgentKind, previousKey: SessionKey?) -> Bool {
        let path = url.standardizedFileURL.path
        guard let result = incrementalScanner.consume(url: url, kind: kind, hooks: hookCache.records) else {
            if let previousKey, !FileManager.default.fileExists(atPath: path) {
                transcriptSessions.removeValue(forKey: previousKey)
                return true
            }
            return false
        }
        let key = SessionKey(kind: kind, id: result.session.id)
        if let previousKey, key != previousKey { transcriptSessions.removeValue(forKey: previousKey) }
        let tracked = transcriptSessions[key]
        if let tracked, tracked.transcriptPath != path,
           processes.contains(where: { $0.openTranscriptPaths.contains(tracked.transcriptPath) }) {
            incrementalScanner.forget(url: url)
            return false
        }
        let known = tracked?.transcriptPath == path
        let pid = matchingProcessID(kind: kind, sessionID: key.id, workingDirectory: result.workingDirectory,
                                    transcriptPath: path, allowDirectoryFallback: result.session.agentName == nil)
        transcriptSessions[key] = TrackedSession(activity: result.session.bound(to: pid), transcriptPath: path)
        return !known || pid == nil || tracked?.activity.processID != pid
    }

    public func processExited(_ processID: Int32, startedAt: Date? = nil) -> LiveActivityState {
        guard let old = processes.first(where: { $0.id == processID }),
              startedAt == nil || startedAt == old.startedAt else {
            return lastState ?? makeState(needsProcessReconciliation: false)
        }
        for record in hookCache.records {
            let key = SessionKey(kind: record.kind, id: record.sessionID)
            if hookProcessIDs[key] == processID { hookStore.removeIfStillOwned(record, by: processID) }
        }
        processes.removeAll { $0.id == processID }
        sharedHostIDs.remove(processID)
        unavailableProcessIDs.remove(processID)
        rebuildBindings()
        for tracked in transcriptSessions.values where tracked.activity.processID == processID {
            incrementalScanner.forget(url: URL(fileURLWithPath: tracked.transcriptPath))
        }
        transcriptSessions = transcriptSessions.filter { $0.value.activity.processID != processID }
        hookCache.refresh()
        refreshHookProcessLinks(records: hookCache.records)
        return makeState(needsProcessReconciliation: true)
    }

    private func makeState(
        needsProcessReconciliation: Bool
    ) -> LiveActivityState {
        let now = now()
        let hookRecords = boundHooks
        var leaseKeys = Set<SessionKey>()
        daemonEvidence.removeAll(keepingCapacity: true)

        let statuses = AgentKind.allCases.map { kind in
            let kindProcesses = processes.filter { $0.kind == kind }
            let hooks = hookRecords.compactMap { record -> AgentSessionActivity? in
                guard record.kind == kind else { return nil }
                let key = SessionKey(kind: record.kind, id: record.sessionID)
                let linkedProcessID = hookProcessIDs[key]
                let matches = hasMatchingProcess(
                    kind: record.kind,
                    processID: linkedProcessID
                )
                guard !unavailableProcessIDs.contains(linkedProcessID ?? -1),
                      matches else { return nil }

                return AgentSessionActivity(
                    id: record.sessionID,
                    kind: record.kind,
                    state: record.state,
                    updatedAt: record.updatedAt,
                    projectName: URL(fileURLWithPath: record.cwd).lastPathComponent,
                    processID: linkedProcessID,
                    source: .hook, agentName: record.agentName, turnID: record.turnID, phase: record.phase
                )
            }

            let transcripts = transcriptSessions.values.compactMap { tracked -> AgentSessionActivity? in
                let session = tracked.activity
                guard session.kind == kind else { return nil }

                let matches = hasMatchingProcess(
                    kind: kind,
                    processID: session.processID
                )
                guard !unavailableProcessIDs.contains(session.processID ?? -1),
                      matches else { return nil }
                return session
            }

            let merged = AgentActivityEvidence.merge(hooks: hooks, transcripts: transcripts).map { session in
                let process = kindProcesses.first { $0.id == session.processID }
                // A transcript's original cwd can predate a project rename.
                // Use only its already-bound PID; never relax identity matching.
                let agentName = transcriptSessions[SessionKey(kind: kind, id: session.id)]?.activity.agentName
                    ?? session.agentName
                let project = agentName == nil ? process?.sessionWorkingDirectory.map { URL(fileURLWithPath: $0).lastPathComponent } : nil
                let named = session.bound(to: session.processID, project: project, agent: agentName)
                return AgentActivityEvidence.forProcessLifetime(
                    named, startedAt: process?.startedAt
                )
            }
            let validGoals = activeCodexGoals.filter { id, updated in
                guard let session = merged.first(where: { $0.id == id }),
                      let process = kindProcesses.first(where: { $0.id == session.processID }) else { return false }
                return process.startedAt.map { updated.timeIntervalSince1970 >= floor($0.timeIntervalSince1970) } ?? true
            }
            let candidates = AgentActivityEvidence.applyingActiveCodexGoals(merged, activeGoals: validGoals).map { session in
                guard kind == .codex, session.source != .goal,
                      let daemon = kindProcesses.first(where: { $0.id == session.processID && $0.isManagedDaemon }),
                      let started = daemon.startedAt else { return session }
                daemonEvidence[session.id] = session
                guard let check = runtimeChecks[session.id], check.evidence == session, check.processStart == started else {
                    runtimeChecks.removeValue(forKey: session.id)
                    return session
                }
                return check.status.applying(to: session, firstSeen: check.firstSeen)
            }
            leaseKeys.formUnion(candidates.map { SessionKey(kind: $0.kind, id: $0.id) })
            let sessions = applyingProgressDeadlines(candidates, now: now)
            let state: AgentActivity
            if kindProcesses.isEmpty && sessions.isEmpty {
                state = .offline
            } else if sessions.contains(where: { $0.state == .working }) {
                state = .working
            } else {
                state = .idle
            }

            return AgentStatus(
                kind: kind,
                state: state,
                runningProcessCount: kindProcesses.count,
                sessions: sessions
            )
        }

        runtimeChecks = runtimeChecks.filter { daemonEvidence[$0.key] != nil }
        progressLeases = progressLeases.filter { leaseKeys.contains($0.key) }
        revision &+= 1
        var state = LiveActivityState(
            revision: revision,
            snapshot: AgentSnapshot(capturedAt: now, statuses: statuses),
            processIDs: processes.map(\.id),
            transcriptPaths: Array(Set(
                transcriptSessions.values.map(\.transcriptPath)
                    + processes.flatMap(\.openTranscriptPaths)
            )).sorted(),
            goalDatabasePaths: goalRegistry.observedPaths,
            needsProcessReconciliation: needsProcessReconciliation
        )
        for process in processes { state.processStarts[process.id] = process.startedAt }
        lastState = state
        return state
    }

    private func applyingProgressDeadlines(_ sessions: [AgentSessionActivity], now: Date) -> [AgentSessionActivity] {
        let elapsed = uptime()
        let timeout = AgentActivityEvidence.inactivityTimeout
        return sessions.map { session in
            let key = SessionKey(kind: session.kind, id: session.id)
            guard session.state == .working else { progressLeases.removeValue(forKey: key); return session }
            if progressLeases[key]?.evidenceAt != session.updatedAt {
                // A backwards wall-clock adjustment cannot indefinitely extend
                // the same evidence. Genuine new progress can renew the lease.
                let age = max(0, now.timeIntervalSince(session.updatedAt))
                progressLeases[key] = ProgressLease(evidenceAt: session.updatedAt,
                    deadline: elapsed + max(0, timeout - age))
            }
            let expired = elapsed >= (progressLeases[key]?.deadline ?? elapsed)
            return AgentActivityEvidence.expiringInactiveSessions([session],
                now: expired ? session.updatedAt.addingTimeInterval(timeout) : now).first!
        }
    }

    private func refreshActiveCodexGoals() {
        let fingerprints = goalRegistry.observedPaths.map { FileFingerprint(path: $0) }
        guard fingerprints != goalFingerprints else { return }
        if let goals = try? goalRegistry.readActiveGoals() {
            activeCodexGoals = goals
            goalFingerprints = fingerprints
        }
    }

    private func hasMatchingProcess(
        kind: AgentKind,
        processID: Int32?
    ) -> Bool {
        // An open agent in the same folder does not prove this session exists.
        // Binding must happen first; otherwise orphaned hooks live indefinitely.
        guard let processID else { return false }
        return processes.contains { $0.kind == kind && $0.id == processID }
    }

    private func rebuildBindings() {
        bindings = Dictionary(grouping: processes, by: \.kind).mapValues(SessionProcessIndex.init)
    }

    private func matchingProcessID(kind: AgentKind, sessionID: String, workingDirectory: String,
                                   transcriptPath: String?, allowDirectoryFallback: Bool = true) -> Int32? {
        bindings[kind]?.owner(id: sessionID, path: transcriptPath, cwd: workingDirectory,
                              kind: kind, allowDirectory: allowDirectoryFallback)
    }

    private func refreshHookProcessLinks(records: [HookStateRecord]) {
        hookProcessIDs.removeAll(keepingCapacity: true)
        boundHookFiles.removeAll(keepingCapacity: true)
        boundHooks.removeAll(keepingCapacity: true)
        for record in records {
            let key = SessionKey(kind: record.kind, id: record.sessionID)
            let explicit = record.processID.flatMap { pid in
                !sharedHostIDs.contains(pid) && hasMatchingProcess(kind: record.kind, processID: pid) ? pid : nil
            }
            let pid = transcriptSessions[key]?.activity.processID
                ?? matchingProcessID(kind: record.kind, sessionID: record.sessionID, workingDirectory: record.cwd,
                                     transcriptPath: nil, allowDirectoryFallback: false)
                ?? explicit
            if let pid {
                hookProcessIDs[key] = pid
                boundHooks.append(record)
            }
        }
        for key in Set(hookProcessIDs.keys).union(transcriptSessions.keys) {
            boundHookFiles.formUnion(hookStore.observedFiles(kind: key.kind, sessionID: key.id))
        }
    }

    private func transcriptKind(for path: String) -> AgentKind? {
        guard URL(fileURLWithPath: path).pathExtension == "jsonl" else { return nil }
        let normalized = normalizedPath(path)
        let codexRoot = normalizedPath(homeDirectory.appendingPathComponent(".codex/sessions").path) + "/"
        let claudeRoot = normalizedPath(homeDirectory.appendingPathComponent(".claude/projects").path) + "/"

        if normalized.hasPrefix(codexRoot) { return .codex }
        if normalized.hasPrefix(claudeRoot) { return .claude }
        return nil
    }

    private func normalizedPath(_ path: String) -> String {
        URL(fileURLWithPath: path).standardizedFileURL.path
    }
}
