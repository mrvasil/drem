import DremCore
import Foundation
import Testing
@testable import Drem

@Suite(.serialized)
@MainActor
struct AgentKeepAwakeTests {
    private final class LidWrites {
        var values: [Bool] = []
        var pending: [(Bool) -> Void] = []

        func write(_ value: Bool, completion: @escaping (Bool) -> Void) {
            values.append(value)
            pending.append(completion)
        }

        func finish() async {
            guard !pending.isEmpty else {
                Issue.record("Expected a pending system write")
                return
            }
            pending.removeFirst()(true)
            // Drain the manager's main-queue completion, without sleeping.
            await withCheckedContinuation { continuation in
                DispatchQueue.main.async { continuation.resume() }
            }
        }
    }

    private func preferences() -> (UserDefaults, String) {
        let name = "DremTests.\(UUID().uuidString)"
        return (UserDefaults(suiteName: name)!, name)
    }

    @Test
    func adjustingManualDurationKeepsSessionAndIgnoresStaleDeadlines() throws {
        let (defaults, suite) = preferences()
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(15, forKey: KeepAwakeDefaultsKey.defaultDuration)
        let manager = KeepAwakeManager(defaults: defaults, monitorSystem: false,
            clamshellWrite: { _, completion in completion(true) }, clamshellRestoreSync: { true },
            clamshellConfigured: true, batterySnapshot: { nil })
        defer { manager.deactivate(reason: .quit) }
        manager.recoverIfNeeded()
        manager.changeManualDuration(minutes: 30)
        #expect(!manager.isActive)
        manager.activate(minutes: 15, trigger: .manual)
        manager.changeManualDuration(minutes: 240)
        let end = try #require(manager.endDate)
        #expect(abs(end.timeIntervalSinceNow - 14400) < 2)
        #expect(manager.manualDurationMinutes == 240)
        #expect(defaults.integer(forKey: KeepAwakeDefaultsKey.defaultDuration) == 15)
        manager.changeManualDuration(minutes: -1)
        #expect(manager.endDate == end)
        manager.changeManualDuration(minutes: 0)
        #expect(manager.isActive && manager.endDate == nil)
        manager.changeManualDuration(minutes: 60)
        #expect(manager.endDate != nil)
        manager.agentActivityDidChange(hasWorkingAgent: true)
        manager.whileAgentsWork = true
        let previous = try #require(manager.endDate)
        manager.changeManualDuration(minutes: 30)
        let current = try #require(manager.endDate)
        manager.timerFired(deadline: previous)
        #expect(manager.sessionTrigger == .manual)
        #expect(manager.endDate == current && manager.manualDurationMinutes == 30)
        manager.agentActivityDidChange(hasWorkingAgent: false)
        #expect(manager.isActive && manager.endDate == current)
        manager.timerFired(deadline: current)
        #expect(!manager.isActive)
    }

    @Test
    func testAgentLifecycleAndDisableSwitch() async {
        let (defaults, suite) = preferences()
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(30, forKey: KeepAwakeDefaultsKey.defaultDuration)
        let writes = LidWrites()
        let manager = KeepAwakeManager(
            defaults: defaults, monitorSystem: false, clamshellWrite: writes.write,
            clamshellConfigured: true, batterySnapshot: { nil }
        )
        manager.recoverIfNeeded()
        manager.agentActivityDidChange(hasWorkingAgent: true)
        #expect(!manager.isActive, "Working agents alone do not enable the opt-in")
        manager.whileAgentsWork = true
        #expect(manager.isActive)
        #expect(manager.sessionTrigger == .automation)
        #expect(manager.activeAutomationConditions == [.agents])
        #expect(manager.endDate == nil, "Agent sessions must outlive the manual default duration")
        #expect(writes.values == [true])
        #expect(defaults.bool(forKey: KeepAwakeDefaultsKey.sleepDisabledFlag))
        await writes.finish()
        #expect(manager.clamshellActive)

        manager.agentActivityDidChange(hasWorkingAgent: true)
        #expect(writes.values == [true], "Repeated working snapshots cost no system writes")
        manager.agentActivityDidChange(hasWorkingAgent: false)
        #expect(!manager.isActive)
        #expect(writes.values == [true, false])
        await writes.finish()
        #expect(!manager.clamshellActive)
        #expect(!defaults.bool(forKey: KeepAwakeDefaultsKey.sleepDisabledFlag))
        #expect(manager.whileAgentsWork, "The switch stays armed for the next task")

        manager.agentActivityDidChange(hasWorkingAgent: true)
        await writes.finish()
        manager.whileAgentsWork = false
        #expect(!manager.isActive)
        await writes.finish()
        #expect(!manager.clamshellActive)
        #expect(!defaults.bool(forKey: KeepAwakeDefaultsKey.whileAgentsWork))
        #expect(!manager.clamshellPreferred, "The independent manual lid preference was not changed")
    }

