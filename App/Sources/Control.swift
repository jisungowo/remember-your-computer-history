import Foundation

/// A private socket between the running app and its MCP server. Only
/// processes of the same user can connect. Each connection carries one
/// request and one reply.
enum Control {
    enum Reply: Sendable {
        case ok(Data), failed(String)
        /// Takes a while, and is worked out aside from the thread that records.
        /// An optional serial queue is shared with window edits. Recheck
        /// that the client still wants the work after reaching its head.
        indirect case later(on: DispatchQueue? = nil, @Sendable () -> Reply)
        /// Only reads external state for a reply. It cannot change anything
        /// and never waits behind a deletion, even for a pause receipt.
        indirect case inspect(@Sendable () -> Reply)
        var whole: Reply { finish { true } ?? .failed("Stopped waiting.") }

        func finish(while waiting: () -> Bool) -> Reply? {
            switch self {
            case .inspect(let work): return work().finish(while: waiting)
            case .later(let queue, let work):
                let next: Reply?
                if let queue { next = queue.sync { waiting() ? work() : nil } }
                else { next = waiting() ? work() : nil }
                return next?.finish(while: waiting)
            case .ok, .failed: return self
            }
        }
    }

    static var path: String { URL.applicationSupportDirectory.appendingPathComponent("Mac History/control.sock").path }

