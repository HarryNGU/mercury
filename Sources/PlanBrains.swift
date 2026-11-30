import Foundation

// Answering with the AI plan you already pay for, instead of a separate key. Mercury uses Claude Code for a
// Claude plan; this does the same for ChatGPT (OpenAI's Codex tool, signed in with your ChatGPT account, so
// Plus and Pro plans count) and for Google (the Antigravity tool, signed in with your Google account,
// including its free plan). Both run on your Mac and answer only: Codex runs read only, and Antigravity's
// actions are refused because Mercury never pre-approves them. Nothing here needs or stores a key.

enum PlanCLI: String {
    case codex, antigravity, grok

    /// The plan, as you'd call it.
    var planName: String { switch self { case .codex: "ChatGPT"; case .antigravity: "Google"; case .grok: "Grok" } }
    /// The maker's own tool that does the signing in.
    var toolName: String { switch self { case .codex: "Codex"; case .antigravity: "Antigravity"; case .grok: "Grok CLI" } }
    var maker: String { switch self { case .codex: "OpenAI"; case .antigravity: "Google"; case .grok: "xAI" } }

    var command: String { switch self { case .codex: "codex"; case .antigravity: "agy"; case .grok: "grok" } }
    /// Codex and Grok sign in with a `login` command Mercury can run itself; Antigravity signs in inside its chat.
    var hasLoginCommand: Bool { self != .antigravity }
    /// The brain that answers with this plan.
    var brain: AssistantBrain { switch self { case .codex: .codex; case .antigravity: .antigravity; case .grok: .grokPlan } }

    /// Where the tool usually lives. Looked for on every check, so installing it is noticed straight away.
    var binary: URL? {
        // Tests point this at a stand in script with -planBinarycodex or -planBinaryantigravity.
        if let test = Settings.d.string(forKey: "planBinary" + rawValue), !test.isEmpty { return URL(fileURLWithPath: test) }
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        // Mercury's own copy first: it was checked against the maker's signature when installed.
        var paths = [PlanInstall.binary(self).path, home + "/.grok/bin/" + command, home + "/.local/bin/" + command, "/opt/homebrew/bin/" + command, "/usr/local/bin/" + command,
                     home + "/.npm-global/bin/" + command, home + "/.volta/bin/" + command, home + "/.bun/bin/" + command]
        // Node version managers keep one folder per Node version.
        let nvm = home + "/.nvm/versions/node"
        if let versions = try? FileManager.default.contentsOfDirectory(atPath: nvm) {
            paths += versions.sorted(by: >).map { "\(nvm)/\($0)/bin/\(command)" }
        }
        return paths.first { FileManager.default.isExecutableFile(atPath: $0) }.map { URL(fileURLWithPath: $0) }
    }

    /// One line to paste into Terminal to install it. These are OpenAI's and Google's own installers.
    var installCommand: String {
        switch self {
        case .codex: "npm install -g @openai/codex"
        case .antigravity: "curl -fsSL https://antigravity.google/cli/install.sh | bash"
        case .grok: "curl -fsSL https://x.ai/cli/install.sh | bash"
        }
    }

    var installNote: String {
        self == .codex
            ? "This needs Node.js. If Terminal says npm isn't found, install Node from nodejs.org first, then run it again."
            : "Google's installer puts it in your home folder. It takes under a minute."
    }

    /// Opens Terminal to sign in. You sign in in your browser; Mercury notices by itself.
    func openSignIn() {
        guard let bin = binary else { return }
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("Sign in to \(planName) for Mercury.command")
        let quoted = "'" + bin.path.replacingOccurrences(of: "'", with: "'\\''") + "'"
        let run = hasLoginCommand ? "\(quoted) login" : quoted
        let after = hasLoginCommand
            ? "When it says you're logged in, close this window and go back to Mercury."
            : "Choose to sign in with your Google account. Once you're signed in and see the chat, close this window and go back to Mercury."
        let script = """
        #!/bin/zsh
        clear
        echo "Signing \(planName) in for Mercury. Your browser will open: sign in there."
        echo "\(after)"
        echo
        export PATH="\(bin.deletingLastPathComponent().path):/opt/homebrew/bin:/usr/local/bin:$PATH"
        \(run)
        """
        try? script.write(to: file, atomically: true, encoding: .utf8)
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: file.path)
        Process.launchedProcessOrNil(open: file)
        log("plan: opened sign in for \(rawValue)")
    }

    /// Whether you're signed in. Codex says so directly; Antigravity has no status command, so it answers a
    /// one word test (only when you press Connect).
    func signedIn() async -> Bool {
        guard let bin = binary else { return false }
        if self == .grok {
            // Grok keeps its sign in in ~/.grok/auth.json (or $GROK_HOME) and has no status command.
            let env = ProcessInfo.processInfo.environment["GROK_HOME"]
            let home = env.map { URL(fileURLWithPath: $0) } ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".grok")
            return FileManager.default.fileExists(atPath: home.appendingPathComponent("auth.json").path)
        }
        if self == .codex {
            let r = await PlanRunner.run(bin, ["login", "status"], stdin: nil, timeout: 15)
            return r.status == 0
        }
        let r = await PlanRunner.run(bin, ["-p", "Reply with the single word OK.", "--output-format", "json"], stdin: nil, timeout: 60)
        let json = (try? JSONSerialization.jsonObject(with: Data(r.out.utf8))) as? [String: Any]
        return r.status == 0 && (json?["status"] as? String)?.lowercased() != "error" && (json?["response"] as? String) != nil
    }
}

