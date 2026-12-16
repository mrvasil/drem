import Foundation

@main struct Bench {
    static func main() async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        let store = HookStateStore(homeDirectory: home)
        let dir = home.appendingPathComponent(".codex/sessions")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        for i in 0..<160 {
            let input = try JSONDecoder().decode(HookInput.self, from: Data("""
            {"session_id":"past-\(i)","cwd":"/tmp/demo","hook_event_name":"SessionStart"}
            """.utf8))
            try store.record(input: input, kind: .codex, processID: nil, now: .distantPast)
        }
        let logs = try (0..<12).map { i in
            let path = dir.appendingPathComponent("rollout-2026-12-16T01-02-03-work-\(i).jsonl")
            try Data("""
            {"type":"session_meta","payload":{"id":"work-\(i)","cwd":"/tmp/project"}}
            {"type":"event_msg","payload":{"type":"task_started"}}

            """.utf8).write(to: path)
            return path
        }
        let p = DetectedAgentProcess(id: 111, parentPID: 1, kind: .codex, elapsed: "01:00", state: "S", command: "codex", openTranscriptPaths: logs.map(\.path))
        let engine = LiveActivityEngine(homeDirectory: home)
        _ = await engine.reconcile(processes: [p])
        let handle = try FileHandle(forWritingTo: logs[0])
        defer { try? handle.close() }
        try handle.seekToEnd()
        let noise = home.appendingPathComponent(".codex/log/codex-tui.log").path
        let noiseStart = ContinuousClock.now
        for _ in 0..<200 { _ = await engine.handleFileEvents([noise]) }
        print("200 unrelated events:", noiseStart.duration(to: .now))
        let hooksStart = ContinuousClock.now
        for _ in 0..<50 { _ = await engine.handleFileEvents([store.directoryURL.path]) }
        print("50 hook directory events:", hooksStart.duration(to: .now))

        let start = ContinuousClock.now
        for _ in 0..<150 {
            try handle.write(contentsOf: Data("{\"type\":\"response_item\",\"payload\":{\"type\":\"function_call\"}}\n".utf8))
            let state = await engine.handleFileEvents([logs[0].path])
            precondition(state.snapshot.workingCount == 12)
        }
        print("150 writes, 12 concurrent sessions, 160 hooks:", start.duration(to: .now))
        let watchdog = ContinuousClock.now
        for _ in 0..<50 {
            let state = await engine.recheckTrackedTranscripts()
            precondition(state.snapshot.workingCount == 12 && !state.needsProcessReconciliation)
        }
        print("50 watchdog checks:", watchdog.duration(to: .now))
        let warm = ContinuousClock.now
        for _ in 0..<10 { _ = await engine.reconcile(processes: [p]) }
        print("10 reconciliations:", warm.duration(to: .now))
    }
}
