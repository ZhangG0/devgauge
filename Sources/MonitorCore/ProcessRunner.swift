#if os(macOS)
import Foundation
import Darwin

public enum CollectorError: Error, Equatable {
    case timedOut, processExited, hardwareUnavailable, invalidHardwareSample
}

public enum ProcessRunner {
    public static let environment = [
        "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
        "LANG": "en_US.UTF-8",
        "HOME": FileManager.default.homeDirectoryForCurrentUser.path
    ]

    public static func run(_ executable: String, _ arguments: [String], timeout: Double) throws -> Data {
        try run(executable, arguments, timeout: timeout, input: nil, cancellation: nil)
    }

    public static func runCancellable(_ executable: String, _ arguments: [String], timeout: Double,
                                      input: Data? = nil) async throws -> Data {
        try await ProcessCancellation.perform { cancellation in
            try run(executable, arguments, timeout: timeout, input: input, cancellation: cancellation)
        }
    }

    private static func run(_ executable: String, _ arguments: [String], timeout: Double,
                            input: Data?, cancellation: ProcessCancellation?) throws -> Data {
        guard timeout.isFinite, timeout > 0 else { throw CocoaError(.fileReadUnknown) }
        let output = Pipe()
        let process = command(executable, arguments, output: output)
        let stdin = try input.map(anonymousInput)
        defer { try? stdin?.close() }
        if let stdin { process.standardInput = stdin }
        if let cancellation { try cancellation.start(process) }
        else { try process.run() }
        let deadline = ContinuousClock.now + .seconds(timeout)
        let timer = watchdog(process, after: timeout)
        defer {
            timer.cancel()
            stop(process)
            process.waitUntilExit()
        }

        var data = Data()
        while let chunk = try read(output.fileHandleForReading, from: process, until: deadline) {
            guard data.count + chunk.count <= 1_048_576 else { throw CocoaError(.fileReadTooLarge) }
            data.append(chunk)
        }
        process.waitUntilExit()
        guard ContinuousClock.now < deadline else { throw CollectorError.timedOut }
        guard process.terminationStatus == 0 else { throw CollectorError.processExited }
        return data
    }

    private static func anonymousInput(_ bytes: Data) throws -> FileHandle {
        // Send data by an unlinked, owner-only descriptor. Starting or stopping a
        // worker cannot block the runner on a pipe writer.
        let template = FileManager.default.temporaryDirectory.appendingPathComponent("macmonitor-input-XXXXXX")
        var path = template.path.utf8CString
        let fd = path.withUnsafeMutableBufferPointer { mkstemp($0.baseAddress!) }
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        do {
            guard path.withUnsafeBufferPointer({ unlink($0.baseAddress!) }) == 0,
                  fcntl(fd, F_SETFD, FD_CLOEXEC) != -1 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            try file.write(contentsOf: bytes)
            try file.seek(toOffset: 0)
            return file
        } catch {
            try? file.close()
            throw error
        }
    }

    fileprivate static func command(_ executable: String, _ arguments: [String], output: Pipe) -> Process {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        process.standardOutput = output
        process.environment = environment
        return process
    }

    /// A subprocess or its descendants can leave stdout open without emitting data.
    fileprivate static func read(_ handle: FileHandle, from process: Process,
                                 until deadline: ContinuousClock.Instant) throws -> Data? {
        var descriptor = pollfd(fd: handle.fileDescriptor, events: Int16(POLLIN), revents: 0)
        while true {
            let now = ContinuousClock.now
            guard now < deadline else { throw CollectorError.timedOut }
            let remaining = now.duration(to: deadline).components
            let wait = Int32(max(1, min(2_000, Double(remaining.seconds) * 1_000
                                         + Double(remaining.attoseconds) / 1e15)))
            let ready = poll(&descriptor, 1, wait)
            if ready < 0 {
                if errno == EINTR { continue }
                throw CocoaError(.fileReadUnknown)
            }
            if ready > 0 {
                guard descriptor.revents & Int16(POLLNVAL | POLLERR) == 0 else {
                    throw CocoaError(.fileReadUnknown)
                }
                let bytes = handle.availableData
                return bytes.isEmpty ? nil : bytes
            }
            if !process.isRunning { return nil }
        }
    }

