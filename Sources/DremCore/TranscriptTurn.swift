import Foundation

/// The same reducer handles cold discovery, appends and missed-event recovery.
/// It retains only the current turn and a bounded set of retired turn IDs.
struct TranscriptTurn {
    let kind: AgentKind
    var compactingSince: Date?
    var firstOwnOrdinal: Int?
    private(set) var id: String?
    private(set) var state: AgentActivity?
    private(set) var phase: AgentPhase?
    private(set) var timestamp: String?
    private(set) var evidenceCount = 0
    private(set) var boundary = false
    private var retired: [String] = []
    private var explicitlyEnded = false

    init(kind: AgentKind, compactingSince: Date? = nil, firstOwnOrdinal: Int? = nil) {
        self.kind = kind
        self.compactingSince = compactingSince
        self.firstOwnOrdinal = firstOwnOrdinal
    }

    static func classify(_ text: String, kind: AgentKind) -> AgentActivity? {
        var turn = Self(kind: kind)
        for line in text.split(whereSeparator: \.isNewline) {
            _ = turn.consume(Data(line.utf8))
        }
        return turn.state
    }

    /// False means the writer may still be flushing the last JSON object.
    mutating func consume(_ line: Data) -> Bool {
        guard let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else { return false }
        if let firstOwnOrdinal, let ordinal = object["ordinal"] as? Int, ordinal < firstOwnOrdinal { return true }
        let stamp = object["timestamp"] as? String
        let next = kind == .codex ? codex(object, stamp: stamp) : claude(object, stamp: stamp)
        if let next {
            phase = next
            switch next {
            case .completed, .cancelled, .failed: state = .idle
            default: state = .working
            }
            timestamp = stamp
            evidenceCount += 1
            boundary = false
        }
        return true
    }

    private func isSummary(_ stamp: String?) -> Bool {
        guard let compactingSince, let date = ActivityTimestamp.parse(stamp) else { return false }
        return date >= compactingSince
    }

    private mutating func codex(_ object: [String: Any], stamp: String?) -> AgentPhase? {
        guard let type = object["type"] as? String, let payload = object["payload"] as? [String: Any] else { return nil }
        let event = payload["type"] as? String
        let turn = payload["turn_id"] as? String ?? object["turn_id"] as? String
        let start = type == "event_msg" && (event == "task_started" || event == "turn_started")
        if let turn {
            if retired.contains(turn) { return nil }
            if let current = id, current != turn {
                guard start || type == "turn_context" else { return nil }
                retired.append(current)
                if retired.count > 32 { retired.removeFirst() }
            } else if id == turn {
                if start && state != nil && !boundary { return nil }
                if explicitlyEnded && type == "turn_context" { return nil }
            }
            id = turn
        } else if start {
            id = nil
        }
        if type == "turn_context" {
            explicitlyEnded = false
            boundary = true
            return nil
        }
        if type == "event_msg" {
            if start {
                explicitlyEnded = false
                return .waitingForModel
            }
            if event == "task_complete" || event == "turn_complete" || event == "turn_aborted" || event == "turn_failed" {
                explicitlyEnded = true
            }
            switch event {
            case "task_complete", "turn_complete": return .completed
            case "turn_aborted": return .cancelled
            case "turn_failed": return .failed
            default: break
            }
            guard state != .idle || boundary else { return nil }
            switch event {
            case "exec_approval_request", "apply_patch_approval_request": return .awaitingApproval
            case "request_user_input": return .awaitingInput
            case "exec_command_begin", "mcp_tool_call_begin": return .tool
            case "exec_command_end", "mcp_tool_call_end": return .waitingForModel
            default: return nil
            }
        }
        guard type == "response_item" else { return nil }
        let role = payload["role"] as? String
        let messagePhase = payload["phase"] as? String
        if event == "message" {
            if role == "user" {
                if explicitlyEnded, turn != nil, turn == id { return nil }
                explicitlyEnded = false
                return .waitingForModel
            }
            if role == "assistant", messagePhase == "final_answer" {
                return isSummary(stamp) ? nil : .completed
            }
        }
        guard boundary || state != .idle else { return nil }
        switch event {
        case "function_call", "custom_tool_call", "local_shell_call":
            return payload["name"] as? String == "request_user_input" ? .awaitingInput : .tool
        case "function_call_output", "custom_tool_call_output": return .waitingForModel
        case "reasoning": return .running
        case "message" where role == "assistant" && messagePhase == "commentary": return .running
        default: return nil
        }
    }

    private func claude(_ object: [String: Any], stamp: String?) -> AgentPhase? {
        switch object["type"] as? String {
        case "user": return .waitingForModel
        case "assistant":
            guard let message = object["message"] as? [String: Any] else { return nil }
            switch message["stop_reason"] as? String {
            case "end_turn", "stop_sequence": return isSummary(stamp) ? nil : .completed
            case "tool_use": return .tool
            default: return nil
            }
        default: return nil
        }
    }
}
