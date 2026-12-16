import Foundation

public struct TranscriptActivityRecord: Sendable {
    public let session: AgentSessionActivity
    public let workingDirectory: String
    public let transcriptPath: String
}

public struct ActivityLogScanner: Sendable {
    private let homeDirectory: URL
    private let now: @Sendable () -> Date
    private let incrementalScanner: IncrementalTranscriptScanner
    private var fileManager: FileManager { .default }

    public init(homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
                now: @escaping @Sendable () -> Date = { Date() }) {
        self.homeDirectory = homeDirectory
        self.now = now
        self.incrementalScanner = IncrementalTranscriptScanner()
    }

    init(homeDirectory: URL, scanner: IncrementalTranscriptScanner) {
        self.homeDirectory = homeDirectory
        now = { Date() }
        incrementalScanner = scanner
    }

    public func scan() throws -> AgentSnapshot {
        let processes = try ProcessScanner().scan()
        return scan(processes: processes)
    }

    public func scan(processes: [DetectedAgentProcess]) -> AgentSnapshot {
        let processes = ClaudeSessionRegistry(homeDirectory: homeDirectory).applying(to: processes)
        let store = HookStateStore(homeDirectory: homeDirectory)
        let records = store.readAll()
        let hookSessions = store.readValid(processes: processes, records: records)
        let transcriptSessions = scanTranscriptRecords(processes: processes, hooks: records)
        let activeCodexGoals = (try? CodexGoalRegistry(homeDirectory: homeDirectory).readActiveGoals()) ?? [:]
        let statuses = AgentKind.allCases.map { kind in
            makeStatus(
                kind: kind,
                processes: processes,
                hookSessions: hookSessions,
                transcriptSessions: transcriptSessions,
                activeCodexGoals: activeCodexGoals
            )
        }
        return AgentSnapshot(statuses: statuses)
    }

    public func scanTranscriptRecords(
        processes: [DetectedAgentProcess],
        hooks suppliedHooks: [HookStateRecord]? = nil
    ) -> [TranscriptActivityRecord] {
        let hooks = suppliedHooks ?? HookStateStore(homeDirectory: homeDirectory).readAll()
        return AgentKind.allCases.flatMap { kind in
            scanTranscripts(
                kind: kind,
                processes: processes.filter { $0.kind == kind },
                hooks: hooks
            )
        }
    }

    private func makeStatus(
        kind: AgentKind,
        processes: [DetectedAgentProcess],
        hookSessions: [AgentSessionActivity],
        transcriptSessions: [TranscriptActivityRecord],
        activeCodexGoals: [String: Date]
    ) -> AgentStatus {
        let kindProcesses = processes.filter { $0.kind == kind }
        guard !kindProcesses.isEmpty else {
            return AgentStatus(kind: kind, state: .offline, runningProcessCount: 0, sessions: [])
        }

        let merged = AgentActivityEvidence.merge(
            hooks: hookSessions.filter { $0.kind == kind },
            transcripts: transcriptSessions.map(\.session).filter { $0.kind == kind }
        ).map { session in
            AgentActivityEvidence.forProcessLifetime(
                session, startedAt: kindProcesses.first { $0.id == session.processID }?.startedAt
            )
        }
        let validGoals = activeCodexGoals.filter { id, updated in
            guard let session = merged.first(where: { $0.id == id }),
                  let process = kindProcesses.first(where: { $0.id == session.processID }) else { return false }
            return process.startedAt.map { updated.timeIntervalSince1970 >= floor($0.timeIntervalSince1970) } ?? true
        }
        let sessions = AgentActivityEvidence.expiringInactiveSessions(
            AgentActivityEvidence.applyingActiveCodexGoals(merged, activeGoals: validGoals), now: now()
        )

        return AgentStatus(
            kind: kind,
            state: sessions.contains { $0.state == .working } ? .working : .idle,
            runningProcessCount: kindProcesses.count,
            sessions: sessions
        )
    }

