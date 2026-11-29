// Accurate captions with Whisper (whisper.cpp), run on this Mac. Optional: Mercury falls back to
// Apple's speech recognition when it isn't set up. Needs the `whisper-cli` tool
// (`brew install whisper-cpp`) and a model file, which Mercury downloads into
// ~/Library/Application Support/Bubble/Models when you ask it to.

import AVFoundation
import Foundation

enum Whisper {
    static let modelName = "ggml-large-v3-turbo-q5_0.bin"
    static let modelSize = "574 MB"
    private static let modelSource = URL(string: "https://huggingface.co/ggerganov/whisper.cpp/resolve/main/ggml-large-v3-turbo-q5_0.bin")!

    static var modelURL: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Bubble/Models", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent(modelName)
    }

    /// Mercury carries its own copy inside the app, so voice works on Macs without Homebrew.
    static var bundled: URL { Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/whisper/whisper-cli") }

    static var binary: URL? {
        [bundled.path, "/opt/homebrew/bin/whisper-cli", "/usr/local/bin/whisper-cli"]
            .first { FileManager.default.isExecutableFile(atPath: $0) }
            .map { URL(fileURLWithPath: $0) }
    }

    static var hasModel: Bool {
        ((try? modelURL.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) > 100_000_000
    }

    static var ready: Bool { binary != nil && hasModel }

    /// Text for a short 16 kHz mono 16-bit clip in whatever language was spoken, Vietnamese and English
    /// mixed included. Runs on this Mac only. Nil if Whisper isn't set up or heard nothing.
    static func quickText(pcm16: Data) async -> String? {
        guard ready, let bin = binary, pcm16.count > 16_000 else { return nil }
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("mercury-\(UUID().uuidString).wav")
        guard (try? WhisperServer.wav(pcm16).write(to: file)) != nil else { return nil }
        defer { try? FileManager.default.removeItem(at: file) }
        return await withCheckedContinuation { c in
            let p = Process()
            p.executableURL = bin
            p.arguments = ["-m", modelURL.path, "-f", file.path, "-l", "auto", "-mc", "0", "-nt", "-np",
                           "-t", "\(max(4, ProcessInfo.processInfo.activeProcessorCount - 2))"]
            let out = Pipe()
            p.standardOutput = out
            p.standardError = FileHandle.nullDevice
            p.terminationHandler = { _ in
                let text = String(data: out.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?
                    .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                c.resume(returning: text.isEmpty ? nil : text)
            }
            do { try p.run() } catch { c.resume(returning: nil) }
        }
    }

    /// Saved with a transcript. Bumped when transcripts get better, so older ones are redone next time they're opened.
    static let engineTag = "whisper2"

    /// What the language picker offers, as (Whisper's code, name).
    static let languages: [(String, String)] = [
        ("auto", "Work it out"), ("en", "English"), ("vi", "Vietnamese"), ("zh", "Chinese"), ("es", "Spanish"), ("fr", "French"),
        ("de", "German"), ("hi", "Hindi"), ("id", "Indonesian"), ("ja", "Japanese"), ("ko", "Korean"), ("th", "Thai"),
    ]

    // MARK: Model download

    static func downloadModel(progress: @escaping @Sendable (Double) -> Void) async throws {
        let tmp = try await Downloader(progress: progress).download(modelSource)
        try? FileManager.default.removeItem(at: modelURL)
        try FileManager.default.moveItem(at: tmp, to: modelURL)
        log("whisper: model downloaded")
    }

    private final class Downloader: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
        let progress: @Sendable (Double) -> Void
        private var cont: CheckedContinuation<URL, Error>?
        init(progress: @escaping @Sendable (Double) -> Void) { self.progress = progress }

        func download(_ url: URL) async throws -> URL {
            try await withCheckedThrowingContinuation { c in
                cont = c
                let session = URLSession(configuration: .default, delegate: self, delegateQueue: nil)
                session.downloadTask(with: url).resume()
            }
        }

        func urlSession(_ s: URLSession, downloadTask: URLSessionDownloadTask, didWriteData _: Int64, totalBytesWritten w: Int64, totalBytesExpectedToWrite t: Int64) {
            if t > 0 { progress(Double(w) / Double(t)) }
        }

        func urlSession(_ s: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
            // The file is deleted when this returns, so move it first.
            let keep = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            do {
                if let http = downloadTask.response as? HTTPURLResponse, http.statusCode != 200 {
                    throw NSError(domain: "Bubble", code: http.statusCode, userInfo: [NSLocalizedDescriptionKey: "Download failed (HTTP \(http.statusCode))."])
                }
                try FileManager.default.moveItem(at: location, to: keep)
                cont?.resume(returning: keep)
            } catch {
                cont?.resume(throwing: error)
            }
            cont = nil
            s.finishTasksAndInvalidate()
        }

        func urlSession(_ s: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            if let error { cont?.resume(throwing: error); cont = nil }
            s.finishTasksAndInvalidate()
        }
    }

    // MARK: Transcribing

    /// Words with timings for the whole recording. `voiced` drops anything Whisper "hears" in
    /// long silences (it sometimes invents text there).
    static func transcribe(_ url: URL, voiced: [TimeSpan], progress: @escaping @Sendable (Double) -> Void) async throws -> [Word] {
        guard let bin = binary, hasModel else { throw NSError(domain: "Bubble", code: 3, userInfo: [NSLocalizedDescriptionKey: "Whisper isn't set up."]) }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("bubble-whisper-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let wav = dir.appendingPathComponent("audio.wav")
        try await writeWAV(from: url, to: wav)

        let lang = await chooseLanguage(bin: bin, wav: wav, voiced: voiced)
        let p = Process()
        p.executableURL = bin
        // One word per segment (-ml 1 -sow), no context carried between windows (-mc 0, which stops
        // Whisper repeating itself in silences), and DTW word timings (-dtw, needs -nfa).
        p.arguments = ["-m", modelURL.path, "-f", wav.path, "-ojf", "-of", dir.appendingPathComponent("out").path,
                       "-ml", "1", "-sow", "-mc", "0", "-nfa", "-dtw", "large.v3.turbo", "-l", lang, "-t", "\(max(4, ProcessInfo.processInfo.activeProcessorCount - 2))", "-pp"]
        let err = Pipe()
        p.standardError = err
        p.standardOutput = FileHandle.nullDevice
        err.fileHandleForReading.readabilityHandler = { h in
            let s = String(decoding: h.availableData, as: UTF8.self)
            // "whisper_print_progress_callback: progress =  45%"
            if let r = s.range(of: #"progress\s*=\s*(\d+)%"#, options: .regularExpression),
               let n = Double(s[r].filter(\.isNumber)) { progress(n / 100) }
        }
        let started = Date()
        try p.run()
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            p.terminationHandler = { _ in c.resume() }
        }
        err.fileHandleForReading.readabilityHandler = nil
        guard p.terminationStatus == 0 else {
            throw NSError(domain: "Bubble", code: Int(p.terminationStatus), userInfo: [NSLocalizedDescriptionKey: "Whisper stopped with an error."])
        }

        struct Out: Decodable {
            struct Seg: Decodable {
                struct Off: Decodable { let from: Int; let to: Int }
                struct Token: Decodable { let text: String; let t_dtw: Int? }
                let offsets: Off
                let text: String
                let tokens: [Token]?
            }
            let transcription: [Seg]
        }
        let data = try Data(contentsOf: dir.appendingPathComponent("out.json"))
        let out = try JSONDecoder().decode(Out.self, from: data)
        var words: [Word] = []
        for seg in out.transcription {
            var t = seg.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if t == "i" || t.hasPrefix("i'") { t = "I" + t.dropFirst() }
            guard !t.isEmpty, !t.hasPrefix("["), !t.hasPrefix("(") else { continue }
            // DTW time (centiseconds) of the word's first real token; segment offsets as a fallback.
            let dtw = seg.tokens?.first(where: { !$0.text.hasPrefix("[_") && ($0.t_dtw ?? -1) >= 0 })?.t_dtw
            let start = dtw.map { Double($0) / 100 } ?? Double(seg.offsets.from) / 1000
            words.append(Word(text: t, start: start, end: start + 0.3))
        }
        words.sort { $0.start < $1.start }
        // Each word lasts until the next one starts (at most a second).
        for i in words.indices {
            let next = i + 1 < words.count ? words[i + 1].start : words[i].start + 0.4
            words[i].end = max(words[i].start + 0.08, min(next, words[i].start + 1))
        }
        // Drop anything "heard" in long silences.
        let padded = voiced.map { TimeSpan(start: $0.start - 0.5, end: $0.end + 0.5) }
        if !padded.isEmpty { words = words.filter { w in padded.contains { w.start < $0.end && w.end > $0.start } } }
        log("whisper: \(words.count) words in \(Int(Date().timeIntervalSince(started)))s")
        return mergePunctuation(withoutInventions(words))
    }

    // MARK: Which language

    /// The Mac's language says nothing about what's spoken in a video: forcing English onto Vietnamese
    /// speech makes Whisper translate it into nonsense. So listen to a few spots. Anyone who mixes
    /// languages gets their other language, because that setting still writes English words as English,
    /// while the English setting mangles everything else.
    private static func chooseLanguage(bin: URL, wav: URL, voiced: [TimeSpan]) async -> String {
        let chosen = Settings.speechLanguage
        guard chosen == "auto" else { return chosen }
        let bytes = (try? wav.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        let length = Double(max(0, bytes - 44)) / 32_000
        let spoken = voiced.reduce(0) { $0 + max(0, $1.end - $1.start) }
        var spots: [Double] = []
        for f in [0.12, 0.3, 0.5, 0.7, 0.88] {
            var left = spoken * f
            var at = length * f
            for v in voiced {
                let d = max(0, v.end - v.start)
                if left <= d { at = v.start + left; break }
                left -= d
            }
            spots.append(max(0, min(at, max(0, length - 20))))
        }
        var found: [(String, Double)] = []
        for at in spots { if let r = await detect(bin: bin, wav: wav, at: at) { found.append(r) } }
        let other = found.filter { $0.0 != "en" && $0.1 >= 0.4 }
        var counts: [String: Int] = [:]
        for f in other { counts[f.0, default: 0] += 1 }
        let picked: String
        if let top = counts.max(by: { $0.value < $1.value }), top.value >= 2 || other.contains(where: { $0.0 == top.key && $0.1 >= 0.8 }) {
            picked = top.key
        } else {
            picked = found.isEmpty ? "auto" : "en"
        }
        log("whisper: language \(picked) from \(found.count) samples")
        return picked
    }

    /// Whisper's guess for 30 seconds of the recording.
    private static func detect(bin: URL, wav: URL, at: Double) async -> (String, Double)? {
        let p = Process()
        p.executableURL = bin
        p.arguments = ["-m", modelURL.path, "-f", wav.path, "-l", "auto", "-dl", "-ot", "\(Int(at * 1000))", "-d", "30000",
                       "-t", "\(max(4, ProcessInfo.processInfo.activeProcessorCount - 2))"]
        let err = Pipe()
        p.standardError = err
        p.standardOutput = err
        guard (try? p.run()) != nil else { return nil }
        let text = await Task.detached { String(decoding: err.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self) }.value
        p.waitUntilExit()
        guard let r = text.range(of: #"auto-detected language: (\w+) \(p = ([0-9.]+)\)"#, options: .regularExpression) else { return nil }
        let parts = text[r].replacingOccurrences(of: "auto-detected language: ", with: "").replacingOccurrences(of: "(p = ", with: "").replacingOccurrences(of: ")", with: "").split(separator: " ")
        guard parts.count == 2, let prob = Double(parts[1]) else { return nil }
        return (String(parts[0]), prob)
    }

    // MARK: Things Whisper makes up

    /// Whisper learned from captioned videos, so over quiet parts it writes channel plugs and gets
    /// stuck repeating a phrase. Take those out.
    private static func withoutInventions(_ input: [Word]) -> [Word] {
        func key(_ w: Word) -> String { w.text.lowercased().trimmingCharacters(in: .punctuationCharacters) }
        var words = input
        // Plugs, from the phrase that starts one to the phrase that ends it.
        let plugs: [([String], [String])] = [
            (["subscribe", "cho", "kênh"], ["hấp", "dẫn"]),
            (["đăng", "kí", "cho", "kênh"], ["hấp", "dẫn"]),
            (["đăng", "ký", "cho", "kênh"], ["hấp", "dẫn"]),
            (["cảm", "ơn", "các", "bạn", "đã", "theo", "dõi"], ["gặp", "lại"]),
            (["để", "không", "bỏ", "lỡ"], ["dẫn"]),
            (["lalaschool"], []),
            (["thanks", "for", "watching"], []),
            (["thank", "you", "for", "watching"], []),
            (["subtitles", "by"], []),
        ]
        var keep = [Bool](repeating: true, count: words.count)
        let keys = words.map(key)
        func match(_ p: [String], at i: Int) -> Bool { i + p.count <= keys.count && Array(keys[i..<(i + p.count)]) == p }
        for i in keys.indices {
            for (start, end) in plugs where match(start, at: i) {
                var last = i + start.count - 1
                if !end.isEmpty, let j = (i..<min(keys.count, i + 24)).first(where: { match(end, at: $0) }) { last = j + end.count - 1 }
                var first = i
                if i > 0, keys[i - 1] == "hãy" || keys[i - 1] == "lalaschool" { first = i - 1 }
                if i > 1, keys[i - 2] == "các", keys[i - 1] == "bạn" { first = i - 2 }
                if i > 2, keys[i - 3] == "các", keys[i - 2] == "bạn", keys[i - 1] == "hãy" { first = i - 3 }
                for k in first...last { keep[k] = false }
            }
        }
        words = zip(words, keep).filter(\.1).map(\.0)
        // A phrase of up to 8 words said over and over: keep it once.
        var out: [Word] = []
        var i = 0
        let k2 = words.map(key)
        while i < words.count {
            var skip = 0
            for n in 1...8 where i + n * 3 <= words.count {
                var repeats = 1
                while i + n * (repeats + 1) <= words.count, Array(k2[i..<(i + n)]) == Array(k2[(i + n * repeats)..<(i + n * (repeats + 1))]) { repeats += 1 }
                if repeats >= (n == 1 ? 6 : 3) { skip = n * (repeats - 1); break }
            }
            if skip > 0 {
                let unit = (1...8).first { u in
                    guard skip % u == 0, i + u + skip <= words.count else { return false }
                    return stride(from: 0, to: skip, by: u).allSatisfy { Array(k2[i..<(i + u)]) == Array(k2[(i + u + $0)..<(i + u + $0 + u)]) }
                } ?? 1
                out.append(contentsOf: words[i..<(i + unit)])
                i += unit + skip
            } else {
                out.append(words[i])
                i += 1
            }
        }
        return out
    }

    /// Whisper sometimes gives punctuation as its own "word"; attach it to the word before.
    private static func mergePunctuation(_ ws: [Word]) -> [Word] {
        var out: [Word] = []
        for w in ws {
            if let last = out.last, w.text.allSatisfy({ $0.isPunctuation }) {
                out[out.count - 1] = Word(text: last.text + w.text, start: last.start, end: max(last.end, w.end))
            } else {
                out.append(w)
            }
        }
        return out
    }

    /// 16 kHz mono 16-bit WAV of the first audio track, which is what whisper.cpp reads.
    private static func writeWAV(from url: URL, to wav: URL) async throws {
        let asset = AVURLAsset(url: url)
        guard let track = try await asset.loadTracks(withMediaType: .audio).first else {
            throw NSError(domain: "Bubble", code: 4, userInfo: [NSLocalizedDescriptionKey: "This recording has no sound."])
        }
        let reader = try AVAssetReader(asset: asset)
        let out = AVAssetReaderTrackOutput(track: track, outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 16_000, AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false, AVLinearPCMIsNonInterleaved: false, AVLinearPCMIsBigEndianKey: false,
        ])
        reader.add(out)
        reader.startReading()
        FileManager.default.createFile(atPath: wav.path, contents: Data(count: 44))
        let h = try FileHandle(forWritingTo: wav)
        try h.seekToEnd()
        var bytes: UInt32 = 0
        while let buf = out.copyNextSampleBuffer() {
            guard let block = CMSampleBufferGetDataBuffer(buf) else { continue }
            let len = CMBlockBufferGetDataLength(block)
            var d = Data(count: len)
            d.withUnsafeMutableBytes { _ = CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: len, destination: $0.baseAddress!) }
            try h.write(contentsOf: d)
            bytes += UInt32(len)
        }
        // Header, now that the length is known.
        var hdr = Data()
        func u32(_ v: UInt32) { var x = v.littleEndian; hdr.append(Data(bytes: &x, count: 4)) }
        func u16(_ v: UInt16) { var x = v.littleEndian; hdr.append(Data(bytes: &x, count: 2)) }
        hdr.append("RIFF".data(using: .ascii)!); u32(36 + bytes)
        hdr.append("WAVEfmt ".data(using: .ascii)!); u32(16); u16(1); u16(1); u32(16_000); u32(32_000); u16(2); u16(16)
        hdr.append("data".data(using: .ascii)!); u32(bytes)
        try h.seek(toOffset: 0)
        try h.write(contentsOf: hdr)
        try h.close()
    }
}

// MARK: - Whisper for voice (dictation and Talk)

/// Keeps whisper.cpp's small server running on this Mac (127.0.0.1 only) once you've used voice,
/// so each dictation is transcribed in about a second without reloading the model.
final class WhisperServer: @unchecked Sendable {
    static let shared = WhisperServer()
    private var process: Process?
    private var port: Int = 0
    private var idle: Timer?
    /// A secret for this launch, like the one BubbleTools uses. whisper-server can't check a key, so the
    /// secret is the start of every address it answers; anything else, a web page included, gets 404.
    /// (Other programs running as you can still read it from the process list, as with any local server.)
    private let secret = UUID().uuidString.replacingOccurrences(of: "-", with: "") + UUID().uuidString.replacingOccurrences(of: "-", with: "")

    private var serverBinary: URL? {
        Whisper.binary.map { $0.deletingLastPathComponent().appendingPathComponent("whisper-server") }
            .flatMap { FileManager.default.isExecutableFile(atPath: $0.path) ? $0 : nil }
    }

    var available: Bool { serverBinary != nil && Whisper.hasModel }

    /// Starts loading the model in the background (call when you start talking).
    func warmUp() {
        guard available, process?.isRunning != true, let bin = serverBinary else { return }
        port = Int.random(in: 52_000...59_000)
        // The languages you speak (Settings, Assistant); see Languages.whisperCode.
        let lang = Languages.whisperCode
        let args = [bin.path, "-m", Whisper.modelURL.path, "--host", "127.0.0.1", "--port", "\(port)", "--request-path", "/\(secret)",
                    "-t", "\(max(4, ProcessInfo.processInfo.activeProcessorCount - 2))", "-l", lang, "-nt"]
        // The server holds about 600 MB, so it must never outlive Mercury, even if Mercury crashes or is
        // force quit: a small shell minder runs it and stops it as soon as Mercury is gone.
        let quoted = args.map { "'" + $0.replacingOccurrences(of: "'", with: "'\\''") + "'" }.joined(separator: " ")
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", "\(quoted) & s=$!; trap 'kill $s 2>/dev/null; exit 0' TERM INT HUP; "
                       + "while kill -0 \(getpid()) 2>/dev/null && kill -0 $s 2>/dev/null; do sleep 2; done; kill $s 2>/dev/null"]
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        do { try p.run(); process = p; log("whisper: voice server starting"); scheduleIdleStop() } catch { log("whisper: server failed: \(error.localizedDescription)") }
    }

    /// Text for a 16 kHz mono 16-bit recording, or nil (then Apple's text is used).
    /// `wait` is how long to give a server that is still loading the model (a cold start can take 20 s or more).
    func transcribe(pcm16: Data, prompt: String, wait: TimeInterval = 20) async -> String? {
        guard available, pcm16.count > 16_000 else { return nil }  // under half a second: nothing said
        warmUp()
        defer { scheduleIdleStop() }
        let wav = Self.wav(pcm16)
        let boundary = "bubble-\(UUID().uuidString)"
        var body = Data()
        func field(_ name: String, _ value: String) {
            body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(value)\r\n".utf8))
        }
        field("response_format", "json")
        field("temperature", "0")
        if !prompt.isEmpty { field("prompt", prompt) }
        body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"voice.wav\"\r\nContent-Type: audio/wav\r\n\r\n".utf8))
        body.append(wav)
        body.append(Data("\r\n--\(boundary)--\r\n".utf8))

        // The server may still be loading the model: keep trying until `wait` runs out.
        let deadline = Date().addingTimeInterval(wait)
        while Date() < deadline {
            var req = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/\(secret)/inference")!)
            req.httpMethod = "POST"
            req.timeoutInterval = 6
            req.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
            req.httpBody = body
            if let (d, r) = try? await URLSession.shared.data(for: req), (r as? HTTPURLResponse)?.statusCode == 200,
               let json = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any], let text = json["text"] as? String {
                // Drop sound labels like *music* or [laughs], then common phrases Whisper "hears" in silence.
                let t = text.replacingOccurrences(of: #"\*[^*]*\*|\[[^\]]*\]|\([^)]*\)"#, with: "", options: .regularExpression)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                let ghosts = ["thank you.", "thanks for watching!", "you", "thank you for watching.", "[blank_audio]", "bye."]
                return t.isEmpty || ghosts.contains(t.lowercased()) ? nil : t
            }
            try? await Task.sleep(for: .milliseconds(300))
        }
        log("whisper: voice server didn't answer in time")
        return nil
    }

    /// Keeps the model loaded a while longer (Mercury Link calls this while the phone is online, so a spoken
    /// request from the phone never waits for a cold start).
    func keepWarm() {
        warmUp()
        scheduleIdleStop()
    }

    /// Frees the memory after 30 minutes without voice.
    private func scheduleIdleStop() {
        DispatchQueue.main.async {
            self.idle?.invalidate()
            self.idle = Timer.scheduledTimer(withTimeInterval: 1800, repeats: false) { [weak self] _ in self?.stop() }
        }
    }

    func stop() {
        process?.terminate()
        process = nil
    }

    /// Stops servers left behind by an earlier Mercury that didn't get to stop them (before the minder existed).
    static func stopLeftovers() {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/pkill")
        p.arguments = ["-P", "1", "-f", "whisper-server -m \(Whisper.modelURL.path)"]
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try? p.run()
    }

    static func wav(_ pcm: Data) -> Data {
        var h = Data()
        func u32(_ v: UInt32) { var x = v.littleEndian; h.append(Data(bytes: &x, count: 4)) }
        func u16(_ v: UInt16) { var x = v.littleEndian; h.append(Data(bytes: &x, count: 2)) }
        h.append(Data("RIFF".utf8)); u32(36 + UInt32(pcm.count))
        h.append(Data("WAVEfmt ".utf8)); u32(16); u16(1); u16(1); u32(16_000); u32(32_000); u16(2); u16(16)
        h.append(Data("data".utf8)); u32(UInt32(pcm.count))
        return h + pcm
    }
}
