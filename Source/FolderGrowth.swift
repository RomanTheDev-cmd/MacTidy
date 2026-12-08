import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

/// One explicitly saved, local baseline. Only immediate child names and logical byte counts are stored.
struct FolderGrowthSnapshot: Codable, Equatable, Sendable {
    let root: URL
    let identity: String
    let exclusionPaths: [String]
    let captured: Date
    let sizes: [String: Int64]
    let inspected: Int
    let omitted: Int
    let inaccessible: Int
    let limited: Bool
    var complete: Bool { inaccessible == 0 && !limited }
}

struct FolderGrowthRow: Identifiable, Equatable, Sendable {
    var id: String { name }
    let name: String
    let before: Int64?
    let after: Int64?
    var delta: Int64 { (after ?? 0) - (before ?? 0) }
}

enum FolderGrowth {
    enum ScanError: LocalizedError {
        case invalidRoot(String), notLocalDirectory, replacedRoot
        var errorDescription: String? {
            switch self {
            case .invalidRoot(let path): return "The selected folder is excluded or redirected: \(path)"
            case .notLocalDirectory: return "The selected location is not a readable local folder."
            case .replacedRoot: return "The selected folder changed during the scan."
            }
        }
    }
    static let key = "MacSpace.folderGrowth.v1"
    static let limit = 100_000
    private static func metadata(_ url: URL) throws -> stat {
        var result = stat()
        guard url.path.withCString({ lstat($0, &result) }) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        return result
    }

    static func canonical(_ url: URL) -> URL {
        guard let path = url.path.withCString({ realpath($0, nil) }) else { return url.standardizedFileURL }
        defer { free(path) }
        return URL(fileURLWithPath: String(cString: path))
    }

