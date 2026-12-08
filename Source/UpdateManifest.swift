import Foundation

struct AppVersion: Comparable, Equatable {
    let parts: [Int]
    init?(_ value: String) {
        let source = value.hasPrefix("v") ? String(value.dropFirst()) : value
        let strings = source.split(separator: ".", omittingEmptySubsequences: false)
        guard strings.count == 3,
              strings.allSatisfy({ !$0.isEmpty && $0.allSatisfy(\.isNumber) }) else { return nil }
        let numbers = strings.compactMap { Int($0) }
        guard numbers.count == 3, numbers.allSatisfy({ $0 >= 0 }) else { return nil }
        parts = numbers
    }
    static func < (a: Self, b: Self) -> Bool {
        for (x, y) in zip(a.parts, b.parts) where x != y { return x < y }
        return false
    }
    var description: String { parts.map(String.init).joined(separator: ".") }
}

struct ReleaseAsset: Decodable {
    let name: String
    let size: Int
    let digest: String?
    let browser_download_url: URL

    var expectedHash: String? {
        guard let digest, digest.hasPrefix("sha256:") else { return nil }
        let hex = String(digest.dropFirst(7))
        return hex.count == 64 && hex.allSatisfy({ $0.isHexDigit }) ? hex.lowercased() : nil
    }
    func validatedURL(tag: String) -> URL? {
        guard browser_download_url.scheme == "https", browser_download_url.host == "github.com",
              browser_download_url.path == "/RomanTheDev-cmd/MacTidy/releases/download/\(tag)/\(name)",
              browser_download_url.query == nil, browser_download_url.fragment == nil else { return nil }
        return browser_download_url
    }
}
struct GitHubRelease: Decodable {
    let tag_name: String
    let draft: Bool
    let prerelease: Bool
    let assets: [ReleaseAsset]
}
struct AvailableUpdate {
    let version: AppVersion
    let tag: String
    let package: ReleaseAsset
    let signature: ReleaseAsset

    static func parse(_ data: Data, current: AppVersion, architecture: String = "arm64") throws -> Self? {
        let release = try JSONDecoder().decode(GitHubRelease.self, from: data)
        guard !release.draft && !release.prerelease,
              release.tag_name.hasPrefix("v"),
              let version = AppVersion(release.tag_name),
              version > current else { return nil }
        guard release.tag_name == "v" + version.description else { throw UpdateError.invalidRelease }
        let packageNames = ["MacSpace-\(version.description)-\(architecture).pkg", "MacTidy-\(version.description)-\(architecture).pkg"]
        guard let packageName = packageNames.first(where: { name in
                  release.assets.contains(where: { $0.name == name }) && release.assets.contains(where: { $0.name == name + ".sig" })
              }),
              let package = release.assets.first(where: { $0.name == packageName }),
              let signature = release.assets.first(where: { $0.name == packageName + ".sig" }),
              package.size > 100_000 && package.size < 600_000_000,
              signature.size == 64,
              package.expectedHash != nil, signature.expectedHash != nil,
              package.validatedURL(tag: release.tag_name) != nil,
              signature.validatedURL(tag: release.tag_name) != nil else { throw UpdateError.invalidRelease }
        return Self(version: version, tag: release.tag_name, package: package, signature: signature)
    }
}

enum UpdateError: LocalizedError {
    case invalidRelease, badResponse, badDownload, badSignature, installerFailed
    var errorDescription: String? {
        switch self {
        case .invalidRelease: return "The GitHub release is missing a valid signed installer."
        case .badResponse: return "GitHub did not return a valid response."
        case .badDownload: return "The downloaded installer failed its SHA-256 check."
        case .badSignature: return "The installer signature is invalid."
        case .installerFailed: return "macOS could not open the installer."
        }
    }
}
