import Foundation

// Local, numerical history only; it never contains filenames or paths.
struct CleanupActivity: Codable, Identifiable, Equatable, Sendable {
    let id: UUID
    let date: Date
    let source: String
    let moved: Int
    let failed: Int
    let estimatedBytes: Int64
}

enum MaintenanceHistory {
    static let key = "MacSpace.cleanupActivity.v1"
    static let limit = 100
    static func adding(_ item: CleanupActivity, to history: [CleanupActivity]) -> [CleanupActivity] {
        Array(([item] + history.filter { $0.id != item.id }).sorted { $0.date > $1.date }.prefix(limit))
    }
    static func load(_ defaults: UserDefaults = .standard) -> [CleanupActivity] {
        guard let data = defaults.data(forKey: key), let history = try? JSONDecoder().decode([CleanupActivity].self, from: data) else { return [] }
        return Array(history.filter { $0.moved >= 0 && $0.failed >= 0 && $0.estimatedBytes >= 0 }.sorted { $0.date > $1.date }.prefix(limit))
    }
    static func record(source: String, moved: Int, failed: Int, estimatedBytes: Int64, defaults: UserDefaults = .standard) {
        guard moved > 0 || failed > 0 else { return }
        let event = CleanupActivity(id: UUID(), date: Date(), source: source, moved: max(0, moved), failed: max(0, failed), estimatedBytes: max(0, estimatedBytes))
        if let data = try? JSONEncoder().encode(adding(event, to: load(defaults))) { defaults.set(data, forKey: key) }
    }
    static func clear(_ defaults: UserDefaults = .standard) { defaults.removeObject(forKey: key) }
}

enum ScanPreferences {
    static let defaultStore: UserDefaults = {
        #if TESTING
        return UserDefaults(suiteName: "MacSpace.ScanPreferences.Tests.\(UUID().uuidString)")!
        #else
        return .standard
        #endif
    }()
    static let thresholdKey = "MacSpace.largeFileThreshold.v1"
    static let categoriesKey = "MacSpace.cleanupCategories.v1"
    static let thresholds: Set<Int64> = [50_000_000, 100_000_000, 500_000_000, 1_000_000_000]
    static func threshold(_ defaults: UserDefaults = defaultStore) -> Int64 {
        let value = (defaults.object(forKey: thresholdKey) as? NSNumber)?.int64Value ?? 100_000_000
        return thresholds.contains(value) ? value : 100_000_000
    }
    static func categories(allowed: Set<String>, fallback: Set<String>, defaults: UserDefaults = defaultStore) -> Set<String> {
        guard let stored = defaults.stringArray(forKey: categoriesKey) else { return fallback }
        return Set(stored).intersection(allowed)
    }
    static func save(threshold: Int64, defaults: UserDefaults = defaultStore) {
        if thresholds.contains(threshold) { defaults.set(threshold, forKey: thresholdKey) }
    }
    static func save(categories: Set<String>, defaults: UserDefaults = defaultStore) {
        defaults.set(categories.sorted(), forKey: categoriesKey)
    }
}
