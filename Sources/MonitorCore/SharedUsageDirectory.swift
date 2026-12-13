import CryptoKit
import Darwin
import Foundation

public enum SharedUsageDirectoryError: Error, Equatable, Sendable {
    case alreadyConfigured
    case namespaceConflict
    case namespaceMismatch
    case unsupportedVersion
    case invalidEntry
    case invalidShard
    case invalidReadState
    case limitExceeded
    case directoryBusy
    case directoryChanged
    case staleRevision
    case conflictingRevision
}

public struct SharedUsageShardID: Codable, Hashable, Sendable {
    public let installationID: UUID
    public let utcDay: SharedUsageDay

    fileprivate var filename: String { "shard-\(installationID.uuidString)-\(utcDay.value).json" }

    fileprivate init?(filename: String) {
        guard filename.utf8.count == 58, filename.hasPrefix("shard-"), filename.hasSuffix(".json") else { return nil }
        let identifier = filename.dropFirst(6).prefix(36)
        let day = filename.dropLast(5).suffix(10)
        guard let id = UUID(uuidString: String(identifier)), let utcDay = try? SharedUsageDay(String(day)) else { return nil }
        self.init(installationID: id, utcDay: utcDay)
        guard filename == self.filename else { return nil }
    }

    public init(installationID: UUID, utcDay: SharedUsageDay) {
        self.installationID = installationID
        self.utcDay = utcDay
    }
}

public struct SharedUsageShardStamp: Codable, Equatable, Sendable {
    public let revision: UInt64
    public let tag: Data
}

public struct SharedUsageDirectorySnapshot: Sendable {
    public let reconciliation: SharedUsageReconciliation
    /// Stamps of shards present in this read.
    public let stamps: [SharedUsageShardID: SharedUsageShardStamp]
    public let readState: SharedUsageDirectoryReadState
}

public struct SharedUsageDirectoryReadState: Codable, Equatable, Sendable {
    fileprivate static let currentVersion = 1
    public let version: Int
    public let namespaceID: Data
    /// Include previous observations of a shard that temporarily disappears from the folder.
    public let stamps: [SharedUsageShardID: SharedUsageShardStamp]

    fileprivate init(namespaceID: Data, stamps: [SharedUsageShardID: SharedUsageShardStamp]) {
        version = Self.currentVersion
        self.namespaceID = namespaceID
        self.stamps = stamps
    }
}

public enum SharedUsageInstallation: Sendable {
    /// A persisted random ID already scoped to the approved group.
    case group(UUID)
    /// Keep the local ID on this Mac. The group derives a separate opaque shard owner ID.
    case local(UUID)

    fileprivate func inGroup(_ group: SharedUsageGroup) -> UUID {
        switch self {
        case .group(let id): return id
        case .local(let id): return group.installationID(for: id)
        }
    }
}

public enum SharedUsageExpiryPolicy: Sendable {
    case disabled
    /// Remove local shared shards strictly before the supplied UTC calendar day.
    case removeLocalBefore(SharedUsageDay)
}

public enum SharedUsageShardWrite: Equatable, Sendable {
    case unchanged, replaced
}

/// Transport for a folder explicitly approved by the user. Folder readers can obtain the
/// group key and therefore are trusted group members. Supply an opaque installation
/// UUID for this group. Filesystem locks apply locally.
public struct SharedUsageDirectory: Sendable {
    public static let folderName = "MacMonitor-SharedUsage-v1"
    public static let maxShardBytes = 512 * 1024
    public static let maxReceiptsPerShard = 2_048
    public static let maxShards = 2_048
    public static let maxTotalShardBytes = 16 * 1024 * 1024
    public static let maxTotalReceipts = 131_072

    private static let version = 1
    private static let manifestName = "namespace.json"
    private static let maxManifestBytes = 512
    private static let directoryFlags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC

    private struct Manifest: Codable {
        let version: Int
        let namespaceID: Data
        let key: Data
    }

    private struct Body: Codable {
        let version: Int
        let namespaceID: Data
        let installationID: UUID
        let utcDay: SharedUsageDay
        let revision: UInt64
        let coverage: SharedUsageCoverage
        let receipts: [SharedUsageReceipt]
    }

    private struct Shard: Codable {
        let body: Body
        let tag: Data

        var stamp: SharedUsageShardStamp { SharedUsageShardStamp(revision: body.revision, tag: tag) }
    }

    private let approvedFolder: URL
    private let installationID: UUID
    public let group: SharedUsageGroup
    public var groupInstallationID: UUID { installationID }

