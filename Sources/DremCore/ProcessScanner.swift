import Darwin
import Foundation

public struct ProcessScanner: Sendable {
    private static let runtimeNames: Set<Substring> = ["codex", "claude", "node", "nodejs", "deno", "bun"]

    private struct OpenFileDetails {
        var workingDirectory: String?
        var transcriptPaths = Set<String>()
    }

    public init() {}

    public func scan() throws -> [DetectedAgentProcess] {
        let process = Process()
        let stdout = Pipe()
        let stderr = Pipe()

        process.executableURL = URL(fileURLWithPath: "/bin/ps")
        process.arguments = ["-axo", "pid=,ppid=,etime=,stat=,comm=,args="]
        process.standardOutput = stdout
        process.standardError = stderr

        do {
            try process.run()
        } catch {
            throw ScannerError.launchFailed(error.localizedDescription)
        }

        let outputData = stdout.fileHandleForReading.readDataToEndOfFile()
        let errorData = stderr.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()

        guard process.terminationStatus == 0 else {
            let message = String(data: errorData, encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? "unknown error"
            throw ScannerError.commandFailed(process.terminationStatus, message)
        }

        let output = String(data: outputData, encoding: .utf8) ?? ""
        let ownPID = ProcessInfo.processInfo.processIdentifier
        let detected = output
            .split(whereSeparator: \Character.isNewline)
            .compactMap(Self.parse(line:))
            .filter { $0.id != ownPID }

        var openFiles: [Int32: OpenFileDetails] = [:]
        var fallback: [Int32] = []
        for item in detected {
            if let paths = Self.transcriptPaths(for: item.id),
               let cwd = Self.workingDirectory(for: item.id) {
                openFiles[item.id] = OpenFileDetails(workingDirectory: cwd, transcriptPaths: paths)
            } else {
                fallback.append(item.id)
            }
        }
        openFiles.merge(openFileDetails(for: fallback)) { _, new in new }
        return detected
            .map { item in
                let details = openFiles[item.id]
                return DetectedAgentProcess(
                    id: item.id,
                    parentPID: item.parentPID,
                    kind: item.kind,
                    elapsed: item.elapsed,
                    state: item.state,
                    command: item.command,
                    workingDirectory: details?.workingDirectory,
                    openTranscriptPaths: details.map { Array($0.transcriptPaths).sorted() } ?? [],
                    sessionIDHint: item.sessionIDHint,
                    startedAt: ProcessLiveness.startTime(item.id),
                    isAppServer: item.isAppServer
                )
            }
            .sorted { lhs, rhs in
                if lhs.kind != rhs.kind { return lhs.kind.rawValue < rhs.kind.rawValue }
                return lhs.id < rhs.id
            }
    }

    public static func parse(line: Substring) -> DetectedAgentProcess? {
        let fields = line.split(
            maxSplits: 5,
            omittingEmptySubsequences: true,
            whereSeparator: { $0 == " " || $0 == "\t" }
        )

        guard fields.count == 6,
              let pid = Int32(fields[0]),
              let parentPID = Int32(fields[1]) else {
            return nil
        }

        let elapsed = String(fields[2])
        let state = String(fields[3])
        let arguments = String(fields[5])
        // macOS truncates a non-final ps comm column (e.g. "/Applications/Ch").
        // argv[0] identifies the embedded CLI independently of that column.
        let argv0 = arguments.prefix { !$0.isWhitespace }
        let name = argv0.split(separator: "/").last
        let command = name.map(runtimeNames.contains) == true ? String(argv0) : String(fields[4])

        guard let kind = classify(command: command, arguments: arguments) else {
            return nil
        }

        let words = arguments.split(whereSeparator: \.isWhitespace)
        // Global config switches can precede the actual Codex subcommand.
        var index = 1
        while index + 1 < words.count, ["-c", "--config", "--enable", "--disable"].contains(words[index]) {
            index += 2
        }
        let appServer = kind == .codex && index < words.count && words[index] == "app-server"
        if appServer, words.dropFirst(index + 1).starts(with: ["daemon", "pid-update-loop"]) { return nil }
        return DetectedAgentProcess(
            id: pid,
            parentPID: parentPID,
            kind: kind,
            elapsed: elapsed,
            state: state,
            command: command,
            sessionIDHint: appServer ? nil : sessionIDHint(in: arguments),
            isAppServer: appServer
        )
    }

    public static func classify(command: String, arguments: String) -> AgentKind? {
        let executable = URL(fileURLWithPath: command).lastPathComponent.lowercased()

        if executable == "codex" {
            return .codex
        }

        if executable == "claude" {
            return .claude
        }

        if chatGPTCodexPath(in: arguments) != nil {
            return .codex
        }

        let isJavaScriptRuntime = ["node", "nodejs", "bun", "deno"].contains(executable)
        guard isJavaScriptRuntime else { return nil }

        let normalizedArguments = arguments.lowercased()
        if normalizedArguments.contains("node_modules/@openai/codex") ||
            normalizedArguments.contains("/@openai/codex/bin/codex") {
            return .codex
        }

        if normalizedArguments.contains("node_modules/@anthropic-ai/claude-code") ||
            normalizedArguments.contains("/@anthropic-ai/claude-code/cli.js") {
            return .claude
        }

        return nil
    }

    static func chatGPTCodexPath(in arguments: String) -> String? {
        let path = arguments.prefix { !$0.isWhitespace }
        guard path.first == "/" else { return nil }
        let executable = path.lowercased()
        guard executable.hasSuffix("/chatgpt.app/contents/resources/codex")
            || executable.hasSuffix("/chatgpt.app/contents/resources/codex-cli/codexcli.app/contents/macos/codex")
        else { return nil }
        return String(path)
    }

    public static func sessionIDHint(in arguments: String) -> String? {
        let fields = arguments.split(whereSeparator: { $0 == " " || $0 == "\t" })
        for (index, field) in fields.enumerated()
        where field == "resume" || field == "--resume" || field == "--session-id" {
            let valueIndex = fields.index(after: index)
            guard valueIndex < fields.endIndex else { continue }
            let value = String(fields[valueIndex])
            if !value.hasPrefix("-") { return value }
        }
        return nil
    }

    private static func workingDirectory(for pid: Int32) -> String? {
        var info = proc_vnodepathinfo()
        let size = Int32(MemoryLayout.size(ofValue: info))
        guard proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &info, size) == size else { return nil }
        return withUnsafeBytes(of: &info.pvi_cdir.vip_path) {
            String(decoding: $0.prefix(while: { $0 != 0 }), as: UTF8.self)
        }
    }

