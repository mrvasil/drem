import AppKit
import DremCore
import DremBrand
import SwiftUI

// Only values visible in the popover participate in deduplication.
struct AgentMenuState: Equatable {
    struct Row: Equatable, Identifiable {
        struct Session: Equatable, Identifiable {
            let id: String
            let project: String
            let isChild: Bool
        }
        let kind: AgentKind
        let sessions: [Session]
        var id: AgentKind { kind }

        // Keep each agent visible when another provider has a long queue.
        static let visibleLimit = 4
        var scrolls: Bool { sessions.count > Self.visibleLimit }
    }
    let isLoading: Bool
    let rows: [Row]
    var workingCount: Int { rows.reduce(0) { $0 + $1.sessions.count } }

    init(snapshot: AgentSnapshot) {
        isLoading = snapshot.capturedAt == .distantPast
        rows = AgentKind.allCases.compactMap { kind in
            let working = snapshot.status(for: kind).workingSessions
            guard !working.isEmpty else { return nil }
            let sessions = working.map { session in
                let project = session.projectName ?? "Сессия"
                return Row.Session(id: session.id,
                    project: session.agentName.map { project + " · " + $0 } ?? project,
                    isChild: session.agentName != nil)
            }.sorted { a, b in
                if a.isChild != b.isChild { return !a.isChild }
                return a.id < b.id
            }
            let counts = Dictionary(grouping: sessions, by: \.project)
            var index: [String: Int] = [:]
            return Row(kind: kind, sessions: sessions.map { session in
                guard (counts[session.project]?.count ?? 0) > 1 else { return session }
                let number = index[session.project, default: 0] + 1
                index[session.project] = number
                return Row.Session(id: session.id, project: "\(session.project) · \(number)",
                                   isChild: session.isChild)
            })
        }
    }
}

@MainActor
enum PanelFeedback {
    static func perform(_ pattern: NSHapticFeedbackManager.FeedbackPattern = .generic) {
        NSHapticFeedbackManager.defaultPerformer.perform(pattern, performanceTime: .now)
    }

    static func toggle(_ binding: Binding<Bool>) -> Binding<Bool> {
        Binding(get: { binding.wrappedValue }, set: { value in
            guard value != binding.wrappedValue else { return }
            binding.wrappedValue = value
            perform()
        })
    }
}

struct StatusPanel: View {
    @ObservedObject var presentation: AgentMenuPresentation
    @ObservedObject var keepAwake: KeepAwakeManager
    @ObservedObject var awayMode: AwayModeController
    let openSettings: () -> Void
    var sizeChanged: (() -> Void)?

    var body: some View {
        VStack(spacing: 10) {
            if #available(macOS 26.0, *) {
                GlassEffectContainer(spacing: 6) { controls }
            } else {
                controls
            }
            if !keepAwake.hiddenMode, !presentation.state.rows.isEmpty {
                VStack(spacing: 9) {
                    ForEach(presentation.state.rows) { row in
                        AgentMenuRow(row: row, diagnostics: { id in
                            presentation.diagnostics(for: row.kind, sessionID: id)
                        })
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 4)
            }
            if let error = awayMode.lastError ?? keepAwake.lastError ?? keepAwake.brightnessError ?? (keepAwake.hiddenMode ? nil : presentation.errorMessage) {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .font(.callout).foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .environment(\.appearsActive, true)
        .padding(12)
        .frame(width: 338)
        .fixedSize(horizontal: false, vertical: true)
        .onGeometryChange(for: CGSize.self) { $0.size } action: { _ in sizeChanged?() }
    }

    private var controls: some View {
        VStack(spacing: 10) {
            HStack(spacing: 8) {
                if keepAwake.hiddenMode {
                    Label("Только таймер", systemImage: "eye.slash")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(.secondary)
                        .padding(.leading, 14)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .help("Скрытый режим · Настройки → Управление")
                } else {
                    agentButton
                }
                Button {
                    keepAwake.awayModeEnabled.toggle()
                    PanelFeedback.perform()
                } label: {
                    symbol(keepAwake.awayModeEnabled ? "lock.fill" : "lock.open",
                           selected: keepAwake.awayModeEnabled)
                }
                .panelGlass(interactive: true)
                .help("Вне дома · Блокировать Mac при закрытии крышки")
                .accessibilityLabel("Вне дома")
                .selectedControl(keepAwake.awayModeEnabled)
                Button(action: openSettings) {
                    symbol("gearshape", selected: false)
                }
                .panelGlass(interactive: true)
                .help("Настройки drem (⌘,)")
                .accessibilityLabel("Настройки drem")
                .keyboardShortcut(",", modifiers: .command)
            }
            .buttonStyle(.plain)
            DurationSlider(awake: keepAwake)
        }
    }

    private func symbol(_ name: String, selected: Bool) -> some View {
        Image(systemName: name)
            .font(.system(size: 17, weight: .medium))
            .foregroundStyle(selected ? Color(nsColor: DremMark.batteryYellow) : Color.primary)
            .frame(width: 48, height: 48)
            .background(selected ? Color(white: 0.16) : Color.clear, in: Circle())
            .compositingGroup()
            .contentShape(Circle())
    }

    private var agentButton: some View {
        Button {
            keepAwake.whileAgentsWork.toggle()
            PanelFeedback.perform()
        } label: {
            HStack(spacing: 8) {
                Image(systemName: "sparkles")
                    .font(.system(size: 16, weight: .medium))
                    .foregroundStyle(keepAwake.whileAgentsWork ? Color(nsColor: DremMark.batteryYellow) : Color.primary)
                    .frame(width: 32, height: 32)
                    .background(keepAwake.whileAgentsWork ? Color(white: 0.16) : Color.primary.opacity(0.08), in: Circle())
                    .compositingGroup()
                Text("Пока работают агенты")
                    .font(.system(size: 13, weight: .semibold))
                    .lineLimit(1).minimumScaleFactor(0.9)
            }
            .padding(.leading, 8)
            .padding(.trailing, 10)
            .frame(maxWidth: .infinity, minHeight: 48, alignment: .leading)
            .contentShape(Capsule())
        }
        .panelGlass(interactive: true)
        .selectedControl(keepAwake.whileAgentsWork)
        .disabled(keepAwake.clamshellSetupInProgress)
        .help(agentHelp)
        .accessibilityHint(agentHelp)
    }

    // Lid writes are asynchronous. Their transient status must not insert a
    // row between the controls and sessions or move the panel under the cursor.
    private var agentHelp: String {
        if keepAwake.clamshellSetupInProgress { return "Настройка разрешения…" }
        if keepAwake.clamshellSetupFailed { return "Проверьте разрешение в настройках" }
        if keepAwake.agentRequiresWake && keepAwake.isKeepingAwake {
            return keepAwake.clamshellActive ? "Можно закрыть крышку" : "Подготовка режима крышки…"
        }
        return "Не давать Mac уснуть во время работы агентов, в том числе с закрытой крышкой"
    }
}

extension View {
    @ViewBuilder func panelGlass(radius: CGFloat = 24, interactive: Bool = false) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        if #available(macOS 26.0, *) {
            glassEffect(interactive ? .regular.interactive() : .regular, in: shape)
        } else {
            background(.regularMaterial, in: shape)
        }
    }