    private init(approvedFolder: URL, installationID: UUID, group: SharedUsageGroup) {
        self.approvedFolder = approvedFolder
        self.installationID = installationID
        self.group = group
    }

    /// Start a new group. An existing namespace is preserved, including when setup is retried.
    public static func create(inApprovedFolder folder: URL, installationID: UUID) throws -> Self {
        try create(inApprovedFolder: folder, installation: .group(installationID))
    }

    public static func create(inApprovedFolder folder: URL, installation: SharedUsageInstallation) throws -> Self {
        try withDirectory(in: folder, create: true) { fd in
            let names = try entryNames(fd)
            if names.contains(manifestName) { throw SharedUsageDirectoryError.alreadyConfigured }
            guard try shardIDs(names).isEmpty else { throw SharedUsageDirectoryError.namespaceConflict }
            let key = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
            let group = try SharedUsageGroup(approvedNamespaceKey: key)
            let manifest = Manifest(version: version, namespaceID: group.namespaceID, key: key)
            let bytes = try encode(manifest)
            try withStagedFile(bytes, in: fd) { temporary in
                // Exclusive staging and an exclusive rename publish the whole completed file.
                guard renameatx_np(fd, temporary, fd, manifestName, UInt32(RENAME_EXCL)) == 0 else {
                    if errno == EEXIST { throw SharedUsageDirectoryError.alreadyConfigured }
                    throw posixError()
                }
            }
            return Self(approvedFolder: folder, installationID: installation.inGroup(group), group: group)
        }
    }

    /// Read only the existing namespace fingerprint for a user-selected folder.
    /// The caller can present this ID for approval before explicitly joining.
    public static func discoverNamespaceID(inSelectedFolder folder: URL) throws -> Data? {
        try withDirectory(in: folder, reading: true, missing: { nil }) { fd in
            let names = try entryNames(fd)
            let ids = try shardIDs(names)
            if !names.contains(manifestName) {
                guard ids.isEmpty else { throw SharedUsageDirectoryError.namespaceConflict }
                return nil
            }
            let group = try readGroup(fd)
            guard try entryNames(fd) == names else { throw SharedUsageDirectoryError.directoryChanged }
            return group.namespaceID
        }
    }

    /// Reopen an already approved namespace. A missing or changed manifest never creates a key.
    public static func join(inApprovedFolder folder: URL, installationID: UUID,
                            expectedNamespaceID: Data) throws -> Self {
        try join(inApprovedFolder: folder, installation: .group(installationID), expectedNamespaceID: expectedNamespaceID)
    }

    public static func join(inApprovedFolder folder: URL, installation: SharedUsageInstallation,
                            expectedNamespaceID: Data) throws -> Self {
        try withDirectory(in: folder, reading: true) { fd in
            _ = try shardIDs(entryNames(fd))
            let group = try readGroup(fd, expected: expectedNamespaceID)
            return Self(approvedFolder: folder, installationID: installation.inGroup(group), group: group)
        }
    }

