import Foundation

@main enum PortableTests {
    static func main() throws {
        var passes = 0
        func check(_ condition: Bool, _ name: String) {
            precondition(condition, name); passes += 1
            fputs("PASS: \(name)\n", stderr)
        }

        let fm = FileManager.default
        let fixture = FolderGrowth.canonical(fm.temporaryDirectory).appendingPathComponent("MacSpacePortable-\(UUID().uuidString)")
        try fm.createDirectory(at: fixture.appendingPathComponent("Media"), withIntermediateDirectories: true)
        let root = FolderGrowth.canonical(fixture)
        defer { try? fm.removeItem(at: root) }
        func write(_ path: String, bytes: Int) throws {
            try Data(repeating: 42, count: bytes).write(to: root.appendingPathComponent(path))
        }
        try write("Media/clip", bytes: 1024)
        try fm.createDirectory(at: root.appendingPathComponent("Media/Deep"), withIntermediateDirectories: true)
        try write("Media/Deep/second", bytes: 200)
        try fm.createSymbolicLink(at: root.appendingPathComponent("Media/loop"), withDestinationURL: root)
        try write("old.bin", bytes: 122)
        try write("private.bin", bytes: 8000)
        try fm.createSymbolicLink(at: root.appendingPathComponent("alias"), withDestinationURL: root.appendingPathComponent("private.bin"))
        let scope: Set<String> = ["private.bin"]
        let skip: @Sendable (URL) -> Bool = { $0.lastPathComponent == "private.bin" }
        fputs("INFO: measuring nested-folder fixture\n", stderr)
        let before = try FolderGrowth.snapshot(root: FolderGrowth.canonical(root), exclusionPaths: scope, excluding: skip)
        check(before.complete, "folder baseline is complete: inspected=\(before.inspected) inaccessible=\(before.inaccessible) omitted=\(before.omitted) groups=\(before.sizes)")
        check(before.sizes == ["Media": 1224, "old.bin": 122] && before.omitted == 3,
              "top-level groups, links and exclusions: \(before.sizes), omitted \(before.omitted)")
        try write("Media/clip", bytes: 8124)
        try fm.removeItem(at: root.appendingPathComponent("old.bin"))
        try write("new.bin", bytes: 230)
        let after = try FolderGrowth.snapshot(root: root, exclusionPaths: scope, excluding: skip)
        let delta = FolderGrowth.compare(after, with: before) ?? []
        check(delta.map(\.name) == ["Media", "new.bin", "old.bin"], "growth ranked by byte impact")
        check(delta.map(\.delta) == [7100,230,-122], "growing, added and removed rows are distinct")
        let limited = try FolderGrowth.snapshot(root: root, limit: 1, exclusionPaths: scope, excluding: skip)
        check(limited.limited && FolderGrowth.compare(limited, with: before) == nil, "partial scan cannot imply false removals")
        let changedScope = try FolderGrowth.snapshot(root: root, excluding: { _ in false })
        check(FolderGrowth.compare(changedScope, with: before) == nil, "changed exclusions cannot imply real growth")
        let alias = root.appendingPathComponent("root-alias")
        try fm.createSymbolicLink(at: alias, withDestinationURL: root)
        do {
            _ = try FolderGrowth.snapshot(root: alias, excluding: { _ in false })
            preconditionFailure("alias should not be used as scan root")
        } catch { check(true, "redirected scan root refused") }
        do {
            _ = try FolderGrowth.snapshot(root: alias.appendingPathComponent("Media"), excluding: { _ in false })
            preconditionFailure("aliased parent should not be used as scan root")
        } catch { check(true, "symbolic links in ancestor components are also rejected") }
        let subfolder = root.appendingPathComponent("Media")
        let subfolderBefore = try FolderGrowth.snapshot(root: subfolder, excluding: { _ in false })
        try fm.moveItem(at: subfolder, to: root.appendingPathComponent("Media-old"))
        try fm.createDirectory(at: subfolder, withIntermediateDirectories: false)
        let subfolderAfter = try FolderGrowth.snapshot(root: subfolder, excluding: { _ in false })
        check(FolderGrowth.compare(subfolderAfter, with: subfolderBefore) == nil, "same path with a replacement folder cannot invalidate the original baseline")
        let suite = "MacSpace.Portable.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        check(FolderGrowth.save(before, defaults: defaults), "complete scan can be saved")
        check(!FolderGrowth.save(limited, defaults: defaults) && FolderGrowth.load(defaults) == before,
              "partial result does not overwrite a valid baseline")
        ScanPreferences.save(categories: [], defaults: defaults)
        check(ScanPreferences.categories(allowed: ["caches"], fallback: ["caches"], defaults: defaults).isEmpty,
              "intentional empty cleanup selection survives reload")
        ScanPreferences.save(threshold: 500_000_000, defaults: defaults)
        check(ScanPreferences.threshold(defaults) == 500_000_000, "custom threshold survives reload")
        MaintenanceHistory.record(source: "cleanup", moved: 3, failed: 0, estimatedBytes: 950, defaults: defaults)
        check(MaintenanceHistory.load(defaults).first?.estimatedBytes == 950, "local activity preserves logical bytes")
        MaintenanceHistory.clear(defaults)
        check(MaintenanceHistory.load(defaults).isEmpty, "clearing activity clears only local history")

        let fakeHome = root.appendingPathComponent("FakeHome")
        let trash = fakeHome.appendingPathComponent(".Trash")
        try fm.createDirectory(at: trash, withIntermediateDirectories: true)
        try Data(repeating: 1, count: 530).write(to: trash.appendingPathComponent("video.mov"))
        try Data(repeating: 2, count: 40).write(to: trash.appendingPathComponent("note.txt"))
        fputs("INFO: measuring local-trash fixture\n", stderr)
        let localTrash = try TrashReview.scan(home: fakeHome)
        check(TrashReview.largest(localTrash).map(\.name) == ["video.mov", "note.txt"],
              "Trash review ranks only current account's items by size")
        check(fm.fileExists(atPath: trash.appendingPathComponent("video.mov").path), "Trash review never moves or deletes anything")
        try Data(repeating: 3, count: 11).write(to: trash.appendingPathComponent(".hidden"))
        try Data(repeating: 4, count: 120).write(to: trash.appendingPathComponent("project.blend"))
        try Data(repeating: 5, count: 12).write(to: trash.appendingPathComponent("installer.pkg"))
        let fullTrash = try TrashReview.scan(home: fakeHome)
        check(fullTrash.measurement.sizes[".hidden"] == 11, "Trash review includes hidden items")
        check(TrashReview.reviewRows(fullTrash).count == 5, "all measured Trash items can be reviewed")
        check(TrashReview.reviewRows(fullTrash, query: "PROJECT").map(\.name) == ["project.blend"], "Trash search is case insensitive")
        check(Set(TrashReview.reviewRows(fullTrash, attentionOnly: true).map(\.name)) == [".hidden", "project.blend", "video.mov", "note.txt"], "potentially important Trash items are highlighted")
        let nested = trash.appendingPathComponent("export.tmp/old.cache")
        try fm.createDirectory(at: nested, withIntermediateDirectories: true)
        try Data([6]).write(to: nested.appendingPathComponent("receipt.pdf"))
        let ordinary = trash.appendingPathComponent("ordinary.tmp")
        try fm.createDirectory(at: ordinary, withIntermediateDirectories: true)
        try Data(repeating: 7, count: 800).write(to: ordinary.appendingPathComponent("large.cache"))
        let nestedTrash = try TrashReview.scan(home: fakeHome)
        let attention = Set(TrashReview.reviewRows(nestedTrash, attentionOnly: true).map(\.name))
        check(attention.contains("export.tmp") && !attention.contains("ordinary.tmp"), "a tiny nested document flags its parent without flagging ordinary cache")
        check(fm.fileExists(atPath: nested.appendingPathComponent("receipt.pdf").path), "nested document is not moved or removed")
        let linked = trash.appendingPathComponent("external.pdf")
        try fm.createSymbolicLink(at: linked, withDestinationURL: nested.appendingPathComponent("receipt.pdf"))
        let skippedTrash = try TrashReview.scan(home: fakeHome)
        check(!skippedTrash.complete && skippedTrash.measurement.omitted == 1 &&
              skippedTrash.measurement.sizes["external.pdf"] == nil, "skipped Trash links make coverage incomplete and are not followed")
        let limitedTrash = try TrashReview.scan(home: fakeHome, limit: 1)
        check(!limitedTrash.complete && limitedTrash.measurement.limited, "limited Trash review cannot claim full coverage")
        try fm.moveItem(at: trash, to: fakeHome.appendingPathComponent("retained"))
        try fm.createSymbolicLink(at: trash, withDestinationURL: root)
        do {
            _ = try TrashReview.scan(home: fakeHome)
            preconditionFailure("redirected Trash accepted")
        } catch { check(true, "redirected Trash is rejected even in a user home") }
        let version = "4.0.1"
        let file = "MacSpace-\(version)-arm64.pkg"
        let oldFile = "MacTidy-\(version)-arm64.pkg"
        let current = AppVersion("3.0.6")!
        func asset(_ name: String, _ size: Int, digest: String? = "sha256:" + String(repeating: "a", count: 64),
                   host: String = "github.com") -> [String: Any] {
            var value: [String: Any] = ["name": name, "size": size,
                "browser_download_url": "https://\(host)/RomanTheDev-cmd/MacTidy/releases/download/v\(version)/\(name)"]
            value["digest"] = digest
            return value
        }
        func release(_ assets: [[String: Any]], draft: Bool = false, prerelease: Bool = false) throws -> Data {
            try JSONSerialization.data(withJSONObject: ["tag_name":"v\(version)", "draft": draft, "prerelease": prerelease, "assets": assets])
        }
        let good = [asset(file, 200_000), asset(file + ".sig", 64)]
        let both = good + [asset(oldFile, 200_000), asset(oldFile + ".sig", 64)]
        let transition = try AvailableUpdate.parse(release(both), current: current)
        check(transition?.version.description == version && transition?.package.name == file, "3.0.6 to 4.0.1 signed-asset manifest shape")
        let fromPrevious = try AvailableUpdate.parse(release(both), current: AppVersion("4.0.0")!)
        check(fromPrevious?.version.description == version, "4.0.0 can see the 4.0.1 signed-asset manifest")
        let legacy = try AvailableUpdate.parse(release(Array(both.suffix(2))), current: current)
        check(legacy?.package.name == oldFile, "legacy installer filename still accepted")
        let equal = try AvailableUpdate.parse(release(both), current: AppVersion(version)!)
        check(equal == nil, "installed release is not reoffered")
        let draft = try AvailableUpdate.parse(release(both, draft: true), current: current)
        let pre = try AvailableUpdate.parse(release(both, prerelease: true), current: current)
        check(draft == nil && pre == nil, "drafts and prereleases do not reach stable users")
        for (name, assets) in [
            ("missing signature", [good[0]]),
            ("signature length", [good[0], asset(file + ".sig", 12)]),
            ("missing package hash", [asset(file,200_000,digest:nil),good[1]]),
            ("wrong serving origin", [asset(file,200_000,host:"example.invalid"),good[1]])
        ] {
            do {
                _ = try AvailableUpdate.parse(release(assets), current: current)
                preconditionFailure("invalid manifest accepted: \(name)")
            } catch UpdateError.invalidRelease { check(true, "rejects \(name)") }
        }
        print("\(passes) portable checks passed")
    }
}
