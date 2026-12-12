#if os(macOS)
import Foundation
import Darwin

public enum ProcessRunner {
    public static let environment = [
        "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
        "LANG": "en_US.UTF-8",
        "HOME": FileManager.default.homeDirectoryForCurrentUser.path
    ]

    public static func run(_ executable: String, _ arguments: [String], timeout: Double) throws -> Data {
        try run(executable, arguments, timeout: timeout, cancellation: nil)
    }

    fileprivate static func run(_ executable: String, _ arguments: [String], timeout: Double,
                                cancellation: ProcessCancellation?) throws -> Data {
        let process = Process()
        let output = Pipe()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        process.standardOutput = output
        process.environment = environment
        if let cancellation {
            try cancellation.start(process)
        } else {
            try process.run()
        }
        let deadline = watchdog(process, after: timeout)
        defer { deadline.cancel() }

        var data = Data()
        while let chunk = try output.fileHandleForReading.read(upToCount: 16_384), !chunk.isEmpty {
            guard data.count + chunk.count <= 1_048_576 else {
                stop(process)
                throw CocoaError(.fileReadTooLarge)
            }
            data.append(chunk)
        }
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw CocoaError(.fileReadUnknown) }
        return data
    }

    static func watchdog(_ process: Process, after seconds: Double) -> DispatchSourceTimer {
        let timer = DispatchSource.makeTimerSource(queue: .global())
        timer.schedule(deadline: .now() + seconds)
        timer.setEventHandler { stop(process) }
        timer.resume()
        return timer
    }

    static func stop(_ process: Process) {
        if process.isRunning { _ = kill(process.processIdentifier, SIGKILL) }
    }
}

final class ProcessCancellation: @unchecked Sendable {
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
    public static func hardwareStream() -> AsyncThrowingStream<Hardware, Error> {
        AsyncThrowingStream(bufferingPolicy: .bufferingNewest(1)) { stream in
            let cancellation = ProcessCancellation()
            stream.onTermination = { _ in cancellation.cancel() }
            DispatchQueue.global(qos: .utility).async {
                do {
                    try streamHardware(cancellation: cancellation) { stream.yield($0) }
                    stream.finish()
                } catch {
                    stream.finish(throwing: error)
                }
            }
        }
    }

    private static func streamHardware(cancellation: ProcessCancellation, receive: (Hardware) -> Void) throws {
        let paths = ["/opt/homebrew/bin/macmon", "/usr/local/bin/macmon"]
        guard let executable = paths.first(where: FileManager.default.isExecutableFile(atPath:)) else {
            throw CocoaError(.fileNoSuchFile)
        }
        let process = Process()
        let pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = ["pipe", "-s", "0", "-i", "1000"]
        process.standardInput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        process.standardOutput = pipe
        process.environment = ProcessRunner.environment
        try cancellation.start(process)
        let deadline = ProcessRunner.watchdog(process, after: 5)
        defer {
            deadline.cancel()
            ProcessRunner.stop(process)
            process.waitUntilExit()
        }
        var pending = Data()
        while true {
            let bytes = pipe.fileHandleForReading.availableData
            guard !bytes.isEmpty else { throw CocoaError(.fileReadUnknown) }
            pending.append(bytes)
            guard pending.count <= 1_048_576 else { throw CocoaError(.fileReadTooLarge) }
            while let end = pending.firstIndex(of: 10) {
                let sample = try JSONDecoder().decode(Hardware.self, from: pending.prefix(upTo: end))
                pending.removeSubrange(...end)
                deadline.schedule(deadline: .now() + 5)
                receive(sample)
            }
        }
    }

    public static func network() async throws -> NetworkResult {
        try await NetworkBenchmark.run()
    }
}
#endif

#if os(macOS)
/// Sample physical network interfaces only. Underlying interfaces already count VPN traffic.
public struct TrafficSampler {
    private var previous: (time: TimeInterval, counters: [String: (UInt32, UInt32)])?
    public init() {}

    public mutating func sample() -> Traffic? {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let list else { return nil }
        defer { freeifaddrs(list) }

        var current: [String: (UInt32, UInt32)] = [:]
        var cursor: UnsafeMutablePointer<ifaddrs>? = list
        while let entry = cursor {
            let address = entry.pointee
            cursor = address.ifa_next
            guard address.ifa_addr?.pointee.sa_family == sa_family_t(AF_LINK),
                  address.ifa_flags & UInt32(IFF_UP | IFF_RUNNING) == UInt32(IFF_UP | IFF_RUNNING),
                  let data = address.ifa_data?.assumingMemoryBound(to: if_data.self).pointee else { continue }
            let name = String(cString: address.ifa_name)
            guard name.hasPrefix("en") else { continue }
            current[name] = (data.ifi_ibytes, data.ifi_obytes)
        }
        let time = ProcessInfo.processInfo.systemUptime
        defer { previous = (time, current) }
        guard let previous, time > previous.time, !current.isEmpty else { return nil }
        var down: UInt64 = 0, up: UInt64 = 0
        for (name, values) in current {
            guard let old = previous.counters[name] else { continue }
            down += UInt64(values.0 &- old.0)
            up += UInt64(values.1 &- old.1)
        }
        let elapsed = time - previous.time
        return Traffic(downloadBytesPerSecond: Double(down) / elapsed, uploadBytesPerSecond: Double(up) / elapsed)
    }
}

public struct Traffic: Codable, Sendable {
    public let downloadBytesPerSecond: Double
    public let uploadBytesPerSecond: Double
}
#endif