    /// A revision advances when a shard changes. An unchanged shard keeps its published stamp
    /// even if the source ledger's global revision has advanced.
    @discardableResult
    public func write(utcDay: SharedUsageDay, revision: UInt64, receipts: [SharedUsageReceipt],
                      coverage: SharedUsageCoverage) throws -> SharedUsageShardWrite {
        let id = SharedUsageShardID(installationID: installationID, utcDay: utcDay)
        guard receipts.count <= Self.maxReceiptsPerShard else { throw SharedUsageDirectoryError.limitExceeded }
        guard revision > 0, receipts.allSatisfy({ $0.utcDay == utcDay && group.authenticates($0) }) else {
            throw SharedUsageDirectoryError.invalidShard
        }
        let body = Body(version: Self.version, namespaceID: group.namespaceID, installationID: installationID,
                        utcDay: utcDay, revision: revision, coverage: coverage, receipts: Self.sortedUnique(receipts))

        return try Self.withDirectory(in: approvedFolder) { fd in
            let ids = try checkedIDs(fd)
            var expectedBytes: Data?
            var unchanged = false
            if ids.contains(id) {
                let existing = try Self.readFile(id.filename, in: fd, limit: Self.maxShardBytes)
                let previous = try checkedShard(existing, id: id)
                guard revision >= previous.body.revision else { throw SharedUsageDirectoryError.staleRevision }
                unchanged = previous.body.coverage == body.coverage &&
                    Self.sortedUnique(previous.body.receipts) == body.receipts
                if !unchanged && revision == previous.body.revision { throw SharedUsageDirectoryError.conflictingRevision }
                expectedBytes = existing
            } else if ids.count == Self.maxShards {
                throw SharedUsageDirectoryError.limitExceeded
            }
            let bytes: Data?
            if unchanged {
                bytes = nil
            } else {
                let shard = Shard(body: body, tag: group.shardTag(for: try Self.encode(body)))
                bytes = try Self.encode(shard)
            }
            guard (bytes?.count ?? 0) <= Self.maxShardBytes else { throw SharedUsageDirectoryError.limitExceeded }
            var budget = bytes.map { $0.count - (expectedBytes?.count ?? 0) } ?? 0
            for entry in ids {
                budget += try Self.fileSize(entry.filename, in: fd, limit: Self.maxShardBytes)
                guard budget <= Self.maxTotalShardBytes else { throw SharedUsageDirectoryError.limitExceeded }
            }
            guard let bytes else {
                guard try checkedIDs(fd) == ids,
                      let expectedBytes, try Self.readFile(id.filename, in: fd, limit: Self.maxShardBytes) == expectedBytes else {
                    throw SharedUsageDirectoryError.directoryChanged
                }
                return .unchanged
            }
            try Self.withStagedFile(bytes, in: fd) { temporary in
                guard try checkedIDs(fd) == ids else { throw SharedUsageDirectoryError.directoryChanged }
                if let expectedBytes {
                    guard try Self.readFile(id.filename, in: fd, limit: Self.maxShardBytes) == expectedBytes else {
                        throw SharedUsageDirectoryError.directoryChanged
                    }
                    guard renameat(fd, temporary, fd, id.filename) == 0 else { throw Self.posixError() }
                } else {
                    guard renameatx_np(fd, temporary, fd, id.filename, UInt32(RENAME_EXCL)) == 0 else {
                        if errno == EEXIST { throw SharedUsageDirectoryError.directoryChanged }
                        throw Self.posixError()
                    }
                }
            }
            return .replaced
        }
    }

    public func read(previousState: SharedUsageDirectoryReadState) throws -> SharedUsageDirectorySnapshot {
        guard previousState.version == SharedUsageDirectoryReadState.currentVersion else {
            throw SharedUsageDirectoryError.unsupportedVersion
        }
        guard previousState.namespaceID == group.namespaceID else { throw SharedUsageDirectoryError.namespaceMismatch }
        return try read(previous: previousState.stamps)
    }

    public func read(previous: [SharedUsageShardID: SharedUsageShardStamp] = [:]) throws -> SharedUsageDirectorySnapshot {
        guard previous.count <= Self.maxShards else { throw SharedUsageDirectoryError.limitExceeded }
        guard previous.values.allSatisfy({ $0.revision > 0 && $0.tag.count == 32 }) else {
            throw SharedUsageDirectoryError.invalidReadState
        }
        return try Self.withDirectory(in: approvedFolder, reading: true) { fd in
            let ids = try checkedIDs(fd)
            var inputs: [SharedUsageInput] = []
            var stamps: [SharedUsageShardID: SharedUsageShardStamp] = [:]
            var bytesRead = 0
            var receiptCount = 0
            for id in ids {
                let remaining = Self.maxTotalShardBytes - bytesRead
                let bytes = try Self.readFile(id.filename, in: fd, limit: min(remaining, Self.maxShardBytes))
                let shard = try checkedShard(bytes, id: id)
                bytesRead += bytes.count
                receiptCount += shard.body.receipts.count
                guard receiptCount <= Self.maxTotalReceipts else { throw SharedUsageDirectoryError.limitExceeded }
                if let stamp = previous[id] { try Self.requireCurrent(shard.stamp, previous: stamp) }
                stamps[id] = shard.stamp
                inputs.append(SharedUsageInput(namespaceID: shard.body.namespaceID, receipts: shard.body.receipts,
                                               coverage: shard.body.coverage))
            }
            if previous.keys.contains(where: { stamps[$0] == nil }) {
                inputs.append(SharedUsageInput(namespaceID: group.namespaceID, receipts: [], coverage: .unknownHistory))
            }
            let known = previous.merging(stamps) { _, observed in observed }
            guard known.count <= Self.maxShards else { throw SharedUsageDirectoryError.limitExceeded }
            guard try checkedIDs(fd) == ids else { throw SharedUsageDirectoryError.directoryChanged }
            return SharedUsageDirectorySnapshot(
                reconciliation: try group.reconcile(inputs),
                stamps: stamps,
                readState: SharedUsageDirectoryReadState(namespaceID: group.namespaceID, stamps: known)
            )
        }
    }

