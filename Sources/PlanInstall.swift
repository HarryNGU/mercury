import Foundation
import CryptoKit
import Security

// Putting the AI companies' own tools on the Mac with one press, so a ChatGPT, Google or SuperGrok plan works
// without Node, npm or Terminal. Each tool comes from its maker's own download:
//   Codex (OpenAI): github.com/openai/codex releases, checked against the SHA 256 GitHub publishes.
//   Antigravity (Google): Google's release manifest, checked against the SHA 512 it lists.
//   Grok CLI (xAI): x.ai/cli, the same files xAI's installer fetches (xAI publishes no checksum).
// Whatever the source, Mercury only keeps the program if Apple's code signature check passes for the maker's
// developer team, the same signature notarisation is built on. It lives in Mercury's own folder and nothing
// else on the Mac changes: no shell setup, no PATH edits.

enum PlanInstall {
    struct Failure: LocalizedError { let errorDescription: String?; init(_ s: String) { errorDescription = s } }

    /// Each maker's Apple developer team, as printed by `codesign -dv` on their notarised tool.
    static func team(_ c: PlanCLI) -> String {
        switch c {
        case .codex: "2DC432GLL2"        // OpenAI OpCo, LLC
        case .antigravity: "EQHXZ8M8AV"  // Google LLC
        case .grok: "5Y6N3AJ54S"         // X.AI Corporation
        }
    }

    /// Roughly how big the download is, for the setup screen.
    static func sizeMB(_ c: PlanCLI) -> Int {
        switch c { case .codex: 120; case .antigravity: 90; case .grok: 190 }
    }

