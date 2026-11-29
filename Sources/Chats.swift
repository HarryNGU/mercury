// Your chats with Mercury, kept on this Mac so the panel always picks up where you left off.
// One file per chat in ~/Library/Application Support/Bubble/Chats, readable only by your account.
// Screenshots are never kept here, only whether Mercury looked at your screen.

import Foundation

extension Settings {
    /// How long chats are kept: -1 forever, 0 not at all, otherwise days.
    static var chatKeepDays: Int { get { d.object(forKey: "chatKeepDays") as? Int ?? 30 } set { d.set(newValue, forKey: "chatKeepDays") } }
}

/// The earlier message you pointed at when replying, like a quoted reply in a messaging app.
struct ChatReply: Codable, Equatable {
    var text: String
    /// True when you're replying to something you said yourself.
    var mine: Bool
    /// Where the message sits in the chat, so tapping the quote can jump back to it.
    var exchange: Int
    /// Which of Mercury's bubbles in that reply; nil means your own message.
    var part: Int?
    /// Your question about this message, when you replied to several at once.
    var ask: String? = nil
    /// Which message this is, for telling replies apart.
    var key: String { "\(exchange)-\(part ?? -1)" }
}

struct ChatRecord: Codable, Identifiable, Equatable {
    struct Turn: Codable, Equatable {
        var question: String
        var answer: String
        var withScreen: Bool
        var at: Date
        var reactions: [Int: [String]] = [:]
        /// The message this one answers, when you replied to something specific.
        var replyTo: ChatReply? = nil
        /// The messages this one answers, when you replied to several at once (each with its own question).
        var replies: [ChatReply]? = nil
        var figures: String? = nil
    }

    var id = UUID()
    var started = Date()
    var updated = Date()
    /// The Claude Code conversation this chat continues, so Mercury remembers it too.
    var claudeSession: String?
    var turns: [Turn] = []
    /// A name you gave the chat; otherwise it's named after your first question.
    var name: String?

    var title: String {
        if let n = name?.trimmingCharacters(in: .whitespacesAndNewlines), !n.isEmpty { return n }
        let q = turns.first?.question.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return q.isEmpty ? "New chat" : String(q.prefix(60))
    }
}

enum ChatStore {
    /// Coming back after this long starts a fresh chat; the last one stays a tap away.
    static let freshAfter: TimeInterval = 6 * 3600

    static var dir: URL {
        let d = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Bubble/Chats", isDirectory: true)
        if !FileManager.default.fileExists(atPath: d.path) {
            try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
        return d
    }

    private static func file(_ id: UUID) -> URL { dir.appendingPathComponent("\(id.uuidString).json") }

    /// Every saved chat, newest first.
    static func all() -> [ChatRecord] {
        let files = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        // Each file is read and decoded once, then again only when it changes. The chat list asks for this on
        // every redraw, and with many saved chats decoding them all each time made Mercury lag.
        lock.lock(); defer { lock.unlock() }
        var seen: Set<String> = []
        var out: [ChatRecord] = []
        for f in files where f.pathExtension == "json" {
            let stamp = (try? f.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            seen.insert(f.path)
            if let hit = cache[f.path], hit.stamp == stamp { out.append(hit.record); continue }
            guard let r = try? dec.decode(ChatRecord.self, from: Data(contentsOf: f)) else { continue }
            cache[f.path] = (stamp, r); out.append(r)
        }
        for k in cache.keys where !seen.contains(k) { cache[k] = nil }
        return out.sorted { $0.updated > $1.updated }
    }
    private static let lock = NSLock()
    nonisolated(unsafe) private static var cache: [String: (stamp: Date, record: ChatRecord)] = [:]

    static func save(_ c: ChatRecord) {
        guard Settings.chatKeepDays != 0, !c.turns.isEmpty else { return }
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        guard let data = try? enc.encode(c) else { return }
        let url = file(c.id)
        try? data.write(to: url, options: [.atomic, .completeFileProtection])
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    static func delete(_ id: UUID) { try? FileManager.default.removeItem(at: file(id)) }

    static func deleteAll() {
        for c in all() { delete(c.id) }
        LocalPicture.deleteAll()
    }

    /// Removes chats older than you chose to keep them.
    static func prune() {
        let days = Settings.chatKeepDays
        if days == 0 { deleteAll(); return }
        guard days > 0 else { return }
        let cutoff = Date().addingTimeInterval(-Double(days) * 86_400)
        for c in all() where c.updated < cutoff { delete(c.id) }
        LocalPicture.prune(olderThan: cutoff)

    }
}
