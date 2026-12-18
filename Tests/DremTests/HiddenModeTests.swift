@testable import Drem
@testable import DremCore
import Foundation
import Testing

@MainActor
struct HiddenModeTests {
    private func withManager(_ run: (KeepAwakeManager, UserDefaults) throws -> Void) rethrows {
        let name = "DremTests.\(UUID())"
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        let manager = KeepAwakeManager(defaults: defaults, monitorSystem: false,
            clamshellWrite: { _, done in done(true) }, clamshellRestoreSync: { true },
            clamshellConfigured: true, batterySnapshot: {
                KeepAwakeBatteryInfo(percent: 75, isCharging: true, isOnBattery: false)
            })
        defer { manager.deactivate(reason: .quit) }
        manager.recoverIfNeeded()
        try run(manager, defaults)
    }

    @Test func hidingKeepsOnlyTheOriginalTimerDeadline() throws {
        try withManager { manager, defaults in
            manager.whileAgentsWork = true
            manager.agentActivityDidChange(hasWorkingAgent: true)
            manager.activate(minutes: 30, trigger: .manual)
            let deadline = try #require(manager.endDate)
            #expect(manager.agentRequiresWake)
            manager.setHiddenMode(true)
            manager.agentActivityDidChange(hasWorkingAgent: true)
            manager.changeManualDuration(minutes: 0)
            #expect(manager.isKeepingAwake && manager.endDate == deadline)
            #expect(!manager.hasWorkingAgent && !manager.agentRequiresWake)
            #expect(manager.activeAutomationConditions.isEmpty)
            #expect(defaults.bool(forKey: KeepAwakeDefaultsKey.whileAgentsWork))
            manager.timerFired(deadline: deadline)
            #expect(!manager.isActive && !manager.isKeepingAwake)
            manager.setHiddenMode(false)
            #expect(manager.agentModeEnabled && !manager.isActive)
            manager.agentActivityDidChange(hasWorkingAgent: true)
            #expect(manager.isKeepingAwake)
            manager.setHiddenMode(true)
            #expect(!manager.isKeepingAwake && !manager.isActive)
        }
    }

    @Test func hiddenModeBlocksUntimedWakeAndLaunchRules() {
        withManager { manager, defaults in
            defaults.set(true, forKey: KeepAwakeDefaultsKey.autoStart)
            defaults.set(true, forKey: KeepAwakeDefaultsKey.connectedToPower)
            manager.automationPreferencesDidChange()
            #expect(manager.activeAutomationConditions == [.power])
            manager.setHiddenMode(true)
            manager.activateOnLaunchIfNeeded()
            manager.automationPreferencesDidChange()
            manager.activate(minutes: 0, trigger: .automation)
            #expect(!manager.isActive && manager.activeAutomationConditions.isEmpty)
            manager.activate(minutes: 0, trigger: .manual)
            #expect(manager.manualDurationMinutes == 60 && manager.endDate != nil)
            manager.finishManualSession()
            #expect(!manager.isActive)
            manager.setHiddenMode(false)
            #expect(manager.activeAutomationConditions == [.power])
            manager.activate(minutes: 0, trigger: .manual)
            #expect(manager.isActive && manager.endDate == nil)
            manager.setHiddenMode(true)
            #expect(!manager.isActive)
        }
    }

    @Test func hiddenModePersistsAndSkipsHooksWithoutReplayingAnOldStart() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        let store = HookStateStore(homeDirectory: home)
        let input = try JSONDecoder().decode(HookInput.self, from: Data("""
            {"session_id":"sample","cwd":"/example","hook_event_name":"UserPromptSubmit"}
            """.utf8))
        try store.record(input: input, kind: .codex, processID: nil, now: Date().addingTimeInterval(-5))
        #expect(store.readAll().count == 1)
        try store.setHiddenMode(true)
        let suite = "DremTests.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let manager = KeepAwakeManager(defaults: defaults, monitorSystem: false,
            hookStore: HookStateStore(homeDirectory: home), clamshellConfigured: true)
        #expect(manager.hiddenMode)
        try store.record(input: input, kind: .claude, processID: nil)
        let files = try FileManager.default.contentsOfDirectory(atPath: store.directoryURL.path)
        #expect(files.filter { $0.hasSuffix(".json") } == ["codex-sample.json"])
        manager.setHiddenMode(false)
        #expect(!store.hiddenMode && store.readAll().isEmpty)
        try store.record(input: input, kind: .claude, processID: nil, now: Date().addingTimeInterval(1))
        #expect(store.readAll().map(\.kind) == [.claude])
    }

    @Test func rapidModeChangesDiscardQueuedStartupAndResetRevisions() async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        let monitor = AgentMonitor(hiddenMode: true, home: home)
        let directory = HookStateStore(homeDirectory: home).directoryURL
        #expect(!FileManager.default.fileExists(atPath: directory.path))
        for _ in 0..<3 {
            monitor.setHiddenMode(false)
            #expect(FileManager.default.fileExists(atPath: directory.path))
            monitor.apply(LiveActivityState(revision: 1, snapshot: AgentSnapshot(statuses: []),
                processIDs: [], transcriptPaths: [], goalDatabasePaths: [], needsProcessReconciliation: false))
            #expect(monitor.snapshot.capturedAt != .distantPast)
            monitor.setHiddenMode(true)
        }
        await Task.yield()
        #expect(monitor.snapshot == .empty && !monitor.isRefreshing)
    }

    @Test func hiddenMonitorRejectsRefreshAndLateSnapshots() async {
        let monitor = AgentMonitor(startAutomatically: false)
        let presentation = AgentMenuPresentation(monitor: monitor)
        let session = AgentSessionActivity(id: "demo", kind: .codex, state: .working, updatedAt: Date(),
            projectName: "sample", processID: 1, source: .transcript)
        let state = LiveActivityState(revision: 1, snapshot: AgentSnapshot(statuses: [
            AgentStatus(kind: .codex, state: .working, runningProcessCount: 1, sessions: [session])
        ]), processIDs: [], transcriptPaths: [], goalDatabasePaths: [], needsProcessReconciliation: false)
        monitor.apply(state)
        #expect(presentation.state.workingCount == 1)
        monitor.setHiddenMode(true)
        await monitor.refresh()
        monitor.apply(state)
        #expect(monitor.snapshot == .empty && !monitor.isRefreshing)
        #expect(presentation.state.rows.isEmpty && presentation.diagnostics(for: .codex) == nil)
        let hidden = AgentMonitor(hiddenMode: true)
        await hidden.refresh()
        #expect(hidden.snapshot == .empty && !hidden.isRefreshing)
    }
}
