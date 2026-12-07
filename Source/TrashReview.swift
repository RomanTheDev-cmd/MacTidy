import Foundation

/// Reviews only this account's local Trash on the startup disk; never empties it.
enum TrashReview {
    struct Row: Identifiable {
        var id: String { name }
        let name: String
        let size: Int64
        var needsAttention: Bool { TrashReview.needsAttention(name) }
    }
    // Name-based triage is deliberately conservative. Unknown names and folders are not safe.
    static func needsAttention(_ name: String) -> Bool {
        let ext = (name as NSString).pathExtension.lowercased()
        let reviewFirst: Set<String> = ["pdf", "doc", "docx", "pages", "xls", "xlsx", "numbers", "ppt", "pptx", "key", "txt", "rtf", "md", "csv", "jpg", "jpeg", "png", "heic", "raw", "dng", "psd", "afphoto", "afdesign", "procreate", "blend", "stl", "3mf", "step", "stp", "obj", "f3d", "logicx", "flp", "als", "mid", "midi", "wav", "aiff", "mov", "mp4", "sqlite", "db", "zip", "rar", "7z", "tar", "gz", "keychain", "pem", "p12"]
        return name.hasPrefix(".") || ext.isEmpty || reviewFirst.contains(ext)
    }
    static func scan(home: URL = FileManager.default.homeDirectoryForCurrentUser,
                     limit: Int = FolderGrowth.limit) throws -> FolderGrowthSnapshot {
        let home = FolderGrowth.canonical(home)
        let root = home.appendingPathComponent(".Trash", isDirectory: true)
        // No user-provided location is followed and a redirected Trash is refused.
        return try FolderGrowth.snapshot(root: root, limit: limit, includePackages: true, includeHidden: true, excluding: { _ in false })
    }

    static func largest(_ snapshot: FolderGrowthSnapshot, count: Int = 5) -> [Row] {
        Array(reviewRows(snapshot).prefix(max(0, count)))
    }

    static func reviewRows(_ snapshot: FolderGrowthSnapshot, query: String = "", attentionOnly: Bool = false) -> [Row] {
        let rows: [Row] = snapshot.sizes.map { Row(name: $0.key, size: $0.value) }
            .filter { (query.isEmpty || $0.name.localizedCaseInsensitiveContains(query)) && (!attentionOnly || $0.needsAttention) }
        let sorted = rows.sorted { a, b in
            if a.size != b.size { return a.size > b.size }
            return a.name < b.name
        }
        return sorted
    }
}