    /// Remove just this installation's authenticated shards. The group key and peer files stay in place.
    public func removeLocalShards() throws -> Int {
        try removeLocalShards(before: nil)
    }

    @discardableResult
    public func expireLocalShards(policy: SharedUsageExpiryPolicy) throws -> Int {
        switch policy {
        case .disabled: return 0
        case .removeLocalBefore(let day): return try removeLocalShards(before: day)
        }
    }

    private func removeLocalShards(before cutoff: SharedUsageDay?) throws -> Int {
        try Self.withDirectory(in: approvedFolder) { fd in
            let ids = try checkedIDs(fd)
            let owned = ids.filter { id in
                id.installationID == installationID && (cutoff.map { id.utcDay.value < $0.value } ?? true)
            }
            for id in owned {
                _ = try checkedShard(Self.readFile(id.filename, in: fd, limit: Self.maxShardBytes), id: id)
            }
            guard try checkedIDs(fd) == ids else { throw SharedUsageDirectoryError.directoryChanged }
            var removed = 0
            for id in owned {
                if unlinkat(fd, id.filename, 0) == 0 { removed += 1 }
                else if errno != ENOENT { throw Self.posixError() }
            }
            return removed
        }
    }

    private func checkedIDs(_ fd: Int32) throws -> [SharedUsageShardID] {
        let ids = try Self.shardIDs(Self.entryNames(fd))
        _ = try Self.readGroup(fd, expected: group.namespaceID)
        return ids
    }

    private func checkedShard(_ bytes: Data, id: SharedUsageShardID) throws -> Shard {
        let shard = try JSONDecoder().decode(Shard.self, from: bytes)
        let body = shard.body
        guard body.version == Self.version else { throw SharedUsageDirectoryError.unsupportedVersion }
        guard body.namespaceID == group.namespaceID else { throw SharedUsageDirectoryError.namespaceMismatch }
        guard body.receipts.count <= Self.maxReceiptsPerShard else { throw SharedUsageDirectoryError.limitExceeded }
        guard id.installationID == body.installationID, id.utcDay == body.utcDay, body.revision > 0,
              body.receipts.allSatisfy({ $0.utcDay == body.utcDay }),
              group.authenticatesShard(try Self.encode(body), tag: shard.tag) else {
            throw SharedUsageDirectoryError.invalidShard
        }
        return shard
    }

    private static func requireCurrent(_ stamp: SharedUsageShardStamp, previous: SharedUsageShardStamp) throws {
        guard stamp.revision >= previous.revision else { throw SharedUsageDirectoryError.staleRevision }
        guard stamp.revision != previous.revision || stamp.tag == previous.tag else {
            throw SharedUsageDirectoryError.conflictingRevision
        }
    }

    private static func sortedUnique(_ receipts: [SharedUsageReceipt]) -> [SharedUsageReceipt] {
        let sorted = receipts.sorted {
            if $0.id != $1.id { return $0.id.lexicographicallyPrecedes($1.id) }
            return $0.payloadTag.lexicographicallyPrecedes($1.payloadTag)
        }
        return sorted.reduce(into: []) { if $0.last != $1 { $0.append($1) } }
    }

    private static func readGroup(_ fd: Int32, expected: Data? = nil) throws -> SharedUsageGroup {
        let bytes = try readFile(manifestName, in: fd, limit: maxManifestBytes)
        let manifest = try JSONDecoder().decode(Manifest.self, from: bytes)
        guard manifest.version == version else { throw SharedUsageDirectoryError.unsupportedVersion }
        let group = try SharedUsageGroup(approvedNamespaceKey: manifest.key)
        guard group.namespaceID == manifest.namespaceID, expected.map({ group.namespaceID == $0 }) ?? true else {
            throw SharedUsageDirectoryError.namespaceMismatch
        }
        return group
    }

