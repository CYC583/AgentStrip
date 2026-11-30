import AgentStripCore
import Darwin
import Foundation

/// An approval an agent is waiting on. The hook keeps its socket open until we answer.
struct PendingRequest: Identifiable, Equatable {
    let id = UUID()
    let message: HookMessage
    let received: Date
    fileprivate let fd: Int32

    static func == (a: PendingRequest, b: PendingRequest) -> Bool { a.id == b.id }
}

/// Listens on ~/.agentstrip/agentstrip.sock for messages from `agentstrip-hook`.
/// Only processes running as the same user can connect: the directory is 0700, the socket 0600,
/// and each peer's uid is checked.
final class HookServer {
    var onMessage: (HookMessage) -> Void = { _ in }
    var onApproval: (PendingRequest) -> Void = { _ in }
    /// The hook went away (the agent was answered elsewhere, timed out, or quit).
    var onAbandoned: (UUID) -> Void = { _ in }
    /// A tool call from the MCP server; answer through the closure (it may be called later, e.g. after a reply arrives).
    var onMesh: (MeshRequest, @escaping (MeshResponse) -> Void) -> Void = { _, r in r(MeshResponse(ok: false, text: "unavailable")) }

    private var listenFD: Int32 = -1
    private var acceptSource: DispatchSourceRead?
    private var watchers: [UUID: DispatchSourceRead] = [:]
    private let queue = DispatchQueue(label: "agentstrip.hooks")

    func start() throws {
        let dir = Bridge.directory
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        chmod(dir, 0o700)
        unlink(Bridge.socketPath)

        listenFD = socket(AF_UNIX, SOCK_STREAM, 0)
        guard listenFD >= 0, var addr = UnixSocket.address(Bridge.socketPath) else { throw POSIXError(.EIO) }
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(listenFD, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard bound == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        chmod(Bridge.socketPath, 0o600)
        guard listen(listenFD, 16) == 0 else { throw POSIXError(.EIO) }

        let source = DispatchSource.makeReadSource(fileDescriptor: listenFD, queue: queue)
        source.setEventHandler { [weak self] in self?.acceptOne() }
        source.resume()
        acceptSource = source
    }

    func stop() {
        acceptSource?.cancel()
        if listenFD >= 0 { close(listenFD) }
        unlink(Bridge.socketPath)
    }

    private func acceptOne() {
        let fd = accept(listenFD, nil, nil)
        guard fd >= 0 else { return }
        var uid: uid_t = 0, gid: gid_t = 0
        guard getpeereid(fd, &uid, &gid) == 0, uid == getuid() else { close(fd); return }
        var noSigPipe: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
        var tv = timeval(tv_sec: 2, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        // Each connection is read off the accept queue so a slow hook cannot hold up the others.
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self, let line = UnixSocket.readLine(fd, limit: Bridge.maxMessageBytes) else { close(fd); return }
            if let req = try? JSONDecoder().decode(MeshRequest.self, from: line) {
                DispatchQueue.main.async {
                    var answered = false
                    self.onMesh(req) { response in
                        guard !answered else { return }
                        answered = true
                        self.queue.async {
                            if var data = try? JSONEncoder().encode(response) {
                                data.append(0x0A)
                                _ = UnixSocket.writeAll(fd, data)
                            }
                            close(fd)
                        }
                    }
                }
                return
            }
            guard let message = try? JSONDecoder().decode(HookMessage.self, from: line) else { close(fd); return }
            if message.kind == .approval {
                let request = PendingRequest(message: message, received: Date(), fd: fd)
                self.watch(request)
                DispatchQueue.main.async { self.onApproval(request) }
            } else {
                close(fd)
                DispatchQueue.main.async { self.onMessage(message) }
            }
        }
    }

    /// Notices when the hook hangs up before we answer.
    private func watch(_ request: PendingRequest) {
        let source = DispatchSource.makeReadSource(fileDescriptor: request.fd, queue: queue)
        source.setEventHandler { [weak self] in
            var byte: UInt8 = 0
            if recv(request.fd, &byte, 1, MSG_PEEK | MSG_DONTWAIT) == 0 {
                self?.finish(request.id, fd: request.fd)
                DispatchQueue.main.async { self?.onAbandoned(request.id) }
            }
        }
        queue.async { self.watchers[request.id] = source }
        source.resume()
    }

    func answer(_ request: PendingRequest, with reply: HookReply) {
        queue.async { [weak self] in
            guard self?.watchers[request.id] != nil, let data = try? JSONEncoder().encode(reply) else { return }
            var line = data
            line.append(0x0A)
            _ = UnixSocket.writeAll(request.fd, line)
            self?.finish(request.id, fd: request.fd)
        }
    }

    private func finish(_ id: UUID, fd: Int32) {
        guard let source = watchers.removeValue(forKey: id) else { return }
        source.cancel()
        close(fd)
    }
}
