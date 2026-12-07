import Foundation

enum StorageKind: String, CaseIterable, Identifiable, Sendable {
    case photos, videos, audio, documents, installers, archives, applications, other
    var id: String { rawValue }
    var title: String {
        switch self {
        case .photos: return L("s159")
        case .videos: return L("s160")
        case .audio: return L("s161")
        case .documents: return L("s162")
        case .installers: return L("s057")
        case .archives: return L("s058")
        case .applications: return L("s014")
        case .other: return L("s163")
        }
    }
    var symbol: String {
        switch self {
        case .photos: return "photo.on.rectangle"
        case .videos: return "film"
        case .audio: return "music.note"
        case .documents: return "doc.text"
        case .installers: return "shippingbox"
        case .archives: return "archivebox"
        case .applications: return "square.grid.2x2"
        case .other: return "ellipsis.circle"
        }
    }
    var reviewable: Bool { self != .applications }
}
struct StorageFile: Identifiable, Sendable {
    var id: String { entry.id }
    let entry: Entry
    let root: URL
    let kind: StorageKind
    let modified: Date?
    let created: Date?
    let added: Date?
}
enum StoragePlanKind: String, CaseIterable, Identifiable {
    case packages, oldDownloads, largeFiles, combined
    var id: String { rawValue }
    var title: String {
        switch self {
        case .packages: return L("s180")
        case .oldDownloads: return L("s181")
        case .largeFiles: return L("s182")
        case .combined: return L("s195")
        }
    }
    var symbol: String {
        switch self {
        case .packages: return "shippingbox"
        case .oldDownloads: return "clock.arrow.circlepath"
        case .largeFiles: return "doc.zipper"
        case .combined: return "square.stack.3d.up"
        }
    }
}
struct StoragePlan: Identifiable {
    var id: StoragePlanKind { kind }
    let kind: StoragePlanKind
    let files: [StorageFile]
    let size: Int64
    let targetReached: Bool
}
struct StoragePlanner {
    static func suggest(snapshot: StorageSnapshot, target: Int64, now: Date = Date()) -> [StoragePlan] {
        guard target > 0 else { return [] }
        func isOldDownload(_ file: StorageFile) -> Bool {
            file.root.lastPathComponent == "Downloads" && Audit.matches(.oldDownloads, url: file.entry.url, modified: file.modified, created: file.created, added: file.added, now: now)
        }
        return StoragePlanKind.allCases.compactMap { kind in
            let candidates = snapshot.files.filter { file in
                switch kind {
                case .packages: return file.kind == .installers || file.kind == .archives
                case .oldDownloads: return isOldDownload(file)
                case .largeFiles: return file.entry.size >= 100_000_000
                case .combined: return file.entry.size >= 10_000_000 || file.kind == .installers || file.kind == .archives || isOldDownload(file)
                }
            }.sorted { a, b in
                if kind == .combined {
                    func priority(_ file: StorageFile) -> Int {
                        if file.kind == .installers || file.kind == .archives { return 0 }
                        if isOldDownload(file) { return 1 }
                        return 2
                    }
                    let pa = priority(a), pb = priority(b)
                    if pa != pb { return pa < pb }
                }
                return a.entry.size == b.entry.size ? a.id < b.id : a.entry.size > b.entry.size
            }
            var files: [StorageFile] = []
            var size: Int64 = 0
            for file in candidates {
                files.append(file)
                let (next, overflow) = size.addingReportingOverflow(file.entry.size)
                size = overflow ? Int64.max : next
                if size >= target { break }
            }
            return files.isEmpty ? nil : StoragePlan(kind: kind, files: files, size: size, targetReached: size >= target)
        }
    }
}
struct StorageSnapshot: Sendable {
    var files: [StorageFile] = []
    var apps: [InstalledApplication] = []
    var skipped = 0
    var totals: [StorageKind: Int64] = [:]
    var counts: [StorageKind: Int] = [:]
}
struct StorageScanner {
    static let rootNames = ["Desktop", "Documents", "Downloads", "Movies", "Music", "Pictures"]
    static let types: [StorageKind: Set<String>] = [
        .photos: ["jpg", "jpeg", "png", "heic", "heif", "gif", "tif", "tiff", "webp", "bmp", "avif", "dng", "cr2", "nef", "arw", "svg"],
        .videos: ["mov", "mp4", "m4v", "mkv", "avi", "webm", "wmv", "mpg", "mpeg"],
        .audio: ["mp3", "m4a", "wav", "aif", "aiff", "flac", "alac", "ogg", "opus"],
        .documents: ["pdf", "doc", "docx", "xls", "xlsx", "ppt", "pptx", "txt", "md", "rtf", "pages", "numbers", "keynote", "epub", "csv", "odt", "ods", "odp"],
        .installers: Audit.installerExtensions,
        .archives: Audit.archiveExtensions
    ]
    static func classify(_ url: URL) -> StorageKind {
        let ext = url.pathExtension.lowercased()
        for kind in StorageKind.allCases where types[kind]?.contains(ext) == true { return kind }
        return .other
    }
    static func scan(home: URL, appRoots: [URL] = [URL(fileURLWithPath: "/Applications"), FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications")], ownBundleID: String?, excluded: Set<String> = [], progress: @Sendable (String) -> Void = { _ in }) throws -> StorageSnapshot {
        var snapshot = StorageSnapshot()
        let fm = FileManager.default
        let home = Scanner.canonical(home)
        let keys = Scanner.keys.union([.creationDateKey, .addedToDirectoryDateKey])
        for name in rootNames {
            try Task.checkCancellation()
            let requested = home.appendingPathComponent(name)
            guard fm.fileExists(atPath: requested.path) else { continue }
            do { try Scanner.validateRoot(requested) }
            catch { snapshot.skipped += 1; continue }
            let root = Scanner.canonical(requested)
            guard root.path == requested.standardizedFileURL.path else { snapshot.skipped += 1; continue }
            guard !Audit.excluded(root, paths: excluded) else { continue }
            progress(name)
            // Explicit directory traversal avoids skipDescendants on a regular file or a
            // symbolic link. A skipped entry must never suppress its readable siblings.
            var pending = [root]
            while let directory = pending.popLast() {
                try Task.checkCancellation()
                let children: [URL]
                do {
                    guard Scanner.canonical(directory).path == directory.path,
                          !Audit.excluded(directory, paths: excluded) else { snapshot.skipped += 1; continue }
                    let directoryValues = try Scanner.values(directory)
                    guard directoryValues.isDirectory == true, directoryValues.isSymbolicLink != true,
                          directoryValues.isUbiquitousItem != true,
                          directory == root || !Scanner.protectedDirectory(directory, values: directoryValues) else {
                        snapshot.skipped += 1; continue
                    }
                    children = try fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: Array(keys), options: [.skipsHiddenFiles])
                } catch { snapshot.skipped += 1; continue }
                for child in children {
                    try Task.checkCancellation()
                    let url = URL(fileURLWithPath: child.path)
                    guard Scanner.isInside(url, root: root),
                          !Audit.excluded(url, paths: excluded),
                          !Scanner.unfinished(url, root: root) else { continue }
                    do {
                        let values = try url.resourceValues(forKeys: keys)
                        guard values.isSymbolicLink != true, values.isUbiquitousItem != true else { continue }
                        if values.isDirectory == true {
                            if !Scanner.protectedDirectory(url, values: values) { pending.append(url) }
                            continue
                        }
                        guard values.isRegularFile == true else { continue }
                        let size = max(0, Int64(values.fileAllocatedSize ?? values.fileSize ?? 0))
                        let kind = classify(url)
                        let entry = Entry(url: url, size: size, stamp: try Scanner.stamp(values), directory: false)
                        snapshot.files.append(StorageFile(entry: entry, root: root, kind: kind, modified: values.contentModificationDate, created: values.creationDate, added: values.addedToDirectoryDate))
                        let (total, overflow) = snapshot.totals[kind, default: 0].addingReportingOverflow(size)
                        snapshot.totals[kind] = overflow ? Int64.max : total
                        snapshot.counts[kind, default: 0] += 1
                    } catch { snapshot.skipped += 1 }
                }
            }
        }
        progress(L("s014"))
        let appScan = try ApplicationScanner.scan(roots: appRoots, ownBundleID: ownBundleID)
        snapshot.apps = appScan.apps
        snapshot.totals[.applications] = appScan.apps.reduce(0) { $0 + $1.entry.size }
        snapshot.counts[.applications] = appScan.apps.count
        snapshot.skipped += appScan.notes.count
        snapshot.files.sort { $0.entry.size == $1.entry.size ? $0.id < $1.id : $0.entry.size > $1.entry.size }
        return snapshot
    }
    static func trash(_ files: [StorageFile], excluded: Set<String> = [], move: (URL) throws -> Void = { try FileManager.default.trashItem(at: $0, resultingItemURL: nil) }) -> TrashResult {
        var result = TrashResult()
        for file in files {
            do {
                guard !Audit.excluded(file.entry.url, paths: excluded) else { throw CleanerError(message: L("cleanupExcluded")) }
                guard file.kind.reviewable, file.kind != .applications, classify(file.entry.url) == file.kind else { throw CleanerError(message: L("s081")) }
                let url = try Cleaner.validate(file.entry, root: file.root, mode: .large, cacheRoot: file.root)
                try move(url)
                result.removed.insert(file.id)
            } catch { result.failures.append("\(file.entry.url.lastPathComponent): \(error.localizedDescription)") }
        }
        return result
    }
}
