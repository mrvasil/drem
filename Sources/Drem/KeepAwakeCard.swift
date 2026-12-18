// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Vorssaint
// Copyright (C) 2026 drem contributors

import DremCore
import DremBrand
import SwiftUI

enum WakeDuration {
    static let timed = KeepAwakePolicy.allowedDurations.filter { $0 > 0 }
    static let minutes = timed + [0]
    // nil is off. Zero minutes is the *opposite* end of the slider (unlimited).
    static let stops: [Int?] = [nil] + minutes.map(Optional.some)

    static func index(of value: Int?) -> Int {
        stops.firstIndex(of: value) ?? 0
    }

    static func value(at position: Double) -> Int? {
        stops[Int(min(Double(stops.count - 1), max(0, position.rounded())))]
    }

    static func label(_ value: Int?) -> String {
        guard let value else { return "Выкл." }
        if value == 0 { return "Бессрочно" }
        return value < 60 ? "\(value) мин" : "\(value / 60) ч"
    }
}

struct DurationSlider: View {
    @ObservedObject var awake: KeepAwakeManager
    private final class Preview: ObservableObject {
        @Published var index: Int?
    }
    @StateObject private var preview = Preview()
    private var index: Int { preview.index ?? WakeDuration.index(of: awake.manualDurationMinutes) }
    private var value: Int? { WakeDuration.stops[index] }
    private var lastIndex: Int { awake.hiddenMode ? WakeDuration.timed.count : WakeDuration.minutes.count }
    private var caption: String {
        if preview.index != nil { return WakeDuration.label(value) }
        if awake.isPausedForScreenLock || (awake.agentModeEnabled && awake.hasWorkingAgent && !awake.isKeepingAwake) {
            return "Пауза"
        }
        if let end = awake.endDate {
            return "До \(end.formatted(date: .omitted, time: .shortened))"
        }
        if awake.sessionTrigger == .automation {
            if awake.agentRequiresWake { return "По задачам" }
            if awake.activeAutomationConditions == [.power] { return "Питание" }
            if awake.activeAutomationConditions == [.externalDisplay] { return "Дисплей" }
            return "Авто"
        }
        return WakeDuration.label(value)
    }

    private var ink: Color { scheme == .dark ? .white : .black }
    private var accent: Color {
        scheme == .dark ? Color(nsColor: DremMark.batteryYellow) : Color(red: 0.78, green: 0.46, blue: 0.04)
    }

