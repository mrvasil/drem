import Foundation

/// Rebuilt after ps/lsof discovery. Multiple possible owners never constitute an exact match.
struct SessionProcessIndex {
    private var files: [String: Set<Int32>] = [:]
    private var filenames: [String: Set<Int32>] = [:]
    private var hints: [String: Set<Int32>] = [:]
    private var directories: [String: [DetectedAgentProcess]] = [:]

    init(_ processes: [DetectedAgentProcess]) {
        for process in processes {
            for path in process.openTranscriptPaths {
                let url = URL(fileURLWithPath: path).standardizedFileURL
                files[url.path, default: []].insert(process.id)
                let stem = url.deletingPathExtension().lastPathComponent
                // rollout-YYYY-MM-DDTHH-mm-ss-<thread id>.jsonl
                let id = process.kind == .codex && stem.hasPrefix("rollout-") && stem.dropFirst(27).first == "-"
                    ? String(stem.dropFirst(28)) : stem
                filenames[id, default: []].insert(process.id)
            }
            if let hint = process.sessionIDHint { hints[hint, default: []].insert(process.id) }
            if let cwd = process.sessionWorkingDirectory {
                directories[URL(fileURLWithPath: cwd).standardizedFileURL.path, default: []].append(process)
            }
        }
    }

    func owner(id: String, path: String?, cwd: String, kind: AgentKind, allowDirectory: Bool) -> Int32? {
        let open: Set<Int32>?
        if let path {
            open = files[URL(fileURLWithPath: path).standardizedFileURL.path]
        } else {
            open = filenames[id]
        }
        if let owners = open, owners.count == 1 { return owners.first }
        if let owners = hints[id], owners.count == 1 { return owners.first }
        if kind == .claude, let parent = ClaudeSubagent.parent(of: id) {
            let owners = (filenames[parent] ?? []).union(hints[parent] ?? [])
            return owners.count == 1 ? owners.first : nil
        }
        guard allowDirectory, let matches = directories[URL(fileURLWithPath: cwd).standardizedFileURL.path],
              matches.count == 1, let process = matches.first, process.openTranscriptPaths.isEmpty,
              process.sessionIDHint == nil else { return nil }
        return process.id
    }
}
