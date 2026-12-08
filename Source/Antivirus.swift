import Foundation
import Combine

struct AntivirusFinding: Identifiable, Hashable {
    var id: String { path + "\u{0}" + signature }
    let path: String
    let signature: String
    let stamp: String?
    let removable: Bool
}

struct AntivirusScanResult {
    let findings: [AntivirusFinding]
    let completed: Bool
    let cancelled: Bool
    let scannedFiles: Int
    let estimatedFiles: Int
    var skippedLocations = 0

    // ClamAV returns 0 (clean), 1 (findings), or 2 (error). A zero exit status
    // alone does not prove coverage: the engine can skip paths and still exit 0.
    static func isCompleted(status: Int32, scannedFiles: Int, skippedLocations: Int = 0) -> Bool {
        (status == 0 || status == 1) && scannedFiles > 0 && skippedLocations == 0
    }
}

struct AntivirusScanProgress {
    enum Phase: Equatable { case counting, scanning }
    let phase: Phase
    let countedFiles: Int
    let scannedFiles: Int
    let estimatedFiles: Int
    let foundThreats: Int

    static func estimatedSecondsRemaining(scanned: Int, total: Int, elapsed: TimeInterval) -> TimeInterval? {
        // Early samples are dominated by startup work and large files; avoid displaying wild estimates.
        guard scanned >= 1_000, total > scanned, elapsed >= 30 else { return nil }
        let estimate = elapsed * Double(total - scanned) / Double(scanned)
        return estimate.isFinite && estimate < 7 * 24 * 3600 ? estimate : nil
    }
}

enum AntivirusUpdatePolicy {
    // Retry transient connection and mirror failures soon, then back off to avoid hammering the server.
    static func retryDelay(after failures: Int) -> UInt64 {
        let seconds: [UInt64] = [3, 10, 30, 60, 300]
        return seconds[min(max(failures - 1, 0), seconds.count - 1)] * 1_000_000_000
    }
}

struct AntivirusHistoryFinding: Codable, Hashable {
    let path: String
    let signature: String
}

struct AntivirusScanRecord: Codable, Identifiable {
    enum Outcome: String, Codable { case finished, stopped, partial, failed }
    let id: UUID
    let startedAt: Date
    let finishedAt: Date
    let scannedFiles: Int
    let outcome: Outcome
    let findings: [AntivirusHistoryFinding]
    // Optional for records written before scoped scans and coverage reporting.
    var skippedLocations: Int? = nil
    var scopePath: String? = nil
}

enum AntivirusScanLine {
    static func parse(_ line: String) -> (path: String, signature: String?)? {
        guard let separator = line.range(of: ": ", options: .backwards) else { return nil }
        let path = String(line[..<separator.lowerBound])
        let result = String(line[separator.upperBound...])
        guard path.hasPrefix("/") else { return nil }
        if result == "OK" { return (path, nil) }
        if result.hasSuffix(" FOUND") && !result.hasPrefix("Heuristics.Limits.Exceeded") {
            return (path, String(result.dropLast(" FOUND".count)))
        }
        return nil
    }

    static func isSkippedLocation(_ line: String) -> Bool {
        if line.hasPrefix("WARNING: Can't open file /") || line.hasPrefix("WARNING: Can't open directory /") { return true }
        guard line.hasPrefix("/"), let separator = line.range(of: ": ", options: .backwards) else { return false }
        let result = line[separator.upperBound...]
        return result == "Can't open directory." || result == "Access denied" || result.hasSuffix(" ERROR") ||
               (result.hasPrefix("Heuristics.Limits.Exceeded") && result.hasSuffix(" FOUND"))
    }
}

final class AntivirusScanControl {
    private let lock = NSLock()
    private var stopped = false
    private var process: Process?

    var isStopped: Bool { lock.lock(); defer { lock.unlock() }; return stopped }

    func attach(_ process: Process) {
        lock.lock(); self.process = process; let shouldStop = stopped; lock.unlock()
        if shouldStop && process.isRunning { process.terminate() }
    }

    func stop() {
        lock.lock(); stopped = true; let current = process; lock.unlock()
        if let current, current.isRunning { current.terminate() }
    }
}