    private static func shardIDs(_ names: [String]) throws -> [SharedUsageShardID] {
        var ids: [SharedUsageShardID] = []
        for name in names {
            if name == manifestName || name == ".DS_Store" { continue }
            if name.hasPrefix(".stage-"), UUID(uuidString: String(name.dropFirst(7))) != nil { continue }
            if name.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: ".")).hasPrefix("namespace") {
                throw SharedUsageDirectoryError.namespaceConflict
            }
            guard let id = SharedUsageShardID(filename: name) else { throw SharedUsageDirectoryError.invalidEntry }
            ids.append(id)
            guard ids.count <= maxShards else { throw SharedUsageDirectoryError.limitExceeded }
        }
        return ids
    }

    private static func withDirectory<T>(in folder: URL, create: Bool = false, reading: Bool = false,
                                         missing: () throws -> T = { throw POSIXError(.ENOENT) },
                                         _ work: (Int32) throws -> T) throws -> T {
        guard folder.isFileURL else { throw SharedUsageDirectoryError.invalidEntry }
        let root = open(folder.path, directoryFlags)
        guard root >= 0 else { throw posixError() }
        defer { close(root) }
        try checkDirectory(root, privateAccess: false)
        if create, mkdirat(root, folderName, 0o700) < 0, errno != EEXIST { throw posixError() }
        let directory = openat(root, folderName, directoryFlags)
        guard directory >= 0 else {
            if errno == ENOENT { return try missing() }
            throw posixError()
        }
        defer { close(directory) }
        try checkDirectory(directory, privateAccess: true)
        let lock = reading ? LOCK_SH : LOCK_EX
        while flock(directory, lock | LOCK_NB) < 0 {
            if errno == EWOULDBLOCK { throw SharedUsageDirectoryError.directoryBusy }
            guard errno == EINTR else { throw posixError() }
        }
        defer { _ = flock(directory, LOCK_UN) }
        return try work(directory)
    }

    private static func checkDirectory(_ fd: Int32, privateAccess: Bool) throws {
        var info = stat()
        guard fstat(fd, &info) == 0 else { throw posixError() }
        guard info.st_uid == getuid(), !privateAccess || info.st_mode & 0o077 == 0 else {
            throw SharedUsageDirectoryError.invalidEntry
        }
    }

    private static func entryNames(_ fd: Int32) throws -> [String] {
        let iterator = openat(fd, ".", directoryFlags)
        guard iterator >= 0 else { throw posixError() }
        guard let directory = fdopendir(iterator) else {
            let error = posixError()
            close(iterator)
            throw error
        }
        defer { closedir(directory) }
        var names: [String] = []
        while true {
            errno = 0
            guard let entry = readdir(directory) else {
                guard errno == 0 else { throw posixError() }
                break
            }
            let name = withUnsafeBytes(of: entry.pointee.d_name) { raw in
                String(bytes: raw.prefix(Int(entry.pointee.d_namlen)), encoding: .utf8)
            }
            guard let name else { throw SharedUsageDirectoryError.invalidEntry }
            if name == "." || name == ".." { continue }
            names.append(name)
            guard names.count <= maxShards + 32 else { throw SharedUsageDirectoryError.limitExceeded }
        }
        return names.sorted()
    }

    private static func checkedSize(_ info: stat, limit: Int) throws -> Int {
        guard info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid(), info.st_nlink == 1,
              info.st_mode & 0o077 == 0 else { throw SharedUsageDirectoryError.invalidEntry }
        guard info.st_size >= 0, info.st_size <= limit else { throw SharedUsageDirectoryError.limitExceeded }
        return Int(info.st_size)
    }

    private static func fileSize(_ name: String, in fd: Int32, limit: Int) throws -> Int {
        var info = stat()
        guard fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else { throw posixError() }
        return try checkedSize(info, limit: limit)
    }

    private static func readFile(_ name: String, in fd: Int32, limit: Int) throws -> Data {
        let descriptor = openat(fd, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { throw posixError() }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(descriptor, &info) == 0 else { throw posixError() }
        let size = try checkedSize(info, limit: limit)
        let bytes = try handle.read(upToCount: limit + 1) ?? Data()
        guard bytes.count == size else { throw SharedUsageDirectoryError.invalidEntry }
        return bytes
    }

    private static func withStagedFile<T>(_ bytes: Data, in fd: Int32, _ work: (String) throws -> T) throws -> T {
        let temporary = ".stage-" + UUID().uuidString
        let descriptor = openat(fd, temporary, O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC | O_WRONLY, 0o600)
        guard descriptor >= 0 else { throw posixError() }
        defer { _ = unlinkat(fd, temporary, 0) }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? handle.close() }
        try handle.write(contentsOf: bytes)
        guard fsync(descriptor) == 0 else { throw posixError() }
        try handle.close()
        return try work(temporary)
    }

    private static func encode<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(value)
    }

    private static func posixError() -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
}
