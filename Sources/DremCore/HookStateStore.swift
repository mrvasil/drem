import Darwin
import Foundation

public struct HookInput: Decodable, Sendable {
    public let sessionID: String
    public let cwd: String
    public let eventName: String
    public let agentID: String?
    public let turnID: String?
    public let source: String?
    public let trigger: String?

    enum CodingKeys: String, CodingKey {
        case sessionID = "session_id"
        case cwd
        case eventName = "hook_event_name"
        case turnID = "turn_id"
        case agentID = "agent_id"
        case source, trigger
    }
}

public struct HookStateRecord: Codable, Sendable {
    public let sessionID: String
    public let kind: AgentKind
    public let state: AgentActivity
    public let updatedAt: Date
    public let cwd: String
    public let processID: Int32?
    public let eventName: String
    /// State to restore after compaction. Optional for old on-disk records.
    public let compactionResumeState: AgentActivity?
    public let agentName: String?
    public let turnID: String?

    var phase: AgentPhase? {
        switch eventName {
        case "PreCompact": return .compacting
        case "PreToolUse": return .tool
        case "UserPromptSubmit", "PostToolUse", "PostToolUseFailure": return .waitingForModel
        case "Interrupt": return .cancelled
        case "StopFailure": return .failed
        case "Stop", "SubagentStop": return .completed
        default: return state == .working ? .running : nil
        }
    }

    public var compactionStartedAt: Date? {
        eventName == "PreCompact" && state == .working ? updatedAt : nil
    }
}

public struct HookStateStore: Sendable {
    private let stateDirectory: URL
    private let legacyStateDirectory: URL
    private var fileManager: FileManager { .default }

    public var directoryURL: URL { stateDirectory }
    public var observedDirectoryURLs: [URL] { [stateDirectory, legacyStateDirectory] }
    private var pauseFile: URL { stateDirectory.appendingPathComponent(".hidden-mode") }
    private var resetFile: URL { stateDirectory.appendingPathComponent(".last-pause") }

    /// Shared by the app and standalone executables, even when the app is closed.
    public var hiddenMode: Bool { fileManager.fileExists(atPath: pauseFile.path) }

    public func setHiddenMode(_ enabled: Bool) throws {
        try ensureDirectory()
        let lock = try lockDirectory()
        defer { close(lock) }
        guard enabled != hiddenMode else { return }
        if enabled {
            try Data().write(to: pauseFile, options: .atomic)
        } else {
            // A Stop event may have been skipped while paused. Keep the start
            // of the pause as a cutoff instead of deleting old hook records.
            guard rename(pauseFile.path, resetFile.path) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        }
    }

    public init(homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser) {
        stateDirectory = homeDirectory
            .appendingPathComponent("Library/Application Support/drem/state", isDirectory: true)
        legacyStateDirectory = homeDirectory
            .appendingPathComponent("Library/Application Support/AgentWatch/state", isDirectory: true)
    }

    public static func activity(for eventName: String) -> AgentActivity? {
        switch eventName {
        case "UserPromptSubmit", "PreToolUse", "PostToolUse", "PostToolUseFailure", "PreCompact", "SubagentStart":
            return .working
        case "SessionStart", "Stop", "StopFailure", "Interrupt", "SubagentStop":
            return .idle
        case "SessionEnd":
            return .offline
        default:
            return nil
        }
    }

    public func record(input: HookInput, kind: AgentKind, processID: Int32?, now: Date = Date()) throws {
        let agent = kind == .claude ? input.agentID.flatMap { $0.isEmpty ? nil : $0 } : nil
        if ["SubagentStart", "SubagentStop"].contains(input.eventName), agent == nil { return }
        let id = agent.map { ClaudeSubagent.sessionID(parent: input.sessionID, agent: $0) } ?? input.sessionID
        try ensureDirectory()
        let lock = try lockDirectory()
        defer { close(lock) }
        // The mode can change between receiving stdin and acquiring the lock.
        guard !hiddenMode else { return }
        let file = stateFile(kind: kind, sessionID: id)
        let previous = readRecord(at: file)
        var resumeState: AgentActivity?
        let activity: AgentActivity
        if input.eventName == "PreCompact" || input.eventName == "PostCompact" {
            // Manual /compact returns to the prompt; automatic compaction
            // continues the running task. Neither requires a new user prompt.
            resumeState = input.trigger == "manual" ? .idle
                : input.trigger == "auto" ? .working
                : previous?.compactionResumeState ?? previous?.state ?? .idle
            activity = input.eventName == "PreCompact" ? .working : resumeState!
        } else if input.eventName == "SessionStart", input.source == "compact" {
            // Older clients may lack PostCompact. A continuation is not a
            // fresh idle session. With no compact hook, leave evidence alone.
            guard let previous,
                  let priorResume = previous.compactionResumeState else { return }
            resumeState = priorResume
            activity = priorResume
        } else {
            guard let value = Self.activity(for: input.eventName) else { return }
            activity = value
        }
        if let previous {
            if previous.updatedAt > now { return }
            if previous.state == .working, let active = previous.turnID, let incoming = input.turnID, active != incoming,
               ["Stop", "StopFailure", "Interrupt", "SessionEnd"].contains(input.eventName) { return }
        }
        if activity == .offline {
            removeSession(kind: kind, sessionID: id)
            return
        }

        let record = HookStateRecord(
            sessionID: id,
            kind: kind,
            state: activity,
            updatedAt: now,
            cwd: input.cwd,
            processID: processID,
            eventName: input.eventName,
            compactionResumeState: resumeState, agentName: agent, turnID: input.turnID
        )
        let encoder = JSONEncoder()
        // A summary and PostCompact can be milliseconds apart. Whole-second
        // hook timestamps allow the earlier summary to win the merge.
        encoder.dateEncodingStrategy = .custom { date, encoder in
            var value = encoder.singleValueContainer()
            try value.encode(ActivityTimestamp.string(date))
        }
        let data = try encoder.encode(record)
        try data.write(to: file, options: .atomic)
        try? fileManager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    }