    @Test
    func testTaskFinishesWhileLidEnableIsPending() async {
        let (defaults, suite) = preferences()
        defer { defaults.removePersistentDomain(forName: suite) }
        let writes = LidWrites()
        let manager = KeepAwakeManager(
            defaults: defaults, monitorSystem: false, clamshellWrite: writes.write,
            clamshellConfigured: true, batterySnapshot: { nil }
        )
        manager.whileAgentsWork = true
        manager.recoverIfNeeded()
        manager.agentActivityDidChange(hasWorkingAgent: true)
        manager.agentActivityDidChange(hasWorkingAgent: false)
        #expect(!manager.isActive)
        #expect(writes.values == [true])
        await writes.finish()
        #expect(writes.values == [true, false], "A late enable is immediately restored")
        await writes.finish()
        #expect(!manager.clamshellActive)
        #expect(!defaults.bool(forKey: KeepAwakeDefaultsKey.sleepDisabledFlag))
    }

    @Test
    func testManualSessionWorksWhenAgentModeIsOff() async {
        let (defaults, suite) = preferences()
        defer { defaults.removePersistentDomain(forName: suite) }
        let writes = LidWrites()
        let manager = KeepAwakeManager(
            defaults: defaults, monitorSystem: false, clamshellWrite: writes.write,
            clamshellConfigured: true, batterySnapshot: { nil }
        )
        manager.recoverIfNeeded()
        manager.activate(minutes: 15, trigger: .manual)
        let manualEnd = manager.endDate
        manager.agentActivityDidChange(hasWorkingAgent: true)
        manager.agentActivityDidChange(hasWorkingAgent: false)
        #expect(manager.isActive)
        #expect(manager.sessionTrigger == .manual)
        #expect(manager.endDate == manualEnd)
        #expect(!manager.clamshellActive)

        manager.clamshellPreferred = true
        await writes.finish()
        manager.agentActivityDidChange(hasWorkingAgent: true)
        manager.agentActivityDidChange(hasWorkingAgent: false)
        #expect(manager.clamshellActive, "Explicit manual lid demand stays enabled")
        #expect(writes.pending.isEmpty)
        manager.deactivate(reason: .manual)
        await writes.finish()
    }

