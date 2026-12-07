import Foundation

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
    static let key = "MacSpace.folderGrowth.v1"
    static let limit = 100_000
    static let keys: Set<URLResourceKey> = [
        .isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey, .isPackageKey,
        .isUbiquitousItemKey, .fileSizeKey, .volumeIdentifierKey, .volumeUUIDStringKey
    ]

    static func snapshot(root: URL, limit: Int = Self.limit, now: Date = Date(),
                         exclusionPaths: Set<String> = [], includePackages: Bool = false,
                         excluding: @Sendable (URL) -> Bool) throws -> FolderGrowthSnapshot {
        let root = root.standardizedFileURL
        guard limit > 0, !excluding(root), root.resolvingSymlinksInPath().path == root.path else {
            throw CocoaError(.fileReadNoPermission)
        }
        let fm = FileManager.default
        let rootInfo = try root.resourceValues(forKeys: keys)
        guard rootInfo.isDirectory == true, rootInfo.isPackage != true, rootInfo.isUbiquitousItem != true else {
            throw CocoaError(.fileReadNoPermission)
        }
        // File and volume identity reject baselines from a replaced folder or disk at the same path.
        let identity = try rootIdentity(root, info: rootInfo)
        var sizes: [String: Int64] = [:], inspected = 0, omitted = 0, inaccessible = 0
        var limited = false
        let rootParts = root.pathComponents
        guard let walker = fm.enumerator(at: root, includingPropertiesForKeys: Array(keys),
                                         options: [.skipsHiddenFiles],
                                         errorHandler: { _, _ in inaccessible += 1; return true }) else {
            throw CocoaError(.fileReadNoPermission)
        }
        for case let item as URL in walker {
            try Task.checkCancellation()
            guard inspected < limit else { limited = true; break }
            inspected += 1
            let parts = item.standardizedFileURL.pathComponents
            guard parts.count > rootParts.count, parts.starts(with: rootParts) else {
                inaccessible += 1; walker.skipDescendants(); continue
            }
            let name = parts[rootParts.count]
            do {
                let info = try item.resourceValues(forKeys: keys)
                let otherVolume: Bool
                if let rootUUID = rootInfo.volumeUUIDString, let itemUUID = info.volumeUUIDString {
                    otherVolume = rootUUID != itemUUID
                } else if let rootVolume = rootInfo.volumeIdentifier as? NSObject,
                          let itemVolume = info.volumeIdentifier as? NSObject {
                    otherVolume = !rootVolume.isEqual(itemVolume)
                } else {
                    otherVolume = false
                }
                if excluding(item) || info.isSymbolicLink == true || (!includePackages && info.isPackage == true) ||
                    info.isUbiquitousItem == true || otherVolume {
                    omitted += 1; walker.skipDescendants(); continue
                }
                if info.isDirectory == true {
                    sizes[name, default: 0] += 0
                } else if info.isRegularFile == true {
                    guard let size = info.fileSize, size >= 0 else { inaccessible += 1; continue }
                    let sum = sizes[name, default: 0].addingReportingOverflow(Int64(size))
                    if sum.overflow { inaccessible += 1 }
                    sizes[name] = sum.overflow ? Int64.max : sum.partialValue
                } else {
                    omitted += 1
                }
            } catch {
                inaccessible += 1; walker.skipDescendants()
            }
        }
        try Task.checkCancellation()
        let fresh = URL(fileURLWithPath: root.path)
        guard try rootIdentity(fresh, info: fresh.resourceValues(forKeys: keys)) == identity else {
            throw CocoaError(.fileReadNoPermission)
        }
        return FolderGrowthSnapshot(root: root, identity: identity, exclusionPaths: exclusionPaths.sorted(), captured: now, sizes: sizes,
                                    inspected: inspected, omitted: omitted, inaccessible: inaccessible, limited: limited)
    }

    private static func rootIdentity(_ url: URL, info: URLResourceValues) throws -> String {
        let values = try FileManager.default.attributesOfItem(atPath: url.path)
        guard let inode = values[.systemFileNumber] as? NSNumber,
              let device = values[.systemNumber] as? NSNumber else { throw CocoaError(.fileReadUnknown) }
        let volume = info.volumeUUIDString ?? device.stringValue
        return "\(volume)|\(inode)"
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
