@testable import DremCore
import Combine
import Foundation
import Testing
import SwiftUI
@testable import Drem

@MainActor
struct AgentMenuTests {
    private func snapshot(_ state: AgentActivity, timestamp: Date = Date(), ids: [String] = ["one"]) -> AgentSnapshot {
        AgentSnapshot(capturedAt: timestamp, statuses: [
            AgentStatus(kind: .codex, state: state, runningProcessCount: state == .offline ? 0 : ids.count,
                sessions: state == .offline ? [] : ids.map {
                    AgentSessionActivity(id: $0, kind: .codex, state: state, updatedAt: timestamp,
                                         projectName: "demo-project", processID: 100, source: .transcript)
                })
        ])
    }

    @Test func diagnosticsUseLatestObservationWithoutChangingRows() {
        let monitor = AgentMonitor(startAutomatically: false)
        let presentation = AgentMenuPresentation(monitor: monitor)
        #expect(presentation.diagnostics(for: .codex) == nil)
        for revision in 1...2 {
            let time = Date(timeIntervalSince1970: Double(revision) * 86400)
            monitor.apply(LiveActivityState(revision: UInt64(revision), snapshot: snapshot(.working, timestamp: time),
                processIDs: [], transcriptPaths: [], goalDatabasePaths: [], needsProcessReconciliation: false))
            let details = presentation.diagnostics(for: .codex)
            #expect(details?.contains("Журнал сессии") == true)
            #expect(details?.contains(time.formatted(date: .abbreviated, time: .standard)) == true)
        }
    }

    @Test func timestampOnlyWritesDoNotRedrawTheMenu() {
        let events = PassthroughSubject<AgentSnapshot, Never>()
        var updates: [AgentMenuState] = []
        let subscription = events.map(AgentMenuState.init).removeDuplicates().sink { updates.append($0) }
        for second in 0..<1_000 {
            events.send(snapshot(.working, timestamp: Date(timeIntervalSince1970: Double(second))))
        }
        #expect(updates.count == 1)
        events.send(snapshot(.idle))
        events.send(snapshot(.working))
        events.send(snapshot(.offline))
        #expect(updates.map { $0.workingCount } == [1, 0, 1, 0])
        withExtendedLifetime(subscription) {}
    }

    @Test func reorderedActivityDoesNotMoveProjectsAndSameDirectorySessionsStayDistinct() {
        let first = AgentMenuState(snapshot: snapshot(.working, ids: ["one", "two"]))
        let second = AgentMenuState(snapshot: snapshot(.working, ids: ["two", "one"]))
        #expect(first == second)
        #expect(first.workingCount == 2)
        #expect(first.rows[0].sessions.map(\.id) == ["one", "two"])
        #expect(first != AgentMenuState(snapshot: snapshot(.working, ids: ["two"])))
    }

    @Test func onlyWorkingAgentsAreVisibleAndInitialScanRemainsDistinct() {
        let idle = AgentMenuState(snapshot: snapshot(.idle))
        let offline = AgentMenuState(snapshot: snapshot(.offline))
        #expect(idle == offline)
        #expect(idle.workingCount == 0)
        #expect(idle.rows.isEmpty)
        #expect(offline.rows.isEmpty)
        #expect(AgentMenuState(snapshot: .empty).isLoading)
        #expect(!offline.isLoading)
    }

    @Test func longQueuesAreIndependentAndRepeatedProjectsHaveDistinctLabels() {
        let many = snapshot(.working, ids: (0..<20).map(String.init)).status(for: .codex)
        let claude = AgentSessionActivity(id: "background", kind: .claude, state: .working,
            updatedAt: Date(), projectName: "design", processID: 102, source: .hook, agentName: "Scout")
        let idle = AgentSessionActivity(id: "done", kind: .claude, state: .idle,
            updatedAt: Date(), projectName: "old", processID: 102, source: .hook)
        let second = AgentStatus(kind: .claude, state: .working, runningProcessCount: 1, sessions: [claude, idle])
        let menu = AgentMenuState(snapshot: AgentSnapshot(statuses: [many, second]))
        #expect(menu.rows.map(\.kind) == [.codex, .claude])
        #expect(menu.workingCount == 21)
        #expect(menu.rows.map(\.scrolls) == [true, false])
        #expect(Set(menu.rows[0].sessions.map(\.project)).count == 20)
        #expect(menu.rows[1].sessions.map(\.project) == ["design · Scout"])
        #expect(menu.rows[1].sessions[0].isChild)
        let solo = AgentMenuState(snapshot: AgentSnapshot(statuses: [second]))
        #expect(solo.rows.map(\.kind) == [.claude])
    }

    @Test func agentButtonDoesNotResizePanelWhileLidWriteIsPending() {
        let suite = "DremTests.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        var requested: Bool?
        let awake = KeepAwakeManager(defaults: defaults, monitorSystem: false,
            clamshellWrite: { value, _ in requested = value },
            clamshellRestoreSync: { true }, clamshellConfigured: true, batterySnapshot: { nil })
        defer { awake.deactivate(reason: .quit) }
        awake.recoverIfNeeded()
        awake.agentActivityDidChange(hasWorkingAgent: true)
        let monitor = AgentMonitor(startAutomatically: false)
        let presentation = AgentMenuPresentation(monitor: monitor)
        let away = AwayModeController(keepAwake: awake)
        func panelSize() -> CGSize {
            NSHostingView(rootView: StatusPanel(presentation: presentation,
                keepAwake: awake, awayMode: away, openSettings: {})).intrinsicContentSize
        }
        let initial = panelSize()
        #expect(initial.height > 0 && !awake.isKeepingAwake)
        awake.whileAgentsWork = true
        #expect(requested == true && !awake.clamshellActive && awake.isKeepingAwake)
        #expect(panelSize() == initial)
    }

