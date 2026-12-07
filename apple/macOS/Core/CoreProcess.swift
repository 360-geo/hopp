import AppKit
import Foundation
import os

/// Runs hopp_core, which sits next to the app's executable, and talks to it
/// over a Unix socket: frames of an 8-byte little-endian length and then the
/// message's JSON (`socket_lib::SocketSender::send`).
///
/// hopp_core is the socket's server. It exits by itself when the socket
/// closes, or when nothing arrives for 30 seconds (hence the pings), so it
/// never outlives the app.
final class CoreProcess: @unchecked Sendable {
    /// Called on the main thread with every message that isn't an answer.
    var onEvent: (@MainActor (CoreMessage) -> Void)?
    /// Called on the main thread when hopp_core exits, with its exit status.
    var onExit: (@MainActor (Int32) -> Void)?

    private let log = Logger(subsystem: "nl.360geo.hopp", category: "core")
    private let lock = NSLock()
    private var process: Process?
    private var socket: Int32 = -1
    private var pinger: Timer?
    /// Requests waiting for their answer, by the answer's name, oldest first.
    private var waiting: [String: [Waiter]] = [:]

    private struct Waiter {
        let id: UUID
        let continuation: CheckedContinuation<CoreMessage, Error>
    }

    static var executableURL: URL? {
        Bundle.main.url(forAuxiliaryExecutable: "hopp_core")
    }

    /// hopp_core's output, for when something goes wrong in a call.
    static var logFile: URL {
        FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Logs/Hopp/hopp_core.log")
    }

    var isRunning: Bool {
        lock.withLock { process?.isRunning == true && socket >= 0 }
    }

    /// hopp_core as macOS sees it, to hand it the focus.
    var runningApplication: NSRunningApplication? {
        lock.withLock { process.flatMap { NSRunningApplication(processIdentifier: $0.processIdentifier) } }
    }

    /// Starts hopp_core and connects to it; throws if either fails.
    func start() async throws {
        guard let executable = Self.executableURL else {
            throw CoreError(description: "hopp_core is missing from the app")
        }
        Self.stopOrphans(of: executable)
        let socketPath = (NSTemporaryDirectory() as NSString)
            .appendingPathComponent("core-socket-\(UUID().uuidString.prefix(10))")
        let logFile = Self.openLogFile()

        let process = Process()
        process.executableURL = executable
        process.arguments = ["--socket-path", socketPath]
        var environment = ProcessInfo.processInfo.environment
        if environment["RUST_LOG"] == nil { environment["RUST_LOG"] = "info" }
        process.environment = environment
        let output = Pipe()
        process.standardOutput = output
        process.standardError = output
        output.fileHandleForReading.readabilityHandler = { [log] handle in
            let data = handle.availableData
            guard !data.isEmpty else { return }
            try? logFile?.write(contentsOf: data)
            guard let text = String(data: data, encoding: .utf8) else { return }
            for line in text.split(separator: "\n") {
                log.info("\(line, privacy: .public)")
            }
        }
        process.terminationHandler = { [weak self] process in
            let status = process.terminationStatus
            self?.stopped(status: status)
        }
        try process.run()
        lock.withLock { self.process = process }
        log.info("started hopp_core (pid \(process.processIdentifier))")

        // hopp_core opens the socket once it's up.
        var lastError: Error = CoreError(description: "hopp_core didn't open its socket")
        for _ in 0..<20 {
            guard process.isRunning else { break }
            do {
                let fd = try Self.connect(to: socketPath)
                lock.withLock { socket = fd }
                startReading(fd)
                startPinging()
                return
            } catch {
                lastError = error
                try await Task.sleep(for: .seconds(1))
            }
        }
        process.terminate()
        throw lastError
    }

    /// Stops hopp_core; it hangs up a call it's in.
    func stop() {
        let (process, fd) = lock.withLock { () -> (Process?, Int32) in
            let taken = (self.process, socket)
            self.process = nil
            socket = -1
            return taken
        }
        DispatchQueue.main.async { self.pinger?.invalidate() }
        if fd >= 0 { close(fd) }
        process?.terminate()
    }

    /// Sends a message that has no answer. Fails quietly if hopp_core is down:
    /// the app sends the settings again when it starts it again.
    func send(_ message: CoreMessage) {
        do {
            try write(message)
        } catch {
            log.error("sending \(String(describing: message), privacy: .public) failed: \(error, privacy: .public)")
        }
    }

    /// Sends a request and waits for its answer, at most `timeout`.
    func request(_ message: CoreMessage, timeout: Duration = .seconds(10)) async throws -> CoreMessage {
        guard let answer = message.expectedResponse else {
            throw CoreError(description: "\(message) has no answer")
        }
        let id = UUID()
        return try await withCheckedThrowingContinuation { continuation in
            lock.withLock {
                waiting[answer, default: []].append(Waiter(id: id, continuation: continuation))
            }
            do {
                try write(message)
            } catch {
                resume(answer, id: id, with: .failure(error))
                return
            }
            Task { [weak self] in
                try? await Task.sleep(for: timeout)
                self?.resume(answer, id: id, with: .failure(CoreError(description: "hopp_core didn't answer in time")))
            }
        }
    }

