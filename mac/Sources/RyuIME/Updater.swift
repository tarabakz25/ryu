import AppKit
import Foundation
import RyuUpdate

/// Keeps the installed copy up to date from GitHub Releases (docs/mac-ime.md「アップデート」).
///
/// Soon after launch and then every few hours, the list of releases is read.
/// If a newer one carries Ryu.zip and its signature, the archive is downloaded,
/// its Ed25519 signature checked against the key in this copy's Info.plist,
/// unpacked and checked again (bundle id, a higher version, code signature,
/// the new copy's `--self-test`), then put in place of this bundle. The
/// running process keeps the old files open; it saves what it learned and
/// exits once nothing is being typed, and the input system starts the new
/// copy at the next key.
///
/// Only a copy in an `Input Methods` folder updates itself, so a build run
/// from mac/dist is never replaced.
final class Updater: @unchecked Sendable {
    static let shared = Updater()

    static let firstCheck: TimeInterval = 60
    static let interval: TimeInterval = 6 * 60 * 60
    /// No key for this long, and nothing being composed, before the restart.
    static let idleBeforeRestart: TimeInterval = 30

    enum Outcome {
        case upToDate(Version)
        case installed(Version)
        case unavailable(String)
        case failed(String)
    }

    private struct Failure: Error, CustomStringConvertible {
        let description: String
        init(_ description: String) { self.description = description }
    }

    /// The window's view of the last check. Main thread only.
    let status = UpdateStatus()