    @Test func artworkShipsForBothProviders() throws {
        let codex = try #require(AgentArtwork.codex)
        let claude = try #require(AgentArtwork.claude)
        #expect(codex.isValid && claude.isValid)
        #expect(codex.isTemplate)
        #expect(codex.tiffRepresentation != claude.tiffRepresentation)
    }

    @Test func sliderUsesEverySupportedDurationAndEndsAtInfinity() {
        #expect(WakeDuration.minutes == [15, 30, 60, 120, 240, 480, 0])
        for value in WakeDuration.stops {
            #expect(WakeDuration.value(at: Double(WakeDuration.index(of: value))) == value)
        }
        #expect(WakeDuration.value(at: -1) == nil)
        #expect(WakeDuration.value(at: 20) == 0)
        #expect(WakeDuration.label(0) == "Бессрочно")
    }

    @Test func popoverOpeningDoesNotDependOnApplicationActivation() {
        var gate = PopoverPresentationGate()

        let initialSchedule = gate.requestPresentation()
        let presentationWithoutActivation = gate.consumePresentation()
        let duplicatePresentation = gate.consumePresentation()

        #expect(initialSchedule)
        #expect(presentationWithoutActivation)
        #expect(!duplicatePresentation)
    }

    @Test func chatGPTChatsHaveIndependentActivityAndProjectNames() async throws {
        let executable = "/Applications/ChatGPT.app/Contents/Resources/codex-cli/CodexCLI.app/Contents/MacOS/codex"
        let line = " 3745 3736 14:19:37 S /Applications/Ch \(executable) -c features.code_mode_host=true app-server"
        let host = try #require(ProcessScanner.parse(line: line[...]))
        #expect(ProcessScanner.parse(line: "3615 1 14:19:39 S /Applications/Ch /Applications/ChatGPT.app/Contents/MacOS/ChatGPT") == nil)

        let home = FileManager.default.temporaryDirectory.appendingPathComponent("Drem-Desktop-\(UUID())")
        let directory = home.appendingPathComponent(".codex/sessions")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let logs = try ["first", "second"].map { id in
            let log = directory.appendingPathComponent("\(id).jsonl")
            try Data("""
            {"type":"session_meta","payload":{"id":"\(id)","cwd":"/projects/\(id)"}}
            {"timestamp":"2026-01-01T00:00:00Z","type":"event_msg","payload":{"type":"task_started"}}

            """.utf8).write(to: log)
            return log
        }
        let process = DetectedAgentProcess(id: host.id, parentPID: host.parentPID, kind: host.kind,
            elapsed: host.elapsed, state: host.state, command: host.command,
            workingDirectory: "/", openTranscriptPaths: logs.map(\.path))
        let now = Date(timeIntervalSince1970: 1_767_225_602) // 2026-01-01T00:00:02Z
        let engine = LiveActivityEngine(homeDirectory: home, now: { now })
        let initial = await engine.reconcile(processes: [process])
        #expect(AgentMenuState(snapshot: initial.snapshot).rows[0].sessions.map(\.project) == ["first", "second"])
        for (index, log) in logs.enumerated() {
            let handle = try FileHandle(forWritingTo: log)
            try handle.seekToEnd()
            let event = index == 0 ? "task_complete" : "turn_aborted"
            let line = #"{"timestamp":"2026-01-01T00:00:01Z","type":"event_msg","payload":{"type":"\#(event)"}}"#
            try handle.write(contentsOf: Data((line + "\n").utf8))
            try handle.close()
            let state = await engine.handleFileEvents([log.path])
            #expect(state.snapshot.status(for: .codex).workingSessions.map(\.id) == (index == 0 ? ["second"] : []))
        }
        let store = HookStateStore(homeDirectory: home)
        let payload = Data(#"{"session_id":"first","cwd":"/projects/first","hook_event_name":"UserPromptSubmit"}"#.utf8)
        try store.record(input: JSONDecoder().decode(HookInput.self, from: payload), kind: .codex, processID: host.id, now: now)
        let resumed = await engine.reconcile(processes: [process])
        #expect(resumed.snapshot.workingCount == 1)
        let closed = await engine.reconcile(processes: [host])
        #expect(closed.snapshot.status(for: .codex).state == .idle)
    }

    @Test func exactBoundProcessSuppliesRenamedProjectForPresentation() async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("Drem-Project-\(UUID())")
        let directory = home.appendingPathComponent(".codex/sessions")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let log = directory.appendingPathComponent("session.jsonl")
        try Data("""
        {"type":"session_meta","payload":{"id":"one","cwd":"/tmp/old-name"}}
        {"type":"event_msg","payload":{"type":"task_started"}}

        """.utf8).write(to: log)
        let process = DetectedAgentProcess(id: 303, parentPID: 1, kind: .codex, elapsed: "01:00", state: "S", command: "codex",
            workingDirectory: "/tmp/new-name", openTranscriptPaths: [log.path])
        let engine = LiveActivityEngine(homeDirectory: home)
        let result = await engine.reconcile(processes: [process])
        #expect(result.snapshot.status(for: .codex).workingSessions.first?.projectName == "new-name")
        #expect(result.snapshot.workingCount == 1)
    }
}
