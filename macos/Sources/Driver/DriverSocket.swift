#if DEBUG
import Foundation
import os

/// The debug control socket of a driven instance (#4656).
///
/// `MINGA_DRIVER_SOCKET` names a Unix socket path. The app listens there and reads one JSON action per line, answers each with one JSON line once the action is done, and handles one connection at a time, in order. Only debug and test builds compile it, and the app opens it only when the variable is set.
enum DriverSocket {
    static let environmentKey = "MINGA_DRIVER_SOCKET"

    private static let logger = Logger(subsystem: "com.minga.editor", category: "driver")

    /// Starts listening on `path` on a background thread. `handle` runs each request line on the main actor.
    static func start(path: String, handle: @escaping @Sendable @MainActor (String) async -> String) throws {
        let listener = try listen(path: path)
        let thread = Thread {
            while true {
                let connection = accept(listener, nil, nil)
                guard connection >= 0 else {
                    if errno == EINTR { continue }
                    logger.error("driver socket accept failed: \(errno)")
                    return
                }
                serve(connection, handle: handle)
                close(connection)
            }
        }
        thread.name = "minga-driver-socket"
        thread.start()
    }

    private static func listen(path: String) throws -> Int32 {
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let capacity = MemoryLayout.size(ofValue: address.sun_path)
        let bytes = Array(path.utf8)
        guard bytes.count < capacity else {
            throw POSIXError(.ENAMETOOLONG)
        }
        withUnsafeMutableBytes(of: &address.sun_path) { buffer in
            buffer.copyBytes(from: bytes)
            buffer[bytes.count] = 0
        }
        // Replace only a stale socket (a previous renderer of this instance); never delete another kind of file.
        var existing = stat()
        if lstat(path, &existing) == 0 {
            guard existing.st_mode & S_IFMT == S_IFSOCK else { throw POSIXError(.EEXIST) }
            unlink(path)
        }
        let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
        guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let bound = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bound == 0, chmod(path, 0o600) == 0, Darwin.listen(descriptor, 1) == 0 else {
            let code = POSIXErrorCode(rawValue: errno) ?? .EIO
            close(descriptor)
            throw POSIXError(code)
        }
        return descriptor
    }

    /// Reads request lines until the client closes, answering each before reading the next.
    private static func serve(_ connection: Int32, handle: @escaping @Sendable @MainActor (String) async -> String) {
        var pending = Data()
        var chunk = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            while let newline = pending.firstIndex(of: 0x0A) {
                let line = String(decoding: pending[pending.startIndex..<newline], as: UTF8.self)
                pending = Data(pending[pending.index(after: newline)...])
                guard !line.trimmingCharacters(in: .whitespaces).isEmpty else { continue }
                let reply = waitForReply(line, handle: handle)
                guard writeAll(connection, Array((reply + "\n").utf8)) else { return }
            }
            let count = read(connection, &chunk, chunk.count)
            if count < 0, errno == EINTR { continue }
            guard count > 0 else { return }
            pending.append(contentsOf: chunk[0..<count])
        }
    }

    private static func waitForReply(_ line: String, handle: @escaping @Sendable @MainActor (String) async -> String) -> String {
        let reply = OSAllocatedUnfairLock<String?>(initialState: nil)
        let done = DispatchSemaphore(value: 0)
        Task { @MainActor in
            let answer = await handle(line)
            reply.withLock { $0 = answer }
            done.signal()
        }
        done.wait()
        return reply.withLock { $0 } ?? #"{"ok":false,"error":"no reply"}"#
    }

    private static func writeAll(_ connection: Int32, _ bytes: [UInt8]) -> Bool {
        var offset = 0
        while offset < bytes.count {
            let written = bytes[offset...].withUnsafeBytes { write(connection, $0.baseAddress, $0.count) }
            if written < 0, errno == EINTR { continue }
            guard written > 0 else { return false }
            offset += written
        }
        return true
    }
}

/// Answers one request line: parses it, performs it on the session, and encodes the reply.
@MainActor
final class DriverController {
    private let session: DriverSession

    init(session: DriverSession) {
        self.session = session
    }

    /// One JSON reply line: `{"ok": true, ...}` with the action's fields, or `{"ok": false, "error": "..."}`. A request's `id`, when it has one, comes back in its reply.
    func handle(line: String) async -> String {
        let object = line.data(using: .utf8).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        var reply: [String: Any]
        do {
            guard let object else { throw DriverParseError.notJSON }
            let command = try DriverCommand.parse(object)
            reply = try await session.perform(command)
            reply["ok"] = true
        } catch {
            reply = ["ok": false, "error": String(describing: error)]
        }
        if let object {
            if let id = object["id"] { reply["id"] = id }
            if let action = object["action"] { reply["action"] = action }
        }
        guard let data = try? JSONSerialization.data(withJSONObject: reply, options: [.sortedKeys]),
              let text = String(data: data, encoding: .utf8) else {
            return #"{"ok":false,"error":"the reply could not be encoded"}"#
        }
        return text
    }
}
#endif
