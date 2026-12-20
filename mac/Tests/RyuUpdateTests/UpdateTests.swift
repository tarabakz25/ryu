import Foundation
import Testing
@testable import RyuUpdate

@Test func versionsParseAndCompare() throws {
    #expect(Version("v1.2.3")?.description == "1.2.3")
    #expect(Version("0.1.10")! > Version("0.1.9")!)
    #expect(Version("1.0.0")! > Version("0.99.99")!)
    for bad in ["1.2", "1.2.3.4", "v1..3", "data-1", "1.2.x", "", "1.2.-3", "１.2.3"] {
        #expect(Version(bad) == nil, "\(bad)")
    }
}

private func release(_ tag: String, draft: Bool = false, prerelease: Bool = false,
                     assets: [String] = [Releases.archiveName, Releases.signatureName],
                     host: String = "github.com") -> [String: Any] {
    ["tag_name": tag, "draft": draft, "prerelease": prerelease,
     "assets": assets.map { ["name": $0, "browser_download_url": "https://\(host)/o/r/releases/download/\(tag)/\($0)"] }]
}

private func newest(_ releases: [[String: Any]], after current: String) throws -> Release? {
    try Releases.newest(in: JSONSerialization.data(withJSONObject: releases), after: Version(current)!)
}

@Test func picksTheNewestCompleteRelease() throws {
    let found = try newest([
        release("v0.2.0", draft: true),
        release("v0.1.9", prerelease: true),
        release("data-1", assets: ["table.ryu"]),
        release("v0.1.8", assets: [Releases.archiveName]),  // no signature yet
        release("v0.1.7", host: "example.com"),
        release("v0.1.5"),
        release("v0.1.6"),
        release("v0.1.4"),
    ], after: "0.1.3")
    #expect(found?.version.description == "0.1.6")
    #expect(found?.archive.absoluteString == "https://github.com/o/r/releases/download/v0.1.6/Ryu.zip")
    #expect(found?.signature.lastPathComponent == "Ryu.zip.sig")
    #expect(try newest([release("v0.1.3"), release("v0.1.2")], after: "0.1.3") == nil)
}

@Test func signaturesBindTheKeyAndTheBytes() throws {
    let pair = UpdateSignature.generate()
    let data = Data("Ryu.app".utf8)
    let signature = try UpdateSignature.sign(data, privateKey: pair.privateKey)
    #expect(try UpdateSignature.publicKey(of: pair.privateKey) == pair.publicKey)
    #expect(UpdateSignature.isValid(signature + "\n", for: data, publicKey: pair.publicKey))
    #expect(!UpdateSignature.isValid(signature, for: Data("Ryu.app!".utf8), publicKey: pair.publicKey))
    #expect(!UpdateSignature.isValid(signature, for: data, publicKey: UpdateSignature.generate().publicKey))
    #expect(!UpdateSignature.isValid("not base64", for: data, publicKey: pair.publicKey))
    #expect(!UpdateSignature.isValid(signature, for: data, publicKey: ""))
    #expect(throws: UpdateSignature.Failure.self) { try UpdateSignature.sign(data, privateKey: "short") }
}
