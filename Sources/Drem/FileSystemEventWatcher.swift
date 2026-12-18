import CoreServices
import Darwin
import Foundation

final class FileSystemEventWatcher {
    private let paths: [String]
    private let handler: ([String]) -> Void
    private let queue = DispatchQueue(label: "Drem.FileSystemEvents", qos: .utility)
    private var stream: FSEventStreamRef?
    // FSEvents may finish a callback after stop(). Keep its context alive
    // without retaining the watcher or blocking the main queue on teardown.
    private final class Context {
        weak var watcher: FileSystemEventWatcher?
        init(_ watcher: FileSystemEventWatcher) { self.watcher = watcher }
    }
    private struct FileWatch {
        let identity: UInt64
        let source: DispatchSourceFileSystemObject
    }
    private let fileLock = NSLock()
    private var fileWatches: [String: FileWatch] = [:]

    init(paths: [String], handler: @escaping ([String]) -> Void) {
        self.paths = paths
        self.handler = handler
    }

    @discardableResult
    func start() -> Bool {
        guard stream == nil, !paths.isEmpty else { return stream != nil }

        let ref = Context(self)
        defer { withExtendedLifetime(ref) {} }
        var context = FSEventStreamContext(
            version: 0,
            info: Unmanaged.passUnretained(ref).toOpaque(),
            retain: { pointer in
                guard let pointer else { return nil }
                _ = Unmanaged<Context>.fromOpaque(pointer).retain()
                return pointer
            },
            release: { pointer in
                if let pointer { Unmanaged<Context>.fromOpaque(pointer).release() }
            },
            copyDescription: nil
        )
        let flags = FSEventStreamCreateFlags(
            kFSEventStreamCreateFlagFileEvents |
            kFSEventStreamCreateFlagUseCFTypes |
            kFSEventStreamCreateFlagNoDefer
        )

        guard let stream = FSEventStreamCreate(
            kCFAllocatorDefault,
            Self.callback,
            &context,
            paths as CFArray,
            FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
            0.15,
            flags
        ) else { return false }

        self.stream = stream
        FSEventStreamSetDispatchQueue(stream, queue)
        guard FSEventStreamStart(stream) else {
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
            self.stream = nil
            return false
        }
        return true
    }

    func stop() {
        setTrackedFiles([])
        if let stream {
            FSEventStreamStop(stream)
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
            self.stream = nil
        }
    }

    /// FSEvents is a discovery stream and may delay writes to open files.
    /// Vnode sources deliver writes to known transcripts without polling.
    func setTrackedFiles(_ paths: [String], changedPaths: Set<String>? = nil) {
        fileLock.lock()
        defer { fileLock.unlock() }
        let wanted = Set(paths)
        for path in Array(fileWatches.keys) where !wanted.contains(path) {
            fileWatches.removeValue(forKey: path)?.source.cancel()
        }
        for path in wanted {
            if fileWatches[path] != nil, let changedPaths, !changedPaths.contains(path) { continue }
            guard let attributes = try? FileManager.default.attributesOfItem(atPath: path),
                  let number = attributes[.systemFileNumber] as? NSNumber else {
                fileWatches.removeValue(forKey: path)?.source.cancel()
                continue
            }
            let identity = number.uint64Value
            if fileWatches[path]?.identity == identity { continue }
            fileWatches.removeValue(forKey: path)?.source.cancel()
            let descriptor = Darwin.open(path, O_EVTONLY | O_CLOEXEC)
            guard descriptor >= 0 else { continue }
            let source = DispatchSource.makeFileSystemObjectSource(
                fileDescriptor: descriptor,
                eventMask: [.write, .extend, .rename, .delete, .revoke],
                queue: queue
            )
            source.setEventHandler { [weak self] in self?.handler([path]) }
            source.setCancelHandler { Darwin.close(descriptor) }
            fileWatches[path] = FileWatch(identity: identity, source: source)
            source.resume()
        }
    }

    deinit {
        stop()
    }

    private func receive(eventPaths: UnsafeMutableRawPointer, flags: UnsafePointer<FSEventStreamEventFlags>, count: Int) {
        let array = unsafeBitCast(eventPaths, to: NSArray.self)
        var changed = array.prefix(count).compactMap { $0 as? String }
        let recoveryFlags = FSEventStreamEventFlags(kFSEventStreamEventFlagMustScanSubDirs |
            kFSEventStreamEventFlagUserDropped | kFSEventStreamEventFlagKernelDropped |
            kFSEventStreamEventFlagRootChanged)
        if (0..<count).contains(where: { flags[$0] & recoveryFlags != 0 }) {
            changed.append(contentsOf: paths)
        }
        if !changed.isEmpty { handler(changed) }
    }

    private static let callback: FSEventStreamCallback = {
        _, clientInfo, count, eventPaths, flags, _ in
        guard let clientInfo else { return }
        let context = Unmanaged<Context>.fromOpaque(clientInfo).takeUnretainedValue()
        context.watcher?.receive(eventPaths: eventPaths, flags: flags, count: count)
    }
}