    private let queue = DispatchQueue(label: "Ryu.update", qos: .utility)
    private var timer: DispatchSourceTimer?
    private var busy = false  // on `queue`
    /// The version put in place of this bundle, waiting for the restart. On `queue`.
    private var installed: Version?
    private let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 60
        configuration.timeoutIntervalForResource = 15 * 60
        return URLSession(configuration: configuration)
    }()

    // Main thread only.
    private var lastKey = Date.distantPast
    private var composing = false
    private var restartTimer: Timer?

    private var info: [String: Any] { Bundle.main.infoDictionary ?? [:] }
    var current: Version? { (info["CFBundleShortVersionString"] as? String).flatMap(Version.init) }
    private var build: Int? { (info["CFBundleVersion"] as? String).flatMap { Int($0) } }

    func start() {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + Self.firstCheck, repeating: Self.interval, leeway: .seconds(60))
        timer.setEventHandler { [weak self] in
            guard let self, Preferences.autoUpdate else { return }
            self.checkOnQueue()
        }
        timer.resume()
        self.timer = timer
    }

    /// From the preferences window. The outcome shows in `status`.
    func checkNow() {
        queue.async { self.checkOnQueue() }
    }

    /// `Ryu --update`. True unless the check failed.
    func checkFromCommandLine() -> Bool {
        queue.sync {
            do {
                switch try update() {
                case .upToDate(let version): print("\(version) is the newest")
                case .installed(let version): print("installed \(version); a running copy switches when restarted")
                case .unavailable(let reason): print("not checked: \(reason)")
                case .failed(let reason): print("failed: \(reason)"); return false
                }
                return true
            } catch {
                print("failed: \(error)")
                return false
            }
        }
    }

    /// The input controller after every key (main thread).
    func noteKey(composing: Bool) {
        lastKey = Date()
        self.composing = composing
    }

    // MARK: checking

    private func checkOnQueue() {
        guard !busy else { return }
        busy = true
        DispatchQueue.main.async { self.status.checking = true }
        let outcome: Outcome
        do {
            outcome = try update()
        } catch {
            outcome = .failed("\(error)")
        }
        busy = false
        switch outcome {
        case .upToDate(let version): NSLog("Ryu: update: \(version) is the newest")
        case .installed(let version): NSLog("Ryu: update: installed \(version); restarting when idle")
        case .unavailable(let reason): NSLog("Ryu: update: not checked (\(reason))")
        case .failed(let reason): NSLog("Ryu: update failed: \(reason)")
        }
        DispatchQueue.main.async {
            self.status.checking = false
            self.status.show(outcome, current: self.current)
            if case .installed = outcome { self.restartWhenIdle() }
        }
    }

    /// This copy, as far as updating goes.
    private struct Here {
        let version: Version
        let build: Int
        let key: String
        let repository: String
        let bundle: URL
        var folder: URL { bundle.deletingLastPathComponent() }
    }

    private struct Unavailable: Error { let reason: String }

    private func here() throws -> Here {
        guard let current, let build else { throw Unavailable(reason: "no version in Info.plist") }
        guard let key = info["RyuUpdatePublicKey"] as? String, !key.isEmpty else {
            throw Unavailable(reason: "no RyuUpdatePublicKey in Info.plist")
        }
        guard let repository = info["RyuUpdateRepository"] as? String, !repository.isEmpty else {
            throw Unavailable(reason: "no RyuUpdateRepository in Info.plist")
        }
        let bundle = Bundle.main.bundleURL
        let folder = bundle.deletingLastPathComponent()
        guard folder.lastPathComponent == "Input Methods", FileManager.default.isWritableFile(atPath: folder.path) else {
            throw Unavailable(reason: "\(bundle.path) is not an installed copy")
        }
        return Here(version: current, build: build, key: key, repository: repository, bundle: bundle)
    }

    private func update() throws -> Outcome {
        let here: Here
        do { here = try self.here() } catch let error as Unavailable { return .unavailable(error.reason) }
        if let installed { return .installed(installed) }

        guard let list = URL(string: "https://api.github.com/repos/\(here.repository)/releases?per_page=30") else {
            return .unavailable("bad RyuUpdateRepository \(here.repository)")
        }
        var request = URLRequest(url: list)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        guard let release = try Releases.newest(in: get(request), after: here.version) else {
            return .upToDate(here.version)
        }
        try staged(here) { staging in
            let signature = String(decoding: try get(URLRequest(url: release.signature)), as: UTF8.self)
            let archive = staging.appendingPathComponent(Releases.archiveName)
            try download(release.archive, to: archive)
            _ = try install(archive, signature: signature, expecting: release.version, here: here, staging: staging)
        }
        installed = release.version
        return .installed(release.version)
    }

    /// `Ryu --install-archive Ryu.zip Ryu.zip.sig`: the checks and the swap of
    /// an update, for an archive on disk (to try the updater without a release).
    func installFromCommandLine(archive: String, signature: String) -> Bool {
        queue.sync {
            do {
                let here = try self.here()
                guard let text = FileManager.default.contents(atPath: signature) else { throw Failure("cannot read \(signature)") }
                let version = try staged(here) { staging in
                    try install(URL(fileURLWithPath: archive), signature: String(decoding: text, as: UTF8.self),
                                expecting: nil, here: here, staging: staging)
                }
                print("installed \(version)")
                return true
            } catch let error as Unavailable {
                print("not installed: \(error.reason)")
            } catch {
                print("failed: \(error)")
            }
            return false
        }
    }

    /// A scratch folder next to the bundle (same volume, so the swap is two renames), removed afterwards.
    private func staged<T>(_ here: Here, _ body: (URL) throws -> T) throws -> T {
        let staging = here.folder.appendingPathComponent(".Ryu-update", isDirectory: true)
        let files = FileManager.default
        try? files.removeItem(at: staging)
        try files.createDirectory(at: staging, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: staging) }
        return try body(staging)
    }

    /// Checks the archive and puts the app in it in place of this bundle.
    private func install(_ archive: URL, signature: String, expecting expected: Version?, here: Here,
                         staging: URL) throws -> Version {
        guard UpdateSignature.isValid(signature, for: try Data(contentsOf: archive, options: .alwaysMapped),
                                      publicKey: here.key) else {
            throw Failure("\(archive.lastPathComponent) is not signed with this copy's key")
        }
        let unpacked = staging.appendingPathComponent("new", isDirectory: true)
        try run("/usr/bin/ditto", ["-x", "-k", archive.path, unpacked.path])
        let name = here.bundle.lastPathComponent
        let app = unpacked.appendingPathComponent(name)
        guard let new = NSDictionary(contentsOf: app.appendingPathComponent("Contents/Info.plist")) as? [String: Any]
        else { throw Failure("no \(name) in the archive") }
        guard new["CFBundleIdentifier"] as? String == Bundle.main.bundleIdentifier else {
            throw Failure("the archive holds another app")
        }
        guard let version = (new["CFBundleShortVersionString"] as? String).flatMap(Version.init), version > here.version,
              expected == nil || version == expected,
              let build = (new["CFBundleVersion"] as? String).flatMap({ Int($0) }), build > here.build
        else { throw Failure("the archive holds an older or unexpected version") }
        try run("/usr/bin/codesign", ["--verify", "--strict", app.path])
        // Loads the bundled engine and converts a few words: a copy that would not work here stays out.
        try run(app.appendingPathComponent("Contents/MacOS")
            .appendingPathComponent(new["CFBundleExecutable"] as? String ?? "Ryu").path, ["--self-test"])

        let files = FileManager.default
        let old = staging.appendingPathComponent("old", isDirectory: true)
        try files.createDirectory(at: old, withIntermediateDirectories: true)
        try files.moveItem(at: here.bundle, to: old.appendingPathComponent(name))
        do {
            try files.moveItem(at: app, to: here.bundle)
        } catch {
            try? files.moveItem(at: old.appendingPathComponent(name), to: here.bundle)
            throw error
        }
        try? run("/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister",
                 ["-f", here.bundle.path])
        return version
    }

    // MARK: restart

    private func restartWhenIdle() {
        guard restartTimer == nil else { return }
        restartTimer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            guard let self, !self.composing, Date().timeIntervalSince(self.lastKey) > Self.idleBeforeRestart,
                  !PreferencesWindow.shared.isVisible else { return }
            Engine.shared.flush()
            NSLog("Ryu: update: exiting so the new copy starts at the next key")
            exit(0)
        }
    }

    // MARK: network and tools (on `queue`)

    private func get(_ request: URLRequest) throws -> Data {
        var request = request
        request.setValue("Ryu-Updater", forHTTPHeaderField: "User-Agent")
        var result: Result<Data, Error> = .failure(Failure("no response"))
        let done = DispatchSemaphore(value: 0)
        session.dataTask(with: request) { data, response, error in
            if let error {
                result = .failure(error)
            } else if let status = (response as? HTTPURLResponse)?.statusCode, status != 200 {
                result = .failure(Failure("HTTP \(status) for \(request.url?.absoluteString ?? "")"))
            } else {
                result = .success(data ?? Data())
            }
            done.signal()
        }.resume()
        done.wait()
        return try result.get()
    }

    private func download(_ url: URL, to destination: URL) throws {
        var request = URLRequest(url: url)
        request.setValue("Ryu-Updater", forHTTPHeaderField: "User-Agent")
        var failure: Error?
        let done = DispatchSemaphore(value: 0)
        session.downloadTask(with: request) { location, response, error in
            if let error {
                failure = error
            } else if let status = (response as? HTTPURLResponse)?.statusCode, status != 200 {
                failure = Failure("HTTP \(status) for \(url.absoluteString)")
            } else if let location {
                // The temporary file is gone once this returns.
                do { try FileManager.default.moveItem(at: location, to: destination) } catch { failure = error }
            }
            done.signal()
        }.resume()
        done.wait()
        if let failure { throw failure }
    }

    private func run(_ tool: String, _ arguments: [String], timeout: TimeInterval = 120) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        let done = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in done.signal() }
        try process.run()
        if done.wait(timeout: .now() + timeout) == .timedOut {
            process.terminate()
            throw Failure("\((tool as NSString).lastPathComponent) did not finish in \(Int(timeout)) s")
        }
        guard process.terminationStatus == 0 else {
            throw Failure("\((tool as NSString).lastPathComponent) \(arguments.first ?? "") exited with \(process.terminationStatus)")
        }
    }
}

/// What the preferences window shows about updates.
final class UpdateStatus: ObservableObject {
    @Published var checking = false
    @Published var message: String?

    func show(_ outcome: Updater.Outcome, current: Version?) {
        switch outcome {
        case .upToDate(let version): message = "最新です（\(version)）"
        case .installed(let version): message = "\(version) を入れました。しばらく入力しないでいると切り替わります"
        case .unavailable(let reason): message = "確認できません（\(reason)）"
        case .failed(let reason): message = "失敗しました（\(reason)）。今の版 \(current.map(String.init(describing:)) ?? "") のまま使えます"
        }
    }
}