    public func readValid(processes: [DetectedAgentProcess], records: [HookStateRecord]? = nil) -> [AgentSessionActivity] {
        let live = Dictionary(uniqueKeysWithValues: processes.map { ($0.id, $0) })
        let indexes = Dictionary(grouping: processes, by: \.kind).mapValues(SessionProcessIndex.init)
        return (records ?? readAll()).compactMap { record in
            let exact = indexes[record.kind]?.owner(id: record.sessionID, path: nil, cwd: record.cwd,
                                                    kind: record.kind, allowDirectory: false)
            let processID: Int32?
            if let pid = record.processID, let process = live[pid], process.kind == record.kind,
               !process.isSharedCodexHost, process.sessionWorkingDirectory.map(normalizedPath) == normalizedPath(record.cwd) {
                processID = pid
            } else {
                processID = exact
            }
            guard let processID else { return nil }

            return AgentSessionActivity(
                id: record.sessionID,
                kind: record.kind,
                state: record.state,
                updatedAt: record.updatedAt,
                projectName: URL(fileURLWithPath: record.cwd).lastPathComponent,
                processID: processID,
                source: .hook, agentName: record.agentName, turnID: record.turnID, phase: record.phase
            )
        }
    }

    public func readAll() -> [HookStateRecord] {
        // Old running agent sessions may still use their cached pre-drem hook.
        let files = observedDirectoryURLs.flatMap { directory in
            (try? fileManager.contentsOfDirectory(
                at: directory, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]
            )) ?? []
        }

        let records: [HookStateRecord] = files.compactMap { file in
            guard file.pathExtension == "json" else { return nil }
            return readRecord(at: file)
        }
        var latest: [String: HookStateRecord] = [:]
        for record in records {
            let key = "\(record.kind.rawValue):\(record.sessionID)"
            if let previous = latest[key], previous.updatedAt >= record.updatedAt { continue }
            latest[key] = record
        }
        return latest.values.sorted { $0.updatedAt > $1.updatedAt }
    }

    func observedFiles(kind: AgentKind, sessionID: String) -> [String] {
        let name = stateFile(kind: kind, sessionID: sessionID).lastPathComponent
        return observedDirectoryURLs.map { $0.appendingPathComponent(name).path }
    }

    public func removeSession(kind: AgentKind, sessionID: String) {
        let name = stateFile(kind: kind, sessionID: sessionID).lastPathComponent
        for directory in [stateDirectory, legacyStateDirectory] {
            try? fileManager.removeItem(at: directory.appendingPathComponent(name))
        }
    }

    // All current hook writers share this short critical section with exit
    // cleanup. An unowned record can belong to a resumed process.
    private func lockDirectory() throws -> Int32 {
        let fd = open(directoryURL.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard fd >= 0 else { throw POSIXError(.EIO) }
        guard flock(fd, LOCK_EX) == 0 else {
            close(fd)
            throw POSIXError(.EIO)
        }
        return fd
    }

    func removeIfStillOwned(_ record: HookStateRecord, by pid: Int32) {
        guard record.processID == pid, let lock = try? lockDirectory() else { return }
        defer { close(lock) }
        let url = stateFile(kind: record.kind, sessionID: record.sessionID)
        guard let current = readRecord(at: url), current.processID == pid,
              current.updatedAt == record.updatedAt, current.turnID == record.turnID else { return }
        try? fileManager.removeItem(at: url)
    }

    func readRecord(at file: URL) -> HookStateRecord? {
        guard let data = try? Data(contentsOf: file) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let value = try decoder.singleValueContainer()
            let string = try value.decode(String.self)
            guard let date = ActivityTimestamp.parse(string) else {
                throw DecodingError.dataCorruptedError(in: value, debugDescription: "Invalid hook timestamp")
            }
            return date
        }
        guard let record = try? decoder.decode(HookStateRecord.self, from: data) else { return nil }
        if let cutoff = FileFingerprint(path: resetFile.path), record.updatedAt <= cutoff.modified { return nil }
        return record
    }

    private func ensureDirectory() throws {
        try fileManager.createDirectory(at: stateDirectory, withIntermediateDirectories: true)
        try? fileManager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: stateDirectory.path)
    }

    private func stateFile(kind: AgentKind, sessionID: String) -> URL {
        let safeID = sessionID.filter { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }
        return stateDirectory.appendingPathComponent("\(kind.rawValue)-\(safeID).json")
    }

    private func normalizedPath(_ path: String) -> String {
        URL(fileURLWithPath: path).standardizedFileURL.path
    }
}