    static func watchdog(_ process: Process, after seconds: Double) -> DispatchSourceTimer {
        let timer = DispatchSource.makeTimerSource(queue: .global())
        timer.schedule(deadline: .now() + seconds)
        timer.setEventHandler { stop(process) }
        timer.resume()
        return timer
    }

    static func stop(_ process: Process) {
        guard process.isRunning else { return }
        let pid = process.processIdentifier
        guard pid > 1 else { return }
        // Foundation gives the spawned process a private group on macOS.
        // Check the group identity before signalling any descendants.
        if getpgid(pid) == pid { _ = kill(-pid, SIGKILL) }
        else { _ = kill(pid, SIGKILL) }
    }
}

final class ProcessCancellation: @unchecked Sendable {
    static func perform<T: Sendable>(
        _ operation: @escaping @Sendable (ProcessCancellation) throws -> T
    ) async throws -> T {
        let cancellation = ProcessCancellation()
        return try await withTaskCancellationHandler {
            let result = await Task.detached(priority: .utility) {
                Result { try operation(cancellation) }
            }.value
            try Task.checkCancellation()
            return try result.get()
        } onCancel: {
            cancellation.cancel()
        }
    }

    private let lock = NSLock()
    private var process: Process?
    private var cancelled = false

    func start(_ process: Process) throws {
        try lock.withLock {
            guard !cancelled else { throw CancellationError() }
            try process.run()
            self.process = process
        }
    }

    func cancel() {
        lock.withLock {
            cancelled = true
            if let process { ProcessRunner.stop(process) }
        }
    }
}

/// Keep these collectors usable without loading SwiftUI.
public enum Collectors {
    public static func hardwareStream(intervalMilliseconds: Int = 1000) -> AsyncThrowingStream<Hardware, Error> {
        let interval = min(max(intervalMilliseconds, 250), 120_000)
        return AsyncThrowingStream(bufferingPolicy: .bufferingNewest(1)) { stream in
            let cancellation = ProcessCancellation()
            stream.onTermination = { _ in cancellation.cancel() }
            DispatchQueue.global(qos: .utility).async {
                do {
                    try streamHardware(interval: interval, cancellation: cancellation) { sample in
                        if case .terminated = stream.yield(sample) { return false }
                        return true
                    }
                    stream.finish()
                } catch {
                    stream.finish(throwing: error)
                }
            }
        }
    }

    private static func streamHardware(interval: Int, cancellation: ProcessCancellation,
                                       receive: (Hardware) -> Bool) throws {
        let paths = ["/opt/homebrew/bin/macmon", "/usr/local/bin/macmon"]
        guard let executable = paths.first(where: FileManager.default.isExecutableFile(atPath:)) else {
            throw CollectorError.hardwareUnavailable
        }
        let pipe = Pipe()
        let process = ProcessRunner.command(executable, ["pipe", "-s", "0", "-i", String(interval)], output: pipe)
        try cancellation.start(process)
        defer {
            ProcessRunner.stop(process)
            process.waitUntilExit()
        }

        let decoder = JSONDecoder()
        let timeout: Duration = max(.seconds(5), .milliseconds(interval * 3))
        var deadline = ContinuousClock.now + timeout
        var pending = Data()
        while let bytes = try ProcessRunner.read(pipe.fileHandleForReading, from: process, until: deadline),
              !bytes.isEmpty {
            pending.append(bytes)
            guard pending.count <= 1_048_576 else { throw CocoaError(.fileReadTooLarge) }
            while let end = pending.firstIndex(of: 10) {
                let sample = try decoder.decode(Hardware.self, from: pending.prefix(upTo: end))
                pending.removeSubrange(...end)
                guard sample.cpu_active_ratio != nil || sample.gpu_active_ratio != nil || sample.memory != nil
                        || sample.temp != nil else { throw CollectorError.invalidHardwareSample }
                deadline = ContinuousClock.now + timeout
                guard receive(sample) else { return }
            }
        }
        throw CollectorError.processExited
    }