    var body: some View {
        VStack(spacing: 3) {
            HStack(spacing: 4) {
                Text("Не давать Mac уснуть")
                    .font(.system(size: 13, weight: .semibold))
                    .lineLimit(1)
                Spacer(minLength: 0)
                durationMenu
            }
            HStack(spacing: 7) {
                endpoint("moon.zzz", "Выключить таймер", minutes: nil)
                track
                if awake.hiddenMode {
                    endpoint("clock", "8 часов", minutes: 480)
                } else {
                    endpoint("infinity", "Бессрочно", minutes: 0)
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .panelGlass(radius: 28)
        .onChange(of: awake.hiddenMode) { _ in preview.index = nil }
        .onDisappear { preview.index = nil }
    }

    private func endpoint(_ symbol: String, _ label: String, minutes: Int?) -> some View {
        Button {
            commit(minutes)
        } label: {
            Image(systemName: symbol)
                .font(.system(size: 14, weight: .medium))
                .frame(width: 20, height: 24)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(label)
        .accessibilityLabel(label)
    }

    @Environment(\.colorScheme) private var scheme

    @ViewBuilder private var track: some View {
        if #available(macOS 14.0, *) {
            trackContent.focusable(true, interactions: .activate)
        } else {
            trackContent.focusable()
        }
    }

    private var trackContent: some View {
        GeometryReader { geometry in
            let width = geometry.size.width
            let distance = width / CGFloat(lastIndex)
            ZStack(alignment: .leading) {
                Capsule().fill(ink.opacity(0.2)).frame(height: 4)
                Capsule().fill(awake.isKeepingAwake ? accent : ink).frame(width: distance * CGFloat(index), height: 4)
                if preview.index != nil {
                    Circle().fill(ink).frame(width: 10, height: 10)
                        .offset(x: distance * CGFloat(index) - 5)
                }
            }
            .compositingGroup()
            .frame(width: width, height: 24, alignment: .leading)
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0)
                .onChanged { drag in
                    let next = WakeDuration.index(of: WakeDuration.value(at: min(CGFloat(lastIndex), drag.location.x / max(1, distance))))
                    if next != index { PanelFeedback.perform(.alignment) }
                    if preview.index != next { preview.index = next }
                }
                .onEnded { drag in
                    let target = WakeDuration.value(at: min(CGFloat(lastIndex), drag.location.x / max(1, distance)))
                    preview.index = nil
                    if target != awake.manualDurationMinutes { commit(target, feedback: false) }
                })
        }
        .frame(height: 24)
        .onMoveCommand { direction in
            switch direction {
            case .left, .down: adjust(-1)
            case .right, .up: adjust(1)
            default: break
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Таймер сна")
        .accessibilityValue(caption)
        .accessibilityAdjustableAction { adjust($0 == .increment ? 1 : -1) }
        .help("Выберите время от текущего момента. Крайнее левое положение отключает таймер.")
    }

    private func adjust(_ step: Int) {
        guard (0...lastIndex).contains(index + step) else { return }
        commit(WakeDuration.stops[index + step])
    }

    private var durationMenu: some View {
        Menu {
            if awake.manualDurationMinutes != nil {
                Button("Выключить таймер") { commit(nil) }
                Divider()
            }
            ForEach(awake.hiddenMode ? WakeDuration.timed : WakeDuration.minutes, id: \.self) { minutes in
                Button { commit(minutes) } label: {
                    if value == minutes { Label(WakeDuration.label(minutes), systemImage: "checkmark") }
                    else { Text(WakeDuration.label(minutes)) }
                }
            }
            if awake.endDate != nil {
                Divider()
                ForEach([15, 30, 60], id: \.self) { minutes in
                    Button("Продлить на \(WakeDuration.label(minutes))") {
                        awake.extend(minutes: minutes)
                        PanelFeedback.perform()
                    }
                }
            }
        } label: {
            HStack(spacing: 5) {
                if awake.isKeepingAwake {
                    Image(systemName: "sparkle").font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(accent)
                }
                Text(caption).monospacedDigit()
                    .font(.system(size: 12, weight: .medium))
                Image(systemName: "chevron.down").font(.system(size: 8, weight: .semibold))
                    .foregroundStyle(.secondary)
            }
            .lineLimit(1).minimumScaleFactor(0.9)
            .padding(.horizontal, 8)
            .frame(height: 22)
            .background(accent.opacity(awake.isKeepingAwake ? 0.13 : 0), in: Capsule())
            .compositingGroup()
            .contentShape(Capsule())
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .accessibilityLabel(awake.isKeepingAwake ? "Сон заблокирован, \(caption)" : "Таймер, \(caption)")
        .help("Выбрать длительность или продлить таймер")
    }

    private func commit(_ minutes: Int?, feedback: Bool = true) {
        if let minutes {
            if awake.manualDurationMinutes == nil { awake.activate(minutes: minutes) }
            else { awake.changeManualDuration(minutes: minutes) }
        } else {
            awake.finishManualSession()
        }
        if feedback { PanelFeedback.perform() }
    }
}

struct KeepAwakeSettings: View {
    @ObservedObject var awake: KeepAwakeManager
    @ObservedObject var awayMode: AwayModeController
    @ObservedObject var presentation: AgentMenuPresentation
    let refresh: () -> Void
    @ObservedObject private var hotkey = KeepAwakeHotkeyManager.shared
    @AppStorage(KeepAwakeDefaultsKey.defaultDuration) private var duration = 0
    @AppStorage(KeepAwakeDefaultsKey.batteryLimit) private var battery = 10
    @AppStorage(KeepAwakeDefaultsKey.autoStart) private var autoStart = false
    @AppStorage(KeepAwakeDefaultsKey.rightClickToggle) private var rightClick = false
    @AppStorage(KeepAwakeDefaultsKey.allowDisplaySleep) private var displaySleep = false
    @AppStorage(KeepAwakeDefaultsKey.externalDisplay) private var externalDisplay = false
    @AppStorage(KeepAwakeDefaultsKey.connectedToPower) private var power = false
    @AppStorage(KeepAwakeDefaultsKey.pauseWhenLocked) private var pauseLocked = false
    @AppStorage(KeepAwakeDefaultsKey.hotkeyEnabled) private var hotkeyEnabled = true

    private final class Selection: ObservableObject {
        @Published var controls = false
    }
    @StateObject private var selection = Selection()

    var body: some View {
        // This NSHostingController lives in a plain AppKit window without
        // an NSToolbar. Keep both settings pages reachable in its content.
        VStack(spacing: 0) {
            Picker("Раздел настроек", selection: $selection.controls) {
                Label("Сон", systemImage: "moon").tag(false)
                Label("Управление", systemImage: "slider.horizontal.3").tag(true)
            }
            .labelsHidden()
            .help("Сон и управление")
            .pickerStyle(.segmented)
            .fixedSize()
            .padding(.top, 8)
            if selection.controls { controlSettings }
            else { sleepSettings }
        }
        .frame(width: 500, height: 680)
        .onDisappear { if hotkey.isCapturing { hotkey.cancelCapture() } }
    }

    private var sleepSettings: some View {
        Form {
            Section("Ручной режим") {
                Picker(selection: Binding(get: { awake.effectiveDuration(duration) }, set: { duration = $0 })) {
                    ForEach(awake.hiddenMode ? WakeDuration.timed : WakeDuration.minutes, id: \.self) { value in
                        Text(WakeDuration.label(value)).tag(value)
                    }
                } label: { Label("Длительность", systemImage: "timer") }
                Toggle(isOn: $displaySleep) { Label("Разрешать дисплею выключаться", systemImage: "display") }
                if !awake.hiddenMode {
                    Toggle(isOn: $autoStart) { Label("Включать при запуске drem", systemImage: "power") }
                }
                Picker(selection: $battery) {
                    Text("Никогда").tag(0)
                    ForEach([5, 10, 15, 20], id: \.self) { Text("\($0)%").tag($0) }
                } label: { Label("Отключать при заряде", systemImage: "battery.25") }
            }
            Section {
                if !awake.hiddenMode {
                    Toggle(isOn: PanelFeedback.toggle($awake.whileAgentsWork)) { Label("Пока работают агенты", systemImage: "sparkles") }
                        .disabled(awake.clamshellSetupInProgress)
                }
                Toggle(isOn: PanelFeedback.toggle($awake.awayModeEnabled)) { Label("Вне дома", systemImage: "lock") }
                if !awake.hiddenMode {
                    Toggle(isOn: $power) { Label("При подключённом питании", systemImage: "powerplug") }
                        .onChange(of: power) { _ in awake.automationPreferencesDidChange() }
                        .disabled(awake.whileAgentsWork)
                    Toggle(isOn: $externalDisplay) { Label("С внешним дисплеем", systemImage: "display.2") }
                        .onChange(of: externalDisplay) { _ in awake.automationPreferencesDidChange() }
                        .disabled(awake.whileAgentsWork)
                }
                Toggle(isOn: $pauseLocked) { Label("Пауза при блокировке Mac", systemImage: "moon") }
            } header: { Text(awake.hiddenMode ? "Блокировка" : "Автоматическое включение") } footer: {
                Text(awake.hiddenMode
                    ? "«Вне дома» блокирует Mac при закрытии крышки."
                    : "Таймер и режим агентов работают одновременно. «Вне дома» блокирует Mac при закрытии крышки.")
            }
            Section {
                Toggle(isOn: $awake.clamshellPreferred) { Label("Не спать с закрытой крышкой", systemImage: "laptopcomputer") }
                    .disabled(awake.clamshellSetupInProgress)
                if awake.clamshellRulePresent, !awake.clamshellActive {
                    Button("Удалить системное разрешение…") { awake.removeClamshellPermission() }
                        .disabled(awake.clamshellSetupInProgress)
                }
            } header: { Text(awake.hiddenMode ? "Крышка" : "Крышка в остальных режимах") } footer: { Text(clamshellCaption) }
            if let error = awayMode.lastError ?? awake.lastError ?? awake.brightnessError {
                Text(error).foregroundStyle(.red)
            }
        }.formStyle(.grouped)
    }
    private var controlSettings: some View {
        Form {
            Section("Строка меню") {
                Toggle(isOn: $rightClick) { Label("Правый клик переключает режим сна", systemImage: "cursorarrow.click.2") }
            }
            Section {
                Toggle(isOn: PanelFeedback.toggle(Binding(
                    get: { awake.hiddenMode }, set: awake.setHiddenMode
                ))) {
                    Label("Скрытый режим", systemImage: "eye.slash")
                }
                if let error = awake.hiddenModeError { Text(error).foregroundStyle(.red) }
                if !awake.hiddenMode {
                    LabeledContent {
                        Button(action: refresh) {
                            Label(presentation.isRefreshing ? "Проверка…" : "Обновить", systemImage: "arrow.clockwise")
                        }
                        .disabled(presentation.isRefreshing)
                        .help("Повторно проверить процессы и журналы агентов")
                        .keyboardShortcut("r", modifiers: .command)
                    } label: {
                        Label("Активных задач: \(presentation.state.workingCount)", systemImage: "sparkles")
                    }
                    if let error = presentation.errorMessage { Text(error).foregroundStyle(.red) }
                }
            } footer: {
                Text("В скрытом режиме drem не отслеживает агентов и удерживает Mac от сна только по таймеру.")
            }
            Section("Горячая клавиша") {
                Toggle(isOn: $hotkeyEnabled) { Label("Глобальная клавиша", systemImage: "keyboard") }
                    .onChange(of: hotkeyEnabled) { hotkey.setEnabled($0) }
                if hotkeyEnabled {
                    LabeledContent("Переключить режим") {
                        Button(hotkey.isCapturing ? "Нажмите сочетание…" : hotkey.shortcut.displayString) { hotkey.beginCapture() }
                        Button { hotkey.resetToDefault() } label: { Image(systemName: "arrow.uturn.backward") }
                            .help("Вернуть ⌃⌥⌘K")
                            .accessibilityLabel("Сбросить сочетание клавиш")
                    }
                    if let error = hotkey.captureError { Text(error).foregroundStyle(.red) }
                    else if hotkey.registrationFailed { Text("Сочетание занято другим приложением").foregroundStyle(.red) }
                }
            }
            Section {
                Button { NSApp.terminate(nil) } label: { Label("Завершить drem", systemImage: "power") }
                LabeledContent("Версия drem", value: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "—")
            }
        }.formStyle(.grouped)
            .onDisappear { if hotkey.isCapturing { hotkey.cancelCapture() } }
    }
    private var clamshellCaption: String {
        if awake.clamshellSetupInProgress { return "Настройка системного разрешения…" }
        if awake.clamshellSetupFailed { return "Не удалось настроить разрешение. Выключите и включите режим, чтобы повторить." }
        if awake.clamshellActive { return "Сон при закрытии крышки отключён до конца активного режима." }
        if awake.passwordlessClamshell { return "Системное разрешение настроено." }
        return "При первом включении macOS попросит пароль администратора."
    }
}