enum AntivirusError: LocalizedError {
    case engineMissing
    case command(String)
    case definitionsMissing
    case protectedFile
    case scanFolderUnavailable

    var errorDescription: String? {
        switch self {
        case .engineMissing: return L("s278")
        case .command: return L("s280")
        case .definitionsMissing: return L("s279")
        case .protectedFile: return L("s290")
        case .scanFolderUnavailable: return L("avFolderUnavailable")
        }
    }
}

enum AntivirusEngine {
    // The ClamAV engine is included in the MacSpace application bundle.
    static let release = "1.5.4"
    private static let scanLock = NSLock()
    private static var activeScan: AntivirusScanControl?
    static var engine: URL { Bundle.main.resourceURL!.appendingPathComponent("ClamAV", isDirectory: true) }

    static var support: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/MacTidy/Antivirus", isDirectory: true)
    }
    static var database: URL { support.appendingPathComponent("Database", isDirectory: true) }
    static var config: URL { support.appendingPathComponent("freshclam.conf") }
    static var certificates: URL { engine.appendingPathComponent("etc/certs", isDirectory: true) }
    static var scanner: URL { engine.appendingPathComponent("bin/clamscan") }
    static var updater: URL { engine.appendingPathComponent("bin/freshclam") }
    static var historyURL: URL { support.appendingPathComponent("scan-history.json") }

    static func loadHistory(from url: URL) -> [AntivirusScanRecord] {
        guard let data = try? Data(contentsOf: url),
              let records = try? JSONDecoder().decode([AntivirusScanRecord].self, from: data) else { return [] }
        return Array(records.prefix(20))
    }

    static func saveHistory(_ records: [AntivirusScanRecord], to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(Array(records.prefix(20))).write(to: url, options: .atomic)
    }

    // The app delegate uses this to stop the child process when MacSpace quits.
    static func cancelActiveScan() {
        scanLock.lock(); let scan = activeScan; scanLock.unlock()
        scan?.stop()
    }

    static func updateDefinitions() throws -> String {
        guard FileManager.default.isExecutableFile(atPath: scanner.path),
              FileManager.default.isExecutableFile(atPath: updater.path) else { throw AntivirusError.engineMissing }
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: database, withIntermediateDirectories: true)
        let configText = "DatabaseDirectory \(database.path)\nDatabaseMirror database.clamav.net\nCVDCertsDirectory \(certificates.path)\n"
        try configText.write(to: config, atomically: true, encoding: .utf8)
        let result = try run(updater, ["--config-file=\(config.path)", "--cvdcertsdir=\(certificates.path)", "--stdout"])
        guard result.status == 0 else { throw AntivirusError.command(result.output.isEmpty ? "ClamAV could not update its virus definitions." : result.output) }
        guard hasDefinitions else { throw AntivirusError.definitionsMissing }
        return result.output.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static var hasDefinitions: Bool {
        return hasCompleteDefinitions(usableDefinitionFiles())
    }

    static func usableDefinitionFiles(in directory: URL = database) -> [URL] {
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey]
        let files = (try? FileManager.default.contentsOfDirectory(at: directory,
            includingPropertiesForKeys: Array(keys), options: [.skipsHiddenFiles])) ?? []
        return files.filter { url in
            guard ["cvd", "cld"].contains(url.pathExtension.lowercased()),
                  ["main", "daily", "bytecode"].contains(url.deletingPathExtension().lastPathComponent.lowercased()),
                  let values = try? url.resourceValues(forKeys: keys) else { return false }
            // A complete-looking set of zero-byte files or aliases is not a ready database.
            return values.isRegularFile == true && values.isSymbolicLink != true && (values.fileSize ?? 0) > 0
        }
    }

    static func hasCompleteDefinitions(_ files: [URL]) -> Bool {
        let present = Set(files.filter { ["cvd", "cld"].contains($0.pathExtension.lowercased()) }
            .map { $0.deletingPathExtension().lastPathComponent.lowercased() })
        return ["main", "daily", "bytecode"].allSatisfy { present.contains($0) }
    }

    static func scanComputer(control: AntivirusScanControl, folder: URL? = nil,
                             onProgress: @escaping (AntivirusScanProgress) -> Void,
                             onFinding: @escaping (AntivirusFinding) -> Void) throws -> AntivirusScanResult {
        scanLock.lock(); activeScan = control; scanLock.unlock()
        defer {
            scanLock.lock(); if activeScan === control { activeScan = nil }; scanLock.unlock()
        }
        if control.isStopped {
            return AntivirusScanResult(findings: [], completed: false, cancelled: true, scannedFiles: 0, estimatedFiles: 0)
        }
        guard FileManager.default.isExecutableFile(atPath: scanner.path) else { throw AntivirusError.engineMissing }
        guard hasDefinitions else { throw AntivirusError.definitionsMissing }
        let targets = try scanTargets(folder: folder)
        let estimatedFiles = countScannableFiles(targets: targets, control: control, onProgress: onProgress)
        if control.isStopped {
            return AntivirusScanResult(findings: [], completed: false, cancelled: true, scannedFiles: 0, estimatedFiles: estimatedFiles)
        }
        var scannedFiles = 0
        var skippedLocations = 0
        var completed = true
        var findings: [AntivirusFinding] = []
        var findingIDs: Set<String> = []
        var lastReport = Date.distantPast
        func handle(_ line: String) {
            let line = line.hasSuffix("\r") ? String(line.dropLast()) : line
            if AntivirusScanLine.isSkippedLocation(line) { skippedLocations += 1 }
            guard let parsed = AntivirusScanLine.parse(line) else { return }
            scannedFiles += 1
            if let signature = parsed.signature {
                let url = URL(fileURLWithPath: parsed.path)
                if !isCloudPath(url) {
                    let values = try? Scanner.values(url)
                    let stamp = values.flatMap { try? Scanner.stamp($0) }
                    let finding = AntivirusFinding(path: parsed.path, signature: signature, stamp: stamp,
                                                   removable: isRemovableCandidate(url, values: values) && stamp != nil)
                    if findingIDs.insert(finding.id).inserted {
                        findings.append(finding)
                        onFinding(finding)
                    }
                }
            }
            if Date().timeIntervalSince(lastReport) >= 0.5 || scannedFiles == 1 {
                lastReport = Date()
                onProgress(AntivirusScanProgress(phase: .scanning, countedFiles: estimatedFiles,
                                                scannedFiles: scannedFiles, estimatedFiles: estimatedFiles,
                                                foundThreats: findings.count))
            }
        }
        // The startup disk and each connected external drive are scanned by separate clamscan runs,
        // because the startup disk run must skip /Volumes while a drive run starts inside it.
        for target in targets {
            if control.isStopped { break }
            let process = Process()
            let pipe = Pipe()
            process.executableURL = scanner
            process.arguments = ["--recursive", "--no-summary", "--stdout", "--alert-exceeds-max=yes", "--database=\(database.path)"]
                + scanExclusions(target.excluded) + [target.root.path]
            process.environment = ProcessInfo.processInfo.environment.merging(["CVD_CERTS_DIR": certificates.path]) { _, new in new }
            process.standardOutput = pipe
            process.standardError = pipe
            do { try process.run() } catch {
                if targets.count == 1 || target.root.path == "/" { throw AntivirusError.command(error.localizedDescription) }
                completed = false; skippedLocations += 1; continue
            }
            control.attach(process)
            let scannedBefore = scannedFiles
            let skippedBefore = skippedLocations
            var pending = Data()
            while true {
                let chunk = pipe.fileHandleForReading.availableData
                if chunk.isEmpty { break }
                pending.append(chunk)
                while let newline = pending.firstIndex(of: 10) {
                    let line = String(decoding: pending[..<newline], as: UTF8.self)
                    pending.removeSubrange(...newline)
                    handle(line)
                }
            }
            if !pending.isEmpty { handle(String(decoding: pending, as: UTF8.self)) }
            process.waitUntilExit()
            if !AntivirusScanResult.isCompleted(status: process.terminationStatus,
                scannedFiles: scannedFiles - scannedBefore, skippedLocations: skippedLocations - skippedBefore) {
                completed = false
            }
        }
        onProgress(AntivirusScanProgress(phase: .scanning, countedFiles: estimatedFiles,
                                        scannedFiles: scannedFiles, estimatedFiles: estimatedFiles,
                                        foundThreats: findings.count))
        return AntivirusScanResult(findings: findings, completed: completed && !control.isStopped,
                                   cancelled: control.isStopped, scannedFiles: scannedFiles, estimatedFiles: estimatedFiles,
                                   skippedLocations: skippedLocations)
    }

    private static func countScannableFiles(targets: [(root: URL, excluded: [String])], control: AntivirusScanControl,
                                            onProgress: (AntivirusScanProgress) -> Void) -> Int {
        let keys: [URLResourceKey] = [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey]
        var count = 0
        var lastReport = Date.distantPast
        for target in targets {
            guard let enumerator = FileManager.default.enumerator(at: target.root, includingPropertiesForKeys: keys,
                                                                   errorHandler: { _, _ in true }) else { continue }
            for case let url as URL in enumerator {
                if control.isStopped { break }
                let path = url.standardizedFileURL.path
                if target.excluded.contains(where: { path == $0 || path.hasPrefix($0 + "/") }) {
                    enumerator.skipDescendants(); continue
                }
                guard let values = try? url.resourceValues(forKeys: Set(keys)) else { continue }
                if values.isSymbolicLink == true { enumerator.skipDescendants(); continue }
                if values.isRegularFile == true { count += 1 }
                if Date().timeIntervalSince(lastReport) >= 0.5 {
                    lastReport = Date()
                    onProgress(AntivirusScanProgress(phase: .counting, countedFiles: count,
                                                    scannedFiles: 0, estimatedFiles: 0, foundThreats: 0))
                }
            }
        }
        onProgress(AntivirusScanProgress(phase: .counting, countedFiles: count,
                                        scannedFiles: 0, estimatedFiles: 0, foundThreats: 0))
        return count
    }

    private static func scanTargets(folder: URL?) throws -> [(root: URL, excluded: [String])] {
        guard let folder else {
            return [(URL(fileURLWithPath: "/", isDirectory: true), scanExcludedPaths)] +
                   externalDrives().map { ($0, []) }
        }
        let root = try validatedScanFolder(folder)
        return [(root, scanExcludedPaths.filter { $0 != "/Volumes" })]
    }

    static func validatedScanFolder(_ folder: URL) throws -> URL {
        guard folder.isFileURL else { throw AntivirusError.scanFolderUnavailable }
        let path = folder.standardizedFileURL
        let root = Scanner.canonical(path)
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isSymbolicLinkKey, .volumeIsLocalKey, .isUbiquitousItemKey]
        let forbidden = scanExcludedPaths.filter { $0 != "/Volumes" } + ["/Volumes/.timemachine"]
        guard root.path != "/", root.path != "/Volumes", path.path == root.path,
              !isCloudPath(root),
              !forbidden.contains(where: { root.path == $0 || root.path.hasPrefix($0 + "/") }),
              let values = try? root.resourceValues(forKeys: keys), values.isDirectory == true,
              values.isSymbolicLink != true, values.isUbiquitousItem != true, values.volumeIsLocal == true else {
            throw AntivirusError.scanFolderUnavailable
        }
        return root
    }

    /// Connected flash drives and external disks. Network shares and Time Machine backup disks are left out:
    /// they are slow to read and can hold many copies of the same files.
    static func externalDrives(fileManager: FileManager = .default) -> [URL] {
        let keys: [URLResourceKey] = [.volumeIsLocalKey, .volumeIsBrowsableKey]
        let volumes = fileManager.mountedVolumeURLs(includingResourceValuesForKeys: keys, options: [.skipHiddenVolumes]) ?? []
        return volumes.filter { url in
            guard url.standardizedFileURL.path.hasPrefix("/Volumes/"),
                  let values = try? url.resourceValues(forKeys: Set(keys)),
                  values.volumeIsLocal == true, values.volumeIsBrowsable != false else { return false }
            return !isTimeMachineDrive(url, fileManager: fileManager)
        }
    }

    static func isTimeMachineDrive(_ url: URL, fileManager: FileManager = .default) -> Bool {
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isSymbolicLinkKey]
        let items = (try? fileManager.contentsOfDirectory(at: url, includingPropertiesForKeys: Array(keys))) ?? []
        return items.contains { item in
            let name = item.lastPathComponent
            guard name == "Backups.backupdb" ||
                    name.range(of: #"^\d{4}-\d{2}-\d{2}-\d{6}\.(backup|previous|inprogress)$"#,
                               options: .regularExpression) != nil else { return false }
            guard let metadata = try? item.resourceValues(forKeys: keys) else { return false }
            return metadata.isDirectory == true && metadata.isSymbolicLink != true
        }
    }

    static func moveToTrash(_ finding: AntivirusFinding) throws {
        let url = URL(fileURLWithPath: finding.path)
        guard finding.removable, let stamp = finding.stamp,
              isRemovableCandidate(url, values: try? Scanner.values(url)) else { throw AntivirusError.protectedFile }
        let entry = Entry(url: url, size: 0, stamp: stamp, directory: false)
        let validated = try Cleaner.validate(entry, root: URL(fileURLWithPath: "/"), mode: .large, cacheRoot: URL(fileURLWithPath: "/Library/Caches"))
        try FileManager.default.trashItem(at: validated, resultingItemURL: nil)
    }

    private static var cloudRoots: [URL] {
        let library = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library", isDirectory: true)
        return [library.appendingPathComponent("Mobile Documents", isDirectory: true),
                library.appendingPathComponent("CloudStorage", isDirectory: true)]
    }
    private static func isCloudPath(_ url: URL) -> Bool {
        let path = url.standardizedFileURL.path
        let roots = cloudRoots.map(\.path) + cloudRoots.map { "/System/Volumes/Data" + $0.path }
        return roots.contains { path == $0 || path.hasPrefix($0 + "/") }
    }
    private static func regexEscaped(_ value: String) -> String {
        let meta = CharacterSet(charactersIn: "\\.^$|?*+()[]{}")
        return value.unicodeScalars.map { meta.contains($0) ? "\\" + String($0) : String($0) }.joined()
    }
    private static var scanExcludedPaths: [String] {
        cloudRoots.map(\.path) + ["/System/Volumes/Data", "/Volumes", "/dev", database.path,
                                  Bundle.main.bundleURL.standardizedFileURL.path]
    }
    private static func scanExclusions(_ paths: [String]) -> [String] {
        guard !paths.isEmpty else { return [] }
        let pattern = "^(" + paths.map { regexEscaped($0) }.joined(separator: "|") + ")(/|$)"
        return ["--exclude-dir=\(pattern)"]
    }
    private static func isRemovableCandidate(_ url: URL, values: URLResourceValues?) -> Bool {
        let path = url.standardizedFileURL.path
        let resolvedPath = Scanner.canonical(url).path
        let protectedPrefixes = ["/System/", "/System/Volumes/Data/System/", "/usr/", "/System/Volumes/Data/usr/",
                                 "/bin/", "/System/Volumes/Data/bin/", "/sbin/", "/System/Volumes/Data/sbin/",
                                 "/private/etc/", "/System/Volumes/Data/private/etc/", "/private/var/db/", "/System/Volumes/Data/private/var/db/",
                                 Bundle.main.bundleURL.standardizedFileURL.path + "/"]
        guard path.hasPrefix("/"), !isCloudPath(url), !isCloudPath(URL(fileURLWithPath: resolvedPath)),
              !protectedPrefixes.contains(where: { path.hasPrefix($0) || resolvedPath.hasPrefix($0) }),
              values?.isRegularFile == true, values?.isSymbolicLink != true, values?.isUbiquitousItem != true else { return false }
        return true
    }

    private static func run(_ executable: URL, _ arguments: [String]) throws -> (status: Int32, output: String) {
        let process = Process()
        let pipe = Pipe()
        process.executableURL = executable
        process.arguments = arguments
        process.environment = ProcessInfo.processInfo.environment.merging(["CVD_CERTS_DIR": certificates.path]) { _, new in new }
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { throw AntivirusError.command(error.localizedDescription) }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, String(decoding: data, as: UTF8.self))
    }
}

