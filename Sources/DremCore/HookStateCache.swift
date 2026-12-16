import Darwin
import Foundation

/// Actor-owned cache. Reconciliation stats every file but decodes only changed
/// records, including same-size rewrites and atomic replacements. Deletions and
/// corrupt replacements remove evidence instead of retaining stale work.
final class HookStateCache {
    private struct Entry {
        let fingerprint: FileFingerprint
        let record: HookStateRecord?
        let priority: Int
    }
    private let store: HookStateStore
    private var directoryFingerprints: [FileFingerprint?] = []
    private var entries: [String: Entry] = [:]
    private(set) var records: [HookStateRecord] = []
    private(set) var decodedFileCount = 0

    init(store: HookStateStore) { self.store = store }

    func containsEventPath(_ path: String) -> Bool {
        store.observedDirectoryURLs.contains { path == $0.path || path.hasPrefix($0.path + "/") }
    }

    @discardableResult
    func refresh() -> Bool {
        directoryFingerprints = store.observedDirectoryURLs.map { FileFingerprint(path: $0.path) }
        var seen = Set<String>()
        var changed = false
        for (priority, directory) in store.observedDirectoryURLs.enumerated() {
            let files = (try? FileManager.default.contentsOfDirectory(at: directory,
                includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? []
            for file in files where file.pathExtension == "json" {
                seen.insert(file.path)
                if update(file, priority: priority) { changed = true }
            }
        }
        for path in Set(entries.keys).subtracting(seen) {
            entries.removeValue(forKey: path)
            changed = true
        }
        if changed { rebuildRecords() }
        return changed
    }

    /// DremHook writes with atomic rename. Directory metadata catches newly
    /// created and replaced hooks even if FSEvents coalesced the notification.
    func recheck(boundFiles: Set<String>) -> Bool {
        let current = store.observedDirectoryURLs.map { FileFingerprint(path: $0.path) }
        return current == directoryFingerprints ? refresh(files: boundFiles) : refresh()
    }

    @discardableResult
    func refresh(files: Set<String>) -> Bool {
        var changed = false
        for path in files {
            let url = URL(fileURLWithPath: path)
            guard let priority = store.observedDirectoryURLs.firstIndex(where: {
                $0.path == url.deletingLastPathComponent().path
            }) else { continue }
            if update(url, priority: priority) { changed = true }
        }
        if changed { rebuildRecords() }
        return changed
    }

    private func update(_ file: URL, priority: Int) -> Bool {
        guard let fingerprint = FileFingerprint(path: file.path) else {
            return entries.removeValue(forKey: file.path) != nil
        }
        guard entries[file.path]?.fingerprint != fingerprint else { return false }
        decodedFileCount += 1
        entries[file.path] = Entry(fingerprint: fingerprint, record: store.readRecord(at: file), priority: priority)
        return true
    }

    private func rebuildRecords() {
        var latest: [String: HookStateRecord] = [:]
        // Prefer the current directory when legacy and current records tie.
        for entry in entries.values.sorted(by: { $0.priority < $1.priority }) {
            guard let record = entry.record else { continue }
            let key = record.kind.rawValue + ":" + record.sessionID
            if let previous = latest[key], previous.updatedAt >= record.updatedAt { continue }
            latest[key] = record
        }
        records = latest.values.sorted { $0.updatedAt > $1.updatedAt }
    }
}

struct FileFingerprint: Equatable {
    let identity: UInt64
    let size: UInt64
    let modified: Date
    private let changedSeconds: Int
    private let changedNanoseconds: Int

    init?(path: String) {
        var info = stat()
        guard lstat(path, &info) == 0, info.st_size >= 0 else { return nil }
        identity = info.st_ino
        size = UInt64(info.st_size)
        modified = Date(timeIntervalSince1970: Double(info.st_mtimespec.tv_sec)
            + Double(info.st_mtimespec.tv_nsec) / 1_000_000_000)
        // A same-size rewrite can restore mtime. Keep the kernel change time too.
        changedSeconds = info.st_ctimespec.tv_sec
        changedNanoseconds = info.st_ctimespec.tv_nsec
    }
}
