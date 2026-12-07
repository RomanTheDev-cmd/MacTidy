import Foundation
import CryptoKit
import AppKit
import SwiftUI

enum UpdateVerifier {
    static let officialPublicKey = Data(base64Encoded: "DNLuaMjniKfU9XFZPX4HEu+uAabqKggUzHzZWSjnnO8=")!
    static func hash(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }
    static func verify(package: Data, signature: Data, publicKey: Data = officialPublicKey) -> Bool {
        guard signature.count == 64,
              let key = try? Curve25519.Signing.PublicKey(rawRepresentation: publicKey) else { return false }
        return key.isValidSignature(signature, for: package)
    }
}

@MainActor final class UpdateModel: ObservableObject {
    @Published private(set) var available: AvailableUpdate?
    @Published private(set) var busy = false
    @Published private(set) var message: String?
    @Published private(set) var shouldOffer = false
    @Published private(set) var postponed = false
    private var checked = false
    private let endpoint = URL(string: "https://api.github.com/repos/RomanTheDev-cmd/MacTidy/releases/latest")!
    private let releaseFetcher: (() async throws -> Data)?
    private let installedVersion: () -> String

    init(releaseFetcher: (() async throws -> Data)? = nil,
         installedVersion: @escaping () -> String = {
             Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
         }) {
        self.releaseFetcher = releaseFetcher
        self.installedVersion = installedVersion
    }

    func hideOffer() { shouldOffer = false }
    func postpone() { shouldOffer = false; postponed = true }

    func check(automatic: Bool = false) async {
        guard !busy, !automatic || !checked else { return }
        checked = true; busy = true
        if !automatic { message = L("s151") }
        defer { busy = false }
        do {
            let data: Data
            if let releaseFetcher { data = try await releaseFetcher() }
            else {
                var request = URLRequest(url: endpoint)
                request.timeoutInterval = 15
                request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
                request.setValue("MacSpace-updater", forHTTPHeaderField: "User-Agent")
                let (downloaded, response) = try await URLSession.shared.data(for: request)
                guard let http = response as? HTTPURLResponse, http.statusCode == 200 else { throw UpdateError.badResponse }
                data = downloaded
            }
            guard data.count < 2_000_000 else { throw UpdateError.badResponse }
            guard let current = AppVersion(installedVersion()) else { throw UpdateError.invalidRelease }
            #if arch(arm64)
            let architecture = "arm64"
            #else
            let architecture = "x86_64"
            #endif
            available = try AvailableUpdate.parse(data, current: current, architecture: architecture)
            if let available {
                message = L("s152", available.version.description)
                shouldOffer = automatic && !postponed
                if !automatic { postponed = false }
            } else {
                shouldOffer = false; postponed = false
                message = automatic ? nil : L("s156")
            }
        } catch {
            // A failed fresh check must not keep an obsolete release actionable.
            available = nil; shouldOffer = false
            message = L("s158", error.localizedDescription)
        }
    }

    func install() async {
        guard let available, !busy else { return }
        shouldOffer = false; postponed = false
        busy = true; message = L("s153")
        defer { busy = false }
        do {
            let packageURL = try await verifiedPackage(for: available)
            guard NSWorkspace.shared.open(packageURL) else { throw UpdateError.installerFailed }
            message = L("s155")
        } catch { message = L("s158", error.localizedDescription) }
    }

    private func verifiedPackage(for release: AvailableUpdate) async throws -> URL {
        let package = try await download(release.package, tag: release.tag)
        let signature = try await download(release.signature, tag: release.tag)
        guard await Task.detached(priority: .utility, operation: { UpdateVerifier.verify(package: package, signature: signature) }).value else { throw UpdateError.badSignature }
        let updates = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/MacTidy/Updates", isDirectory: true)
        try FileManager.default.createDirectory(at: updates, withIntermediateDirectories: true)
        let destination = updates.appendingPathComponent(release.package.name)
        try await Task.detached(priority: .utility) {
            try package.write(to: destination, options: .atomic)
            // Recheck the on-disk file before handing it to Installer.
            guard UpdateVerifier.verify(package: try Data(contentsOf: destination, options: .mappedIfSafe), signature: signature) else {
                try? FileManager.default.removeItem(at: destination)
                throw UpdateError.badSignature
            }
        }.value
        return destination
    }

    private func download(_ asset: ReleaseAsset, tag: String) async throws -> Data {
        guard let url = asset.validatedURL(tag: tag), let hash = asset.expectedHash else { throw UpdateError.invalidRelease }
        var request = URLRequest(url: url)
        request.timeoutInterval = 600
        request.setValue("MacSpace-updater", forHTTPHeaderField: "User-Agent")
        let (file, response) = try await URLSession.shared.download(for: request)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else { throw UpdateError.badResponse }
        return try await Task.detached(priority: .utility) {
            let data = try Data(contentsOf: file, options: .mappedIfSafe)
            guard data.count == asset.size, UpdateVerifier.hash(data) == hash else { throw UpdateError.badDownload }
            return data
        }.value
    }
}