    fileprivate func selectedControl(_ selected: Bool) -> some View {
        accessibilityValue(selected ? "Включено" : "Выключено")
            .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

@MainActor
enum AgentArtwork {
    static let codex = load("codex")
    static let claude = load("claudecode")

    private static func load(_ name: String) -> NSImage? {
        let url = Bundle.main.url(forResource: name, withExtension: "png", subdirectory: "Agents")
            ?? Bundle.module.url(forResource: name, withExtension: "png", subdirectory: "Agents")
        let image = url.flatMap(NSImage.init(contentsOf:))
        image?.isTemplate = name == "codex"
        return image
    }
}

private struct AgentMenuRow: View {
    let row: AgentMenuState.Row
    let diagnostics: (String) -> String?
    private final class Tooltip: ObservableObject {
        @Published var text: String?
    }
    @StateObject private var tooltip = Tooltip()

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 9) {
                Group {
                    if let image = row.kind == .codex ? AgentArtwork.codex : AgentArtwork.claude {
                        Image(nsImage: image).resizable().interpolation(.high)
                    } else {
                        Image(systemName: row.kind.systemImage)
                    }
                }
                .frame(width: 18, height: 18)
                .accessibilityHidden(true)
                Text(row.kind.displayName).font(.system(size: 13, weight: .semibold)).fixedSize()
                Spacer(minLength: 0)
                if row.sessions.count == 1, let session = row.sessions.first {
                    sessionLabel(session)
                } else {
                    Text("\(row.sessions.count)").monospacedDigit().foregroundStyle(.secondary)
                        .accessibilityLabel("Активных задач \(row.sessions.count)")
                }
                Circle().fill(.green).frame(width: 6, height: 6).accessibilityHidden(true)
            }
            .frame(height: 22)
            .accessibilityElement(children: .combine)
            if row.scrolls {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) { sessionLines }
                }
                .frame(height: CGFloat(AgentMenuState.Row.visibleLimit) * 20)
                .accessibilityLabel("Задачи \(row.kind.displayName)")
            } else if row.sessions.count > 1 {
                sessionLines
            }
        }
    }

    private var sessionLines: some View {
        ForEach(row.sessions) { session in
            sessionLabel(session)
                .frame(maxWidth: .infinity, minHeight: 20, maxHeight: 20, alignment: .leading)
                .padding(.leading, 27)
        }
    }

    private func sessionLabel(_ session: AgentMenuState.Row.Session) -> some View {
        HStack(spacing: 5) {
            if session.isChild {
                Image(systemName: "arrow.turn.down.right").font(.caption)
                    .accessibilityLabel("Субагент")
            }
            Text(session.project).lineLimit(1).truncationMode(.middle)
        }
        .font(.system(size: 12))
        .foregroundStyle(.secondary)
        .contentShape(Rectangle())
        .onHover { inside in tooltip.text = inside ? diagnostics(session.id) : nil }
        .help(tooltip.text ?? session.project)
    }
}