/// Runs one of the tools and collects what it prints.
enum PlanRunner {
    struct Result { var status: Int32; var out: String; var err: String }

    static func environment(for bin: URL) -> [String: String] {
        var env = ProcessInfo.processInfo.environment
        let extra = [bin.deletingLastPathComponent().path, "/opt/homebrew/bin", "/usr/local/bin"]
        env["PATH"] = (extra + [env["PATH"] ?? "/usr/bin:/bin"]).joined(separator: ":")
        // A key in the environment would quietly bill the key instead of the plan.
        for k in ["OPENAI_API_KEY", "CODEX_API_KEY", "GEMINI_API_KEY", "GOOGLE_API_KEY", "XAI_API_KEY"] { env[k] = nil }
        env["GROK_DISABLE_AUTOUPDATER"] = "1"
        return env
    }

    static func run(_ bin: URL, _ args: [String], stdin: String?, timeout: TimeInterval, cwd: URL? = nil) async -> Result {
        await withCheckedContinuation { c in
            let p = Process()
            p.executableURL = bin
            p.arguments = args
            p.environment = environment(for: bin)
            if let cwd { p.currentDirectoryURL = cwd }
            let out = Pipe(), err = Pipe(), inn = Pipe()
            p.standardOutput = out; p.standardError = err; p.standardInput = inn
            let lock = NSLock()
            var done = false
            func finish(_ r: Result) { lock.lock(); defer { lock.unlock() }; if !done { done = true; c.resume(returning: r) } }
            p.terminationHandler = { proc in
                let o = String(data: out.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
                let e = String(data: err.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
                finish(Result(status: proc.terminationStatus, out: o, err: e))
            }
            do { try p.run() } catch { finish(Result(status: -1, out: "", err: error.localizedDescription)); return }
            if let stdin { inn.fileHandleForWriting.write(Data(stdin.utf8)) }
            try? inn.fileHandleForWriting.close()
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { if p.isRunning { p.terminate() } }
        }
    }
}

/// Asks your ChatGPT or Google plan a question, with the same instructions the other brains get.
enum PlanBrain {
    static func ask(_ cli: PlanCLI, question: String, history: [AssistantClient.Turn], screenshot: Data?, transcript: String,
                    onText: @escaping @MainActor (String) -> Void) async throws {
        guard let bin = cli.binary else {
            throw LiveListener.Failure("Set up your \(cli.planName) plan in Mercury, Settings, Assistant first.")
        }
        // A fresh folder per question: the tool only ever sees this folder and the screenshot in it.
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("mercury-plan-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        var shotFile: URL?
        if let screenshot {
            let f = dir.appendingPathComponent("screen.jpg")
            if (try? screenshot.write(to: f)) != nil { shotFile = f }
        }

        var prompt = "<instructions>\n\(AssistantClient.answerOnlySystem)\nDon't run commands or change files with your own tools: put them in Mercury's ```run blocks, and use its [[open: ...]] and [[play: ...]] lines, as described above.\n</instructions>\n\n"
        let past = history.suffix(8).filter { !$0.answer.isEmpty }
        if !past.isEmpty {
            prompt += "<earlier_in_this_chat>\n" + past.map { "Me: \($0.question)\nYou: \($0.answer)" }.joined(separator: "\n\n") + "\n</earlier_in_this_chat>\n\n"
        }
        if !transcript.isEmpty { prompt += "<recent_conversation>\n\(transcript)\n</recent_conversation>\n\n" }
        if shotFile != nil {
            prompt += cli == .codex ? "(The attached image is a screenshot of my screen right now.)\n\n"
                    : cli == .grok ? "(A screenshot of my screen right now is the file screen.jpg in this folder. Read it with read_file and look at it.)\n\n"
                                    : "(A screenshot of my screen right now is the file screen.jpg in this folder. Look at it.)\n\n"
        }
        prompt += question

        let result: PlanRunner.Result
        if cli == .codex {
            var args = ["exec", "--json", "--skip-git-repo-check", "--ephemeral", "--sandbox", "read-only", "-C", dir.path]
            if let shotFile { args += ["-i", shotFile.path] }
            args.append("-")
            result = await PlanRunner.run(bin, args, stdin: prompt, timeout: 180, cwd: dir)
        } else if cli == .grok {
            // Answer only: it may read the folder (for the screenshot) and nothing else.
            let args = ["-p", prompt, "--output-format", "json", "--no-auto-update", "--cwd", dir.path,
                        "--tools", "read_file,list_dir",
                        "--disallowed-tools", "run_terminal_cmd,search_replace,web_search,web_fetch,Agent",
                        "--max-turns", "4"]
            result = await PlanRunner.run(bin, args, stdin: nil, timeout: 180, cwd: dir)
        } else {
            result = await PlanRunner.run(bin, ["-p", prompt, "--output-format", "json"], stdin: nil, timeout: 180, cwd: dir)
        }
        try Task.checkCancellation()
        let answer = cli == .codex ? codexAnswer(result.out) : cli == .grok ? grokAnswer(result.out) : antigravityAnswer(result.out)
        if let text = answer.text, !text.isEmpty { await onText(text); return }
        let problem = answer.error ?? result.err
        log("plan: \(cli.rawValue) failed, status \(result.status)")
        throw LiveListener.Failure(friendly(cli, problem))
    }

    /// The final message from Codex's event stream, or its error.
    static func codexAnswer(_ out: String) -> (text: String?, error: String?) {
        var texts: [String] = []
        var error: String?
        for line in out.split(separator: "\n") {
            guard let ev = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any] else { continue }
            let type = ev["type"] as? String ?? ""
            if type == "item.completed", let item = ev["item"] as? [String: Any],
               item["type"] as? String == "agent_message", let t = item["text"] as? String { texts.append(t) }
            if type == "turn.failed" || type == "error" {
                error = ((ev["error"] as? [String: Any])?["message"] as? String) ?? (ev["message"] as? String) ?? error
            }
        }
        return (texts.isEmpty ? nil : texts.joined(separator: "\n\n"), error)
    }

    /// The answer from Grok's JSON result ({"text": ...}), or its error ({"type": "error", "message": ...}).
    static func grokAnswer(_ out: String) -> (text: String?, error: String?) {
        let line = out.split(separator: "\n").last { $0.hasPrefix("{") }.map(String.init) ?? out
        guard let json = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any] else { return (nil, nil) }
        if json["type"] as? String == "error" { return (nil, json["message"] as? String ?? "error") }
        return (json["text"] as? String, nil)
    }

    /// The answer from Antigravity's JSON envelope, or its error.
    static func antigravityAnswer(_ out: String) -> (text: String?, error: String?) {
        guard let json = (try? JSONSerialization.jsonObject(with: Data(out.utf8))) as? [String: Any] else { return (nil, nil) }
        let err = (json["error"] as? String) ?? ((json["error"] as? [String: Any])?["message"] as? String)
        if (json["status"] as? String)?.lowercased() == "error" { return (nil, err ?? "error") }
        return (json["response"] as? String, err)
    }

    static func friendly(_ cli: PlanCLI, _ raw: String) -> String {
        let r = raw.lowercased()
        if r.contains("log in") || r.contains("login") || r.contains("not logged") || r.contains("authenticat") || r.contains("sign in") {
            return "Your \(cli.planName) sign in has run out. Sign in again in Mercury, Settings, Assistant."
        }
        if r.contains("usage limit") || r.contains("rate limit") || r.contains("quota") || r.contains("credit") {
            return "You've reached your \(cli.planName) plan's limit for now. It resets after a while, or switch to another AI in Settings, Assistant."
        }
        if r.isEmpty { return "\(cli.toolName) didn't answer. Try again, or check you're still signed in in Settings, Assistant." }
        return "\(cli.planName) couldn't answer: \(raw.trimmingCharacters(in: .whitespacesAndNewlines).prefix(200))"
    }
}

private extension Process {
    /// Opens a file with its default app (Terminal for a .command file).
    static func launchedProcessOrNil(open file: URL) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        p.arguments = [file.path]
        try? p.run()
    }
}