    private static func address(_ path: String) -> sockaddr_un? {
        var out = sockaddr_un()
        out.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: out.sun_path) else { return nil }
        withUnsafeMutableBytes(of: &out.sun_path) { $0.copyBytes(from: bytes) }
        return out
    }

    private static func with<T>(_ path: String, _ call: (UnsafePointer<sockaddr>, socklen_t) -> T) -> T? {
        guard var target = address(path) else { return nil }
        return withUnsafePointer(to: &target) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { call($0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
    }

    /// Nil where the other side has gone already. Writing to it could end this process then.
    private static func ready(_ fd: Int32, seconds: Int = 10) -> FileHandle? {
        var limit = timeval(tv_sec: seconds, tv_usec: 0), on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &limit, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &limit, socklen_t(MemoryLayout<timeval>.size))
        guard setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size)) == 0 else { close(fd); return nil }
        return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    }

    /// Whoever asked does not wait any more.
    private static func isGone(_ file: FileHandle) -> Bool {
        var look = pollfd(fd: file.fileDescriptor, events: Int16(POLLIN), revents: 0), byte: UInt8 = 0
        guard poll(&look, 1, 0) > 0 else { return false }
        return look.revents & Int16(POLLHUP | POLLERR | POLLNVAL) != 0 || recv(file.fileDescriptor, &byte, 1, MSG_PEEK | MSG_DONTWAIT) == 0
    }

    /// Reads up to the end of one line.
    private static func line(_ file: FileHandle) -> Data? {
        var out = Data(), part = [UInt8](repeating: 0, count: 65536)
        while out.count < 67_108_864 {
            // FileHandle would wait for the full count or the end of the stream.
            let count = read(file.fileDescriptor, &part, part.count)
            guard count > 0 else { return nil }
            out.append(contentsOf: part[..<count])
            if let end = out.firstIndex(of: 10) { return out[..<end] }
        }
        return nil
    }

    /// The last requests that change something or take a while, and how they
    /// went, for whoever did not get the answer. In memory only.
    final class Log: @unchecked Sendable {
        private struct Entry { let id = UUID(), method: String, sent: [String: Any], at = Date(); var state = "running", answer: Any?, missed = false }
        private let lock = NSLock()
        private var entries = [Entry]()

        fileprivate func begin(_ method: String, _ sent: [String: Any]) -> UUID? {
            // Never put personal prompt selectors, tokens or missed replies in status.
            guard !["status", "get_settings", "show", "read_prompts"].contains(method) else { return nil }
            return lock.withLock {
                entries.append(Entry(method: method, sent: sent))
                if entries.count > 5 { entries.removeFirst() }
                return entries.last?.id
            }
        }
        fileprivate func end(_ id: UUID?, _ state: String, _ answer: Any? = nil, missed: Bool = false) {
            lock.withLock {
                guard let index = entries.firstIndex(where: { $0.id == id }) else { return }
                (entries[index].state, entries[index].answer, entries[index].missed) = (state, answer, missed)
            }
        }
        /// The latest first. The answer again where it was not taken, or came late.
        var list: [[String: Any]] {
            lock.withLock { entries.reversed().map { entry in
                var out: [String: Any] = ["method": entry.method, "request": entry.sent, "at": ISO8601DateFormatter().string(from: entry.at), "state": entry.state]
                if entry.missed { out["answer"] = entry.answer }
                return out
            } }
        }
    }

    /// Each caller is served apart, so that a question about the status or a
    /// pause does not wait for a long search. What takes a while goes one after another.
    final class Server {
        private let source: DispatchSourceRead
        private static let most = 32
        init?(_ path: String, log: Log = Log(), answer: @escaping @MainActor @Sendable (String, Data) -> Reply) {
            let fd = socket(AF_UNIX, SOCK_STREAM, 0)
            guard fd >= 0 else { return nil }
            unlink(path) // Left by a previous run. The app holds the single instance lock on records.
            let old = umask(0o077)
            let bound = Control.with(path) { bind(fd, $0, $1) } == 0
            umask(old)
            guard bound, listen(fd, 8) == 0 else { close(fd); return nil }
            source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: DispatchQueue(label: "control"))
            let callers = DispatchQueue(label: "control.callers", attributes: .concurrent), long = DispatchQueue(label: "control.long"), places = DispatchSemaphore(value: Self.most)
            // Bound concurrent catalog / launchd reads independently of mutations.
            let reports = DispatchQueue(label: "control.reports")
            let settings = DispatchQueue(label: "control.settings")
            source.setEventHandler {
                let peer = accept(fd, nil, nil)
                guard peer >= 0 else { return }
                guard places.wait(timeout: .now()) == .success else { close(peer); return }
                callers.async {
                defer { places.signal() }
                guard let file = Control.ready(peer) else { return }
                var user = uid_t(), group = gid_t()
                guard getpeereid(peer, &user, &group) == 0, user == getuid(), let request = Control.line(file),
                      let row = try? JSONSerialization.jsonObject(with: request) as? [String: Any],
                      let method = row["method"] as? String else { return }
                let body = (try? JSONSerialization.data(withJSONObject: row["params"] ?? [String: Any]())) ?? Data("{}".utf8)
                let began = Date(), entry = log.begin(method, row["params"] as? [String: Any] ?? [:])
                // The main thread can have been busy. Nobody waits for it any more, so it is not done.
                let first: Reply? = DispatchQueue.main.sync { Control.isGone(file) ? nil : MainActor.assumeIsolated { answer(method, body) } }
                guard var reply = first else { log.end(entry, "not done, since nobody waited for it any more"); return }
                if case .inspect = reply {
                    // A slow keychain must not delay a pause or status report.
                    let queue = method == "get_settings" || method == "update_settings" ? settings : reports
                    reply = queue.sync { reply.whole }
                } else if case .later = reply {
                    let done = long.sync { reply.finish { !Control.isGone(file) } }
                    guard let done else { log.end(entry, "not finished, since nobody waited for it any more"); return }
                    reply = done
                }
                let out: [String: Any]
                switch reply {
                case .ok(let data): out = ["result": (try? JSONSerialization.jsonObject(with: data)) ?? [String: Any]()]
                case .failed(let text): out = ["error": text]
                case .later, .inspect: return
                }
                let sent = !Control.isGone(file) && (try? JSONSerialization.data(withJSONObject: out)).flatMap { try? file.write(contentsOf: $0 + Data([10])) } != nil
                log.end(entry, out["error"] == nil ? "done" : "refused or failed", out["result"] ?? out["error"], missed: !sent || Date().timeIntervalSince(began) > 5)
                }
            }
            source.setCancelHandler { close(fd) }
            source.resume()
        }
        deinit { source.cancel() }
    }

    enum Answer {
        case reply([String: Any])
        /// The app may be running all the same: whoever asks can lack the
        /// right to reach it, or the way to it was not set up.
        case unreachable
        /// It was sent there, and no answer came. It may be done all the same.
        case unknown
    }

    /// Whatever looks through records or statistics takes a while.
    static func patience(_ method: String) -> Int { ["status", "pause", "resume", "get_settings", "show"].contains(method) ? 10 : 300 }

    static func ask(_ method: String, _ params: Any = [String: Any](), path: String = path) -> Answer {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return .unreachable }
        // The records are looked through before the answer.
        guard let file = ready(fd, seconds: patience(method)) else { return .unreachable }
        guard with(path, { connect(fd, $0, $1) }) == 0 else { return .unreachable }
        guard let data = try? JSONSerialization.data(withJSONObject: ["method": method, "params": params]),
              (try? file.write(contentsOf: data + Data([10]))) != nil else { return .unreachable }
        guard let reply = line(file), let row = try? JSONSerialization.jsonObject(with: reply) as? [String: Any] else { return .unknown }
        return .reply(row)
    }
}