    /// Compare symlink metadata, not URL spellings: Darwin may normalise a path
    /// differently without redirecting it to another directory.
    static func firstSymlink(_ url: URL) throws -> String? {
        var path = ""
        for component in url.path.split(separator: "/") {
            path += "/" + component
            var disk = stat()
            guard path.withCString({ lstat($0, &disk) }) == 0 else {
                if errno == ENOENT { return nil }
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            if (disk.st_mode & mode_t(S_IFMT)) == mode_t(S_IFLNK) {
                #if os(macOS)
                // macOS exposes its private temporary roots through fixed system
                // aliases. Accept only the actual stock destinations.
                if path == "/var" || path == "/tmp" {
                    if let resolved = path.withCString({ realpath($0, nil) }) {
                        defer { free(resolved) }
                        if String(cString: resolved) == "/private" + path { continue }
                    }
                }
                #endif
                return path
            }
        }
        return nil
    }

    static let keys: Set<URLResourceKey> = [
        .isDirectoryKey, .isPackageKey, .isUbiquitousItemKey, .volumeUUIDStringKey
    ]

    static func snapshot(root: URL, limit: Int = Self.limit, now: Date = Date(),
                         exclusionPaths: Set<String> = [], includePackages: Bool = false, includeHidden: Bool = false,
                         observe: ((String, String) -> Void)? = nil,
                         excluding: @Sendable (URL) -> Bool) throws -> FolderGrowthSnapshot {
        let requested = root.standardizedFileURL
        guard requested.isFileURL, limit > 0, !excluding(requested) else {
            throw ScanError.invalidRoot(requested.path)
        }
        if let link = try firstSymlink(requested) { throw ScanError.invalidRoot(link) }
        let root = canonical(requested)
        guard !excluding(root) else { throw ScanError.invalidRoot(root.path) }
        let fm = FileManager.default
        let rootInfo = try root.resourceValues(forKeys: keys)
        guard rootInfo.isDirectory == true, rootInfo.isPackage != true, rootInfo.isUbiquitousItem != true else {
            throw ScanError.notLocalDirectory
        }
        // File and volume identity reject baselines from a replaced folder or disk at the same path.
        let identity = try rootIdentity(root, info: rootInfo)
        var sizes: [String: Int64] = [:], inspected = 0, omitted = 0, inaccessible = 0
        var limited = false
        let rootDevice = try metadata(root).st_dev
        var pending: [(directory: URL, group: String?)] = [(root, nil)]
        traversal: while let next = pending.popLast() {
            try Task.checkCancellation()
            let children: [URL]
            do {
                guard try firstSymlink(next.directory) == nil else {
                    inaccessible += 1; continue
                }
                children = try fm.contentsOfDirectory(at: next.directory, includingPropertiesForKeys: nil,
                                                      options: includeHidden ? [] : [.skipsHiddenFiles])
            } catch {
                inaccessible += 1; continue
            }
            for entry in children {
                try Task.checkCancellation()
                guard inspected < limit else { limited = true; break traversal }
                inspected += 1
                let item = URL(fileURLWithPath: entry.path)
                let name = next.group ?? item.lastPathComponent
                do {
                    if excluding(item) { omitted += 1; continue }
                    let infoFromDisk = try metadata(item)
                    let type = infoFromDisk.st_mode & mode_t(S_IFMT)
                    if type == mode_t(S_IFLNK) || infoFromDisk.st_dev != rootDevice {
                        omitted += 1; continue
                    }
                    let info = try item.resourceValues(forKeys: [.isUbiquitousItemKey, .isPackageKey])
                    if info.isUbiquitousItem == true || (!includePackages && info.isPackage == true) {
                        omitted += 1; continue
                    }
                    if type == mode_t(S_IFDIR) {
                        observe?(name, item.lastPathComponent)
                        if sizes[name] == nil { sizes[name] = 0 }
                        pending.append((item, name))
                    } else if type == mode_t(S_IFREG) {
                        let size = Int64(infoFromDisk.st_size)
                        guard size >= 0 else {
                            inaccessible += 1; continue
                        }
                        observe?(name, item.lastPathComponent)
                        let sum = sizes[name, default: 0].addingReportingOverflow(size)
                        if sum.overflow { inaccessible += 1 }
                        sizes[name] = sum.overflow ? Int64.max : sum.partialValue
                    } else {
                        omitted += 1
                    }
                } catch {
                    inaccessible += 1
                }
            }
        }
        try Task.checkCancellation()
        let fresh = URL(fileURLWithPath: root.path)
        guard try rootIdentity(fresh, info: fresh.resourceValues(forKeys: keys)) == identity else {
            throw ScanError.replacedRoot
        }
        return FolderGrowthSnapshot(root: root, identity: identity, exclusionPaths: exclusionPaths.sorted(), captured: now, sizes: sizes,
                                    inspected: inspected, omitted: omitted, inaccessible: inaccessible, limited: limited)
    }

    private static func rootIdentity(_ url: URL, info: URLResourceValues) throws -> String {
        let disk = try metadata(url)
        guard (disk.st_mode & mode_t(S_IFMT)) == mode_t(S_IFDIR) else { throw ScanError.notLocalDirectory }
        let volume = info.volumeUUIDString ?? String(disk.st_dev)
        return "\(volume)|\(disk.st_ino)"
    }

    static func compare(_ current: FolderGrowthSnapshot, with baseline: FolderGrowthSnapshot) -> [FolderGrowthRow]? {
        guard current.root.path == baseline.root.path, current.identity == baseline.identity,
              current.complete, baseline.complete, current.exclusionPaths == baseline.exclusionPaths,
              validSizes(current.sizes), validSizes(baseline.sizes) else { return nil }
        return Set(current.sizes.keys).union(baseline.sizes.keys).compactMap { name in
            let row = FolderGrowthRow(name: name, before: baseline.sizes[name], after: current.sizes[name])
            return row.before == row.after ? nil : row
        }.sorted { a, b in
            if abs(a.delta) != abs(b.delta) { return abs(a.delta) > abs(b.delta) }
            return a.name < b.name
        }
    }

    private static func validSizes(_ sizes: [String: Int64]) -> Bool {
        sizes.count <= limit && sizes.allSatisfy { name, size in
            !name.isEmpty && name != "." && name != ".." && !name.contains("/") && size >= 0
        }
    }

    static func load(_ defaults: UserDefaults = .standard) -> FolderGrowthSnapshot? {
        guard let raw = defaults.data(forKey: key),
              let value = try? JSONDecoder().decode(FolderGrowthSnapshot.self, from: raw),
              value.complete, validSizes(value.sizes) else { return nil }
        return value
    }

    @discardableResult
    static func save(_ snapshot: FolderGrowthSnapshot, defaults: UserDefaults = .standard) -> Bool {
        guard snapshot.complete, validSizes(snapshot.sizes),
              let data = try? JSONEncoder().encode(snapshot) else { return false }
        defaults.set(data, forKey: key)
        return true
    }
}
