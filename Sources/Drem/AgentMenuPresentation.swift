import DremCore
import Combine
import Foundation

@MainActor
final class AgentMenuPresentation: ObservableObject {
    @Published private(set) var state: AgentMenuState
    @Published private(set) var errorMessage: String?
    @Published private(set) var isRefreshing = false
    private weak var monitor: AgentMonitor?
    private var cancellables = Set<AnyCancellable>()

    init(monitor: AgentMonitor) {
        self.monitor = monitor
        state = AgentMenuState(snapshot: monitor.snapshot)
        monitor.$snapshot.map(AgentMenuState.init).removeDuplicates()
            .sink { [weak self] in self?.state = $0 }
            .store(in: &cancellables)
        monitor.$errorMessage.removeDuplicates()
            .sink { [weak self] in self?.errorMessage = $0 }
            .store(in: &cancellables)
        monitor.$isRefreshing.removeDuplicates()
            .sink { [weak self] in self?.isRefreshing = $0 }
            .store(in: &cancellables)
    }

    /// Read only on hover. Progress timestamps never invalidate the popover.
    func diagnostics(for kind: AgentKind, sessionID: String? = nil) -> String? {
        guard let status = monitor?.snapshot.status(for: kind) else { return nil }
        let sessions = status.workingSessions.filter { sessionID == nil || $0.id == sessionID }
        guard !sessions.isEmpty else { return nil }
        return sessions.map { session in
            let project = session.projectName ?? "Сессия"
            let name = session.agentName.map { project + " · " + $0 } ?? project
            let time = session.updatedAt.formatted(date: .abbreviated, time: .standard)
            return "\(name) — \(session.phase?.label ?? (session.state == .working ? "В работе" : "Ожидание"))\n\(session.source.label) · \(time)"
        }.joined(separator: "\n\n")
    }
}

private extension AgentPhase {
    var label: String {
        switch self {
        case .running: return "В работе"
        case .waitingForModel: return "Ожидание модели"
        case .tool: return "Вызов инструмента"
        case .compacting: return "Сжатие контекста"
        case .awaitingApproval: return "Ожидание разрешения"
        case .awaitingInput: return "Ожидание ответа"
        case .completed: return "Завершено"
        case .cancelled: return "Отменено"
        case .failed: return "Ошибка"
        case .expired: return "15 минут без прогресса"
        }
    }
}

private extension ActivitySource {
    var label: String {
        switch self {
        case .appServer: return "Сервер Codex"
        case .hook: return "Хук агента"
        case .transcript: return "Журнал сессии"
        case .goal: return "Цель Codex"
        case .process: return "Процесс"
        }
    }
}