    /// Where Mercury keeps its copy. PlanCLI.binary looks here first.
    static func binary(_ c: PlanCLI) -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("Mercury/Tools/\(c.command)")
    }

    static var appleSilicon: Bool {
        var v: Int32 = 0; var n = MemoryLayout<Int32>.size
        // True even when Mercury itself runs under Rosetta.
        return sysctlbyname("hw.optional.arm64", &v, &n, nil, 0) == 0 && v == 1
    }

    /// What to download and how to check it.
    private struct Plan { var url: URL; var hosts: [String]; var sha256: String?; var sha512: String?; var tarMember: String?; var version: String }

    private static func plan(_ c: PlanCLI) async throws -> Plan {
        let arm = appleSilicon
        switch c {
        case .codex:
            var req = URLRequest(url: URL(string: "https://api.github.com/repos/openai/codex/releases/latest")!, timeoutInterval: 30)
            req.setValue("application/vnd.github+json", forHTTPHeaderField: "accept")
            let name = arm ? "codex-aarch64-apple-darwin" : "codex-x86_64-apple-darwin"
            guard let json = try await fetchJSON(req),
                  let asset = (json["assets"] as? [[String: Any]])?.first(where: { $0["name"] as? String == name + ".tar.gz" }),
                  let url = (asset["browser_download_url"] as? String).flatMap(URL.init(string:)),
                  let digest = (asset["digest"] as? String)?.replacingOccurrences(of: "sha256:", with: ""), digest.count == 64
            else { throw Failure("Couldn't reach OpenAI's Codex download on GitHub. Check the internet and try again.") }
            return Plan(url: url, hosts: ["github.com"], sha256: digest.lowercased(), sha512: nil, tarMember: name, version: json["tag_name"] as? String ?? "?")
        case .antigravity:
            let manifest = URL(string: "https://antigravity-cli-auto-updater-974169037036.us-central1.run.app/manifests/\(arm ? "darwin_arm64" : "darwin_amd64").json")!
            guard let json = try await fetchJSON(URLRequest(url: manifest, timeoutInterval: 30)),
                  let url = (json["url"] as? String).flatMap(URL.init(string:)),
                  let sum = json["sha512"] as? String, sum.count == 128
            else { throw Failure("Couldn't reach Google's Antigravity download. Check the internet and try again.") }
            return Plan(url: url, hosts: ["storage.googleapis.com"], sha256: nil, sha512: sum.lowercased(), tarMember: "antigravity", version: json["version"] as? String ?? "?")
        case .grok:
            guard let (data, r) = try? await URLSession.shared.data(from: URL(string: "https://x.ai/cli/stable")!),
                  (r as? HTTPURLResponse)?.statusCode == 200,
                  let v = String(data: data, encoding: .utf8)?.split(separator: "\n").first.map({ $0.trimmingCharacters(in: .whitespaces) }),
                  v.range(of: #"^[0-9]+\.[0-9]+\.[0-9]+(-[A-Za-z0-9._]+)?$"#, options: .regularExpression) != nil
            else { throw Failure("Couldn't reach xAI's Grok download. Check the internet and try again.") }
            let url = URL(string: "https://x.ai/cli/grok-\(v)-macos-\(arm ? "aarch64" : "x86_64")")!
            return Plan(url: url, hosts: ["x.ai"], sha256: nil, sha512: nil, tarMember: nil, version: v)
        }
    }

    /// Downloads, checks and installs the tool. `progress` gets 0...1 while downloading.
    static func install(_ c: PlanCLI, progress: @escaping @MainActor (Double) -> Void) async throws {
        let p = try await plan(c)
        guard p.url.scheme == "https", let host = p.url.host, p.hosts.contains(host) else {
            throw Failure("The \(c.toolName) download pointed somewhere unexpected, so I stopped.")
        }
        let file = try await download(p.url, progress: progress)
        defer { try? FileManager.default.removeItem(at: file) }

        // The maker's checksum, when they publish one.
        if let want = p.sha256, try sha(of: file, SHA256()) != want { throw mismatch(c) }
        if let want = p.sha512, try sha(of: file, SHA512()) != want { throw mismatch(c) }

        let work = FileManager.default.temporaryDirectory.appendingPathComponent("mercury-tool-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: work) }
        let program: URL
        if let member = p.tarMember {
            let tar = Process()
            tar.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
            tar.arguments = ["-xzf", file.path, "-C", work.path, member]
            try tar.run(); tar.waitUntilExit()
            program = work.appendingPathComponent(member)
            guard tar.terminationStatus == 0, FileManager.default.fileExists(atPath: program.path) else {
                throw Failure("Couldn't unpack \(c.toolName). Try again.")
            }
        } else {
            program = work.appendingPathComponent(c.command)
            try FileManager.default.moveItem(at: file, to: program)
        }

        // Signed by the maker, and untouched since.
        guard signed(program, team: team(c)) else {
            log("plan install: \(c.rawValue) signature check failed")
            throw Failure("\(c.toolName) wasn't signed by \(c.maker), so I didn't install it.")
        }

        let dest = binary(c)
        try FileManager.default.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? FileManager.default.removeItem(at: dest)
        try FileManager.default.moveItem(at: program, to: dest)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dest.path)
        log("plan install: \(c.rawValue) \(p.version) installed")
    }

    private static func mismatch(_ c: PlanCLI) -> Failure {
        log("plan install: \(c.rawValue) checksum mismatch")
        return Failure("The download didn't match \(c.maker)'s checksum, so I threw it away. Try again.")
    }

    /// Apple's code signature check against the maker's team.
    static func signed(_ url: URL, team: String) -> Bool {
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess, let code else { return false }
        var requirement: SecRequirement?
        let text = "anchor apple generic and certificate leaf[subject.OU] = \"\(team)\"" as CFString
        guard SecRequirementCreateWithString(text, [], &requirement) == errSecSuccess else { return false }
        let flags = SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSStrictValidate)
        return SecStaticCodeCheckValidity(code, flags, requirement) == errSecSuccess
    }

    static func sha<H: HashFunction>(of url: URL, _ start: H) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = start
        while let chunk = try handle.read(upToCount: 4 << 20), !chunk.isEmpty { hasher.update(data: chunk) }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private static func fetchJSON(_ req: URLRequest) async throws -> [String: Any]? {
        guard let (data, r) = try? await URLSession.shared.data(for: req), (r as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    }

    private static func download(_ url: URL, progress: @escaping @MainActor (Double) -> Void) async throws -> URL {
        let watcher = Watcher(progress)
        let session = URLSession(configuration: .default, delegate: watcher, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        let (temp, response) = try await session.download(from: url)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw Failure("The download failed. Try again.") }
        // URLSession deletes its file when this returns, so keep our own copy.
        let kept = FileManager.default.temporaryDirectory.appendingPathComponent("mercury-tool-\(UUID().uuidString).download")
        try FileManager.default.moveItem(at: temp, to: kept)
        return kept
    }

    private final class Watcher: NSObject, URLSessionDownloadDelegate {
        let report: @MainActor (Double) -> Void
        init(_ report: @escaping @MainActor (Double) -> Void) { self.report = report }
        func urlSession(_ s: URLSession, downloadTask: URLSessionDownloadTask, didWriteData _: Int64, totalBytesWritten done: Int64, totalBytesExpectedToWrite total: Int64) {
            guard total > 0 else { return }
            let f = Double(done) / Double(total)
            Task { @MainActor in report(f) }
        }
        func urlSession(_ s: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {}
    }

    // MARK: Signing in without Terminal

    private static var loginProcess: Process?

    /// Runs the tool's own `login` (Codex and Grok have one), which opens the browser on the maker's sign in
    /// page and finishes by itself. Mercury never sees the password or the token. Returns false for a tool
    /// without a login command (Antigravity signs in inside its own chat, so that one still uses Terminal).
    @discardableResult
    static func startLogin(_ c: PlanCLI, onLink: @escaping @MainActor (URL) -> Void) -> Bool {
        guard c.hasLoginCommand, let bin = c.binary else { return false }
        loginProcess?.terminate()   // only one can listen for the browser's answer
        let p = Process()
        p.executableURL = bin
        p.arguments = ["login"]
        p.environment = PlanRunner.environment(for: bin)
        let out = Pipe()
        p.standardOutput = out; p.standardError = out; p.standardInput = FileHandle.nullDevice
        let sent = Box(false)
        out.fileHandleForReading.readabilityHandler = { h in
            let data = h.availableData
            guard !data.isEmpty, !sent.value, let text = String(data: data, encoding: .utf8),
                  let r = text.range(of: #"https://(auth\.openai\.com|auth\.x\.ai|accounts\.x\.ai)/\S+"#, options: .regularExpression),
                  let link = URL(string: String(text[r])) else { return }
            sent.value = true
            Task { @MainActor in onLink(link) }
        }
        p.terminationHandler = { _ in out.fileHandleForReading.readabilityHandler = nil }
        do { try p.run() } catch { log("plan login: \(error.localizedDescription)"); return false }
        loginProcess = p
        // Give up after ten minutes so the port isn't held forever.
        DispatchQueue.global().asyncAfter(deadline: .now() + 600) { if p.isRunning { p.terminate() } }
        log("plan login: started \(c.rawValue)")
        return true
    }

    private final class Box: @unchecked Sendable { var value: Bool; init(_ v: Bool) { value = v } }
}
