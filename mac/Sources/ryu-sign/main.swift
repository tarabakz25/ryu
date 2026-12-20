import Foundation
import RyuUpdate

// Signs release archives for the app's updater (see docs/mac-ime.md「アップデート」).
//   ryu-sign keygen                       new key pair: the private key goes to the clipboard, never to the screen
//   ryu-sign sign FILE                    signature of FILE, base64, with the key in $RYU_UPDATE_SIGNING_KEY
//   ryu-sign public-key                   the public key of $RYU_UPDATE_SIGNING_KEY
//   ryu-sign verify FILE SIGNATURE PLIST  check FILE against the RyuUpdatePublicKey of an Info.plist

let keyVariable = "RYU_UPDATE_SIGNING_KEY"

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(1)
}

func privateKey() -> String {
    guard let key = ProcessInfo.processInfo.environment[keyVariable], !key.isEmpty else { fail("\(keyVariable) is not set") }
    return key
}

func read(_ path: String) -> Data {
    guard let data = FileManager.default.contents(atPath: path) else { fail("cannot read \(path)") }
    return data
}

let arguments = Array(CommandLine.arguments.dropFirst())
switch arguments.first {
case "keygen":
    let pair = UpdateSignature.generate()
    let copy = Process()
    copy.executableURL = URL(fileURLWithPath: "/usr/bin/pbcopy")
    let pipe = Pipe()
    copy.standardInput = pipe
    try copy.run()
    pipe.fileHandleForWriting.write(Data(pair.privateKey.utf8))
    try pipe.fileHandleForWriting.close()
    copy.waitUntilExit()
    guard copy.terminationStatus == 0 else { fail("pbcopy failed") }
    print("""
    The private key is on the clipboard (it is not shown or written to disk).
      1. Paste it into your password manager now and save it. A lost key cannot
         be recovered: installed copies accept only updates signed with it.
      2. gh secret set \(keyVariable)   (paste when asked)
      3. Copy something else, so the key leaves the clipboard.
    Public key, for RyuUpdatePublicKey in mac/packaging/Info.plist:
    \(pair.publicKey)
    """)
case "sign" where arguments.count == 2:
    do {
        print(try UpdateSignature.sign(read(arguments[1]), privateKey: privateKey()))
    } catch {
        fail("\(keyVariable) is not a base64 Ed25519 private key")
    }
case "public-key":
    guard let key = try? UpdateSignature.publicKey(of: privateKey()) else {
        fail("\(keyVariable) is not a base64 Ed25519 private key")
    }
    print(key)
case "verify" where arguments.count == 4:
    let plist = try PropertyListSerialization.propertyList(from: read(arguments[3]), format: nil) as? [String: Any]
    guard let key = plist?["RyuUpdatePublicKey"] as? String, !key.isEmpty else {
        fail("no RyuUpdatePublicKey in \(arguments[3])")
    }
    let signature = String(decoding: read(arguments[2]), as: UTF8.self)
    guard UpdateSignature.isValid(signature, for: read(arguments[1]), publicKey: key) else {
        fail("signature does not match RyuUpdatePublicKey")
    }
    print("signature ok")
default:
    fail("usage: ryu-sign keygen | sign FILE | public-key | verify FILE SIGNATURE PLIST")
}
