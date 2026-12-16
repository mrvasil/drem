import DremCore
import Foundation
import Testing
@testable import Drem

struct BackgroundAgentTests {
    private func write(_ text: String, to file: URL) throws {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data((text + "\n").utf8).write(to: file, options: .atomic)
    }

    @Test func codexCLIAndDesktopHostsTrackWorkersIndependently() async throws {
        let daemon = "/Users/example/.codex/packages/app-server-daemon/releases/v1/bin/codex"
        let desktop = "/Applications/ChatGPT.app/Contents/Resources/codex-cli/CodexCLI.app/Contents/MacOS/codex"
        for executable in [daemon, desktop] {
            let args = "300 1 01:00 S /truncated/path \(executable) -c features.example=true app-server --listen unix://"
            let process = try #require(ProcessScanner.parse(line: args[...]))
            #expect(process.kind == .codex && process.isAppServer == true)
        }
        let supervisor = "301 1 01:00 S /truncated/path \(daemon) app-server daemon pid-update-loop"
        #expect(ProcessScanner.parse(line: supervisor[...]) == nil)

        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        let logs = home.appendingPathComponent(".codex/sessions")
        let parent = logs.appendingPathComponent("parent.jsonl")
        let child = logs.appendingPathComponent("child.jsonl")
        let detached = logs.appendingPathComponent("detached.jsonl")
        let start = #"{"type":"event_msg","payload":{"type":"task_started"}}"#
        let end = #"{"type":"event_msg","payload":{"type":"task_complete"}}"#
        let ordinary = { (id: String) in #"{"type":"session_meta","payload":{"id":"\#(id)","cwd":"/work/project"}}"# }
        let childMeta = #"{"type":"session_meta","payload":{"id":"child","cwd":"/work/project","source":{"subagent":{"thread_spawn":{"parent_thread_id":"parent","agent_nickname":"Scout"}}},"subagent_history_start_ordinal":5}}"#
        let replay = #"{"ordinal":2,"type":"event_msg","payload":{"type":"task_started"}}"#
        try write(ordinary("parent") + "\n" + start, to: parent)
        try write(childMeta + "\n" + replay, to: child)
        try write(ordinary("detached") + "\n" + start, to: detached)

        let host = DetectedAgentProcess(id: 300, parentPID: 301, kind: .codex, elapsed: "01:00",
            state: "S", command: daemon, workingDirectory: "/", openTranscriptPaths: [parent.path, child.path], isAppServer: true)
        let worker = DetectedAgentProcess(id: 305, parentPID: 1, kind: .codex, elapsed: "01:00",
            state: "S", command: "codex", workingDirectory: "/work/project", openTranscriptPaths: [detached.path])
        let engine = LiveActivityEngine(homeDirectory: home)
        let initial = await engine.reconcile(processes: [host, worker])
        #expect(Set(initial.snapshot.status(for: .codex).workingSessions.map(\.id)) == ["parent", "detached"])

        let ownStart = #"{"ordinal":5,"type":"event_msg","payload":{"type":"task_started"}}"#
        try write(childMeta + "\n" + replay + "\n" + ownStart, to: child)
        try write(ordinary("parent") + "\n" + end, to: parent)
        let working = await engine.handleFileEvents([child.path, parent.path])
        let sessions = working.snapshot.status(for: .codex).workingSessions
        #expect(Set(sessions.map(\.id)) == ["child", "detached"])
        #expect(sessions.first { $0.id == "child" }?.agentName == "Scout")
        #expect(sessions.first { $0.id == "child" }?.projectName == "project")
        #expect(AgentMenuState(snapshot: working.snapshot).rows[0].sessions.contains { $0.project == "project · Scout" })
        let exited = await engine.processExited(worker.id)
        #expect(exited.snapshot.status(for: .codex).workingSessions.map(\.id) == ["child"])
        let abort = #"{"ordinal":6,"type":"event_msg","payload":{"type":"turn_aborted"}}"#
        try write(childMeta + "\n" + ownStart + "\n" + abort, to: child)
        #expect(!(await engine.recheckTrackedTranscripts()).snapshot.hasWorkingAgent)
    }

    @Test(arguments: [true, false])
    func claudeBackgroundSiblingsSurviveParentStopAndMergeWithTheirHooks(parentOpen: Bool) async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        let root = home.appendingPathComponent(".claude/projects/demo")
        let parent = root.appendingPathComponent("parent.jsonl")
        let children = root.appendingPathComponent("parent/subagents")
        let idle = #"{"timestamp":"2026-01-01T00:00:00Z","type":"assistant","sessionId":"parent","cwd":"/demo","message":{"stop_reason":"end_turn"}}"#
        let started = #"{"timestamp":"2026-01-01T00:00:00Z","type":"user","sessionId":"parent","cwd":"/demo","isSidechain":true}"#
        let first = children.appendingPathComponent("agent-one.jsonl")
        let second = children.appendingPathComponent("agent-two.jsonl")
        try write(idle, to: parent)
        try write(started, to: first)
        try write(started, to: second)
        for index in 0..<41 {
            try write("{}", to: root.appendingPathComponent("history-\(index).jsonl"))
        }
        let now = Date(timeIntervalSince1970: 1_767_225_605)
        let store = HookStateStore(homeDirectory: home)
        func hook(_ event: String, agent: String, offset: Double) throws {
            let json = #"{"session_id":"parent","agent_id":"\#(agent)","cwd":"/demo","hook_event_name":"\#(event)"}"#
            try store.record(input: JSONDecoder().decode(HookInput.self, from: Data(json.utf8)),
                             kind: .claude, processID: nil, now: now.addingTimeInterval(offset))
        }
        try hook("SubagentStart", agent: "one", offset: -2)
        try hook("SubagentStart", agent: "three", offset: -1)
        let proc = DetectedAgentProcess(id: 400, parentPID: 1, kind: .claude, elapsed: "01:00", state: "S",
            command: "claude", workingDirectory: "/demo", openTranscriptPaths: parentOpen ? [parent.path] : [],
            sessionIDHint: parentOpen ? nil : "parent")
        let engine = LiveActivityEngine(homeDirectory: home, now: { now })
        let initial = await engine.reconcile(processes: [proc])
        #expect(Set(initial.snapshot.status(for: .claude).workingSessions.compactMap(\.agentName)) == ["one", "two", "three"])
        #expect(initial.snapshot.workingCount == 3)
        try hook("SubagentStop", agent: "one", offset: 0)
        let remaining = await engine.handleFileEvents([store.directoryURL.path])
        #expect(Set(remaining.snapshot.status(for: .claude).workingSessions.compactMap(\.agentName)) == ["two", "three"])
        let stopped = await engine.processExited(proc.id)
        #expect(!stopped.snapshot.hasWorkingAgent)
    }
}