@MainActor final class AntivirusModel: ObservableObject {
    // FreshClam applies small database patches after its first download. Keep
    // checking while the app is open without polling Talos on every UI refresh.
    private static let updateInterval: UInt64 = 2 * 60 * 60 * 1_000_000_000
    private static let scanRetryInterval: UInt64 = 5 * 60 * 1_000_000_000
    @Published var updating = false
    @Published var scanning = false
    @Published var ready = false
    @Published var status = L("s257")
    @Published var lastUpdated: Date?
    @Published var findings: [AntivirusFinding] = []
    @Published var history: [AntivirusScanRecord]
    @Published var historyExpanded = false
    @Published var scanPhase: AntivirusScanProgress.Phase = .counting
    @Published var countedFiles = 0
    @Published var scannedFiles = 0
    @Published var estimatedFiles = 0
    @Published var elapsedSeconds: TimeInterval = 0
    @Published var scanElapsedSeconds: TimeInterval = 0
    @Published var stopping = false
    @Published private(set) var lastOutcome: AntivirusScanRecord.Outcome?
    @Published private(set) var scanFolder: URL?
    @Published var pendingRemoval: AntivirusFinding?
    @Published var error: String?
    private let definitionUpdater: () throws -> String
    private let historyURL: URL
    private var scanControl: AntivirusScanControl?
    private var scanID: UUID?
    private var scanBeganAt: Date?
    private var elapsedTask: Task<Void, Never>?