    /// nil means the list is incomplete. Never treat a failed read as a closed chat.
    static func transcriptPaths(for pid: Int32) -> Set<String>? {
        let stride = MemoryLayout<proc_fdinfo>.stride
        let bytes = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
        guard bytes > 0, bytes < 1_048_576 else { return nil }
        var descriptors = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(bytes) / stride + 64)
        let used = descriptors.withUnsafeMutableBytes {
            proc_pidinfo(pid, PROC_PIDLISTFDS, 0, $0.baseAddress, Int32($0.count))
        }
        guard used > 0, Int(used) < descriptors.count * stride else { return nil }
        var paths = Set<String>()
        for fd in descriptors.prefix(Int(used) / stride) where fd.proc_fdtype == PROX_FDTYPE_VNODE {
            var info = vnode_fdinfowithpath()
            let size = Int32(MemoryLayout.size(ofValue: info))
            guard proc_pidfdinfo(pid, fd.proc_fd, PROC_PIDFDVNODEPATHINFO, &info, size) == size else {
                // Revoked vnodes and descriptors closed between the two calls
                // no longer name a file. Permission errors are inconclusive.
                if errno == ENOENT || errno == EBADF { continue }
                return nil
            }
            let path = withUnsafeBytes(of: &info.pvip.vip_path) {
                String(decoding: $0.prefix(while: { $0 != 0 }), as: UTF8.self)
            }
            if isAgentTranscript(path) { paths.insert(path) }
        }
        return paths
    }

    private func openFileDetails(for processIDs: [Int32]) -> [Int32: OpenFileDetails] {
        guard !processIDs.isEmpty else { return [:] }

        let process = Process()
        let stdout = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/sbin/lsof")
        process.arguments = ["-n", "-P", "-Fpcfn", "-p", processIDs.map(String.init).joined(separator: ",")]
        process.standardOutput = stdout
        process.standardError = FileHandle.nullDevice

        guard (try? process.run()) != nil else { return [:] }
        let data = stdout.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()

        let output = String(data: data, encoding: .utf8) ?? ""
        var currentPID: Int32?
        var currentDescriptor: String?
        var result: [Int32: OpenFileDetails] = [:]

        for line in output.split(whereSeparator: \Character.isNewline) {
            guard let prefix = line.first else { continue }
            let value = line.dropFirst()
            if prefix == "p" {
                currentPID = Int32(value)
                if let currentPID, result[currentPID] == nil {
                    result[currentPID] = OpenFileDetails()
                }
            } else if prefix == "f" {
                currentDescriptor = String(value)
            } else if prefix == "n", let currentPID {
                let path = String(value)
                if currentDescriptor == "cwd" {
                    result[currentPID, default: OpenFileDetails()].workingDirectory = path
                } else if Self.isAgentTranscript(path) {
                    result[currentPID, default: OpenFileDetails()].transcriptPaths.insert(
                        URL(fileURLWithPath: path).standardizedFileURL.path
                    )
                }
            }
        }

        return result
    }

    private static func isAgentTranscript(_ path: String) -> Bool {
        guard path.hasSuffix(".jsonl") else { return false }
        return path.contains("/.codex/sessions/") || path.contains("/.claude/projects/")
    }
}