    @Test(arguments: [0, 15])
    func testAgentModePreservesAnExistingManualSession(minutes: Int) async {
        let (defaults, suite) = preferences()
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: KeepAwakeDefaultsKey.clamshellPreferred)
        let writes = LidWrites()
        let manager = KeepAwakeManager(
            defaults: defaults, monitorSystem: false, clamshellWrite: writes.write,
            clamshellConfigured: true, batterySnapshot: { nil }
        )
        manager.recoverIfNeeded()
        manager.activate(minutes: minutes, trigger: .manual)
        await writes.finish()
        let deadline = manager.endDate
        manager.agentActivityDidChange(hasWorkingAgent: true)
        manager.whileAgentsWork = true
        #expect(manager.sessionTrigger == .manual)
        #expect(manager.endDate == deadline)
        #expect(manager.activeAutomationConditions == [.agents])
        #expect(writes.values == [true])
        manager.agentActivityDidChange(hasWorkingAgent: false)
        #expect(manager.isActive && manager.endDate == deadline)
        #expect(manager.manualDurationMinutes == minutes)
        #expect(manager.activeAutomationConditions.isEmpty)
        #expect(writes.values == [true])
        manager.finishManualSession()
        #expect(!manager.isActive)
        #expect(writes.values == [true, false])
        await writes.finish()
        #expect(!manager.clamshellActive)
        #expect(!defaults.bool(forKey: KeepAwakeDefaultsKey.sleepDisabledFlag))
        #expect(manager.clamshellPreferred, "Stored manual preferences are preserved, not applied while idle")
        #expect(manager.whileAgentsWork)
    }

    @Test
    func testTimerCanStartDuringWorkAndHandBackToAgentWithoutLidToggle() async throws {
        let (defaults, suite) = preferences()
        defer { defaults.removePersistentDomain(forName: suite) }
        let writes = LidWrites()
        let manager = KeepAwakeManager(
            defaults: defaults, monitorSystem: false, clamshellWrite: writes.write,
            clamshellConfigured: true, batterySnapshot: { nil }
        )
        manager.recoverIfNeeded()
        manager.whileAgentsWork = true
        manager.activate(minutes: 15, trigger: .manual)
        #expect(manager.isActive && manager.endDate != nil)
        manager.finishManualSession()
        #expect(!manager.isActive && manager.whileAgentsWork)
        manager.agentActivityDidChange(hasWorkingAgent: true)
        await writes.finish()
        manager.activate(minutes: 15, trigger: .manual)
        let old = try #require(manager.endDate)
        manager.extend(minutes: 15)
        manager.timerFired(deadline: old)
        let extended = try #require(manager.endDate)
        #expect(extended.timeIntervalSince(old) == 900)
        manager.timerFired(deadline: extended)
        #expect(manager.isActive && manager.sessionTrigger == .automation)
        #expect(manager.endDate == nil && manager.manualDurationMinutes == nil)
        #expect(writes.values == [true])
        manager.agentActivityDidChange(hasWorkingAgent: false)
        #expect(!manager.isActive)
        await writes.finish()
        #expect(writes.values == [true, false])
    }

    @Test
    func cancelTimerAndRestartWhileLockedDoesNotInterruptAnAgent() async throws {
        let (defaults, suite) = preferences()
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: KeepAwakeDefaultsKey.pauseWhenLocked)
        let writes = LidWrites()
        let manager = KeepAwakeManager(defaults: defaults, monitorSystem: false, clamshellWrite: writes.write,
                                       clamshellConfigured: true, batterySnapshot: { nil })
        manager.recoverIfNeeded()
        manager.whileAgentsWork = true
        manager.agentActivityDidChange(hasWorkingAgent: true)
        await writes.finish()
        manager.activate(minutes: 15, trigger: .manual)
        let cancelled = try #require(manager.endDate)
        manager.finishManualSession()
        #expect(manager.isActive && manager.endDate == nil)
        #expect(manager.sessionTrigger == .automation && manager.clamshellActive)
        manager.activate(minutes: 60, trigger: .manual)
        let deadline = try #require(manager.endDate)
        manager.timerFired(deadline: cancelled)
        manager.screenLockStateDidChange(locked: true)
        #expect(!manager.isPausedForScreenLock && manager.endDate == deadline)
        #expect(writes.values == [true])
        manager.agentActivityDidChange(hasWorkingAgent: false)
        await writes.finish()
        #expect(manager.isPausedForScreenLock && manager.endDate == deadline)
        #expect(!manager.isKeepingAwake)
        manager.screenLockStateDidChange(locked: false)
        #expect(manager.isActive && !manager.isPausedForScreenLock && manager.endDate == deadline)
        #expect(manager.isKeepingAwake)
        manager.timerFired(deadline: deadline)
        #expect(!manager.isActive && writes.values == [true, false])
    }

    @Test
    func turningOffAgentsKeepsManualDeadlineButReleasesAgentLidDemand() async throws {
        let (defaults, suite) = preferences()
        defer { defaults.removePersistentDomain(forName: suite) }
        let writes = LidWrites()
        let manager = KeepAwakeManager(defaults: defaults, monitorSystem: false, clamshellWrite: writes.write,
                                       clamshellConfigured: true, batterySnapshot: { nil })
        manager.recoverIfNeeded()
        manager.whileAgentsWork = true
        manager.agentActivityDidChange(hasWorkingAgent: true)
        await writes.finish()
        manager.activate(minutes: 60, trigger: .manual)
        let deadline = try #require(manager.endDate)
        manager.whileAgentsWork = false
        await writes.finish()
        #expect(manager.endDate == deadline && manager.isActive)
        #expect(!manager.clamshellActive)
        manager.timerFired(deadline: deadline)
        #expect(!manager.isActive)
    }

    @Test
    func testLaunchWithPersistedAgentModeDoesNotStartAnIdleManualSession() {
        let (defaults, suite) = preferences()
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: KeepAwakeDefaultsKey.autoStart)
        defaults.set(true, forKey: KeepAwakeDefaultsKey.whileAgentsWork)
        let writes = LidWrites()
        let manager = KeepAwakeManager(
            defaults: defaults, monitorSystem: false, clamshellWrite: writes.write,
            clamshellConfigured: true, batterySnapshot: { nil }
        )
        manager.recoverIfNeeded { manager.activateOnLaunchIfNeeded() }
        #expect(!manager.isActive)
        #expect(manager.sessionTrigger == nil)
        #expect(writes.values.isEmpty)
    }

    @Test
    func testAgentModeOverridesPowerAutomationUntilDisabled() async {
        let (defaults, suite) = preferences()
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: KeepAwakeDefaultsKey.connectedToPower)
        let writes = LidWrites()
        let manager = KeepAwakeManager(
            defaults: defaults, monitorSystem: false, clamshellWrite: writes.write,
            clamshellConfigured: true,
            batterySnapshot: { KeepAwakeBatteryInfo(percent: 80, isCharging: true, isOnBattery: false) }
        )
        manager.recoverIfNeeded()
        #expect(manager.activeAutomationConditions == [.power])
        manager.whileAgentsWork = true
        #expect(!manager.isActive, "An idle agent mode also stops pre-existing power automation")
        manager.agentActivityDidChange(hasWorkingAgent: true)
        await writes.finish()
        #expect(manager.activeAutomationConditions == [.agents])
        manager.agentActivityDidChange(hasWorkingAgent: false)
        #expect(!manager.isActive, "Connected power must not override final agent completion")
        await writes.finish()
        manager.syncWithPreferences()
        #expect(!manager.isActive, "Unrelated preferences cannot resurrect the session")
        manager.whileAgentsWork = false
        #expect(manager.isActive, "The stored power preference works again outside agent mode")
        #expect(manager.activeAutomationConditions == [.power])
        manager.deactivate(reason: .manual)
    }

    @Test(arguments: [false, true])
    func testAgentModeExcludesOtherAutomationConditions(working: Bool) {
        let matches = KeepAwakeAutomationSupport.matchingConditions(
            externalDisplayEnabled: true, externalDisplayConnected: true,
            powerEnabled: true, connectedToPower: true,
            agentsEnabled: true, hasWorkingAgent: working
        )
        #expect(matches == (working ? [.agents] : []))
    }

    @Test(arguments: [false, true])
    func testLockDoesNotInterruptAgentAndBatteryProtectionStillStopsIt(withTimer: Bool) async {
        let (defaults, suite) = preferences()
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: KeepAwakeDefaultsKey.pauseWhenLocked)
        var battery = KeepAwakeBatteryInfo(percent: 50, isCharging: false, isOnBattery: true)
        let writes = LidWrites()
        let manager = KeepAwakeManager(
            defaults: defaults, monitorSystem: false, clamshellWrite: writes.write,
            clamshellConfigured: true, batterySnapshot: { battery }
        )
        manager.whileAgentsWork = true
        manager.recoverIfNeeded()
        manager.screenLockStateDidChange(locked: true)
        manager.agentActivityDidChange(hasWorkingAgent: true)
        #expect(manager.isActive)
        #expect(!manager.isPausedForScreenLock)
        await writes.finish()
        if withTimer { manager.activate(minutes: 15, trigger: .manual) }
        battery = KeepAwakeBatteryInfo(percent: 10, isCharging: false, isOnBattery: true)
        manager.syncWithPreferences()
        #expect(!manager.isActive && manager.endDate == nil, "Battery protection outranks both wake reasons")
        await writes.finish()
        manager.syncWithPreferences()
        #expect(!manager.isActive, "Battery cutoff cannot immediately restart automation")
        #expect(writes.pending.isEmpty)
        battery = KeepAwakeBatteryInfo(percent: 10, isCharging: true, isOnBattery: false)
        manager.syncWithPreferences()
        #expect(manager.isActive, "Power recovery can resume the unfinished agent")
        await writes.finish()
        manager.agentActivityDidChange(hasWorkingAgent: false)
        #expect(!manager.isActive, "The last agent releases sleep even while locked")
        await writes.finish()
    }

    @Test
    func testQuitDuringPendingEnableRestoresBeforeLateCallback() async {
        let (defaults, suite) = preferences()
        defer { defaults.removePersistentDomain(forName: suite) }
        let writes = LidWrites()
        var restoredSynchronously = false
        let manager = KeepAwakeManager(
            defaults: defaults, monitorSystem: false, clamshellWrite: writes.write,
            clamshellRestoreSync: { restoredSynchronously = true; return true },
            clamshellConfigured: true, batterySnapshot: { nil }
        )
        manager.whileAgentsWork = true
        manager.recoverIfNeeded()
        manager.agentActivityDidChange(hasWorkingAgent: true)
        manager.deactivate(reason: .quit)
        #expect(restoredSynchronously)
        #expect(!defaults.bool(forKey: KeepAwakeDefaultsKey.sleepDisabledFlag))
        await writes.finish()
        #expect(!manager.clamshellActive)
        #expect(!defaults.bool(forKey: KeepAwakeDefaultsKey.sleepDisabledFlag))
        manager.agentActivityDidChange(hasWorkingAgent: false)
        manager.agentActivityDidChange(hasWorkingAgent: true)
        #expect(!manager.isActive)
        #expect(writes.values == [true], "Late callbacks cannot re-enable sleep prevention after quit")
    }

    @Test
    func testManualStopDoesNotRestartUntilAgentsGoIdle() async {
        let (defaults, suite) = preferences()
        defer { defaults.removePersistentDomain(forName: suite) }
        let writes = LidWrites()
        let manager = KeepAwakeManager(
            defaults: defaults, monitorSystem: false, clamshellWrite: writes.write,
            clamshellConfigured: true, batterySnapshot: { nil }
        )
        manager.whileAgentsWork = true
        manager.recoverIfNeeded()
        manager.agentActivityDidChange(hasWorkingAgent: true)
        await writes.finish()
        manager.toggle()
        await writes.finish()
        manager.syncWithPreferences()
        #expect(!manager.isActive)
        #expect(writes.pending.isEmpty)
        manager.agentActivityDidChange(hasWorkingAgent: false)
        manager.agentActivityDidChange(hasWorkingAgent: true)
        #expect(manager.isActive)
        await writes.finish()
        manager.whileAgentsWork = false
        await writes.finish()
    }
}
