import Foundation

/// Neither source permanently wins. Compare the time of the actual activity
/// event, not a transcript's last file write (which may just be token accounting).
public enum AgentActivityEvidence {
    public static func forProcessLifetime(
        _ session: AgentSessionActivity,
        startedAt: Date?
    ) -> AgentSessionActivity {
        guard session.state == .working, let startedAt,
              session.updatedAt.timeIntervalSince1970 < floor(startedAt.timeIntervalSince1970) else {
            return session
        }
        // Resuming a transcript does not resume its historical work. Legacy hooks use
        // whole seconds, so accept evidence in the process's first second.
        return session.transitioning(to: .idle, phase: .completed, at: startedAt)
    }

    public static func merge(
        hooks: [AgentSessionActivity],
        transcripts: [AgentSessionActivity]
    ) -> [AgentSessionActivity] {
        var bySession: [String: AgentSessionActivity] = [:]
        for session in transcripts + hooks {
            let key = session.kind.rawValue + ":" + session.id
            if let previous = bySession[key] {
                // Stop from a retired turn cannot close its successor. A fresh
                // prompt with a different ID can start the next turn.
                if let prior = previous.turnID, let incoming = session.turnID, prior != incoming,
                   session.source == .hook, session.state == .idle,
                   session.phase == .completed || session.phase == .cancelled || session.phase == .failed { continue }
                if previous.updatedAt > session.updatedAt { continue }
                if previous.updatedAt == session.updatedAt, previous.state == .idle,
                   session.state == .working, previous.turnID == session.turnID, session.turnID != nil { continue }
            }
            bySession[key] = session
        }
        return bySession.values.sorted { $0.updatedAt > $1.updatedAt }
    }

    public static let inactivityTimeout: TimeInterval = 15 * 60

    /// A live process or active goal is not an unlimited lease. Only semantic
    /// progress renews it; file mtimes, token accounting and PID presence do not.
    public static func expiringInactiveSessions(
        _ sessions: [AgentSessionActivity], now: Date = Date(),
        timeout: TimeInterval = inactivityTimeout
    ) -> [AgentSessionActivity] {
        sessions.map { session in
            guard session.state == .working,
                  now.timeIntervalSince(session.updatedAt) >= timeout else { return session }
            return session.transitioning(to: .idle, phase: .expired)
        }
    }

    public static func applyingActiveCodexGoals(
        _ sessions: [AgentSessionActivity],
        activeGoals: [String: Date]
    ) -> [AgentSessionActivity] {
        sessions.map { session in
            guard session.kind == .codex, let goalUpdatedAt = activeGoals[session.id] else {
                return session
            }
            return session.transitioning(to: .working, phase: session.state == .working ? session.phase ?? .running : .running,
                                         at: max(session.updatedAt, goalUpdatedAt), source: .goal)
        }.sorted { $0.updatedAt > $1.updatedAt }
    }
}
