import CryptoKit
import Darwin
import Foundation

/// Optional cross-check for the managed CLI daemon. Desktop stdio hosts are
/// independent. Never start a daemon, resume a thread or subscribe to content.
enum CodexRuntime {
    struct Status: Decodable, Equatable, Sendable {
        let type: String
        let activeFlags: [String]?

        func applying(to session: AgentSessionActivity, firstSeen: Date) -> AgentSessionActivity {
            guard session.source != .goal, session.phase != .compacting else { return session }
            switch type {
            case "active":
                let phase: AgentPhase
                if activeFlags?.contains("waitingOnApproval") == true { phase = .awaitingApproval }
                else if activeFlags?.contains("waitingOnUserInput") == true { phase = .awaitingInput }
                else { phase = session.state == .working ? session.phase ?? .running : .running }
                // One observed transition can start a lease. Polls cannot renew it.
                return session.transitioning(to: .working, phase: phase,
                    at: session.state == .working ? session.updatedAt : firstSeen, source: .appServer)
            case "idle", "systemError":
                // Hooks can precede the daemon status change at the start of a turn.
                guard session.state == .working, firstSeen.timeIntervalSince(session.updatedAt) >= 10 else { return session }
                return session.transitioning(to: .idle, phase: type == "idle" ? .completed : .failed, source: .appServer)
            default: return session
            }
        }
    }

    private struct Reply: Decodable {
        struct Result: Decodable {
            struct Thread: Decodable {
                let id: String
                let status: Status
            }
            let thread: Thread?
        }
        let id: Int
        let result: Result?
    }

    static func read(home: URL, pid: Int32, ids: [String]) -> [String: Status] {
        var statuses: [String: Status] = [:]
        let path = home.appendingPathComponent(".codex/app-server-control/app-server-control.sock").path
        do {
            let channel = try LocalStatusSocket(path: path, pid: pid)
            let decoder = JSONDecoder()
            func request(_ id: Int, _ method: String, _ params: [String: Any]) throws -> Reply {
                try channel.sendJSON(["id": id, "method": method, "params": params])
                for _ in 0..<8 {
                    let data = try channel.receive()
                    if let reply = try? decoder.decode(Reply.self, from: data), reply.id == id { return reply }
                }
                throw POSIXError(.EPROTO)
            }
            let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0.0"
            let client = ["name": "drem", "title": "Drem", "version": version]
            guard try request(1, "initialize", ["clientInfo": client]).result != nil else { return [:] }
            try channel.sendJSON(["method": "initialized", "params": [String: String]()])
            for (index, id) in ids.prefix(32).enumerated() where UUID(uuidString: id) != nil {
                let reply = try request(index + 2, "thread/read", ["threadId": id, "includeTurns": false])
                if let thread = reply.result?.thread, thread.id == id { statuses[id] = thread.status }
            }
            try channel.finish()
        } catch {
            // Unsupported, busy or disappearing hosts leave local evidence intact.
        }
        return statuses
    }
}

/// The daemon speaks WebSocket over AF_UNIX. URLSession supports only URL
/// endpoints. Accept only small, unfragmented replies within a single deadline.
private final class LocalStatusSocket {
    private let fd: Int32
    private let deadline = ProcessInfo.processInfo.systemUptime + 0.5
    private var remaining = 1_048_576

