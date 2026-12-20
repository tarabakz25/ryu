import CryptoKit
import Foundation

/// A release version, X.Y.Z (a leading v, as in the tag v1.2.3, is allowed).
public struct Version: Comparable, CustomStringConvertible, Sendable {
    public let major: Int, minor: Int, patch: Int

    public init?(_ text: String) {
        let text = text.hasPrefix("v") ? text.dropFirst() : Substring(text)
        let parts = text.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3, parts.allSatisfy({ !$0.isEmpty && $0.allSatisfy(\.isASCII) }),
              let major = Int(parts[0]), let minor = Int(parts[1]), let patch = Int(parts[2]),
              major >= 0, minor >= 0, patch >= 0 else { return nil }
        (self.major, self.minor, self.patch) = (major, minor, patch)
    }

    public static func < (a: Version, b: Version) -> Bool {
        (a.major, a.minor, a.patch) < (b.major, b.minor, b.patch)
    }

    public var description: String { "\(major).\(minor).\(patch)" }
}

/// A published release that carries the app and its signature.
public struct Release: Equatable, Sendable {
    public let version: Version
    public let archive: URL
    public let signature: URL
}

/// GitHub's list of releases (`GET /repos/{owner}/{repo}/releases`).
public enum Releases {
    /// `ditto -c -k --keepParent Ryu.app Ryu.zip`.
    public static let archiveName = "Ryu.zip"
    /// The archive's Ed25519 signature, base64.
    public static let signatureName = "Ryu.zip.sig"

    private struct Entry: Decodable {
        let tag_name: String
        let draft: Bool
        let prerelease: Bool
        let assets: [Asset]
    }

    private struct Asset: Decodable {
        let name: String
        let browser_download_url: String
    }

    /// The newest release after `current` that has both files. Drafts,
    /// prereleases and tags that are not vX.Y.Z (such as the data release) are skipped.
    public static func newest(in json: Data, after current: Version) throws -> Release? {
        try JSONDecoder().decode([Entry].self, from: json)
            .compactMap { entry -> Release? in
                guard !entry.draft, !entry.prerelease, let version = Version(entry.tag_name), version > current,
                      let archive = download(archiveName, in: entry.assets),
                      let signature = download(signatureName, in: entry.assets) else { return nil }
                return Release(version: version, archive: archive, signature: signature)
            }
            .max { $0.version < $1.version }
    }

    /// Only files served from github.com over https.
    private static func download(_ name: String, in assets: [Asset]) -> URL? {
        guard let asset = assets.first(where: { $0.name == name }),
              let url = URL(string: asset.browser_download_url),
              url.scheme == "https", url.host == "github.com" else { return nil }
        return url
    }
}

/// Ed25519 signatures over the release archive. The private key is kept as a
/// GitHub secret (and a copy in a password manager); the public key is in the
/// app's Info.plist (`RyuUpdatePublicKey`), so an update is accepted only if
/// signed by the key the running copy already trusts. Keys and signatures are base64.
public enum UpdateSignature {
    public enum Failure: Error { case badKey }

    public static func generate() -> (privateKey: String, publicKey: String) {
        let key = Curve25519.Signing.PrivateKey()
        return (key.rawRepresentation.base64EncodedString(), key.publicKey.rawRepresentation.base64EncodedString())
    }

    public static func publicKey(of privateKey: String) throws -> String {
        try signingKey(privateKey).publicKey.rawRepresentation.base64EncodedString()
    }

    public static func sign(_ data: Data, privateKey: String) throws -> String {
        try signingKey(privateKey).signature(for: data).base64EncodedString()
    }

    public static func isValid(_ signature: String, for data: Data, publicKey: String) -> Bool {
        guard let raw = Data(base64Encoded: publicKey.trimmingCharacters(in: .whitespacesAndNewlines)),
              let key = try? Curve25519.Signing.PublicKey(rawRepresentation: raw),
              let signature = Data(base64Encoded: signature.trimmingCharacters(in: .whitespacesAndNewlines))
        else { return false }
        return key.isValidSignature(signature, for: data)
    }

    private static func signingKey(_ text: String) throws -> Curve25519.Signing.PrivateKey {
        guard let raw = Data(base64Encoded: text.trimmingCharacters(in: .whitespacesAndNewlines)),
              let key = try? Curve25519.Signing.PrivateKey(rawRepresentation: raw) else { throw Failure.badKey }
        return key
    }
}