    /// The log file, emptied once it passes 10 MB.
    private static func openLogFile() -> FileHandle? {
        let url = logFile
        let manager = FileManager.default
        try? manager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let size = (try? manager.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0
        if size > 10 << 20 || !manager.fileExists(atPath: url.path) {
            manager.createFile(atPath: url.path, contents: nil)
        }
        let handle = try? FileHandle(forWritingTo: url)
        _ = try? handle?.seekToEnd()
        return handle
    }

    /// Stops a hopp_core that a crashed Hopp left behind (launchd adopted
    /// it): it would hold the camera, or a call, until it times out.
    private static func stopOrphans(of executable: URL) {
        let count = proc_listallpids(nil, 0)
        guard count > 0 else { return }
        var pids = [pid_t](repeating: 0, count: Int(count) * 2)
        let found = Int(proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.size)))
        for pid in pids.prefix(max(found, 0)) where pid > 0 {
            var info = proc_bsdinfo()
            guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, Int32(MemoryLayout<proc_bsdinfo>.size)) > 0,
                  info.pbi_ppid == 1
            else { continue }
            var path = [CChar](repeating: 0, count: 4096)
            guard proc_pidpath(pid, &path, UInt32(path.count)) > 0,
                  String(cString: path) == executable.resolvingSymlinksInPath().path
            else { continue }
            kill(pid, SIGTERM)
        }
    }

    // MARK: Socket

    private func write(_ message: CoreMessage) throws {
        let body = try message.encoded()
        var length = UInt64(body.count).littleEndian
        var frame = Data(bytes: &length, count: 8)
        frame.append(body)
        try lock.withLock {
            guard socket >= 0 else { throw CoreError(description: "hopp_core isn't running") }
            try frame.withUnsafeBytes { buffer in
                var sent = 0
                while sent < buffer.count {
                    let n = Darwin.write(socket, buffer.baseAddress! + sent, buffer.count - sent)
                    if n < 0 {
                        if errno == EINTR { continue }
                        throw CoreError(description: "writing to hopp_core: \(String(cString: strerror(errno)))")
                    }
                    sent += n
                }
            }
        }
    }

    private static func connect(to path: String) throws -> Int32 {
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw CoreError(description: "no socket: \(String(cString: strerror(errno)))") }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: address.sun_path) else {
            close(fd)
            throw CoreError(description: "socket path too long")
        }
        withUnsafeMutableBytes(of: &address.sun_path) { buffer in
            buffer.copyBytes(from: bytes)
        }
        let length = socklen_t(MemoryLayout<sockaddr_un>.size)
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(fd, $0, length) }
        }
        guard result == 0 else {
            let message = String(cString: strerror(errno))
            close(fd)
            throw CoreError(description: "connecting to hopp_core: \(message)")
        }
        // A write after hopp_core died fails with EPIPE instead of killing the app.
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        return fd
    }

    private func startReading(_ fd: Int32) {
        let thread = Thread { [weak self] in
            while let body = Self.readFrame(fd) {
                self?.received(body)
            }
            self?.log.info("hopp_core's socket closed")
        }
        thread.name = "hopp-core-reader"
        thread.start()
    }

    private static func readFrame(_ fd: Int32) -> Data? {
        guard let header = readExactly(fd, 8) else { return nil }
        let length = header.withUnsafeBytes { $0.loadUnaligned(as: UInt64.self) }.littleEndian
        guard length < 64 << 20 else { return nil }
        return readExactly(fd, Int(length))
    }

    private static func readExactly(_ fd: Int32, _ count: Int) -> Data? {
        var data = Data(count: count)
        var got = 0
        while got < count {
            let n = data.withUnsafeMutableBytes { read(fd, $0.baseAddress! + got, count - got) }
            if n < 0, errno == EINTR { continue }
            guard n > 0 else { return nil }
            got += n
        }
        return data
    }

    private func received(_ body: Data) {
        let message: CoreMessage
        do {
            message = try CoreMessage(json: body)
        } catch {
            log.error("unreadable message from hopp_core: \(error, privacy: .public)")
            return
        }
        if let name = CoreMessage.name(of: body), CoreMessage.responses.contains(name), name != "PreferredCamera" {
            let waiter = lock.withLock { () -> Waiter? in
                guard var queue = waiting[name], !queue.isEmpty else { return nil }
                let first = queue.removeFirst()
                waiting[name] = queue
                return first
            }
            if let waiter {
                waiter.continuation.resume(returning: message)
            } else {
                log.info("dropped an answer nobody waits for: \(name, privacy: .public)")
            }
            return
        }
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated { self?.onEvent?(message) }
        }
    }

    private func resume(_ answer: String, id: UUID, with result: Result<CoreMessage, Error>) {
        let waiter = lock.withLock { () -> Waiter? in
            guard let index = waiting[answer]?.firstIndex(where: { $0.id == id }) else { return nil }
            return waiting[answer]?.remove(at: index)
        }
        waiter?.continuation.resume(with: result)
    }

    // MARK: Keeping it alive, and its end

    /// hopp_core exits after 30 seconds without a message.
    private func startPinging() {
        DispatchQueue.main.async { [weak self] in
            self?.pinger?.invalidate()
            self?.pinger = Timer.scheduledTimer(withTimeInterval: 15, repeats: true) { [weak self] _ in
                self?.send(.ping)
            }
        }
    }

    private func stopped(status: Int32) {
        let (wasCurrent, fd, waiters) = lock.withLock { () -> (Bool, Int32, [Waiter]) in
            let wasCurrent = process != nil
            let fd = socket
            socket = -1
            process = nil
            let waiters = waiting.values.flatMap { $0 }
            waiting = [:]
            return (wasCurrent, fd, waiters)
        }
        if fd >= 0 { close(fd) }
        for waiter in waiters {
            waiter.continuation.resume(throwing: CoreError(description: "hopp_core stopped"))
        }
        log.info("hopp_core exited with \(status)")
        guard wasCurrent else { return } // stopped on purpose
        DispatchQueue.main.async { [weak self] in
            self?.pinger?.invalidate()
            MainActor.assumeIsolated { self?.onExit?(status) }
        }
    }
}
