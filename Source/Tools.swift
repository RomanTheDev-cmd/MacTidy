import Foundation
import CryptoKit
import SwiftUI
import AppKit

// History contains only the startup volume's numeric capacity, never file paths.
struct SpaceSample: Codable, Identifiable, Equatable, Sendable {
    var id: Date { day }
    let day: Date
    let total: Int64
    let free: Int64
}

enum SpaceHistory {
    static let key = "MacSpace.storageHistory.v1"
    static let defaultStore: UserDefaults = {
        #if TESTING
        return UserDefaults(suiteName: "MacSpace.SpaceHistory.Tests.\(UUID().uuidString)")!
        #else
        return .standard
        #endif
    }()
    static let limit = 180
    static func adding(_ capacity: DiskCapacity, to samples: [SpaceSample], now: Date = Date(), calendar: Calendar = .current) -> [SpaceSample] {
        guard capacity.total > 0 else { return samples }
        let day = calendar.startOfDay(for: now)
        let sample = SpaceSample(day: day, total: capacity.total, free: capacity.immediateFree)
        return Array((samples.filter { !calendar.isDate($0.day, inSameDayAs: day) } + [sample])
            .sorted { $0.day < $1.day }.suffix(limit))
    }
    static func load(_ defaults: UserDefaults = defaultStore) -> [SpaceSample] {
        guard let data = defaults.data(forKey: key),
              let samples = try? JSONDecoder().decode([SpaceSample].self, from: data) else { return [] }
        return Array(samples.filter { $0.total > 0 && $0.free >= 0 && $0.free <= $0.total }.sorted { $0.day < $1.day }.suffix(limit))
    }
    static func record(_ capacity: DiskCapacity, defaults: UserDefaults = defaultStore) {
        guard capacity.total > 0 else { return }
        let previous = load(defaults)
        let next = adding(capacity, to: previous)
        guard previous != next else { return }
        if let data = try? JSONEncoder().encode(next) { defaults.set(data, forKey: key) }
    }
}

struct DuplicateGroup: Identifiable, Sendable {
    let id: String
    let size: Int64
    let files: [URL]
    // Logical file bytes, not a promise of physical APFS space savings.
    var duplicateBytes: Int64 { size.multipliedReportingOverflow(by: Int64(max(0, files.count - 1))).overflow ? Int64.max : size * Int64(max(0, files.count - 1)) }
}
struct DuplicateReport: Sendable {
    var groups: [DuplicateGroup] = []
    var examined = 0
    var skipped = 0
    var limited = false
    var fullHashes = 0
}

