#if os(macOS)
import CoreServices
import Foundation

/// The importer remains authoritative. Events only decide when to run a normal scan again.
public final class RolloutWatch {
    public struct Checkpoint: Equatable {
        fileprivate let generation: UInt64
        public let rootChanged: Bool
    }

    private final class Activity {
        private let lock = NSLock()
        private var generation: UInt64 = 0
        private var rootChanged = false

        func record(rootChanged: Bool) {
            lock.withLock {
                generation &+= 1
                self.rootChanged = self.rootChanged || rootChanged
            }
        }

        func checkpoint() -> Checkpoint {
            lock.withLock { Checkpoint(generation: generation, rootChanged: rootChanged) }
        }
    }

    private let activity = Activity()
    private let stream: FSEventStreamRef

    public convenience init?(codexRoot: URL) {
        guard Self.isDirectory(codexRoot) else { return nil }
        self.init(directories: ["sessions", "archived_sessions"].map {
            codexRoot.appendingPathComponent($0, isDirectory: true)
        })
    }

    init?(directories: [URL]) {
        guard !directories.isEmpty, directories.allSatisfy(Self.isDirectory) else { return nil }
        var context = FSEventStreamContext(
            version: 0,
            info: Unmanaged.passUnretained(activity).toOpaque(),
            retain: { pointer in
                guard let pointer else { return nil }
                _ = Unmanaged<Activity>.fromOpaque(pointer).retain()
                return pointer
            },
            release: { pointer in
                if let pointer { Unmanaged<Activity>.fromOpaque(pointer).release() }
            },
            copyDescription: nil
        )
        let flags = FSEventStreamCreateFlags(kFSEventStreamCreateFlagWatchRoot)
        guard let stream = FSEventStreamCreate(
            nil,
            { _, context, count, _, flags, _ in
                guard count > 0, let context else { return }
                let root = FSEventStreamEventFlags(kFSEventStreamEventFlagRootChanged)
                let replaced = UnsafeBufferPointer(start: flags, count: count).contains { $0 & root != 0 }
                Unmanaged<Activity>.fromOpaque(context).takeUnretainedValue().record(rootChanged: replaced)
            },
            &context,
            directories.map(\.path) as CFArray,
            FSEventsGetCurrentEventId(),
            0.5,
            flags
        ) else { return nil }

        FSEventStreamSetDispatchQueue(stream, DispatchQueue(label: "local.macmonitor.rollout-events", qos: .utility))
        guard FSEventStreamStart(stream) else {
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
            return nil
        }
        self.stream = stream
    }

    deinit {
        FSEventStreamStop(stream)
        FSEventStreamInvalidate(stream)
        FSEventStreamRelease(stream)
    }

    public var checkpoint: Checkpoint { activity.checkpoint() }

    private static func isDirectory(_ url: URL) -> Bool {
        guard let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]) else { return false }
        return values.isDirectory == true && values.isSymbolicLink != true
    }
}
#endif