    init(path: String, pid: Int32) throws {
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        let chars = path.utf8CString
        guard chars.count <= MemoryLayout.size(ofValue: address.sun_path) else { throw POSIXError(.ENAMETOOLONG) }
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: chars.map { UInt8(bitPattern: $0) }) }
        let socketFD = socket(AF_UNIX, SOCK_STREAM, 0)
        guard socketFD >= 0 else { throw POSIXError(.EIO) }
        fd = socketFD
        var one: Int32 = 1
        guard fcntl(fd, F_SETFD, FD_CLOEXEC) == 0, fcntl(fd, F_SETFL, O_NONBLOCK) == 0,
              setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout.size(ofValue: one))) == 0
        else { throw POSIXError(.EIO) }
        let connected = withUnsafePointer(to: &address) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(socketFD, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard connected == 0 || errno == EINPROGRESS else { throw POSIXError(.ECONNREFUSED) }
        try wait(Int16(POLLOUT))
        var uid = uid_t(), gid = gid_t(), peer = pid_t()
        var size = socklen_t(MemoryLayout.size(ofValue: peer))
        guard getpeereid(fd, &uid, &gid) == 0, uid == geteuid(),
              getsockopt(fd, SOL_LOCAL, LOCAL_PEERPID, &peer, &size) == 0, peer == pid else {
            throw POSIXError(.EPERM)
        }
        let key = Data((0..<16).map { _ in UInt8.random(in: .min ... .max) }).base64EncodedString()
        let headers = ["GET / HTTP/1.1", "Host: localhost", "Upgrade: websocket", "Connection: Upgrade",
                       "Sec-WebSocket-Key: \(key)", "Sec-WebSocket-Version: 13", "", ""]
        try write(Data(headers.joined(separator: "\r\n").utf8))
        var response = Data()
        while !response.suffix(4).elementsEqual([13, 10, 13, 10]) {
            guard response.count < 4096 else { throw POSIXError(.EPROTO) }
            response += try read(1)
        }
        let lines = String(decoding: response, as: UTF8.self).components(separatedBy: "\r\n")
        let magic = Data((key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").utf8)
        let accept = Data(Insecure.SHA1.hash(data: magic)).base64EncodedString()
        guard lines.first?.hasPrefix("HTTP/1.1 101 ") == true, lines.contains(where: {
            $0.lowercased().hasPrefix("sec-websocket-accept:") && $0.hasSuffix(" " + accept)
        }) else { throw POSIXError(.EPROTO) }
    }

    deinit { close(fd) }

    private func wait(_ event: Int16) throws {
        let ms = Int32(max(0, (deadline - ProcessInfo.processInfo.systemUptime) * 1000))
        var pfd = pollfd(fd: fd, events: event, revents: 0)
        guard ms > 0, poll(&pfd, 1, ms) == 1, pfd.revents & event != 0 else { throw POSIXError(.ETIMEDOUT) }
    }

    private func write(_ data: Data) throws {
        try data.withUnsafeBytes { bytes in
            var offset = 0
            while offset < bytes.count {
                try wait(Int16(POLLOUT))
                let count = Darwin.write(fd, bytes.baseAddress!.advanced(by: offset), bytes.count - offset)
                guard count > 0 else { throw POSIXError(.EIO) }
                offset += count
            }
        }
    }

    private func read(_ length: Int) throws -> Data {
        guard length <= remaining else { throw POSIXError(.EMSGSIZE) }
        remaining -= length
        var data = Data(count: length)
        try data.withUnsafeMutableBytes { bytes in
            var offset = 0
            while offset < length {
                try wait(Int16(POLLIN))
                let count = Darwin.read(fd, bytes.baseAddress!.advanced(by: offset), length - offset)
                guard count > 0 else { throw POSIXError(.EIO) }
                offset += count
            }
        }
        return data
    }

    func sendJSON(_ object: [String: Any]) throws {
        try sendFrame(0x81, JSONSerialization.data(withJSONObject: object))
    }

    func finish() throws { try sendFrame(0x88, Data()) }

    private func sendFrame(_ type: UInt8, _ data: Data) throws {
        guard data.count <= 65535 else { throw POSIXError(.EMSGSIZE) }
        var bytes = Data([type])
        if data.count < 126 {
            bytes.append(0x80 | UInt8(data.count))
        } else {
            bytes += [0xfe, UInt8(data.count >> 8), UInt8(truncatingIfNeeded: data.count)]
        }
        let mask = (0..<4).map { _ in UInt8.random(in: .min ... .max) }
        bytes += mask
        for (i, value) in data.enumerated() { bytes.append(value ^ mask[i % 4]) }
        try write(bytes)
    }

    func receive() throws -> Data {
        for _ in 0..<4 {
            let header = try read(2)
            guard header[1] < 127 else { throw POSIXError(.EPROTO) }
            let length = header[1] == 126 ? try read(2).reduce(0) { $0 * 256 + Int($1) } : Int(header[1])
            let data = try read(length)
            if header[0] == 0x81 { return data }
            guard header[0] == 0x89, length <= 125 else { throw POSIXError(.EPROTO) }
            try sendFrame(0x8a, data)
        }
        throw POSIXError(.EPROTO)
    }
}
