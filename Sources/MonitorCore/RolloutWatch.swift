#if os(macOS)
import CoreServices
import Darwin
import Foundation

/// Filesystem events select work for the importer. The importer validates each file.
public final class RolloutWatch {
    public struct Checkpoint: Equatable {
        fileprivate let stream: UUID
        fileprivate let generation: UInt64
        public let rootChanged: Bool
        public let requiresFullScan: Bool
        public let relativePaths: [String]
    }

    struct WatchedDirectory {
        let canonicalPath: String
        let givenPath: String
        let name: String

        init?(url: URL) {
            guard let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
                  values.isDirectory == true, values.isSymbolicLink != true,
                  let canonical = realpath(url.path, nil) else { return nil }
            defer { free(canonical) }
            canonicalPath = String(cString: canonical)
            givenPath = url.path
            name = url.lastPathComponent
        }

        func relativeSuffix(of path: String) -> String? {
            for root in [canonicalPath, givenPath] {
                if path == root { return "" }
                let prefix = root + "/"
                if path.hasPrefix(prefix) { return String(path.dropFirst(prefix.count)) }
            }
            return nil
        }
    }

    final class Activity {
        private let lock = NSLock()
        private let stream = UUID()
        private let directories: [WatchedDirectory]
        private let containsCollections: Bool
        private var generation: UInt64 = 0
        private var fullScanGeneration: UInt64? = 0
        private var rootChanged = false
        private var pending: [String: UInt64] = [:]

        init(directories: [WatchedDirectory], containsCollections: Bool = false) {
            self.directories = directories
            self.containsCollections = containsCollections
        }

        private func forceFullScan() {
            generation &+= 1
            fullScanGeneration = generation
        }

        func record(path: String?, flags: FSEventStreamEventFlags) {
            let root = FSEventStreamEventFlags(kFSEventStreamEventFlagRootChanged)
            let missed = FSEventStreamEventFlags(kFSEventStreamEventFlagMustScanSubDirs
                | kFSEventStreamEventFlagUserDropped | kFSEventStreamEventFlagKernelDropped
                | kFSEventStreamEventFlagEventIdsWrapped)
            let mount = FSEventStreamEventFlags(kFSEventStreamEventFlagMount | kFSEventStreamEventFlagUnmount)
            let directory = FSEventStreamEventFlags(kFSEventStreamEventFlagItemIsDir)
            let structure = FSEventStreamEventFlags(kFSEventStreamEventFlagItemCreated
                | kFSEventStreamEventFlagItemRemoved | kFSEventStreamEventFlagItemRenamed)
            let historyDone = FSEventStreamEventFlags(kFSEventStreamEventFlagHistoryDone)
            let fileEvent = FSEventStreamEventFlags(kFSEventStreamEventFlagItemIsFile | kFSEventStreamEventFlagItemIsSymlink)

            lock.withLock {
                if flags & (root | missed) != 0 {
                    forceFullScan()
                    if flags & root != 0 { rootChanged = true }
                    return
                }
                if flags & historyDone != 0 { return }
                guard let path, let (watch, suffix) = directories.lazy.compactMap({ candidate in
                    candidate.relativeSuffix(of: path).map { (candidate, $0) }
                }).first else {
                    forceFullScan()
                    return
                }
                let relative: String
                if containsCollections {
                    if suffix.isEmpty {
                        // Parent directory metadata changes for unrelated files are noise.
                        if flags & mount != 0 { forceFullScan() }
                        return
                    }
                    let collection = suffix.prefix(while: { $0 != "/" })
                    guard collection == "sessions" || collection == "archived_sessions" else { return }
                    // Creation, removal or replacement of the collection itself is
                    // discovered through the still-running Codex-root watch.
                    if !suffix.contains("/") {
                        if flags & (structure | mount) != 0 || flags & directory == 0 { forceFullScan() }
                        return
                    }
                    relative = suffix
                } else {
                    relative = watch.name + "/" + suffix
                }
                if flags & (directory | mount) != 0 || flags & fileEvent == 0 {
                    forceFullScan()
                    return
                }
                guard RolloutRelativePath(relative) != nil else { return }

                generation &+= 1
                if pending[relative] == nil, pending.count >= LocalStore.maximumRolloutDeltaPaths {
                    pending.removeAll(keepingCapacity: true)
                    fullScanGeneration = generation
                } else {
                    pending[relative] = generation
                }
            }
        }

        func checkpoint() -> Checkpoint {
            lock.withLock {
                Checkpoint(stream: stream, generation: generation, rootChanged: rootChanged,
                           requiresFullScan: fullScanGeneration != nil || rootChanged,
                           relativePaths: pending.keys.sorted())
            }
        }

        func acknowledge(_ checkpoint: Checkpoint, fullScan: Bool) {
            lock.withLock {
                guard checkpoint.stream == stream, checkpoint.generation <= generation,
                      fullScan || !checkpoint.requiresFullScan else { return }
                pending = pending.filter { $0.value > checkpoint.generation }
                if fullScan, let fullScanGeneration, fullScanGeneration <= checkpoint.generation {
                    self.fullScanGeneration = nil
                }
            }
        }
    }

    private let activity: Activity
    private let stream: FSEventStreamRef

    public convenience init?(codexRoot: URL) {
        self.init(directories: [codexRoot], containsCollections: true)
    }

    init?(directories: [URL], containsCollections: Bool = false) {
        let watched = directories.compactMap(WatchedDirectory.init)
        guard !directories.isEmpty, watched.count == directories.count else { return nil }
        let activity = Activity(directories: watched, containsCollections: containsCollections)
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
        let flags = FSEventStreamCreateFlags(kFSEventStreamCreateFlagWatchRoot | kFSEventStreamCreateFlagFileEvents)
        guard let stream = FSEventStreamCreate(
            nil,
            { _, context, count, paths, flags, _ in
                guard count > 0, let context else { return }
                // Without UseCFTypes the callback's paths are an array of C strings.
                let strings = paths.assumingMemoryBound(to: UnsafePointer<CChar>?.self)
                let activity = Unmanaged<Activity>.fromOpaque(context).takeUnretainedValue()
                for index in 0..<count {
                    let path = strings[index].flatMap { String(validatingUTF8: $0) }
                    activity.record(path: path, flags: flags[index])
                }
            },
            &context,
            watched.map(\.canonicalPath) as CFArray,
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
        self.activity = activity
        self.stream = stream
    }

    deinit {
        FSEventStreamStop(stream)
        FSEventStreamInvalidate(stream)
        FSEventStreamRelease(stream)
    }

    public var checkpoint: Checkpoint { activity.checkpoint() }

    /// Invoke only after the corresponding import succeeds and applies its full capture.
    /// A root change remains set until this watch is replaced.
    public func acknowledge(_ checkpoint: Checkpoint, fullScan: Bool) {
        activity.acknowledge(checkpoint, fullScan: fullScan)
    }
}
#endif
