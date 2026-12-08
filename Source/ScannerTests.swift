import Foundation
import CryptoKit
func blockOn(_ gate: DispatchSemaphore) { gate.wait() }

final class DefinitionUpdateProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var attempts = 0
    func run() throws -> String {
        lock.lock()
        attempts += 1
        let current = attempts
        lock.unlock()
        if current == 1 { throw AntivirusError.definitionsMissing }
        return "updated"
    }
}

@main struct Tests {
    static var count = 0
    static func check(_ value: Bool, _ name: String) {
        precondition(value, name); count += 1; fputs("PASS: \(name)\n", stderr)
    }
    static func rejects(_ name: String, _ action: () throws -> Void) {
        do { try action(); preconditionFailure(name) } catch { count += 1; fputs("PASS: \(name)\n", stderr) }
    }
    @MainActor static func main() async throws {
        check(AppLocalization.base("en-US") == "en", "regional language resolution")
        check(AppLocalization.base("zh-TW") == "zh-Hant", "traditional Chinese resolution")
        check(AppLocalization.format("{1} / {0}", ["literal {1}", "second"]) == "second / literal {1}", "translation placeholders cannot expand argument content")
        let definitions = ["main.cvd", "daily.cld", "bytecode.cvd"].map { URL(fileURLWithPath: "/tmp/" + $0) }
        check(AntivirusEngine.hasCompleteDefinitions(definitions), "complete official antivirus database is ready")
        check(!AntivirusEngine.hasCompleteDefinitions(Array(definitions.dropLast())), "partial antivirus database is not ready")
        check(AntivirusScanLine.parse("/tmp/clean.txt: OK")?.path == "/tmp/clean.txt", "clean antivirus line advances progress")
        check(AntivirusScanLine.parse("/tmp/name:part.txt: Test.Signature FOUND")?.path == "/tmp/name:part.txt" &&
              AntivirusScanLine.parse("/tmp/name:part.txt: Test.Signature FOUND")?.signature == "Test.Signature",
              "antivirus finding preserves paths containing colons")
        check(AntivirusScanLine.parse("LibClamAV warning") == nil, "antivirus warnings do not count as files")
        check(AntivirusScanLine.parse("/tmp/locked.txt: Access denied ERROR") == nil,
              "antivirus read errors do not count as scanned files")
        check(AntivirusScanLine.isSkippedLocation("/private/var/root: Can't open directory.") &&
              AntivirusScanLine.isSkippedLocation("/tmp/locked.txt: Access denied ERROR") &&
              !AntivirusScanLine.isSkippedLocation("/tmp/clean.txt: OK"), "inaccessible antivirus locations are counted as skipped")
        check(!AntivirusScanResult.isCompleted(status: 2, scannedFiles: 10) &&
              !AntivirusScanResult.isCompleted(status: 0, scannedFiles: 10, skippedLocations: 1) &&
              !AntivirusScanResult.isCompleted(status: 0, scannedFiles: 0) &&
              AntivirusScanResult.isCompleted(status: 1, scannedFiles: 1),
              "engine errors, skips and zero coverage prevent clean completion")
        let limitedArchive = "/fixture/archive.zip: Heuristics.Limits.Exceeded.MaxFileSize FOUND"
        check(AntivirusScanLine.parse(limitedArchive) == nil && AntivirusScanLine.isSkippedLocation(limitedArchive) &&
              AntivirusScanLine.isSkippedLocation("/tmp/file: Access denied"),
              "scan limits and denied files reduce coverage without being marked as malware")
        let driveRoot = FileManager.default.temporaryDirectory.appendingPathComponent("MacSpaceDrive-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: driveRoot, withIntermediateDirectories: true)
        try? Data().write(to: driveRoot.appendingPathComponent("photo.jpg"))
        for name in ["session.backup", "2026-10-11-120000.previous", "movie.inprogress"] {
            try Data().write(to: driveRoot.appendingPathComponent(name))
        }
        check(!AntivirusEngine.isTimeMachineDrive(driveRoot), "ordinary backup-like files do not exclude a flash drive")
        try? FileManager.default.createDirectory(at: driveRoot.appendingPathComponent("2026-10-11-120000.backup"), withIntermediateDirectories: true)
        check(AntivirusEngine.isTimeMachineDrive(driveRoot), "Time Machine backup drive is not scanned")
        try? FileManager.default.removeItem(at: driveRoot)
        check(AntivirusEngine.externalDrives().allSatisfy { $0.path.hasPrefix("/Volumes/") }, "startup disk is not listed as an external drive")
        check(AntivirusScanProgress.estimatedSecondsRemaining(scanned: 1_000, total: 2_000, elapsed: 30) == 30 &&
              AntivirusScanProgress.estimatedSecondsRemaining(scanned: 138, total: 792_346, elapsed: 2) == nil,
              "remaining scan time waits for a stable scanning sample")
        check(AntivirusUpdatePolicy.retryDelay(after: 1) == 3_000_000_000 &&
              AntivirusUpdatePolicy.retryDelay(after: 2) == 10_000_000_000 &&
              AntivirusUpdatePolicy.retryDelay(after: 20) == 300_000_000_000,
              "virus definitions retry quickly and back off after repeated failures")
        let updateProbe = DefinitionUpdateProbe()
        let updateModel = AntivirusModel(definitionUpdater: { try updateProbe.run() })
        let firstUpdate = await updateModel.refreshCycle(failures: 0)
        check(firstUpdate.failures == 1 && firstUpdate.delay == 3_000_000_000 &&
              updateModel.error == nil,
              "failed virus definition update schedules retry without showing an error")
        let secondUpdate = await updateModel.refreshCycle(failures: firstUpdate.failures)
        check(secondUpdate.failures == 0 && secondUpdate.delay == 2 * 60 * 60 * 1_000_000_000 &&
              updateModel.lastUpdated != nil,
              "successful virus definition retry restores the regular interval")
        let sampleScan = AntivirusScanRecord(id: UUID(), startedAt: Date(), finishedAt: Date(), scannedFiles: 42,
                                             outcome: .finished, findings: [AntivirusHistoryFinding(path: "/tmp/sample", signature: "Test")])
        let decodedScan = try JSONDecoder().decode(AntivirusScanRecord.self, from: JSONEncoder().encode(sampleScan))
        check(decodedScan.scannedFiles == 42 && decodedScan.findings.first?.signature == "Test", "scan history preserves results")
        let scanControl = AntivirusScanControl()
        let stoppable = Process()
        stoppable.executableURL = URL(fileURLWithPath: "/bin/sleep")
        stoppable.arguments = ["10"]
        try stoppable.run()
        scanControl.attach(stoppable)
        scanControl.stop()
        stoppable.waitUntilExit()
        check(scanControl.isStopped && stoppable.terminationStatus != 0, "stopping a scan terminates its child process")
        let catalogs = URL(fileURLWithPath: ProcessInfo.processInfo.environment["MACTIDY_LOCALIZATION_DIR"]!)
        let english = AppLocalization.shared.english
        check(english.count == 385, "English fallback is complete")
        for url in try FileManager.default.contentsOfDirectory(at: catalogs, includingPropertiesForKeys: nil) where url.pathExtension == "json" {
            let catalog = try JSONDecoder().decode([String: String].self, from: Data(contentsOf: url))
            check(Set(catalog.keys) == Set(english.keys) && english.allSatisfy { AppLocalization.tokens($0.value) == AppLocalization.tokens(catalog[$0.key] ?? "") }, "catalog keys and placeholders: " + url.lastPathComponent)
        }
        do {
            let calendar = Calendar(identifier: .gregorian)
            let now = Date()
            let c = DiskCapacity(total: 1000, immediateFree: 200, available: 350)
            let c2 = DiskCapacity(total: 1000, immediateFree: 300, available: 450)
            let first = SpaceHistory.adding(c, to: [], now: now, calendar: calendar)
            let second = SpaceHistory.adding(c2, to: first, now: now, calendar: calendar)
            check(second.count == 1 && second[0].free == 300, "same-day storage samples are replaced; immediate free is recorded")
            let history = (0..<200).reduce([SpaceSample]()) { previous, offset in
                SpaceHistory.adding(c, to: previous, now: calendar.date(byAdding: .day, value: offset, to: now)!, calendar: calendar)
            }
            check(history.count == 180, "storage history is bounded")
            check(SpaceHistory.adding(DiskCapacity(total: 0, immediateFree: 0, available: 0), to: second) == second, "invalid disk samples are ignored")
            let fm = FileManager.default
            let requestedFixture = fm.homeDirectoryForCurrentUser.appendingPathComponent(".MacSpaceDuplicateTest-\(UUID().uuidString)")
            try fm.createDirectory(at: requestedFixture, withIntermediateDirectories: false)
            let fixture = Scanner.canonical(requestedFixture)
            defer { try? fm.removeItem(at: fixture) }
            let a = fixture.appendingPathComponent("a.bin")
            let b = fixture.appendingPathComponent("b.bin")
            let different = fixture.appendingPathComponent("different.bin")
            let contents = Data(repeating: 65, count: Int(DuplicateFinder.minimumSize))
            try contents.write(to: a); try contents.write(to: b)
            try Data(repeating: 66, count: contents.count).write(to: different)
            var sameSample = contents
            sameSample[200_000] = 88
            try sameSample.write(to: fixture.appendingPathComponent("same-sample.bin"))
            try fm.linkItem(at: a, to: fixture.appendingPathComponent("hard.bin"))
            try fm.createSymbolicLink(at: fixture.appendingPathComponent("link.bin"), withDestinationURL: a)
            let result = try DuplicateFinder.scan(fixture)
            check(result.groups.count == 1 && result.groups[0].files.count == 2, "full hashes distinguish equal-sized files and hard links are counted once")
            check(result.fullHashes == 3, "sampling avoids full reads for obvious nonmatches but cannot confirm a duplicate")
            check(result.groups[0].duplicateBytes == Int64(contents.count), "duplicate logical bytes exclude the first copy")
            check(fm.fileExists(atPath: a.path) && fm.fileExists(atPath: b.path), "duplicate review is read only")
            check(DuplicateFinder.excluded(URL(fileURLWithPath: "/System/Library")), "system locations are excluded")
        }
        do {
            let suite = "MacSpaceTests-\(UUID().uuidString)"
            let defaults = UserDefaults(suiteName: suite)!
            defer { defaults.removePersistentDomain(forName: suite) }
            check(ScanPreferences.threshold(defaults) == 100_000_000, "new installs retain the default threshold")
            ScanPreferences.save(threshold: 500_000_000, defaults: defaults)
            check(ScanPreferences.threshold(defaults) == 500_000_000, "threshold persists")
            defaults.set(-1, forKey: ScanPreferences.thresholdKey)
            check(ScanPreferences.threshold(defaults) == 100_000_000, "invalid threshold falls back safely")
            ScanPreferences.save(categories: [], defaults: defaults)
            check(ScanPreferences.categories(allowed: ["caches"], fallback: ["caches"], defaults: defaults).isEmpty, "explicit empty selection is preserved")
            ScanPreferences.save(categories: ["caches", "unknown"], defaults: defaults)
            check(ScanPreferences.categories(allowed: ["caches"], fallback: [], defaults: defaults) == ["caches"], "obsolete categories are ignored")
            MaintenanceHistory.record(source: "cleanup", moved: 2, failed: 1, estimatedBytes: 8192, defaults: defaults)
            check(MaintenanceHistory.load(defaults).first?.estimatedBytes == 8192, "manual cleanup activity persists")
            MaintenanceHistory.clear(defaults)
            check(MaintenanceHistory.load(defaults).isEmpty, "cleanup activity can be cleared independently")
            let now = Date()
            let events = (0..<120).map { CleanupActivity(id: UUID(), date: now.addingTimeInterval(Double($0)), source: "cleanup", moved: 1, failed: 0, estimatedBytes: 1) }
            check(MaintenanceHistory.adding(events.last!, to: events).count == 100, "cleanup activity is bounded")
            let home = URL(fileURLWithPath: "/Users/Test")
            check(Scanner.personalScanRootAllowed(home.appendingPathComponent("Documents"), home: home), "personal folder allowed")
            check(!Scanner.personalScanRootAllowed(home.appendingPathComponent("Library/CloudStorage"), home: home), "cloud and system library roots blocked")
            check(!Scanner.personalScanRootAllowed(URL(fileURLWithPath: "/System"), home: home), "system root blocked")
            check(Scanner.personalScanRootAllowed(URL(fileURLWithPath: "/Volumes/Media/Files"), home: home), "external drive allowed")
            check(Scanner.unfinished(home.appendingPathComponent("Downloads/video.MOV.download/payload"), root: home), "nested partial download protected")
            check(!Scanner.unfinished(home.appendingPathComponent("Downloads/report.pdf"), root: home), "ordinary file not mistaken for partial download")
        }

        check(AppVersion("v2.3.0")! > AppVersion("2.2.9")!, "semantic update version comparison")
        check(AppVersion("2.3.0-beta") == nil && AppVersion("2.3") == nil, "prerelease and malformed versions rejected")
        let key = Curve25519.Signing.PrivateKey()
        let package = Data("test package".utf8)
        let signature = try key.signature(for: package)
        check(UpdateVerifier.verify(package: package, signature: signature, publicKey: key.publicKey.rawRepresentation), "valid update signature")
        check(!UpdateVerifier.verify(package: Data("tampered".utf8), signature: signature, publicKey: key.publicKey.rawRepresentation), "changed package rejected")
        func asset(_ name: String, _ size: Int) -> [String: Any] {
            ["name": name, "size": size, "digest": "sha256:" + String(repeating: "a", count: 64),
             "browser_download_url": "https://github.com/RomanTheDev-cmd/MacTidy/releases/download/v2.4.0/" + name]
        }
        let release: [String: Any] = ["tag_name": "v2.4.0", "draft": false, "prerelease": false,
                                       "assets": [asset("MacTidy-2.4.0-arm64.pkg", 2_000_000), asset("MacTidy-2.4.0-arm64.pkg.sig", 64)]]
        let releaseData = try JSONSerialization.data(withJSONObject: release)
        check(try AvailableUpdate.parse(releaseData, current: AppVersion("2.3.0")!)?.version == AppVersion("2.4.0"), "signed update selected")
        var renamed = release
        renamed["assets"] = [asset("MacSpace-2.4.0-arm64.pkg", 2_000_000), asset("MacSpace-2.4.0-arm64.pkg.sig", 64)]
        check(try AvailableUpdate.parse(JSONSerialization.data(withJSONObject: renamed), current: AppVersion("2.3.0")!)?.package.name == "MacSpace-2.4.0-arm64.pkg", "renamed signed update selected")
        check(try AvailableUpdate.parse(releaseData, current: AppVersion("2.4.0")!) == nil, "current release is not reinstalled")
        var unsigned = release; unsigned["assets"] = [asset("MacTidy-2.4.0-arm64.pkg", 2_000_000)]
        rejects("unsigned release rejected") { _ = try AvailableUpdate.parse(JSONSerialization.data(withJSONObject: unsigned), current: AppVersion("2.3.0")!) }
        let startupUpdate = UpdateModel(releaseFetcher: { releaseData }, installedVersion: { "2.3.0" })
        await startupUpdate.check(automatic: true)
        check(startupUpdate.shouldOffer && startupUpdate.available?.version == AppVersion("2.4.0"),
              "startup check offers a newer signed release")
        startupUpdate.postpone()
        await startupUpdate.check(automatic: true)
        check(startupUpdate.postponed && !startupUpdate.shouldOffer,
              "later dismisses the offer for this launch")
        await startupUpdate.check()
        check(startupUpdate.available != nil && !startupUpdate.postponed && !startupUpdate.shouldOffer,
              "manual check restores the update action without another startup alert")
        var failFreshCheck = false
        let retryUpdate = UpdateModel(releaseFetcher: {
            if failFreshCheck { throw UpdateError.badResponse }; return releaseData
        }, installedVersion: { "2.3.0" })
        await retryUpdate.check()
        check(retryUpdate.available != nil, "successful check provides the update")
        failFreshCheck = true
        await retryUpdate.check()
        check(retryUpdate.available == nil && !retryUpdate.shouldOffer, "failed recheck clears the stale offer")
        let currentUpdate = UpdateModel(releaseFetcher: { releaseData }, installedVersion: { "2.4.0" })
        await currentUpdate.check(automatic: true)
        check(currentUpdate.available == nil && !currentUpdate.shouldOffer,
              "startup check stays quiet for the installed release")
        let fm = FileManager.default
        let capacity = DiskCapacity.current()!
        let diskURL = fm.homeDirectoryForCurrentUser
        if let systemAvailable = try diskURL.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage {
            let tolerance = max(1_000_000_000, capacity.total / 100)
            check(abs(capacity.available - systemAvailable) < tolerance,
                  "displayed disk availability follows macOS purgeable-aware capacity")
        }
        let parsedDisk = DiskAudit.parse("100\t/System/Volumes/Data\n60\t/System/Volumes/Data/Library\n40\t/System/Volumes/Data/Users\n5\t/System/Volumes/Data/Users/name\n", root: DiskAudit.dataRoot)
        check(parsedDisk.0 == 102_400 && parsedDisk.1.map(\.url.lastPathComponent) == ["Library", "Users"], "disk overview parses only direct children and sorts largest first")
        let partialDisk = DiskAudit.parse("6\t/System/Volumes/Data/Users\n9\t/System/Volumes/Data/Users\n100\t/System/Volumes/Data/Users/child\n4\t/System/Volumes/Data/Library\n", root: DiskAudit.dataRoot)
        check(partialDisk.0 == nil && partialDisk.1.map(\.url.lastPathComponent) == ["Users", "Library"] &&
              partialDisk.1.map(\.bytes) == [9216, 4096], "partial disk report keeps a unique measured row per direct child")
        let storageModel = StorageModel()
        storageModel.hasScanned = true
        storageModel.status = L("s171", 0)
        let completedStatus = storageModel.status
        let completedGeneration = storageModel.generation
        storageModel.cancel()
        check(storageModel.hasScanned && storageModel.status == completedStatus &&
              storageModel.generation == completedGeneration, "closing idle storage preserves completed scan status")
        storageModel.busy = true
        let activeStorageWorker = Task<StorageSnapshot, Error> { StorageSnapshot() }
        storageModel.worker = activeStorageWorker
        storageModel.cancel()
        check(activeStorageWorker.isCancelled && !storageModel.busy && storageModel.worker == nil &&
              storageModel.generation != completedGeneration, "closing active storage cancels its worker and invalidates callbacks")
        let rawRoot = fm.temporaryDirectory.appendingPathComponent("MacTidy-tests-" + UUID().uuidString)
        try fm.createDirectory(at: rawRoot, withIntermediateDirectories: true)
        let root = Scanner.canonical(rawRoot)
        defer { try? fm.removeItem(at: root) }
        check(try CloudLocal.scan(root: root).isEmpty, "ordinary folders are not scanned as iCloud Drive")
        let stoppedHistory = root.appendingPathComponent("isolated-scan-history.json")
        let earlyStop = AntivirusModel(historyURL: stoppedHistory)
        earlyStop.ready = true
        earlyStop.scan()
        earlyStop.stopScan()
        let stopDeadline = Date().addingTimeInterval(3)
        while earlyStop.scanning && Date() < stopDeadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let stoppedRecord = AntivirusEngine.loadHistory(from: stoppedHistory).first
        check(!earlyStop.scanning && stoppedRecord?.outcome == .stopped && stoppedRecord?.scannedFiles == 0,
              "immediate antivirus stop reaches the worker before the engine starts")
        let ordinaryCloudCandidate = CloudLocalFile(url: root.appendingPathComponent("local.bin"), bytes: 8192, stamp: "test")
        rejects("ordinary files cannot use the iCloud local-copy action") {
            try CloudLocal.evict(ordinaryCloudCandidate, root: root) { _ in }
        }
        func write(_ path: String, _ size: Int = 8192) throws {
            let url = root.appendingPathComponent(path)
            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(repeating: 1, count: size).write(to: url)
        }
        try write("appdatahome/Library/Application Support/Vendor/data.bin")
        let appDataHome = root.appendingPathComponent("appdatahome")
        let vendor = appDataHome.appendingPathComponent("Library/Application Support/Vendor")
        let reviewableData = DiskOpportunity(url: vendor, bytes: 8192, kind: .userAppData,
                                             stamp: try Scanner.stamp(Scanner.values(vendor)))
        var movedAppData: [URL] = []
        try DiskAudit.trashAppData(reviewableData, home: appDataHome) { movedAppData.append($0) }
        check(movedAppData == [vendor], "explicitly selected user app data can be validated before Trash")
        try write("appdatahome/Library/Application Support/Vendor/new.bin")
        rejects("changed app data is rejected before Trash") { try DiskAudit.trashAppData(reviewableData, home: appDataHome) { _ in } }
        let protectedData = DiskOpportunity(url: appDataHome.appendingPathComponent("Library/Application Support/com.apple.test"), bytes: 8192, kind: .userAppData, stamp: "test")
        rejects("Apple app data is not offered for direct Trash") { try DiskAudit.trashAppData(protectedData, home: appDataHome) { _ in } }
        let sharedData = DiskOpportunity(url: vendor, bytes: 8192, kind: .sharedAppData, stamp: nil)
        rejects("shared app resources cannot be trashed directly") { try DiskAudit.trashAppData(sharedData, home: appDataHome) { _ in } }
        try write("Library/Arturia/Analog Lab V/content.bin")
        let sharedVendor = root.appendingPathComponent("Library/Arturia/Analog Lab V")
        let eligibleShared = DiskOpportunity(url: sharedVendor, bytes: 8192, kind: .sharedAppData,
                                             stamp: try Scanner.stamp(Scanner.values(sharedVendor)))
        var movedShared: [URL] = []
        try DiskAudit.trashAppData(eligibleShared, home: appDataHome, library: root.appendingPathComponent("Library")) { movedShared.append($0) }
        check(movedShared == [sharedVendor], "individual third-party shared content can be validated before Trash")
        let protectedShared = DiskOpportunity(url: root.appendingPathComponent("Library/Audio/Instrument"), bytes: 8192,
                                              kind: .sharedAppData, stamp: "test")
        rejects("system audio library cannot be offered for direct Trash") {
            try DiskAudit.trashAppData(protectedShared, home: appDataHome, library: root.appendingPathComponent("Library")) { _ in }
        }
        let nestedData = DiskOpportunity(url: vendor.appendingPathComponent("data.bin"), bytes: 8192, kind: .userAppData, stamp: "test")
        rejects("nested app data cannot be trashed by a folder suggestion") { try DiskAudit.trashAppData(nestedData, home: appDataHome) { _ in } }
        for name in ["scan/large.bin", "scan/Library/skip.bin", "scan/.hidden/skip.bin", "scan/sample.app/skip.bin", "scan/nested/second.bin"] { try write(name) }
        try write("scan/small.bin", 10)
        try write("storagehome/Documents/report.pdf")
        try write("storagehome/Downloads/setup.pkg")
        try write("storagehome/Downloads/archive.zip")
        try write("storagehome/Pictures/photo.heic")
        try write("storagehome/Documents/cache.db")
        try write("storagehome/Documents/.secret.key")
        try write("storagehome/Pictures/Family.photoslibrary/internal.jpg")
        let storageHome = root.appendingPathComponent("storagehome")
        try fm.createSymbolicLink(at: storageHome.appendingPathComponent("Documents/outside.pdf"), withDestinationURL: root.appendingPathComponent("scan/large.bin"))
        let excludedReport = storageHome.appendingPathComponent("Documents/report.pdf")
        try write("storagehome/Downloads/video.mp4.download/payload.mp4")
        let filteredStorage = try StorageScanner.scan(home: storageHome, appRoots: [], ownBundleID: nil, excluded: [excludedReport.path])
        check(!filteredStorage.files.contains { $0.entry.url.path == excludedReport.path || $0.entry.url.path.contains(".download/") }, "storage scan respects exclusions and unfinished downloads")
        check(filteredStorage.files.contains { $0.entry.url.lastPathComponent == "cache.db" } &&
              filteredStorage.counts[.installers] == 1 && filteredStorage.counts[.archives] == 1 &&
              filteredStorage.counts[.photos] == 1, "excluding one file preserves its siblings and other categories")
        let excludedDownloads = try StorageScanner.scan(home: storageHome, appRoots: [], ownBundleID: nil,
                                                         excluded: [storageHome.appendingPathComponent("Downloads").path])
        check(!excludedDownloads.files.contains { $0.root.lastPathComponent == "Downloads" }, "excluded storage root is not enumerated")
        let overview = try StorageScanner.scan(home: storageHome, appRoots: [], ownBundleID: nil)
        check(overview.counts[.documents] == 1 && overview.counts[.installers] == 1 && overview.counts[.archives] == 1 && overview.counts[.photos] == 1, "personal file types and packages classified: \(overview.counts), paths: \(overview.files.map(\.id)), skipped: \(overview.skipped)")
        check(!overview.files.contains { $0.entry.url.path.contains("photoslibrary") || $0.entry.url.lastPathComponent == "outside.pdf" || $0.entry.url.lastPathComponent == ".secret.key" }, "protected packages, links and hidden files skipped")
        check(overview.files.contains { $0.kind == .other && $0.entry.url.lastPathComponent == "cache.db" } && StorageKind.other.reviewable && !StorageKind.applications.reviewable, "other personal files are reviewable; apps use their own window")
        let other = overview.files.first { $0.kind == .other }!
        var movedOther: [URL] = []
        let otherResult = StorageScanner.trash([other]) { movedOther.append($0) }
        check(otherResult.removed == [other.id] && movedOther == [other.entry.url], "selected other personal file can be moved to Trash")
        let plans = StoragePlanner.suggest(snapshot: overview, target: 1)
        check(plans.first { $0.kind == .packages }?.files.allSatisfy { $0.kind == .installers || $0.kind == .archives } == true, "package suggestion contains installers and archives only")
        let plannedLarge = StorageFile(entry: Entry(url: other.entry.url, size: 150_000_000, stamp: other.entry.stamp, directory: false), root: other.root, kind: .other, modified: Date().addingTimeInterval(-40 * 86400), created: Date().addingTimeInterval(-40 * 86400), added: nil)
        let largePlans = StoragePlanner.suggest(snapshot: StorageSnapshot(files: [plannedLarge]), target: 100_000_000)
        check(largePlans.first { $0.kind == .largeFiles }?.targetReached == true, "large personal file can meet space target")
        check(largePlans.first { $0.kind == .combined }?.targetReached == true, "combined suggestion can reach space target")
        let freshDownload = StorageFile(entry: plannedLarge.entry, root: storageHome.appendingPathComponent("Downloads"), kind: .other, modified: Date().addingTimeInterval(-40 * 86400), created: Date(), added: Date())
        check(StoragePlanner.suggest(snapshot: StorageSnapshot(files: [freshDownload]), target: 1).first { $0.kind == .oldDownloads } == nil, "recently downloaded old file is not suggested as an old download")
        let document = overview.files.first { $0.kind == .documents }!
        var movedStorage: [URL] = []
        let denied = StorageScanner.trash([document], excluded: [document.id]) { movedStorage.append($0) }
        check(denied.removed.isEmpty && movedStorage.isEmpty, "new exclusion is respected before moving to Trash")
        let planned = StorageScanner.trash([document]) { movedStorage.append($0) }
        check(planned.removed == [document.id] && movedStorage == [document.entry.url], "selected category file validated before cleanup")
        try write("storagehome/Documents/report.pdf", 16_384)
        let changed = StorageScanner.trash([document]) { movedStorage.append($0) }
        check(changed.removed.isEmpty && movedStorage.count == 1, "changed category file rejected before cleanup")
        let scanRoot = root.appendingPathComponent("scan")
        try fm.createSymbolicLink(at: scanRoot.appendingPathComponent("link.bin"), withDestinationURL: scanRoot.appendingPathComponent("large.bin"))
        try write("scan/movie.download/payload.bin")
        try write("scan/Library.photoslibrary/photo.jpg")
        let r = try Scanner.scan(root: scanRoot, caches: false, threshold: 4096)
        check(Set(r.entries.map { $0.url.lastPathComponent }) == ["large.bin", "second.bin"], "recursive scan and excluded paths")
        check(r.entries.reduce(0) { $0 + $1.size } == 16384, "size threshold")
        rejects("missing root is an error") { _ = try Scanner.scan(root: root.appendingPathComponent("missing"), caches: false, threshold: 0) }
        rejects("file cannot be scan root") { _ = try Scanner.scan(root: scanRoot.appendingPathComponent("large.bin"), caches: false, threshold: 0) }
        let alias = root.appendingPathComponent("alias")
        try fm.createSymbolicLink(at: alias, withDestinationURL: scanRoot)
        let aliased = try Scanner.scan(root: alias, caches: false, threshold: 4096)
        check(aliased.entries == r.entries, "canonical results for folder aliases")
        _ = try Cleaner.validate(r.entries[0], root: scanRoot, mode: .large, cacheRoot: root)
        check(Scanner.isInside(root, root: URL(fileURLWithPath: "/")), "root filesystem containment")
        check(!Scanner.isInside(root.appendingPathComponent("scan-other/file"), root: scanRoot), "sibling prefix is outside scan root")
        let original = r.entries.first { $0.url.lastPathComponent == "large.bin" }!
        // Populate Foundation URL cache before modifying the file.
        _ = try original.url.resourceValues(forKeys: Scanner.keys)
        try write("scan/large.bin", 20000)
        rejects("stale cached metadata cannot authorize modified file") { _ = try Cleaner.validate(original, root: scanRoot, mode: .large, cacheRoot: root) }
        let second = r.entries.first { $0.url.lastPathComponent == "second.bin" }!
        try fm.removeItem(at: second.url)
        try fm.createSymbolicLink(at: second.url, withDestinationURL: original.url)
        rejects("replacement symlink is rejected") { _ = try Cleaner.validate(second, root: scanRoot, mode: .large, cacheRoot: root) }
        try write("cache/app/nested/data")
        let cache = root.appendingPathComponent("cache")
        let cached = try Scanner.scan(root: cache, caches: true, threshold: 0).entries[0]
        let appDate = try Scanner.values(cached.url).contentModificationDate!
        try write("cache/app/nested/data", 24000)
        try fm.setAttributes([.modificationDate: appDate], ofItemAtPath: cached.url.path)
        check((try? Cleaner.validate(cached, root: cache, mode: .caches, cacheRoot: cache)) != nil, "cache written to by its app can still be moved")
        try fm.removeItem(at: cached.url)
        try write("cache/app/nested/data")
        rejects("replaced cache folder is rejected") { _ = try Cleaner.validate(cached, root: cache, mode: .caches, cacheRoot: cache) }
        try write("trash/a"); try write("trash/b")
        let trashRoot = root.appendingPathComponent("trash")
        let pending = try Scanner.scan(root: trashRoot, caches: false, threshold: 0).entries
        var called: [String] = []
        let batch = Cleaner.trash(pending, root: trashRoot, mode: .large, cacheRoot: cache) { u in
            called.append(u.lastPathComponent)
            if u.lastPathComponent == "a" { throw CleanerError(message: "Injected failure") }
        }
        check(called.count == 2 && batch.removed.count == 1 && batch.failures.count == 1, "trash continues after individual failure")
        // Test real Trash API only with our own fixture, then restore it immediately.
        var destination: NSURL?
        let testFile = pending[0].url
        try fm.trashItem(at: testFile, resultingItemURL: &destination)
        guard let destination else { throw CleanerError(message: "Trash API returned no restore URL") }
        try fm.moveItem(at: destination as URL, to: testFile)
        check(fm.fileExists(atPath: testFile.path), "real Trash move and restore of generated fixture")
        try write("weekly/fresh.txt", 10); try write("weekly/folder/child", 10); try write("weekly/.hidden", 10)
        let weekly = root.appendingPathComponent("weekly")
        try fm.createSymbolicLink(at: weekly.appendingPathComponent("link"), withDestinationURL: original.url)
        try write("weekly/.localized", 0); try write("weekly/.DS_Store", 10)
        try write("weekly/movie.mp4.crdownload", 10); try write("weekly/page.download/data", 10)
        var recent: [String] = []
        _ = WeeklyCleanup.run(root: weekly) { recent.append($0.lastPathComponent) }
        check(recent.isEmpty, "weekly leaves items changed in the last minutes")
        let later = Date().addingTimeInterval(WeeklyCleanup.recentGrace + 60)
        var moved: [String] = []
        let report = WeeklyCleanup.run(root: weekly, now: later) { moved.append($0.lastPathComponent) }
        check(Set(moved) == ["fresh.txt", "folder", ".hidden", "link"] && report.moved == 4, "weekly includes older files, whole folders, hidden files and links")
        check(!moved.contains(".localized") && !moved.contains(".DS_Store"), "weekly keeps Finder metadata such as .localized")
        check(!moved.contains("movie.mp4.crdownload") && !moved.contains("page.download"), "weekly keeps unfinished downloads")
        check(fm.fileExists(atPath: original.url.path), "weekly does not traverse symlink targets")
        let partial = WeeklyCleanup.run(root: weekly, now: later) { u in if u.lastPathComponent == "folder" { throw CleanerError(message: "Injected failure") } }
        check(partial.moved == 3 && partial.failures.count == 1, "weekly reports partial failures")
        try write("weekly-nested/Partial/movie.crdownload", 10)
        try write("weekly-nested/Recent/movie.mp4", 10)
        try write("weekly-nested/Complete/movie.mp4", 10)
        let nested = root.appendingPathComponent("weekly-nested")
        let oldNested = Date().addingTimeInterval(-3600)
        for path in ["Partial", "Partial/movie.crdownload", "Recent", "Complete", "Complete/movie.mp4"] {
            try fm.setAttributes([.modificationDate: oldNested], ofItemAtPath: nested.appendingPathComponent(path).path)
        }
        var nestedMoves: [String] = []
        _ = WeeklyCleanup.run(root: nested) { nestedMoves.append($0.lastPathComponent) }
        check(nestedMoves == ["Complete"], "weekly keeps folders containing recent files or unfinished downloads")
        try write("weekly-restricted/Folder/child.txt", 10)
        let restrictedRoot = root.appendingPathComponent("weekly-restricted")
        let restrictedFolder = restrictedRoot.appendingPathComponent("Folder")
        try fm.setAttributes([.modificationDate: oldNested, .posixPermissions: 0o000], ofItemAtPath: restrictedFolder.path)
        do {
            defer { try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: restrictedFolder.path) }
            if !fm.isReadableFile(atPath: restrictedFolder.path) {
                let restricted = WeeklyCleanup.run(root: restrictedRoot) { _ in preconditionFailure("Must not move") }
                check(restricted.moved == 0 && restricted.failures.count == 1, "unreadable contents protect the folder")
            }
        }
        let redirected = root.appendingPathComponent("weekly-alias")
        try fm.createSymbolicLink(at: redirected, withDestinationURL: weekly)
        let redirectedReport = WeeklyCleanup.run(root: redirected, now: later) { _ in preconditionFailure("Redirected root must not be cleaned") }
        check(redirectedReport.moved == 0 && redirectedReport.failures.count == 1, "scheduled cleanup refuses redirected roots")
        let missing = WeeklyCleanup.run(root: root.appendingPathComponent("missing")) { _ in preconditionFailure("Must not move") }
        check(missing.moved == 0 && missing.failures.count == 1, "weekly reports inaccessible root")
        let gate = DispatchSemaphore(value: 0)
        let task = Task.detached { blockOn(gate); return try Scanner.scan(root: scanRoot, caches: false, threshold: 0) }
        task.cancel(); gate.signal()
        do { _ = try await task.value; preconditionFailure("Cancellation") } catch is CancellationError { check(true, "scanner observes cancellation directly") }
        let model = Model(); model.enabled = [.large]; model.folder = scanRoot; model.threshold = 0
        model.scan(); model.cancel()
        try await Task.sleep(nanoseconds: 100_000_000)
        check(!model.busy && model.candidates.isEmpty && !model.hasScanned, "cancelled scan cannot publish stale results")
        model.search = "old filter"; model.reset()
        check(model.search.isEmpty && model.completed.isEmpty, "new scan clears filters and prior scope")
        model.cleaning = true; model.scan()
        check(!model.busy, "scan is blocked while trash operation runs")
        let weeklyConfig = WeeklySchedule.configuration(helper: root.appendingPathComponent("Helper With Spaces.app"))
        let calendar = weeklyConfig["StartCalendarInterval"] as? [String: Int]
        check(calendar == ["Weekday": 0, "Hour": 12, "Minute": 0], "weekly launch calendar")
        check(weeklyConfig["RunAtLoad"] as? Bool == true && weeklyConfig["KeepAlive"] == nil, "login checks for a missed run without enabling repeated retries")
        let helperURL = root.appendingPathComponent("Helper With Spaces.app")
        let dailyConfig = WeeklySchedule.configuration(helper: helperURL, cadence: .daily)
        let monthlyConfig = WeeklySchedule.configuration(helper: helperURL, cadence: .monthly)
        var cleanupCalendar = Calendar(identifier: .gregorian)
        cleanupCalendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let dates = ISO8601DateFormatter()
        let start = dates.date(from: "2026-11-19T12:00:00Z")!
        let schedules: [(CleanupCadence, String, String)] = [
            (.daily, "2026-11-20T12:00:00Z", "2026-11-21T12:00:00Z"),
            (.weekly, "2026-11-22T12:00:00Z", "2026-11-29T12:00:00Z"),
            (.monthly, "2026-12-01T12:00:00Z", "2027-01-01T12:00:00Z")
        ]
        for (cadence, first, second) in schedules {
            let next = cadence.nextOccurrence(after: start, calendar: cleanupCalendar)!
            check(next == dates.date(from: first) && cadence.nextOccurrence(after: next, calendar: cleanupCalendar) == dates.date(from: second),
                  "cleanup stays on schedule across consecutive \(cadence.rawValue) runs")
        }
        let legacyWeekly = dates.date(from: "2026-11-22T12:00:00Z")!
        check(WeeklySchedule.scheduledDate(previous: legacyWeekly, cadence: .daily, now: start, calendar: cleanupCalendar) == dates.date(from: "2026-11-20T12:00:00Z") &&
              WeeklySchedule.scheduledDate(previous: legacyWeekly, cadence: .monthly, now: start, calendar: cleanupCalendar) == dates.date(from: "2026-12-01T12:00:00Z"),
              "upgrade replaces an incorrect legacy next date")
        let missedSunday = dates.date(from: "2026-11-15T12:00:00Z")!
        check(WeeklySchedule.scheduledDate(previous: missedSunday, cadence: .weekly, now: start, calendar: cleanupCalendar) == missedSunday &&
              WeeklySchedule.scheduledDate(previous: legacyWeekly, cadence: .weekly, now: start, calendar: cleanupCalendar) == legacyWeekly,
              "upgrade preserves a valid pending occurrence")
        check(dailyConfig["StartCalendarInterval"] as? [String: Int] == ["Hour": 12, "Minute": 0], "daily launch calendar")
        check(monthlyConfig["StartCalendarInterval"] as? [String: Int] == ["Day": 1, "Hour": 12, "Minute": 0], "monthly launch calendar")
        let dueTime = Date()
        let encodedNextRun = try PropertyListEncoder().encode(CleanupNextRun(date: dueTime))
        let decodedNextRun = try PropertyListDecoder().decode(CleanupNextRun.self, from: encodedNextRun)
        check(abs(decodedNextRun.date.timeIntervalSince(dueTime)) < 0.001, "next cleanup date can be saved and restored")
        check(WeeklySchedule.isDue(nextRun: dueTime.addingTimeInterval(-1), now: dueTime), "missed run is due after next login")
        check(!WeeklySchedule.isDue(nextRun: dueTime.addingTimeInterval(1), now: dueTime) && !WeeklySchedule.isDue(nextRun: nil, now: dueTime), "new schedule does not clean up immediately")
        let args = weeklyConfig["ProgramArguments"] as? [String]
        check(args == [helperURL.appendingPathComponent("Contents/MacOS/MacTidyHelper").path, "weekly"] &&
              (dailyConfig["ProgramArguments"] as? [String])?.last == "daily" &&
              (monthlyConfig["ProgramArguments"] as? [String])?.last == "monthly",
              "launchd passes each cadence to the helper and keeps its path as a single argument")
        let now = Date()
        let old = now.addingTimeInterval(-40 * 86400)
        check(Audit.matches(.installers, url: URL(fileURLWithPath: "/a/Install.DMG"), modified: nil, created: nil, added: nil, now: now), "installer extensions are case insensitive")
        check(!Audit.matches(.archives, url: URL(fileURLWithPath: "/a/photo.jpg"), modified: nil, created: nil, added: nil, now: now), "ordinary documents are not archives")
        check(Audit.matches(.oldDownloads, url: original.url, modified: old, created: old, added: old, now: now), "old downloads date rule")
        check(!Audit.matches(.oldDownloads, url: original.url, modified: old, created: old, added: now, now: now), "recently downloaded old file is retained")
        check(!Audit.matches(.logs, url: original.url, modified: now, created: old, added: nil, now: now), "recent logs are retained")
        try write("home/Downloads/installer.dmg")
        try write("home/Downloads/archive.zip")
        try write("home/Downloads/video.mov")
        try write("home/Library/Caches/TestCache/content")
        try write("home/Library/Logs/old.log")
        try write("home/Library/Logs/current.log")
        try write("home/Library/Developer/Xcode/DerivedData/Build/output")
        let home = root.appendingPathComponent("home")
        try fm.setAttributes([.modificationDate: old], ofItemAtPath: home.appendingPathComponent("Library/Logs/old.log").path)
        var config = AuditConfiguration(home: home, folder: home.appendingPathComponent("Downloads"), threshold: 1, categories: Set(CleanupCategory.allCases), now: now)
        let audited = try Audit.scan(config)
        check(!audited.unavailableChosenFolder, "readable chosen folder has no access warning")
        try write("home/Projects/old-install.pkg")
        try write("home/Projects/archive.txz")
        try write("home/Projects/Keep/do-not-show.pkg")
        try write("home/Projects/SyStEm/keep.iso")
        try write("home/Projects/Artwork.PhotosLibrary/original.zip")
        var projectConfig = config
        projectConfig.folder = home.appendingPathComponent("Projects")
        projectConfig.threshold = 10_000_000
        projectConfig.categories = [.installers, .archives]
        projectConfig.excluded = [home.appendingPathComponent("Projects/Keep").path]
        let projects = try Audit.scan(projectConfig)
        check(projects.candidates.contains { $0.entry.url.lastPathComponent == "old-install.pkg" && $0.category == .installers } &&
              projects.candidates.contains { $0.entry.url.lastPathComponent == "archive.txz" && $0.category == .archives },
              "explicit personal folder adds installers and archives independently of large-file threshold")
        check(!projects.candidates.contains { ["keep.iso","original.zip","do-not-show.pkg"].contains($0.entry.url.lastPathComponent) },
              "protected and package folders are not walked even with mixed case")
        projectConfig.folder = home.appendingPathComponent("Downloads/Nested")
        check(Audit.reviewRoots(for: .installers, config: projectConfig).count == 1,
              "chosen folder below Downloads is already covered")
        var inaccessibleConfig = config
        inaccessibleConfig.categories = [.large]
        inaccessibleConfig.folder = root.appendingPathComponent("missing-folder")
        let inaccessibleAudit = try Audit.scan(inaccessibleConfig)
        check(inaccessibleAudit.unavailableChosenFolder && inaccessibleAudit.candidates.isEmpty,
              "inaccessible chosen folder produces an actionable warning")
        check(audited.candidates.filter { $0.entry.url.lastPathComponent == "installer.dmg" }.count == 1, "overlapping categories count a file once")
        check(audited.candidates.first { $0.entry.url.lastPathComponent == "installer.dmg" }?.category == .installers, "installer classification takes priority over large file")
        check(audited.candidates.filter { $0.category == .logs }.map { $0.entry.url.lastPathComponent } == ["old.log"], "only old log files included")
        check(audited.candidates.contains { $0.category == .developer }, "Xcode DerivedData included when requested")
        let cacheItem = audited.candidates.first { $0.category == .caches }!
        let nestedURL = home.appendingPathComponent("Library/Caches/TestCache/content")
        let child = try Scanner.scan(root: nestedURL.deletingLastPathComponent(), caches: false, threshold: 0).entries[0]
        let overlap = Candidate(entry: child, root: nestedURL.deletingLastPathComponent(), mode: .large, category: .large, modified: nil)
        check(Audit.deduplicate([overlap, cacheItem]).count == 1, "parent directory suppresses nested file")
        config.excluded = [nestedURL.path]
        let excludedAudit = try Audit.scan(config)
        check(!excludedAudit.candidates.contains { $0.category == .caches }, "excluded file protects its containing cache folder")
        let dataFile = audited.candidates.first { $0.entry.url.lastPathComponent == "video.mov" }!
        var movedCandidates: [String] = []
        let excludedNow = Audit.trash([cacheItem], excluded: [overlap.id]) { _ in
            preconditionFailure("A directory containing a new exclusion must not be moved")
        }
        check(excludedNow.removed.isEmpty && excludedNow.failures.count == 1, "cleanup rechecks exclusions inside selected folders before moving")
        let movedResult = Audit.trash([dataFile, dataFile]) { movedCandidates.append($0.path) }
        check(movedResult.removed.count == 1 && movedCandidates.count == 1, "mixed cleanup deduplicates selected candidates")
        check(ApplicationScanner.isRare(lastUsed: old, days: 30, now: now), "rare application age filter")
        check(!ApplicationScanner.isRare(lastUsed: nil, days: 30, now: now), "unknown history never implies rarely used")
        check(!ApplicationScanner.isRare(lastUsed: now, days: 90, now: now), "recent app is not rare")
        try write("Apps/Example.app/Contents/MacOS/example")
        let appsRoot = root.appendingPathComponent("Apps")
        let appURL = appsRoot.appendingPathComponent("Example.app")
        let info: [String: Any] = ["CFBundleIdentifier": "test.example", "CFBundleName": "Example", "CFBundlePackageType": "APPL", "CFBundleExecutable": "example"]
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0).write(to: appURL.appendingPathComponent("Contents/Info.plist"))
        let appScan = try ApplicationScanner.scan(roots: [appsRoot], ownBundleID: nil)
        check(appScan.apps.count == 1, "application discovery handles absent own bundle ID")
        let example = appScan.apps[0]
        _ = try ApplicationScanner.validate(example, allowedRoots: [appsRoot], runningPaths: [], ownBundleID: "other.app")
        check(ApplicationScanner.canMoveToTrash(example), "writable app in writable folder is removable")
        try fm.setAttributes([.posixPermissions: 0o555], ofItemAtPath: appURL.path)
        check(ApplicationScanner.canMoveToTrash(example), "read-only app in writable folder remains removable")
        _ = try ApplicationScanner.validate(example, allowedRoots: [appsRoot], runningPaths: [], ownBundleID: nil)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: appURL.path)
        try fm.setAttributes([.posixPermissions: 0o555], ofItemAtPath: appsRoot.path)
        check(!ApplicationScanner.canMoveToTrash(example), "app in read-only folder needs macOS authorization")
        _ = try ApplicationScanner.validate(example, allowedRoots: [appsRoot], runningPaths: [], ownBundleID: nil)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: appsRoot.path)
        let scriptedApp = appsRoot.appendingPathComponent("Script Case.app")
        try fm.createDirectory(at: scriptedApp, withIntermediateDirectories: true)
        let secondScriptedApp = appsRoot.appendingPathComponent("Script Case Two.app")
        try fm.createDirectory(at: secondScriptedApp, withIntermediateDirectories: true)
        let testTrash = root.appendingPathComponent("TestTrash")
        let scriptedMoves = try ApplicationScanner.authorizedMoves([scriptedApp, secondScriptedApp], trash: testTrash)
        let scriptedResult = try ApplicationScanner.performAuthorizedMoves(scriptedMoves, elevated: false)
        check(scriptedResult == Set([scriptedApp.path, secondScriptedApp.path]) &&
              scriptedMoves.allSatisfy { fm.fileExists(atPath: $0.destination.path) },
              "built-in move script handles a selected batch with one authorization")
        let staleApp = appsRoot.appendingPathComponent("Stale.app")
        try fm.createDirectory(at: staleApp, withIntermediateDirectories: true)
        let validMove = try ApplicationScanner.authorizedMoves([staleApp], trash: testTrash)[0]
        let wrongIdentity = ApplicationScanner.AuthorizedMove(source: validMove.source,
                         destination: validMove.destination, identity: "0:0")
        check(try ApplicationScanner.performAuthorizedMoves([wrongIdentity], elevated: false).isEmpty &&
              fm.fileExists(atPath: staleApp.path), "authorized app move rejects a changed item")
        rejects("running app cannot be removed") { _ = try ApplicationScanner.validate(example, allowedRoots: [appsRoot], runningPaths: [example.id], ownBundleID: nil) }
        rejects("app outside allowed roots cannot be removed") { _ = try ApplicationScanner.validate(example, allowedRoots: [root.appendingPathComponent("Elsewhere")], runningPaths: [], ownBundleID: nil) }
        rejects("MacTidy cannot remove itself") { _ = try ApplicationScanner.validate(example, allowedRoots: [appsRoot], runningPaths: [], ownBundleID: "test.example") }
        try write("Apps/Example.app/Contents/MacOS/example", 30000)
        rejects("updated application rejected after scan") { _ = try ApplicationScanner.validate(example, allowedRoots: [appsRoot], runningPaths: [], ownBundleID: nil) }
        let unknownApp = InstalledApplication(url: example.url, name: example.name, bundleID: example.bundleID, lastUsed: nil, entry: example.entry, root: example.root)
        let appModel = ApplicationsModel(); appModel.apps = [unknownApp]; appModel.days = 90
        check(appModel.visible.isEmpty, "unknown app history hidden by default")
        appModel.includeUnknown = true
        check(appModel.visible.count == 1, "unknown history opt-in filter")
        print("\(count) checks passed")
    }
}
