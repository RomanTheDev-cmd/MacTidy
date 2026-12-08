import Foundation

/// Reviews only this account's local Trash on the startup disk; never empties it.
enum TrashReview {
    struct Report: Sendable {
        let measurement: FolderGrowthSnapshot
        let attention: Set<String>
        var complete: Bool { measurement.complete && measurement.omitted == 0 }
    }
    struct Row: Identifiable {
        var id: String { name }
        let name: String
        let size: Int64
        let needsAttention: Bool
    }
    // Name-based triage is deliberately conservative. Unknown names and folders are not safe.
    static func needsAttention(_ name: String) -> Bool {
        let ext = (name as NSString).pathExtension.lowercased()
        let reviewFirst: Set<String> = ["pdf", "doc", "docx", "pages", "xls", "xlsx", "numbers", "ppt", "pptx", "key", "txt", "rtf", "md", "csv", "jpg", "jpeg", "png", "heic", "raw", "dng", "psd", "afphoto", "afdesign", "procreate", "blend", "stl", "3mf", "step", "stp", "obj", "f3d", "logicx", "flp", "als", "mid", "midi", "wav", "aiff", "mov", "mp4", "sqlite", "db", "zip", "rar", "7z", "tar", "gz", "keychain", "pem", "p12"]
        return name.hasPrefix(".") || ext.isEmpty || reviewFirst.contains(ext)
    }
    static func scan(home: URL = FileManager.default.homeDirectoryForCurrentUser,
                     limit: Int = FolderGrowth.limit) throws -> Report {
        let home = FolderGrowth.canonical(home)
        let root = home.appendingPathComponent(".Trash", isDirectory: true)
        // No user-provided location is followed and a redirected Trash is refused.
        var attention: Set<String> = []
        let measurement = try FolderGrowth.snapshot(root: root, limit: limit, includePackages: true, includeHidden: true,
            observe: { group, name in
                if !attention.contains(group) && needsAttention(name) { attention.insert(group) }
            }, excluding: { _ in false })
        return Report(measurement: measurement, attention: attention)
    }

    static func largest(_ report: Report, count: Int = 5) -> [Row] {
        Array(reviewRows(report).prefix(max(0, count)))
    }

    static func reviewRows(_ report: Report, query: String = "", attentionOnly: Bool = false) -> [Row] {
        let rows: [Row] = report.measurement.sizes.map { Row(name: $0.key, size: $0.value, needsAttention: report.attention.contains($0.key)) }
            .filter { (query.isEmpty || $0.name.localizedCaseInsensitiveContains(query)) && (!attentionOnly || $0.needsAttention) }
        let sorted = rows.sorted { a, b in
            if a.size != b.size { return a.size > b.size }
            return a.name < b.name
        }
        return sorted
    }
}
