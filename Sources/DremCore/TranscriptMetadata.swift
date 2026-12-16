import Foundation

struct TranscriptMetadata: Equatable {
    let sessionID: String
    let cwd: String
    let agentName: String?
    let firstOwnOrdinal: Int?

    static func read(from url: URL, kind: AgentKind) -> Self? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: 128 * 1_024) else { return nil }
        for line in data.split(separator: 0x0A) {
            guard let object = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any] else { continue }
            switch kind {
            case .codex:
                guard object["type"] as? String == "session_meta",
                      let payload = object["payload"] as? [String: Any],
                      let id = payload["id"] as? String, let cwd = payload["cwd"] as? String else { continue }
                let source = payload["source"] as? [String: Any]
                let subagent = source?["subagent"]
                let spawn = (subagent as? [String: Any])?["thread_spawn"] as? [String: Any]
                let name = payload["agent_nickname"] as? String ?? spawn?["agent_nickname"] as? String
                return Self(sessionID: id, cwd: cwd,
                            agentName: subagent == nil ? nil : name ?? String(id.suffix(8)),
                            firstOwnOrdinal: payload["subagent_history_start_ordinal"] as? Int)
            case .claude:
                guard let parent = object["sessionId"] as? String, let cwd = object["cwd"] as? String else { continue }
                let stem = url.deletingPathExtension().lastPathComponent
                if stem.hasPrefix("agent-"), stem.count > 6 {
                    let agent = String(stem.dropFirst(6))
                    return Self(sessionID: ClaudeSubagent.sessionID(parent: parent, agent: agent), cwd: cwd, agentName: agent, firstOwnOrdinal: nil)
                }
                return Self(sessionID: parent, cwd: cwd, agentName: nil, firstOwnOrdinal: nil)
            }
        }
        return nil
    }
}

enum ClaudeSubagent {
    static func sessionID(parent: String, agent: String) -> String { parent + ":agent:" + agent }
    static func parent(of id: String) -> String? {
        guard let marker = id.range(of: ":agent:") else { return nil }
        return String(id[..<marker.lowerBound])
    }
}
