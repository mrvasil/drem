// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Vorssaint
// Copyright (C) 2026 drem contributors

import AppKit
import DremBrand
import Combine
import SwiftUI

struct PopoverPresentationGate {
    private var isRequested = false
    private var isScheduled = false

    mutating func requestPresentation() -> Bool {
        isRequested = true
        return scheduleIfNeeded()
    }

    mutating func consumePresentation() -> Bool {
        guard isScheduled else { return false }
        isScheduled = false
        guard isRequested else { return false }
        isRequested = false
        return true
    }

    mutating func cancel() {
        isRequested = false
        isScheduled = false
    }

    private mutating func scheduleIfNeeded() -> Bool {
        guard !isScheduled else { return false }
        isScheduled = true
        return true
    }
}

@MainActor
final class StatusItemController: NSObject, NSWindowDelegate {
    private let monitor: AgentMonitor
    private let keepAwake: KeepAwakeManager
    private let awayMode: AwayModeController
    private let statusItem: NSStatusItem
    private lazy var panel = StatusWindow(rootView: StatusPanel(
        presentation: presentation, keepAwake: keepAwake, awayMode: awayMode,
        openSettings: { [weak self] in self?.showSettings() }
    ))
    private let presentation: AgentMenuPresentation
    private var popoverPresentationGate = PopoverPresentationGate()
    private var settingsWindow: NSWindow?
    private var iconKeepsAwake: Bool?
    private var cancellables = Set<AnyCancellable>()

    init(monitor: AgentMonitor, keepAwake: KeepAwakeManager, awayMode: AwayModeController) {
        self.monitor = monitor
        self.keepAwake = keepAwake
        self.awayMode = awayMode
        presentation = AgentMenuPresentation(monitor: monitor)
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        super.init()

        configureStatusItem()
        configureApplicationMenu()
        bind()
        refresh()
    }

    deinit {
        NSStatusBar.system.removeStatusItem(statusItem)
    }

    func showPopover() {
        let shouldSchedule = popoverPresentationGate.requestPresentation()
        if shouldSchedule { schedulePopoverPresentation() }
    }