    public static func network() async throws -> NetworkResult {
        try await NetworkBenchmark.run()
    }
}
#endif

#if os(macOS)
/// Sample physical network interfaces only. Underlying interfaces already count VPN traffic.
public struct TrafficSampler {
    struct Counters: Sendable {
        let index: UInt16
        let received: UInt64
        let sent: UInt64
        let linkChange: Int64

        init(index: UInt16, received: UInt64, sent: UInt64, linkChange: Int64 = 0) {
            self.index = index
            self.received = received
            self.sent = sent
            self.linkChange = linkChange
        }
    }

    private var previous: (time: TimeInterval, counters: [String: Counters])?
    public init() {}

    public mutating func sample() -> Traffic? {
        guard let counters = Self.interfaceCounters() else {
            previous = nil
            return nil
        }
        return sample(counters: counters, time: ProcessInfo.processInfo.systemUptime)
    }

    mutating func sample(counters: [String: Counters], time: TimeInterval) -> Traffic? {
        defer { previous = (time, counters) }
        guard let previous, time > previous.time else { return nil }
        var down = 0.0, up = 0.0
        var hasContinuousInterface = false
        for (name, values) in counters {
            guard let old = previous.counters[name], old.index == values.index,
                  old.linkChange == values.linkChange, values.received >= old.received, values.sent >= old.sent else { continue }
            hasContinuousInterface = true
            down += Double(values.received - old.received)
            up += Double(values.sent - old.sent)
        }
        guard hasContinuousInterface else { return nil }
        let elapsed = time - previous.time
        return Traffic(downloadBytesPerSecond: down / elapsed, uploadBytesPerSecond: up / elapsed)
    }

    /// RTM_IFINFO2 supplies 64-bit Darwin counters on both Intel and Apple silicon.
    private static func interfaceCounters() -> [String: Counters]? {
        var route: [Int32] = [CTL_NET, PF_ROUTE, 0, AF_UNSPEC, NET_RT_IFLIST2, 0]
        let count = u_int(route.count)
        var length = 0
        guard sysctl(&route, count, nil, &length, nil, 0) == 0, length > 0, length <= 4_194_304 else { return nil }
        var buffer = Data(count: length)
        let result = buffer.withUnsafeMutableBytes { bytes in
            sysctl(&route, count, bytes.baseAddress, &length, nil, 0)
        }
        guard result == 0, length <= buffer.count else { return nil }

        return buffer.withUnsafeBytes { bytes -> [String: Counters]? in
            var offset = 0
            var counters: [String: Counters] = [:]
            while offset + 4 <= length {
                let size = Int(bytes.loadUnaligned(fromByteOffset: offset, as: UInt16.self))
                guard size >= 4, size <= length - offset else { return nil }
                let version = bytes[offset + 2]
                let type = bytes[offset + 3]
                defer { offset += size }
                guard version == RTM_VERSION, type == RTM_IFINFO2,
                      size >= MemoryLayout<if_msghdr2>.size else { continue }
                let info = bytes.loadUnaligned(fromByteOffset: offset, as: if_msghdr2.self)
                let active = IFF_UP | IFF_RUNNING
                guard info.ifm_flags & active == active else { continue }
                var name = [CChar](repeating: 0, count: Int(IF_NAMESIZE))
                guard if_indextoname(UInt32(info.ifm_index), &name) != nil else { continue }
                let interface = String(cString: name)
                guard interface.hasPrefix("en") else { continue }
                let change = info.ifm_data.ifi_lastchange
                let linkChange = Int64(change.tv_sec) * 1_000_000 + Int64(change.tv_usec)
                counters[interface] = Counters(index: info.ifm_index, received: info.ifm_data.ifi_ibytes,
                                               sent: info.ifm_data.ifi_obytes, linkChange: linkChange)
            }
            return offset == length ? counters : nil
        }
    }
}

public struct Traffic: Codable, Sendable {
    public let downloadBytesPerSecond: Double
    public let uploadBytesPerSecond: Double
}
#endif
