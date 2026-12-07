import Foundation

/// Reviews only this account's local Trash on the startup disk; never empties it.
enum TrashReview {
    struct Row: Identifiable {
        var id: String { name }
        let name: String
        let size: Int64
    }
    static func scan(home: URL = FileManager.default.homeDirectoryForCurrentUser,
                     limit: Int = FolderGrowth.limit) throws -> FolderGrowthSnapshot {
        let home = home.standardizedFileURL.resolvingSymlinksInPath()
        let root = home.appendingPathComponent(".Trash", isDirectory: true)
        // No user-provided location is followed and a redirected Trash is refused.
        return try FolderGrowth.snapshot(root: root, limit: limit, includePackages: true, excluding: { _ in false })
    }

    static func largest(_ snapshot: FolderGrowthSnapshot, count: Int = 5) -> [Row] {
        guard count > 0 else { return [] }
        let rows: [Row] = snapshot.sizes.map { Row(name: $0.key, size: $0.value) }
        let sorted = rows.sorted { a, b in
            if a.size != b.size { return a.size > b.size }
            return a.name < b.name
        }
        return Array(sorted.prefix(count))
    }
}