    private func schedulePopoverPresentation() {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            guard self.popoverPresentationGate.consumePresentation() else { return }
            self.presentPopover()
        }
    }

    private func presentPopover() {
        guard let button = statusItem.button else { return }
        panel.show(below: button)
    }

    private func configureStatusItem() {
        statusItem.autosaveName = "DremMenuBarItem"
        statusItem.isVisible = true
        guard let button = statusItem.button else { return }
        button.target = self
        button.action = #selector(statusItemClicked)
        button.sendAction(on: [.leftMouseUp, .rightMouseUp])
        button.imagePosition = .imageLeading
        button.imageScaling = .scaleProportionallyDown
        button.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
    }

    private func configureApplicationMenu() {
        let main = NSMenu()
        let appMenu = NSMenu(title: "drem")
        let appItem = NSMenuItem()
        appItem.submenu = appMenu
        main.addItem(appItem)
        let show = NSMenuItem(title: "Открыть drem", action: #selector(openPopover), keyEquivalent: "1")
        show.target = self
        appMenu.addItem(show)
        let settings = NSMenuItem(title: "Настройки…", action: #selector(showSettings), keyEquivalent: ",")
        settings.target = self
        appMenu.addItem(settings)
        appMenu.addItem(.separator())
        let quitItem = NSMenuItem(title: "Завершить drem", action: #selector(quit), keyEquivalent: "q")
        quitItem.image = NSImage(systemSymbolName: "power", accessibilityDescription: nil)
        quitItem.target = self
        appMenu.addItem(quitItem)
        let windowMenu = NSMenu(title: "Окно")
        windowMenu.addItem(NSMenuItem(title: "Закрыть окно", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w"))
        let windowItem = NSMenuItem()
        windowItem.submenu = windowMenu
        main.addItem(windowItem)
        NSApp.mainMenu = main
        NSApp.windowsMenu = windowMenu
    }

    @objc private func showSettings() {
        popoverPresentationGate.cancel()
        panel.orderOut(nil)
        if settingsWindow == nil {
            let host = NSHostingController(
                rootView: KeepAwakeSettings(awake: keepAwake, awayMode: awayMode,
                    presentation: presentation, refresh: { [weak self] in self?.refreshAgents() })
            )
            let window = NSWindow(contentViewController: host)
            window.title = "Настройки drem"
            window.styleMask = [.titled, .closable, .miniaturizable]
            window.titleVisibility = .hidden
            window.isReleasedWhenClosed = false
            window.delegate = self
            window.setContentSize(host.view.fittingSize)
            window.center()
            settingsWindow = window
        }
        NSApp.activate(ignoringOtherApps: true)
        settingsWindow?.makeKeyAndOrderFront(nil)
    }

    func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow, window === settingsWindow else { return }
        // AppKit can retain a closed hosting view without SwiftUI onDisappear.
        // Never leave the global shortcut recorder armed behind a closed window.
        if KeepAwakeHotkeyManager.shared.isCapturing {
            KeepAwakeHotkeyManager.shared.cancelCapture()
        }
    }

    private func bind() {
        monitor.$snapshot
            .map { $0.workingCount }
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.refresh() }
            .store(in: &cancellables)

        keepAwake.$isActive
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.refresh() }
            .store(in: &cancellables)

        keepAwake.$hiddenMode
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.refresh() }
            .store(in: &cancellables)

        keepAwake.$whileAgentsWork
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.refresh() }
            .store(in: &cancellables)

        keepAwake.$endDate
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.refresh() }
            .store(in: &cancellables)

        keepAwake.$isPausedForScreenLock
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.refresh() }
            .store(in: &cancellables)

        awayMode.$state
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.refresh() }
            .store(in: &cancellables)
    }

    @objc private func statusItemClicked() {
        if NSApp.currentEvent?.type == .rightMouseUp {
            panel.orderOut(nil)
            if UserDefaults.standard.bool(forKey: KeepAwakeDefaultsKey.rightClickToggle) {
                keepAwake.toggle()
            } else {
                showContextMenu()
            }
        } else if panel.isVisible {
            popoverPresentationGate.cancel()
            panel.orderOut(nil)
        } else {
            showPopover()
        }
    }

    private func showContextMenu() {
        guard let button = statusItem.button else { return }
        let menu = NSMenu()

        let awakeItem = NSMenuItem(
            title: "Не давать Mac уснуть",
            action: #selector(toggleKeepAwake),
            keyEquivalent: ""
        )
        awakeItem.image = NSImage(systemSymbolName: "cup.and.saucer", accessibilityDescription: nil)
        awakeItem.target = self
        awakeItem.state = keepAwake.isActive ? .on : .off
        menu.addItem(awakeItem)

        let awayItem = NSMenuItem(
            title: "Вне дома",
            action: #selector(toggleAwayMode),
            keyEquivalent: ""
        )
        awayItem.image = NSImage(systemSymbolName: "lock", accessibilityDescription: nil)
        awayItem.target = self
        awayItem.state = keepAwake.awayModeEnabled ? .on : .off
        menu.addItem(awayItem)

        let durations = NSMenu(title: "Длительность")
        for (title, minutes) in [
            ("15 минут", 15), ("30 минут", 30), ("1 час", 60),
            ("2 часа", 120), ("4 часа", 240), ("8 часов", 480),
            ("Бессрочно", 0),
        ] where !keepAwake.hiddenMode || minutes > 0 {
            let item = NSMenuItem(
                title: title,
                action: #selector(activateForDuration(_:)),
                keyEquivalent: ""
            )
            item.target = self
            item.tag = minutes
            durations.addItem(item)
        }
        let durationItem = NSMenuItem(title: "Включить на…", action: nil, keyEquivalent: "")
        durationItem.image = NSImage(systemSymbolName: "timer", accessibilityDescription: nil)
        durationItem.submenu = durations
        menu.addItem(durationItem)

        menu.addItem(.separator())
        let openItem = NSMenuItem(
            title: "Открыть drem",
            action: #selector(openPopover),
            keyEquivalent: ""
        )
        openItem.image = NSImage(systemSymbolName: "sparkles", accessibilityDescription: nil)
        openItem.target = self
        menu.addItem(openItem)
        if !keepAwake.hiddenMode {
            let refreshItem = NSMenuItem(
                title: "Обновить агентов",
                action: #selector(refreshAgents),
                keyEquivalent: ""
            )
            refreshItem.image = NSImage(systemSymbolName: "arrow.clockwise", accessibilityDescription: nil)
            refreshItem.target = self
            menu.addItem(refreshItem)
        }

        let settingsItem = NSMenuItem(title: "Настройки…", action: #selector(showSettings), keyEquivalent: ",")
        settingsItem.image = NSImage(systemSymbolName: "gearshape", accessibilityDescription: nil)
        settingsItem.target = self
        menu.addItem(settingsItem)

        menu.addItem(.separator())
        let quitItem = NSMenuItem(
            title: "Завершить drem",
            action: #selector(quit),
            keyEquivalent: "q"
        )
        quitItem.image = NSImage(systemSymbolName: "power", accessibilityDescription: nil)
        quitItem.target = self
        menu.addItem(quitItem)

        statusItem.menu = menu
        button.performClick(nil)
        statusItem.menu = nil
    }

    @objc private func toggleKeepAwake() {
        keepAwake.toggle()
    }

    @objc private func toggleAwayMode() {
        keepAwake.awayModeEnabled.toggle()
    }

    @objc private func activateForDuration(_ sender: NSMenuItem) {
        keepAwake.activate(minutes: sender.tag)
    }

    @objc private func openPopover() {
        showPopover()
    }

    @objc private func refreshAgents() {
        Task { await monitor.refresh() }
    }

    @objc private func quit() {
        NSApp.terminate(nil)
    }

    private func refresh() {
        guard let button = statusItem.button else { return }

        let keepsAwake = keepAwake.isKeepingAwake
        if iconKeepsAwake != keepsAwake {
            button.image = DremMark.menuImage(tint: keepsAwake ? DremMark.batteryYellow : nil)
            iconKeepsAwake = keepsAwake
        }
        let title = menuTitle
        if button.title != title { button.title = title }
        let description = tooltip
        if button.toolTip != description { button.toolTip = description }
        button.setAccessibilityLabel("drem. \(description)")
        button.imageHugsTitle = true
    }

    private var menuTitle: String {
        guard !keepAwake.hiddenMode else { return "" }
        let working = monitor.snapshot.workingCount
        return working > 0 ? "\(working)" : ""
    }

    private var tooltip: String {
        var lines: [String] = []
        if keepAwake.hiddenMode {
            lines.append("Только таймер")
        } else {
            let working = monitor.snapshot.workingCount
            lines.append(working == 0 ? "Агенты сейчас не работают" : "Работают агенты: \(working)")
        }
        if keepAwake.isPausedForScreenLock {
            lines.append("Удержание сна приостановлено")
        } else if keepAwake.isActive {
            if let end = keepAwake.endDate {
                lines.append("Таймер до \(end.formatted(date: .omitted, time: .shortened))")
                if keepAwake.agentModeEnabled { lines.append("После таймера — пока работают агенты") }
            } else {
                lines.append(keepAwake.sessionTrigger == .automation
                    ? "Mac не уснёт, пока действует автоматический режим"
                    : "Mac не уснёт, пока режим не выключен")
            }
        }
        return lines.joined(separator: "\n")
    }
}