    private func scanTranscripts(
        kind: AgentKind,
        processes: [DetectedAgentProcess],
        hooks: [HookStateRecord]
    ) -> [TranscriptActivityRecord] {
        guard !processes.isEmpty else { return [] }

        let root: URL
        switch kind {
        case .codex:
            root = homeDirectory.appendingPathComponent(".codex/sessions", isDirectory: true)
        case .claude:
            root = homeDirectory.appendingPathComponent(".claude/projects", isDirectory: true)
        }

        // The recent-history limit is for discovery, never for files already
        // held by a live agent. An older idle session can still have a stale hook.
        let openPaths = Set(processes.flatMap(\.openTranscriptPaths).map {
            URL(fileURLWithPath: $0).standardizedFileURL.path
        })
        let openFiles: [(url: URL, modifiedAt: Date)] = openPaths.compactMap { path in
            let url = URL(fileURLWithPath: path)
            guard let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .isRegularFileKey]),
                  values.isRegularFile == true, let date = values.contentModificationDate else { return nil }
            return (url, date)
        }
        var hinted = Set(processes.compactMap(\.sessionIDHint))
        if kind == .claude {
            // Older child logs may be closed between writes while the parent is open.
            for file in openFiles {
                let folder = file.url.deletingLastPathComponent()
                if folder.lastPathComponent == "subagents" {
                    hinted.insert(folder.deletingLastPathComponent().lastPathComponent)
                } else {
                    hinted.insert(file.url.deletingPathExtension().lastPathComponent)
                }
            }
        }
        let needsHistory = processes.contains { $0.openTranscriptPaths.isEmpty && $0.sessionWorkingDirectory != nil }
            || !hinted.isEmpty || kind == .claude
        let history = needsHistory ? recentJSONLFiles(
            at: root, limit: 40, sessionIDs: hinted
        ) : []
        let bindings = SessionProcessIndex(processes)
        let candidates = openFiles.sorted { $0.modifiedAt > $1.modifiedAt } + history.filter {
            !openPaths.contains($0.url.standardizedFileURL.path)
        }
        var results: [TranscriptActivityRecord] = []
        var matchedDirectories = Set<String>()
        var matchedSessions = Set<String>()

        for candidate in candidates {
            guard let metadata = incrementalScanner.metadata(for: candidate.url, kind: kind),
                  !matchedSessions.contains(metadata.sessionID), let cwd = normalizedPath(metadata.cwd) else {
                continue
            }

            let exactProcessID = bindings.owner(id: metadata.sessionID, path: candidate.url.path,
                cwd: cwd, kind: kind, allowDirectory: false)
            if exactProcessID == nil, matchedDirectories.contains(cwd) { continue }
            guard let processID = exactProcessID ?? bindings.owner(id: metadata.sessionID, path: candidate.url.path,
                cwd: cwd, kind: kind, allowDirectory: metadata.agentName == nil),
                  let result = incrementalScanner.consume(url: candidate.url, kind: kind, hooks: hooks, metadata: metadata)
            else { continue }

            matchedDirectories.insert(cwd)
            matchedSessions.insert(metadata.sessionID)
            results.append(
                TranscriptActivityRecord(
                    session: result.session.bound(to: processID),
                    workingDirectory: cwd,
                    transcriptPath: candidate.url.standardizedFileURL.path
                )
            )
        }

        return results
    }

    public static func classifyCodexLog(_ text: String) -> AgentActivity? {
        TranscriptTurn.classify(text, kind: .codex)
    }

    public static func classifyClaudeLog(_ text: String) -> AgentActivity? {
        TranscriptTurn.classify(text, kind: .claude)
    }

    private func recentJSONLFiles(
        at root: URL,
        limit: Int,
        sessionIDs: Set<String>
    ) -> [(url: URL, modifiedAt: Date)] {
        guard let enumerator = fileManager.enumerator(
            at: root,
            includingPropertiesForKeys: [.contentModificationDateKey, .isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else { return [] }

        var result: [(URL, Date)] = []
        for case let url as URL in enumerator where url.pathExtension == "jsonl" {
            guard let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .isRegularFileKey]),
                  values.isRegularFile == true,
                  let date = values.contentModificationDate else { continue }
            result.append((url, date))
        }

        let sorted = result.sorted { $0.1 > $1.1 }
        let bound = sorted.dropFirst(limit).filter { url, _ in
            let name = url.deletingPathExtension().lastPathComponent
            let folder = url.deletingLastPathComponent()
            let boundChild = folder.lastPathComponent == "subagents"
                && sessionIDs.contains(folder.deletingLastPathComponent().lastPathComponent)
            return boundChild || sessionIDs.contains(name)
                || (name.hasPrefix("rollout-") && sessionIDs.contains { name.hasSuffix("-" + $0) })
        }
        return Array(sorted.prefix(limit)) + bound
    }

    private func normalizedPath(_ path: String?) -> String? {
        guard let path, !path.isEmpty else { return nil }
        return URL(fileURLWithPath: path).standardizedFileURL.path
    }
}
