import Foundation
import Testing
@testable import DremCore

struct AgentRecoveryTests {
    private let metadata = #"{"type":"session_meta","payload":{"id":"demo","cwd":"/demo"}}"#
    private let start = #"{"type":"event_msg","payload":{"type":"task_started","turn_id":"one"}}"#
    private let stop = #"{"type":"event_msg","payload":{"type":"task_complete","turn_id":"one"}}"#
    private let token = #"{"type":"event_msg","payload":{"type":"token_count"}}"#

    private func makeHome() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root.appendingPathComponent(".codex/sessions"), withIntermediateDirectories: true)
        return root
    }

    private func process(_ id: Int32, launch: Date? = nil) -> DetectedAgentProcess {
        DetectedAgentProcess(id: id, parentPID: 1, kind: .codex, elapsed: "00:01",
            state: "S", command: "codex", sessionIDHint: "demo", startedAt: launch)
    }

    private func hook(_ event: String, turn: String) throws -> HookInput {
        let data = try JSONSerialization.data(withJSONObject: [
            "session_id": "demo", "cwd": "/demo", "hook_event_name": event, "turn_id": turn
        ])
        return try JSONDecoder().decode(HookInput.self, from: data)
    }

    @Test func growingRewriteWithNewMtimeMustReclassify() throws {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let log = home.appendingPathComponent(".codex/sessions/demo.jsonl")
        try Data((metadata + "\n" + start + "\n").utf8).write(to: log)
        let scanner = IncrementalTranscriptScanner()
        #expect(scanner.consume(url: log, kind: .codex)?.session.state == .working)
        let handle = try FileHandle(forWritingTo: log)
        try handle.truncate(atOffset: 0)
        try handle.write(contentsOf: Data(([metadata, stop, token, ""].joined(separator: "\n")).utf8))
        try handle.close()
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(2)], ofItemAtPath: log.path)
        #expect(scanner.consume(url: log, kind: .codex)?.session.state == .idle)
    }

    @Test func exitCannotEraseResumedHook() async throws {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let store = HookStateStore(homeDirectory: home)
        let engine = LiveActivityEngine(homeDirectory: home)
        try store.record(input: hook("UserPromptSubmit", turn: "one"), kind: .codex, processID: nil)
        _ = await engine.reconcile(processes: [process(101)])
        try store.record(input: hook("UserPromptSubmit", turn: "two"), kind: .codex, processID: nil)
        _ = await engine.processExited(101)
        #expect(store.readAll().count == 1)
        #expect(await engine.reconcile(processes: [process(202)]).snapshot.workingCount == 1)
    }

    @Test func lateStopCannotEndAnotherTurn() throws {
        let next = start.replacingOccurrences(of: "one", with: "two")
        #expect(ActivityLogScanner.classifyCodexLog([start, next, stop].joined(separator: "\n")) == .working)
    }

    @Test func delayedPIDExitAndUnrelatedEventCannotChangeOwner() async throws {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let store = HookStateStore(homeDirectory: home)
        let launch = Date().addingTimeInterval(-10)
        let engine = LiveActivityEngine(homeDirectory: home)
        try store.record(input: hook("UserPromptSubmit", turn: "two"), kind: .codex, processID: nil)
        let initial = await engine.reconcile(processes: [process(101, launch: launch)])
        #expect(initial.snapshot.hasWorkingAgent)
        let late = await engine.processExited(101, startedAt: launch.addingTimeInterval(-1))
        #expect(late.revision == initial.revision)
        #expect(!(await engine.processExited(101, startedAt: launch)).snapshot.hasWorkingAgent)
        let unrelated = await engine.handleFileEvents([store.directoryURL.path])
        #expect(!unrelated.snapshot.hasWorkingAgent)
    }

    @Test func missedOpenAndCloseOnSharedHost() async throws {
        let home = try makeHome().resolvingSymlinksInPath()
        defer { try? FileManager.default.removeItem(at: home) }
        let log = home.appendingPathComponent(".codex/sessions/demo.jsonl")
        try Data((metadata + "\n" + start + "\n").utf8).write(to: log)
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/bin/sh")
        child.arguments = ["-c", #"exec 3<"$1"; echo +; read x; exec 3<&-; echo -; read x"#, "fixture", log.path]
        let input = Pipe()
        let output = Pipe()
        child.standardInput = input
        child.standardOutput = output
        try child.run()
        defer {
            try? input.fileHandleForWriting.close()
            child.waitUntilExit()
        }
        let ready = try output.fileHandleForReading.read(upToCount: 2)
        #expect(ready == Data("+\n".utf8))
        let pid = child.processIdentifier
        let host = DetectedAgentProcess(id: pid, parentPID: 1, kind: .codex, elapsed: "00:01",
            state: "S", command: "codex", startedAt: ProcessLiveness.startTime(pid), isAppServer: true)
        let engine = LiveActivityEngine(homeDirectory: home)
        #expect(!(await engine.reconcile(processes: [host])).snapshot.hasWorkingAgent)
        let discovered = await engine.watchdog()
        #expect(discovered.snapshot.workingCount == 1)
        let observed = try #require(discovered.transcriptPaths.first)
        #expect(URL(fileURLWithPath: observed).resolvingSymlinksInPath().path == log.resolvingSymlinksInPath().path)
        try input.fileHandleForWriting.write(contentsOf: Data("close\n".utf8))
        let closed = try output.fileHandleForReading.read(upToCount: 2)
        #expect(closed == Data("-\n".utf8))
        let idle = await engine.watchdog()
        #expect(idle.transcriptPaths.isEmpty)
        #expect(!idle.snapshot.hasWorkingAgent)
        #expect(child.isRunning)
    }

    @Test func partialUTF8AndUnterminatedRecordSurviveSeparateNotifications() throws {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let log = home.appendingPathComponent(".codex/sessions/demo.jsonl")
        try Data((metadata + "\n" + start + "\n").utf8).write(to: log)
        let scanner = IncrementalTranscriptScanner()
        #expect(scanner.consume(url: log, kind: .codex)?.session.state == .working)
        let file = try FileHandle(forWritingTo: log)
        defer { try? file.close() }
        try file.seekToEnd()
        let line = Data(#"{"type":"event_msg","payload":{"type":"task_complete","note":"🍏","turn_id":"one"}}"#.utf8)
        let split = try #require(line.firstIndex(of: 0xf0)) + 2
        try file.write(contentsOf: line.prefix(split))
        #expect(scanner.consume(url: log, kind: .codex)?.session.state == .working)
        try file.write(contentsOf: line.dropFirst(split))
        #expect(scanner.consume(url: log, kind: .codex)?.session.state == .idle)
        #expect(scanner.consume(url: log, kind: .codex)?.bytesRead == 0)
    }

    @Test func sameTurnCompactionCanContinueButTerminalTurnCannotBeReplayed() {
        let context = #"{"type":"turn_context","payload":{"turn_id":"one"}}"#
        let final = #"{"type":"response_item","payload":{"type":"message","role":"assistant","phase":"final_answer"}}"#
        let tool = #"{"type":"response_item","payload":{"type":"function_call"}}"#
        let continued = [start, final, context, tool].joined(separator: "\n")
        let finished = [start, stop, context, tool].joined(separator: "\n")
        #expect(ActivityLogScanner.classifyCodexLog(continued) == .working)
        #expect(ActivityLogScanner.classifyCodexLog(finished) == .idle)
    }

    @Test func hookStopFromPriorTurnIsIgnored() throws {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let store = HookStateStore(homeDirectory: home)
        try store.record(input: hook("UserPromptSubmit", turn: "one"), kind: .codex, processID: 101)
        try store.record(input: hook("UserPromptSubmit", turn: "two"), kind: .codex, processID: 101)
        try store.record(input: hook("Stop", turn: "one"), kind: .codex, processID: 101)
        #expect(store.readAll().first?.state == .working)
        try store.record(input: hook("Stop", turn: "two"), kind: .codex, processID: 101)
        #expect(store.readAll().first?.state == .idle)
    }

    @Test func runtimeStatusIsBoundedAndCannotExtendStaleWork() {
        let now = Date()
        let working = AgentSessionActivity(id: "demo", kind: .codex, state: .working,
            updatedAt: now.addingTimeInterval(-900), projectName: "demo", processID: 101, source: .transcript)
        let active = CodexRuntime.Status(type: "active", activeFlags: ["waitingOnApproval"])
        let verified = active.applying(to: working, firstSeen: now)
        #expect(verified.phase == .awaitingApproval)
        #expect(AgentActivityEvidence.expiringInactiveSessions([verified], now: now)[0].phase == .expired)
        let idle = CodexRuntime.Status(type: "idle", activeFlags: nil)
        #expect(idle.applying(to: working, firstSeen: now).state == .idle)
        let fresh = working.transitioning(to: .working, phase: .tool, at: now)
        #expect(idle.applying(to: fresh, firstSeen: now) == fresh)
        let unknown = CodexRuntime.Status(type: "notLoaded", activeFlags: nil)
        #expect(unknown.applying(to: working, firstSeen: now) == working)
        let goal = working.transitioning(to: .working, phase: .running, source: .goal)
        #expect(idle.applying(to: goal, firstSeen: now) == goal)
    }

    @Test func replayThousandTurnsWithDuplicatesDelayedStopsAndMissedEvents() async throws {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let log = home.appendingPathComponent(".codex/sessions/demo.jsonl")
        try Data((metadata + "\n").utf8).write(to: log)
        let engine = LiveActivityEngine(homeDirectory: home)
        var host = process(101)
        host.openTranscriptPaths = [log.path]
        _ = await engine.reconcile(processes: [host])
        let file = try FileHandle(forWritingTo: log)
        defer { try? file.close() }
        try file.seekToEnd()
        for index in 1...1_000 {
            let begin = start.replacingOccurrences(of: "one", with: "\(index)")
            let finish = stop.replacingOccurrences(of: "one", with: "\(index)")
            let late = stop.replacingOccurrences(of: "one", with: "\(index - 1)")
            try file.write(contentsOf: Data([begin, begin, late, token, ""].joined(separator: "\n").utf8))
            let working = index.isMultiple(of: 5) ? await engine.recheckTrackedTranscripts()
                : await engine.handleFileEvents([log.path, log.path])
            let session = try #require(working.snapshot.status(for: .codex).workingSessions.first)
            #expect(session.turnID == "\(index)")
            try file.write(contentsOf: Data([finish, finish, begin, token, ""].joined(separator: "\n").utf8))
            let idle = index.isMultiple(of: 3) ? await engine.recheckTrackedTranscripts()
                : await engine.handleFileEvents([log.path])
            #expect(!idle.snapshot.hasWorkingAgent)
        }
        #expect(IncrementalTranscriptScanner().consume(url: log, kind: .codex)?.session.state == .idle)
    }
}