    init(definitionUpdater: @escaping () throws -> String = AntivirusEngine.updateDefinitions,
         historyURL: URL = AntivirusEngine.historyURL) {
        self.definitionUpdater = definitionUpdater
        self.historyURL = historyURL
        history = AntivirusEngine.loadHistory(from: historyURL)
        ready = FileManager.default.isExecutableFile(atPath: AntivirusEngine.scanner.path) && AntivirusEngine.hasDefinitions
        let files = AntivirusEngine.usableDefinitionFiles()
        if let date = files.compactMap({ try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate }).max() {
            lastUpdated = date
        }
    }

    func maintainDefinitions() async {
        var failures = 0
        while !Task.isCancelled {
            let delay: UInt64
            if scanning {
                delay = Self.scanRetryInterval
            } else {
                let cycle = await refreshCycle(failures: failures)
                failures = cycle.failures
                delay = cycle.delay
            }
            do {
                try await Task.sleep(nanoseconds: delay)
            } catch { return }
        }
    }

    func refreshCycle(failures: Int) async -> (delay: UInt64, failures: Int) {
        if await updateDefinitions() { return (Self.updateInterval, 0) }
        let nextFailures = failures + 1
        return (AntivirusUpdatePolicy.retryDelay(after: nextFailures), nextFailures)
    }