enum DuplicateFinder {
    struct Item: Sendable {
        let url: URL
        let stamp: String
        let identity: String
        let size: Int64
    }
    static let minimumSize: Int64 = 1_048_576
    static let itemLimit = 100_000
    static let keys: Set<URLResourceKey> = Scanner.keys.union([.volumeIdentifierKey, .isPackageKey])
    static func excluded(_ url: URL, home: URL = FileManager.default.homeDirectoryForCurrentUser) -> Bool {
        let path = url.standardizedFileURL.path
        let blocked = ["/System", "/Library", "/private", "/usr", "/bin", "/sbin", "/dev", "/Applications", "/Network", "/Volumes/.timemachine", home.appendingPathComponent("Library").path, home.appendingPathComponent(".Trash").path]
        return path == "/" || blocked.contains { path == $0 || path.hasPrefix($0 + "/") }
    }
    static func metadata(_ url: URL) throws -> Item? {
        let v = try URL(fileURLWithPath: url.path).resourceValues(forKeys: keys)
        guard v.isRegularFile == true, v.isSymbolicLink != true, v.isUbiquitousItem != true,
              let size = v.fileSize, Int64(size) >= minimumSize,
              let fileID = v.fileResourceIdentifier, let volumeID = v.volumeIdentifier else { return nil }
        return Item(url: url, stamp: try Scanner.stamp(v), identity: "\(volumeID)|\(fileID)", size: Int64(size))
    }
    private static func unchanged(_ item: Item) throws -> Bool {
        guard !excluded(item.url), try FolderGrowth.firstSymlink(item.url) == nil,
              let current = try metadata(item.url) else { return false }
        return current.stamp == item.stamp && current.identity == item.identity
    }
    static func hash(_ item: Item, sampled: Bool = false) throws -> String? {
        try Task.checkCancellation()
        guard try unchanged(item) else { return nil }
        let handle = try FileHandle(forReadingFrom: item.url)
        defer { try? handle.close() }
        var digest = SHA256()
        if sampled {
            // A sample is only a negative filter. A positive result always requires the full hash.
            let window = 65_536
            let offsets = [0, (item.size - Int64(window)) / 2, item.size - Int64(window)]
            for offset in offsets {
                try Task.checkCancellation()
                try handle.seek(toOffset: UInt64(offset))
                guard let data = try handle.read(upToCount: window), data.count == window else { return nil }
                digest.update(data: data)
            }
        } else {
            var count: Int64 = 0
            while let data = try handle.read(upToCount: 1_048_576), !data.isEmpty {
                try Task.checkCancellation()
                count += Int64(data.count)
                guard count <= item.size else { return nil }
                digest.update(data: data)
            }
            guard count == item.size else { return nil }
        }
        guard try unchanged(item) else { return nil }
        return digest.finalize().map { String(format: "%02x", $0) }.joined()
    }
    static func scan(_ root: URL, exclusions: Set<String> = []) throws -> DuplicateReport {
        let root = root.standardizedFileURL
        guard !excluded(root), !Audit.excluded(root, paths: exclusions), try FolderGrowth.firstSymlink(root) == nil else { throw CleanerError(message: L("toolsRootError")) }
        try Scanner.validateRoot(root)
        let rootValues = try root.resourceValues(forKeys: keys)
        guard rootValues.isUbiquitousItem != true, rootValues.isPackage != true else { throw CleanerError(message: L("toolsRootError")) }
        var report = DuplicateReport()
        var errors = 0
        var buckets: [Int64: [Item]] = [:]
        var identities = Set<String>()
        guard let enumerator = FileManager.default.enumerator(at: root, includingPropertiesForKeys: Array(keys), options: [.skipsHiddenFiles, .skipsPackageDescendants], errorHandler: { _, _ in errors += 1; return true }) else { throw CleanerError(message: L("toolsRootError")) }
        for case let url as URL in enumerator {
            try Task.checkCancellation()
            if report.examined >= itemLimit { report.limited = true; break }
            report.examined += 1
            do {
                let values = try URL(fileURLWithPath: url.path).resourceValues(forKeys: keys)
                if excluded(url) || Audit.excluded(url, paths: exclusions) || Scanner.unfinished(url, root: root) ||
                    values.isUbiquitousItem == true || values.isSymbolicLink == true || Scanner.protectedDirectory(url, values: values) {
                    if values.isDirectory == true { enumerator.skipDescendants() }
                    report.skipped += 1; continue
                }
                if values.isDirectory == true { continue }
                if let item = try metadata(url), identities.insert(item.identity).inserted { buckets[item.size, default: []].append(item) }
            } catch { report.skipped += 1 }
        }
        report.skipped += errors
        for (size, items) in buckets where items.count > 1 {
            try Task.checkCancellation()
            var hashes: [String: [URL]] = [:]
            var sampleGroups: [String: [Item]] = [:]
            for item in items {
                do {
                    if let sample = try hash(item, sampled: true) { sampleGroups[sample, default: []].append(item) }
                    else { report.skipped += 1 }
                } catch is CancellationError { throw CancellationError() }
                  catch { report.skipped += 1 }
            }
            for group in sampleGroups.values where group.count > 1 {
                for item in group {
                    do {
                        report.fullHashes += 1
                        if let digest = try hash(item) { hashes[digest, default: []].append(item.url) }
                        else { report.skipped += 1 }
                    } catch is CancellationError { throw CancellationError() }
                      catch { report.skipped += 1 }
                }
            }
            for (hash, files) in hashes where files.count > 1 {
                report.groups.append(DuplicateGroup(id: "\(size)-\(hash)", size: size, files: files.sorted { $0.path < $1.path }))
            }
        }
        report.groups.sort { $0.duplicateBytes == $1.duplicateBytes ? $0.id < $1.id : $0.duplicateBytes > $1.duplicateBytes }
        return report
    }
}

