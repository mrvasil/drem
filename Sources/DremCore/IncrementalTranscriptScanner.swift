import Foundation

public struct IncrementalTranscriptResult: Sendable {
    public let session: AgentSessionActivity
    public let workingDirectory: String
    /// Newly consumed bytes, excluding the small overlap used to validate an append.
    public let bytesRead: Int
    public let wasIncremental: Bool
}

public final class IncrementalTranscriptScanner: @unchecked Sendable {
    private struct Cursor {
        var fingerprint: FileFingerprint
        let metadata: TranscriptMetadata
        var turn: TranscriptTurn
        var activityAt: Date
        var overlap = Data()
        var remainder = Data()
        var skippingLine = false

        mutating func consume(_ bytes: Data, modified: Date, maxLine: Int) {
            let before = turn.evidenceCount
            var start = bytes.startIndex
            while start < bytes.endIndex {
                let newline = bytes[start...].firstIndex(of: 0x0A)
                let end = newline ?? bytes.endIndex
                if !skippingLine {
                    if remainder.count + end - start > maxLine {
                        skippingLine = true
                        remainder = Data()
                    } else if end > start {
                        remainder.append(bytes[start..<end])
                    }
                }
                guard let newline else { break }
                if !skippingLine, !remainder.isEmpty {
                    _ = autoreleasepool { turn.consume(remainder) }
                }
                skippingLine = false
                remainder = Data()
                start = bytes.index(after: newline)
            }
            if turn.evidenceCount != before {
                activityAt = ActivityTimestamp.parse(turn.timestamp) ?? modified
            }
        }

        mutating func finish(modified: Date) {
            // Some producers flush a valid final record without a line terminator.
            guard !skippingLine, remainder.last == 0x7D || remainder.last == 0x0D || remainder.last == 0x20 else { return }
            let before = turn.evidenceCount
            if turn.consume(remainder) { remainder = Data() }
            if turn.evidenceCount != before { activityAt = ActivityTimestamp.parse(turn.timestamp) ?? modified }
        }

        func result(bytes: Int, incremental: Bool) -> IncrementalTranscriptResult? {
            guard turn.state != nil || turn.boundary else { return nil }
            let cwd = URL(fileURLWithPath: metadata.cwd).standardizedFileURL
            let session = AgentSessionActivity(id: metadata.sessionID, kind: turn.kind,
                state: turn.state ?? .idle, updatedAt: activityAt, projectName: cwd.lastPathComponent,
                processID: nil, source: .transcript, agentName: metadata.agentName, turnID: turn.id, phase: turn.phase)
            return IncrementalTranscriptResult(session: session, workingDirectory: cwd.path,
                                               bytesRead: bytes, wasIncremental: incremental)
        }
    }

    private let tailLimit: Int
    private var cursors: [String: Cursor] = [:]
    private let lock = NSLock()

    public init(tailLimit: Int = 4 * 1_024 * 1_024) {
        self.tailLimit = max(1, tailLimit)
    }

    public func consume(url: URL, kind: AgentKind, hooks: [HookStateRecord] = []) -> IncrementalTranscriptResult? {
        consume(url: url, kind: kind, hooks: hooks, metadata: nil)
    }

    func metadata(for url: URL, kind: AgentKind) -> TranscriptMetadata? {
        lock.lock()
        defer { lock.unlock() }
        let path = url.standardizedFileURL.path
        if let cursor = cursors[path], cursor.turn.kind == kind, cursor.fingerprint == FileFingerprint(path: path) {
            return cursor.metadata
        }
        return TranscriptMetadata.read(from: url, kind: kind)
    }

    func consume(url: URL, kind: AgentKind, hooks: [HookStateRecord], metadata: TranscriptMetadata?) -> IncrementalTranscriptResult? {
        lock.lock()
        defer { lock.unlock() }
        let path = url.standardizedFileURL.path
        guard let fingerprint = FileFingerprint(path: path) else {
            cursors.removeValue(forKey: path)
            return nil
        }
        func compaction(_ id: String) -> Date? {
            hooks.first { $0.kind == kind && $0.sessionID == id }?.compactionStartedAt
        }

        let size = fingerprint.size
        var previous = cursors[path]
        let compatible = previous.map { cursor in
            cursor.turn.kind == kind && cursor.fingerprint.identity == fingerprint.identity
                && cursor.turn.compactingSince == compaction(cursor.metadata.sessionID)
        } ?? false
        if compatible, let previous, previous.fingerprint == fingerprint {
            return previous.result(bytes: 0, incremental: true)
        }

        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        var offset: UInt64
        var cursor: Cursor
        let incremental: Bool
        if compatible, let previous, size > previous.fingerprint.size,
           size - previous.fingerprint.size <= UInt64(tailLimit),
           (metadata == nil || metadata == previous.metadata), fingerprint.modified > previous.fingerprint.modified,
           matchesOverlap(previous, handle: handle) {
            cursor = previous
            offset = previous.fingerprint.size
            incremental = true
        } else {
            cursors.removeValue(forKey: path)
            guard let meta = metadata ?? TranscriptMetadata.read(from: url, kind: kind) else { return nil }
            let turn = TranscriptTurn(kind: kind, compactingSince: compaction(meta.sessionID),
                                      firstOwnOrdinal: meta.firstOwnOrdinal)
            cursor = Cursor(fingerprint: fingerprint, metadata: meta, turn: turn, activityAt: fingerprint.modified)
            offset = size > UInt64(tailLimit) ? size - UInt64(tailLimit) : 0
            // A failed overlap check already advanced this handle.
            do {
                try handle.seek(toOffset: offset == 0 ? 0 : offset - 1)
                if offset > 0 { cursor.skippingLine = try handle.read(upToCount: 1)?.first != 0x0A }
            } catch { return nil }
            incremental = false
        }
        // Transfer ownership before appending to a potentially large partial line.
        previous = nil
        cursors.removeValue(forKey: path)
        let initialOffset = offset
        // Never consume bytes beyond the initial stat. A concurrent append belongs
        // to the next notification. A short read must not advance the saved offset.
        while offset < size {
            let count = Int(min(size - offset, 64 * 1024))
            guard let data = try? handle.read(upToCount: count), !data.isEmpty else { return nil }
            cursor.consume(data, modified: fingerprint.modified, maxLine: tailLimit)
            let suffix = data.suffix(256)
            cursor.overlap = Data(cursor.overlap.suffix(256 - suffix.count)) + suffix
            offset += UInt64(data.count)
        }
        cursor.finish(modified: fingerprint.modified)
        cursor.fingerprint = fingerprint
        cursors[path] = cursor
        return cursor.result(bytes: Int(offset - initialOffset), incremental: incremental)
    }

    private func matchesOverlap(_ cursor: Cursor, handle: FileHandle) -> Bool {
        do {
            try handle.seek(toOffset: cursor.fingerprint.size - UInt64(cursor.overlap.count))
            return try handle.read(upToCount: cursor.overlap.count) == cursor.overlap
        } catch { return false }
    }

    func retain(paths: Set<String>) {
        lock.lock()
        defer { lock.unlock() }
        cursors = cursors.filter { paths.contains($0.key) }
    }

    public func forget(url: URL) {
        lock.lock()
        defer { lock.unlock() }
        cursors.removeValue(forKey: url.standardizedFileURL.path)
    }
}
