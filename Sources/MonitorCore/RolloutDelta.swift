import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

public struct RolloutDeltaResult: Codable, Equatable, Sendable {
    public fileprivate(set) var ignoredPaths = 0
    public fileprivate(set) var missingPaths = 0
    public fileprivate(set) var unreadableRollouts = 0
    public fileprivate(set) var requiresFullScan = false

    static var fullScanRequired: Self { Self(requiresFullScan: true) }
}

public struct RolloutDeltaRefresh: Codable, Sendable {
    public let summary: UsageSummary?
    public let outcome: RolloutDeltaResult
}

struct RolloutRelativePath {
    let raw: String
    let directories: [Substring]
    let filename: String
    var isArchive: Bool { directories.first == "archived_sessions" }

    init?(_ path: String) {
        guard path.utf8.count < Int(PATH_MAX),
              !path.contains("\\"),
              !path.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { return nil }
        let segments = path.split(separator: "/", omittingEmptySubsequences: false)
        guard segments.count >= 2,
              let source = segments.first, source == "sessions" || source == "archived_sessions",
              segments.allSatisfy({ !$0.isEmpty && !$0.hasPrefix(".") && $0.utf8.count <= Int(NAME_MAX) }),
              let name = segments.last, name.hasPrefix("rollout-"), name.hasSuffix(".jsonl") else { return nil }
        raw = path
        directories = Array(segments.dropLast())
        filename = String(name)
    }
}

private enum RolloutPathError: Error {
    case ignored
}

private struct RolloutRoot {
    private static let directoryFlags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
    let descriptor: Int32

    init(_ root: URL) throws {
        guard root.isFileURL, !root.path.utf8.contains(0) else { throw CocoaError(.fileReadInvalidFileName) }
        let fd = open(root.path, Self.directoryFlags)
        guard fd >= 0 else { throw Self.posixError() }
        do {
            try Self.checkOwnedDirectory(fd)
        } catch {
            close(fd)
            throw error
        }
        descriptor = fd
    }

    func closeRoot() { close(descriptor) }

    func withParent<T>(of path: RolloutRelativePath, _ action: (Int32) throws -> T) throws -> T {
        var parent = descriptor
        defer { if parent != descriptor { close(parent) } }
        for component in path.directories {
            let next = openat(parent, String(component), Self.directoryFlags)
            guard next >= 0 else { throw Self.posixError(rejectLinks: true) }
            do {
                try Self.checkOwnedDirectory(next)
            } catch {
                close(next)
                throw error
            }
            if parent != descriptor { close(parent) }
            parent = next
        }
        return try action(parent)
    }

    static func stamp(_ name: String, relativeTo parent: Int32) throws -> RolloutFileStamp {
        var metadata = stat()
        guard fstatat(parent, name, &metadata, AT_SYMLINK_NOFOLLOW) == 0 else { throw posixError(rejectLinks: true) }
        guard metadata.st_mode & S_IFMT == S_IFREG else { throw RolloutPathError.ignored }
        return try LocalStore.validatedStamp(metadata)
    }

    static func openFile(_ name: String, relativeTo parent: Int32) throws -> LocalStore.OpenedFile {
        let descriptor = openat(parent, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { throw posixError(rejectLinks: true) }
        return try LocalStore.adoptPrivateRegularFile(descriptor)
    }

    private static func checkOwnedDirectory(_ fd: Int32) throws {
        var metadata = stat()
        guard fstat(fd, &metadata) == 0 else { throw posixError() }
        guard metadata.st_mode & S_IFMT == S_IFDIR, metadata.st_uid == getuid() else {
            throw CocoaError(.fileReadNoPermission)
        }
    }

    private static func posixError(rejectLinks: Bool = false) -> Error {
        let code = errno
        if rejectLinks, code == ENOTDIR || code == ELOOP { return RolloutPathError.ignored }
        return POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
    }
}

extension LocalStore {
    public static let maximumRolloutDeltaPaths = 512

    /// Import a bounded set of file events below a trusted Codex root. Callers still
    /// run occasional full scans for event loss and directory-level changes.
    @discardableResult
    public static func importChangedUsage(root: URL, relativePaths: [String], ledger: inout Ledger) throws -> RolloutDeltaResult {
        try importChangedUsage(root: root, relativePaths: relativePaths, ledger: &ledger, receiptBatch: nil)
    }

    static func importChangedUsage(root: URL, relativePaths: [String], ledger: inout Ledger,
                                   receiptBatch: NativeReceiptBatch?) throws -> RolloutDeltaResult {
        var result = RolloutDeltaResult()
        guard relativePaths.count <= maximumRolloutDeltaPaths else { return .fullScanRequired }
        var accepted: [RolloutRelativePath] = []
        var seen = Set<String>()
        for input in relativePaths {
            guard let path = RolloutRelativePath(input) else { result.ignoredPaths += 1; continue }
            if seen.insert(path.raw).inserted { accepted.append(path) }
        }
        guard !accepted.isEmpty else { return result }
        // A persisted v4 ledger must use its transactional receipt index.
        guard ledger.version < 4 || receiptBatch != nil else { throw CocoaError(.fileWriteUnsupportedScheme) }
        let openedRoot: RolloutRoot
        do {
            openedRoot = try RolloutRoot(root)
        } catch let error as POSIXError where error.code == .ENOENT {
            result.missingPaths = accepted.count
            return result
        }
        defer { openedRoot.closeRoot() }

        for path in accepted.sorted(by: {
            if $0.isArchive != $1.isArchive { return !$0.isArchive }
            return $0.raw < $1.raw
        }) {
            do {
                try openedRoot.withParent(of: path) { parent in
                    let stamp = try RolloutRoot.stamp(path.filename, relativeTo: parent)
                    try ledger.ingest(filename: path.filename, seenAt: Date(), receiptBatch: receiptBatch,
                                      stamp: { stamp }, open: { try RolloutRoot.openFile(path.filename, relativeTo: parent) })
                }
            } catch RolloutPathError.ignored {
                result.ignoredPaths += 1
            } catch let error as POSIXError where error.code == .ENOENT {
                result.missingPaths += 1
            } catch let error as ReceiptDatabaseError {
                throw error
            } catch {
                result.unreadableRollouts += 1
            }
        }
        return result
    }
}