@MainActor final class SpaceToolsModel: ObservableObject {
    @Published var folder = FolderGrowth.load()?.root ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Downloads")
    @Published var report: DuplicateReport?
    @Published var busy = false
    @Published var error: String?
    @Published var search = ""
    @Published var history = SpaceHistory.load()
    @Published var activities = MaintenanceHistory.load()
    @Published var confirmClearHistory = false
    @Published private(set) var growth: FolderGrowthSnapshot?
    @Published private(set) var baseline = FolderGrowth.load()
    @Published private(set) var growthBusy = false
    @Published private(set) var trashReport: TrashReview.Report?
    @Published private(set) var trashBusy = false
    @Published private(set) var trashError: String?
    @Published var trashQuery = ""
    @Published var trashAttentionOnly = false
    @Published var trashPageSize = 25
    private var trashWork: Task<TrashReview.Report, Error>?
    private var trashGeneration = UUID()
    @Published private(set) var growthError: String?
    @Published var confirmBaseline = false
    @Published var confirmForgetBaseline = false
    private var growthWork: Task<FolderGrowthSnapshot, Error>?
    private var growthGeneration = UUID()
    private var worker: Task<DuplicateReport, Error>?
    private var generation = UUID()
    func refreshHistory() { history = SpaceHistory.load(); activities = MaintenanceHistory.load() }
    func clearActivity() { MaintenanceHistory.clear(); refreshHistory() }
    func scanTrash() {
        guard !trashBusy else { return }
        let token = UUID(); trashGeneration = token
        trashBusy = true; trashError = nil; trashReport = nil; trashPageSize = 25
        let work = Task.detached(priority: .utility) { try TrashReview.scan() }
        trashWork = work
        Task {
            do {
                let value = try await work.value
                guard trashGeneration == token else { return }
                trashReport = value
            } catch is CancellationError {} catch {
                guard trashGeneration == token else { return }
                trashError = L("trashReadError")
            }
            if trashGeneration == token { trashWork = nil; trashBusy = false }
        }
    }
    func cancelTrash() {
        trashWork?.cancel(); trashWork = nil; trashGeneration = UUID(); trashBusy = false
    }
    func scanGrowth() {
        guard !growthBusy, !busy else { return }
        let root = folder
        let home = FileManager.default.homeDirectoryForCurrentUser
        let exclusions = Set(UserDefaults.standard.stringArray(forKey: "excludedPaths") ?? [])
        let token = UUID()
        growthGeneration = token
        growthBusy = true; growthError = nil; growth = nil
        let task = Task.detached(priority: .utility) {
            try FolderGrowth.snapshot(root: root, exclusionPaths: exclusions) { url in
                !Scanner.personalScanRootAllowed(url, home: home) ||
                    Audit.excluded(url, paths: exclusions)
            }
        }
        growthWork = task
        Task {
            do {
                let value = try await task.value
                guard growthGeneration == token else { return }
                growth = value
            } catch is CancellationError {} catch {
                guard growthGeneration == token else { return }
                growthError = error.localizedDescription
            }
            if growthGeneration == token { growthWork = nil; growthBusy = false }
        }
    }
    func cancelGrowth() {
        growthWork?.cancel(); growthWork = nil; growthGeneration = UUID(); growthBusy = false
    }
    func saveBaseline() {
        guard let growth, FolderGrowth.save(growth) else { return }
        baseline = growth
    }
    func forgetBaseline() {
        UserDefaults.standard.removeObject(forKey: FolderGrowth.key)
        baseline = nil
    }
    func chooseFolder() {
        guard !busy, !growthBusy else { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true; panel.canChooseFiles = false; panel.allowsMultipleSelection = false
        panel.directoryURL = folder
        if panel.runModal() == .OK, let url = panel.url { folder = url; report = nil; error = nil; search = ""; growth = nil; growthError = nil }
    }
    func scan() {
        guard !busy, !growthBusy else { return }
        let root = folder
        let token = UUID(); generation = token
        busy = true; report = nil; error = nil; search = ""
        let exclusions = Set(UserDefaults.standard.stringArray(forKey: "excludedPaths") ?? [])
        let task = Task.detached(priority: .utility) { try DuplicateFinder.scan(root, exclusions: exclusions) }
        worker = task
        Task {
            do {
                let result = try await task.value
                guard generation == token else { return }
                report = result
            } catch is CancellationError {} catch {
                guard generation == token else { return }
                self.error = error.localizedDescription
            }
            if generation == token { busy = false; worker = nil }
        }
    }
    func cancel() { worker?.cancel(); worker = nil; generation = UUID(); busy = false }
    var visible: [DuplicateGroup] {
        (report?.groups ?? []).filter { group in search.isEmpty || group.files.contains { $0.path.localizedCaseInsensitiveContains(search) } }
    }
}

struct SpaceToolsView: View {
    @ObservedObject var model: SpaceToolsModel
    @ObservedObject var disk: Model
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                historyPanel
                growthPanel
                duplicatesPanel
                trashPanel
                activityPanel
            }.frame(maxWidth: .infinity, alignment: .leading)
        }.onAppear { model.refreshHistory() }
            .onDisappear { model.cancel(); model.cancelGrowth(); model.cancelTrash() }
    }
    private var historyPanel: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label(L("toolsHistory"), systemImage: "chart.bar.xaxis").font(.headline)
                Spacer()
                Button(L("toolsRefresh")) { disk.refreshDisk(); model.refreshHistory() }
            }
            Text(L("toolsHistoryHint")).font(.caption).foregroundStyle(.secondary)
            if let latest = model.history.last {
                HStack(alignment: .firstTextBaseline) {
                    Text(bytes(latest.free)).font(.title2.bold()).monospacedDigit()
                    Text(L("toolsFree")).foregroundStyle(.secondary)
                    Spacer()
                    if let first = model.history.first, model.history.count > 1, first.total == latest.total {
                        let change = latest.free - first.free
                        Text(L("toolsChange", (change >= 0 ? "+" : "−") + bytes(abs(change)))).font(.caption).monospacedDigit()
                    }
                }
                HStack(alignment: .bottom, spacing: 3) {
                    ForEach(Array(model.history.suffix(30))) { sample in
                        GeometryReader { geo in
                            RoundedRectangle(cornerRadius: 3).fill(Brand.blue.opacity(0.75))
                                .frame(height: max(2, geo.size.height * CGFloat(Double(sample.free) / Double(sample.total))))
                                .frame(maxHeight: .infinity, alignment: .bottom)
                        }.frame(height: 65).help("\(sample.day.formatted(date: .abbreviated, time: .omitted)): \(bytes(sample.free))")
                    }
                }.accessibilityLabel(L("toolsHistory"))
                HStack {
                    Text(model.history.suffix(30).first?.day.formatted(date: .abbreviated, time: .omitted) ?? "")
                    Spacer(); Text(latest.day.formatted(date: .abbreviated, time: .omitted))
                }.font(.caption2).foregroundStyle(.secondary)
            } else { Text(L("toolsNoHistory")).foregroundStyle(.secondary) }
        }.padding(18).glassPanel(radius: 17)
    }
    private var growthPanel: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label(L("growthTitle"), systemImage: "folder.badge.plus").font(.headline)
            Text(L("growthHint")).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack {
                Text(displayPath(model.folder)).lineLimit(1).truncationMode(.middle)
                Spacer()
                Button(L("toolsChoose")) { model.chooseFolder() }.disabled(model.busy || model.growthBusy)
                if model.growthBusy {
                    ProgressView().controlSize(.small)
                    Button(L("toolsStop")) { model.cancelGrowth() }
                } else {
                    Button(L("growthMeasure")) { model.scanGrowth() }.disabled(model.busy).primaryControl()
                }
            }
            if let baseline = model.baseline {
                HStack {
                    Text(L("growthBaseline", displayPath(baseline.root), baseline.captured.formatted(date: .abbreviated, time: .shortened)))
                        .lineLimit(2).font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button(L("growthForget")) { model.confirmForgetBaseline = true }
                }
            }
            if let error = model.growthError { Text(error).font(.caption).foregroundStyle(.red) }
            if let current = model.growth {
                Text(L("growthSummary", current.inspected, current.omitted, current.inaccessible))
                    .font(.caption).foregroundStyle(.secondary)
                if !current.complete {
                    Text(L("growthPartial")).font(.caption).foregroundStyle(.orange)
                } else {
                    if let baseline = model.baseline {
                        if let rows = FolderGrowth.compare(current, with: baseline) {
                            if rows.isEmpty { Text(L("growthNoChange")).foregroundStyle(.secondary) }
                            ForEach(Array(rows.prefix(20))) { row in
                                HStack {
                                    Text(row.name).lineLimit(1).truncationMode(.middle)
                                    Spacer()
                                    Text((row.delta < 0 ? "−" : "+") + bytes(abs(row.delta))).monospacedDigit()
                                    if row.after != nil {
                                        Button(L("toolsReveal")) {
                                            NSWorkspace.shared.activateFileViewerSelecting([current.root.appendingPathComponent(row.name)])
                                        }.buttonStyle(.borderless)
                                    }
                                }.font(.caption)
                            }
                            if rows.count > 20 { Text(L("growthTop", rows.count)).font(.caption).foregroundStyle(.secondary) }
                        } else {
                            Text(L("growthDifferent")).font(.caption).foregroundStyle(.orange)
                        }
                    }
                    Button(L("growthSave")) {
                        if model.baseline == nil { model.saveBaseline() }
                        else { model.confirmBaseline = true }
                    }
                }
            }
        }.padding(18).glassPanel(radius: 17)
            .confirmationDialog(L("growthSaveConfirm"), isPresented: $model.confirmBaseline, titleVisibility: .visible) {
                Button(L("growthSave")) { model.saveBaseline() }
                Button(L("s039"), role: .cancel) {}
            }
            .alert(L("growthForgetConfirm"), isPresented: $model.confirmForgetBaseline) {
                Button(L("s039"), role: .cancel) {}
                Button(L("growthForget"), role: .destructive) { model.forgetBaseline() }
            }
    }
    private var trashPanel: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label(L("trashReview"), systemImage: "trash").font(.headline)
                Spacer()
                if model.trashBusy {
                    ProgressView().controlSize(.small)
                    Button(L("toolsStop")) { model.cancelTrash() }
                } else {
                    Button(L("trashMeasure")) { model.scanTrash() }
                }
            }
            Text(L("trashHint")).font(.caption).foregroundStyle(.secondary)
            if let error = model.trashError { Text(error).font(.caption).foregroundStyle(.orange) }
            if let report = model.trashReport {
                if !report.complete {
                    Text(L("trashPartial")).font(.caption).foregroundStyle(.orange)
                } else if report.measurement.sizes.isEmpty {
                    Text(L("trashEmpty")).font(.caption).foregroundStyle(.secondary)
                }
                if report.measurement.omitted > 0 {
                    Text(L("trashOmitted", report.measurement.omitted)).font(.caption).foregroundStyle(.secondary)
                }
                Text(L("trashCaution")).font(.caption).foregroundStyle(.secondary)
                TextField(L("toolsSearch"), text: $model.trashQuery)
                Toggle(L("trashAttentionOnly"), isOn: $model.trashAttentionOnly)
                let rows = TrashReview.reviewRows(report, query: model.trashQuery, attentionOnly: model.trashAttentionOnly)
                Text(L("trashCount", min(model.trashPageSize, rows.count), rows.count)).font(.caption).foregroundStyle(.secondary)
                ForEach(Array(rows.prefix(model.trashPageSize))) { row in
                    HStack {
                        if row.needsAttention { Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange).help(L("trashAttentionOnly")) }
                        Text(row.name).lineLimit(1).truncationMode(.middle)
                        Spacer()
                        Text(bytes(row.size)).monospacedDigit()
                        Button(L("toolsReveal")) {
                            NSWorkspace.shared.activateFileViewerSelecting([report.measurement.root.appendingPathComponent(row.name)])
                        }.buttonStyle(.borderless)
                    }.font(.caption)
                }
                if rows.count > model.trashPageSize {
                    Button(L("trashMore")) { model.trashPageSize += 25 }
                }
            }
        }.padding(18).glassPanel(radius: 17)
    }
    private var activityPanel: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label(L("cleanupHistory"), systemImage: "clock.arrow.circlepath").font(.headline)
                Spacer()
                Button(L("cleanupHistoryClear")) { model.confirmClearHistory = true }.disabled(model.activities.isEmpty)
            }
            Text(L("cleanupHistoryHint")).font(.caption).foregroundStyle(.secondary)
            if model.activities.isEmpty { Text(L("cleanupHistoryEmpty")).foregroundStyle(.secondary) }
            else {
                ForEach(model.activities) { event in
                    HStack {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(event.source == "storage" ? L("cleanupHistoryStorage") : L("s256")).font(.subheadline.weight(.medium))
                            Text(L("cleanupHistoryRow", event.moved, event.failed, bytes(event.estimatedBytes))).font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Text(event.date.formatted(date: .abbreviated, time: .shortened)).font(.caption).foregroundStyle(.secondary)
                    }
                    Divider()
                }
            }
        }.padding(18).glassPanel(radius: 17)
            .alert(L("cleanupHistoryClearConfirm"), isPresented: $model.confirmClearHistory) {
                Button(L("s039"), role: .cancel) {}
                Button(L("cleanupHistoryClear"), role: .destructive) { model.clearActivity() }
            }
    }
    private var duplicatesPanel: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label(L("toolsDuplicates"), systemImage: "doc.on.doc").font(.headline)
            Text(L("toolsDuplicateHint")).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack {
                Text(displayPath(model.folder)).lineLimit(1).truncationMode(.middle)
                Spacer()
                Button(L("toolsChoose")) { model.chooseFolder() }.disabled(model.busy || model.growthBusy)
                if model.busy {
                    ProgressView().controlSize(.small)
                    Button(L("toolsStop")) { model.cancel() }
                } else { Button(L("toolsScan")) { model.scan() }.primaryControl().disabled(model.growthBusy) }
            }
            if let error = model.error { Text(error).foregroundStyle(.red).font(.caption) }
            if let report = model.report {
                Text(L("toolsResult", report.groups.count, report.examined, report.skipped)).font(.caption).foregroundStyle(.secondary)
                if report.limited { Text(L("toolsLimit")).foregroundStyle(.orange).font(.caption) }
                if report.groups.isEmpty { Text(L("toolsNoDuplicates")).foregroundStyle(.secondary) }
                else {
                    TextField(L("toolsSearch"), text: $model.search).textFieldStyle(.roundedBorder)
                    LazyVStack(alignment: .leading, spacing: 12) {
                        ForEach(model.visible) { group in
                            VStack(alignment: .leading, spacing: 6) {
                                Text(L("toolsGroup", group.files.count, bytes(group.size))).font(.subheadline.weight(.semibold))
                                Text(L("toolsLogical", bytes(group.duplicateBytes))).font(.caption).foregroundStyle(.secondary)
                                ForEach(group.files, id: \.path) { file in
                                    HStack {
                                        Text(displayPath(file)).font(.caption).lineLimit(1).truncationMode(.middle)
                                        Spacer()
                                        Button(L("toolsReveal")) { NSWorkspace.shared.activateFileViewerSelecting([file]) }.buttonStyle(.borderless)
                                    }
                                }
                            }.padding(10).frame(maxWidth: .infinity, alignment: .leading).background(Color.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 9))
                        }
                    }
                }
            }
        }.padding(18).glassPanel(radius: 17)
    }
}