    @discardableResult func updateDefinitions() async -> Bool {
        guard !updating, !scanning else { return false }
        updating = true
        error = nil
        status = L("s257")
        do {
            _ = try await Task.detached(priority: .utility) { [definitionUpdater] in
                try definitionUpdater()
            }.value
            ready = true
            lastUpdated = Date()
            status = L("s258")
            updating = false
            return true
        } catch {
            ready = FileManager.default.isExecutableFile(atPath: AntivirusEngine.scanner.path) && AntivirusEngine.hasDefinitions
            status = ready ? L("s317") : L("s318")
            NSLog("MacSpace definition update will retry: %@", error.localizedDescription)
            updating = false
            return false
        }
    }

    func scan(folder: URL? = nil) {
        guard ready, !updating, !scanning else { return }
        let scope: URL?
        do { scope = try folder.map(AntivirusEngine.validatedScanFolder) }
        catch { self.error = error.localizedDescription; return }
        scanFolder = scope
        lastOutcome = nil
        let id = UUID()
        let startedAt = Date()
        let control = AntivirusScanControl()
        scanControl = control
        scanID = id
        scanning = true
        stopping = false
        scanPhase = .counting
        countedFiles = 0
        scannedFiles = 0
        estimatedFiles = 0
        elapsedSeconds = 0
        scanElapsedSeconds = 0
        scanBeganAt = nil
        findings = []
        error = nil
        status = L("s261")
        elapsedTask?.cancel()
        elapsedTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                guard let self, self.scanID == id, self.scanning else { return }
                self.elapsedSeconds = Date().timeIntervalSince(startedAt)
                if let scanBeganAt = self.scanBeganAt {
                    self.scanElapsedSeconds = Date().timeIntervalSince(scanBeganAt)
                }
            }
        }
        Task { [self] in
            do {
                let result = try await Task.detached(priority: .userInitiated) { [weak self] in
                    try AntivirusEngine.scanComputer(control: control, folder: scope, onProgress: { progress in
                        Task { @MainActor [weak self] in
                            guard let self, self.scanID == id else { return }
                            if progress.phase == .scanning && self.scanBeganAt == nil {
                                self.scanBeganAt = Date()
                            }
                            self.scanPhase = progress.phase
                            self.countedFiles = progress.countedFiles
                            self.scannedFiles = max(self.scannedFiles, progress.scannedFiles)
                            self.estimatedFiles = progress.estimatedFiles
                        }
                    }, onFinding: { finding in
                        Task { @MainActor [weak self] in
                            guard let self, self.scanID == id else { return }
                            self.findings.append(finding)
                        }
                    })
                }.value
                guard scanID == id else { return }
                findings = result.findings
                scannedFiles = result.scannedFiles
                estimatedFiles = result.estimatedFiles
                let outcome: AntivirusScanRecord.Outcome
                if result.cancelled || control.isStopped {
                    outcome = .stopped
                    status = L("s300")
                } else if result.completed {
                    outcome = .finished
                    status = result.findings.isEmpty ? L("s262") : L("s263", result.findings.count)
                } else if result.scannedFiles > 0 {
                    outcome = .partial
                    status = L("s264")
                } else {
                    outcome = .failed
                    status = L("avNoFilesChecked")
                }
                if outcome != .stopped, result.skippedLocations > 0 {
                    status += " " + L("avSkipped", result.skippedLocations)
                }
                lastOutcome = outcome
                saveRecord(startedAt: startedAt, scanned: result.scannedFiles, findings: result.findings,
                           outcome: outcome, skipped: result.skippedLocations, scope: scope)
            } catch {
                guard scanID == id else { return }
                self.error = error.localizedDescription
                status = L("s264")
                lastOutcome = .failed
                saveRecord(startedAt: startedAt, scanned: scannedFiles, findings: findings,
                           outcome: .failed, skipped: nil, scope: scope)
            }
            elapsedTask?.cancel()
            elapsedSeconds = Date().timeIntervalSince(startedAt)
            if let scanBeganAt { scanElapsedSeconds = Date().timeIntervalSince(scanBeganAt) }
            scanBeganAt = nil
            scanID = nil
            scanControl = nil
            stopping = false
            scanning = false
        }
    }

    func stopScan() {
        guard scanning, !stopping else { return }
        stopping = true
        status = L("s299")
        scanControl?.stop()
    }

    private func saveRecord(startedAt: Date, scanned: Int, findings: [AntivirusFinding],
                            outcome: AntivirusScanRecord.Outcome, skipped: Int?, scope: URL?) {
        let record = AntivirusScanRecord(id: UUID(), startedAt: startedAt, finishedAt: Date(),
                                         scannedFiles: scanned, outcome: outcome,
                                         findings: findings.map { AntivirusHistoryFinding(path: $0.path, signature: $0.signature) },
                                         skippedLocations: skipped, scopePath: scope?.path)
        history.insert(record, at: 0)
        if history.count > 20 { history = Array(history.prefix(20)) }
        do { try AntivirusEngine.saveHistory(history, to: historyURL) }
        catch { self.error = L("s308") }
    }

    func requestRemoval(_ finding: AntivirusFinding) {
        guard finding.removable, !scanning, !updating else { return }
        pendingRemoval = finding
    }

    func confirmRemoval() {
        guard let finding = pendingRemoval, finding.removable else { pendingRemoval = nil; return }
        pendingRemoval = nil
        error = nil
        Task {
            do {
                try await Task.detached(priority: .utility) { try AntivirusEngine.moveToTrash(finding) }.value
                findings.removeAll { $0.id == finding.id }
                status = L("s284")
            } catch {
                self.error = L("s285", error.localizedDescription)
            }
        }
    }
}
