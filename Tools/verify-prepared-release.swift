import Foundation
import CryptoKit
let expected = Data(base64Encoded: "DNLuaMjniKfU9XFZPX4HEu+uAabqKggUzHzZWSjnnO8=")!
let args = CommandLine.arguments
if args.count == 3 && args[1] == "--key" {
    let privateKey = try Curve25519.Signing.PrivateKey(rawRepresentation: Data(contentsOf: URL(fileURLWithPath: args[2])))
    guard privateKey.publicKey.rawRepresentation == expected else { fatalError("Signing key does not match installed MacSpace") }
    print("Release signing key matches existing updater")
} else if args.count == 3 {
    let publicKey = try Curve25519.Signing.PublicKey(rawRepresentation: expected)
    let package = try Data(contentsOf: URL(fileURLWithPath: args[1]), options: .mappedIfSafe)
    let signature = try Data(contentsOf: URL(fileURLWithPath: args[2]))
    guard package.count > 100_000, package.count < 600_000_000, signature.count == 64, publicKey.isValidSignature(signature, for: package) else { fatalError("Package does not satisfy existing updater signature/size requirements") }
    print("Verified signed package: \(args[1])")
} else { fatalError("Usage: --key PRIVATE_KEY or PACKAGE SIGNATURE") }
