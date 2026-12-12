import Foundation

/// What was heard and answered, kept on this Mac in history/YYYY-MM-DD.jsonl (one JSON object per line)
/// and fed back to Claude as a small digest, so a repeated or related question is answered consistently.
/// Session content only. Used from the main thread; files are written and removed off it.
final class HistoryStore {
    struct Entry: Codable, Equatable {
        var time: Date
        var heard: String
        var answerEN = ""
        var answerVI = ""
    }

    /// Kept on disk this long, then deleted at launch.
    static let days = 35
    /// Characters of digest items; with the note around them the prompt block stays under 3,000.
    static let digestLimit = 2500
    /// Of those, held for related earlier days, so a talkative today cannot push them all out.
    static let earlierShare = 800

    /// An entry with what matching needs, worked out once when it is read or added.
    private struct Stored {
        let entry: Entry
        let key: String
        let words: Set<String>

        init(_ entry: Entry) {
            self.entry = entry
            key = " " + HistoryStore.split(entry.heard).joined(separator: " ") + " "
            words = HistoryStore.keywords(entry.heard + " " + entry.answerEN)
        }
    }

    /// Oldest first. Confined to `queue`, whose first job reads the files, so launch does not wait for them.
    private var stored: [Stored] = []
    private let directory: URL
    private let queue = DispatchQueue(label: "undertone.history", qos: .utility)

    init(directory: URL, now: Date = Date()) {
        self.directory = directory
        queue.async { [self] in load(now: now) }
    }

    /// The last `days` of the log, oldest first.
    var entries: [Entry] { queue.sync { stored.map(\.entry) } }

    private func load(now: Date) {
        let oldest = Self.fileName(for: now.addingTimeInterval(-Double(Self.days) * 86_400))
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        // Days that have left the window are deleted; only files named by this store.
        for name in names
        where name < oldest && name.range(of: #"^\d{4}-\d{2}-\d{2}\.jsonl$"#, options: .regularExpression) != nil {
            try? FileManager.default.removeItem(at: directory.appendingPathComponent(name))
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        stored = names.filter { $0.hasSuffix(".jsonl") && $0 >= oldest }.sorted().flatMap { name -> [Stored] in
            let text = (try? String(contentsOf: directory.appendingPathComponent(name), encoding: .utf8)) ?? ""
            // A line cut off by a crash is skipped, not fatal.
            return text.split(separator: "\n").compactMap {
                (try? decoder.decode(Entry.self, from: Data($0.utf8))).map(Stored.init)
            }
        }
    }

    func add(_ entry: Entry) {
        queue.async { [self] in
            stored.append(Stored(entry))
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            guard var line = try? encoder.encode(entry) else { return }
            line.append(0x0A)
            do {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                let file = directory.appendingPathComponent(Self.fileName(for: entry.time))
                if !FileManager.default.fileExists(atPath: file.path) {
                    try line.write(to: file)
                } else {
                    let handle = try FileHandle(forWritingTo: file)
                    defer { try? handle.close() }
                    try handle.seekToEnd()
                    try handle.write(contentsOf: line)
                }
            } catch {
                DebugLog.log("history not saved: \(error.localizedDescription)")
            }
        }
    }

    func clear() {
        queue.async { [self] in
            stored = []
            try? FileManager.default.removeItem(at: directory)
        }
    }

    /// Waits for pending writes.
    func flush() { queue.sync {} }

    /// What to send along with `question`, at most `digestLimit` characters, one item per question, each with
    /// its day: today's entries first, newest first; then, from the earlier days, only those sharing a keyword
    /// with `question`, most shared first, which get at least `earlierShare` of the room when there are any. Entries logged since `questionStart` answered pieces of the question
    /// being asked now: left out.
    func digest(before questionStart: Date, question: String = "", calendar: Calendar = .current) -> String {
        let oldest = questionStart.addingTimeInterval(-Double(Self.days) * 86_400)
        let today = calendar.startOfDay(for: questionStart)
        let asked = Self.keywords(question)
        let candidates = queue.sync {
            stored.reversed().compactMap { item -> (item: Stored, score: Int)? in
                let time = item.entry.time
                guard time < questionStart, time >= oldest else { return nil }
                let score = asked.intersection(item.words).count
                return time >= today || score > 0 ? (item, score) : nil
            }
        }
        // Newest first: drop the same question again, and an earlier piece of a longer one heard within a minute.
        var seen: Set<String> = []
        var recent: [Stored] = []
        let unique = candidates.filter { candidate in
            let item = candidate.item
            recent.removeAll { $0.entry.time.timeIntervalSince(item.entry.time) >= 60 }
            guard !seen.contains(item.key), !recent.contains(where: { $0.key.contains(item.key) }) else { return false }
            seen.insert(item.key)
            recent.append(item)
            return true
        }
        func line(_ candidate: (item: Stored, score: Int)) -> String {
            let entry = candidate.item.entry
            let age = calendar.dateComponents([.day], from: calendar.startOfDay(for: entry.time), to: today).day ?? 0
            let day = age == 0 ? "today" : age == 1 ? "yesterday" : "\(age) days ago"
            let heard = "- (\(day)) Heard: " + Self.clip(entry.heard, to: 300)
            return entry.answerEN.isEmpty ? heard : heard + "\n  Answered: " + Self.clip(entry.answerEN, to: 400)
        }
        let todays = unique.filter { $0.item.entry.time >= today }.lazy.map(line)
        let earlier = unique.filter { $0.item.entry.time < today }
            .sorted { ($0.score, $0.item.entry.time) > ($1.score, $1.item.entry.time) }.lazy.map(line)
        // Today may use what the earlier days do not need of their share; they then take all that is left.
        let held = Self.fitting(earlier, in: Self.earlierShare).size
        let first = Self.fitting(todays, in: Self.digestLimit - held)
        let rest = Self.fitting(earlier, in: Self.digestLimit - first.size)
        return (first.lines + rest.lines).joined(separator: "\n")
    }

    /// The leading lines that fit in `budget` characters, line breaks counted.
    private static func fitting(_ lines: some Sequence<String>, in budget: Int) -> (lines: [String], size: Int) {
        var taken: [String] = []
        var size = 0
        for line in lines {
            if size + line.count + 1 > budget { break }
            taken.append(line)
            size += line.count + 1
        }
        return (taken, size)
    }

    private static func split(_ text: String) -> [String] {
        text.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init)
    }

    /// The words that say what a sentence is about, plural "s" dropped.
    static func keywords(_ text: String) -> Set<String> {
        Set(split(text).compactMap { word in
            guard word.count > 2, !stopWords.contains(word) else { return nil }
            var stem = word
            if stem.count > 3, stem.hasSuffix("s"), !stem.hasSuffix("ss") {
                stem.removeLast()
                if stem.hasSuffix("she") || stem.hasSuffix("che") || stem.hasSuffix("sse") { stem.removeLast() }
            }
            return stopWords.contains(stem) ? nil : stem
        })
    }

    /// Words too common in this kind of talk to tie two questions together.
    private static let stopWords = Set("""
    the and but for with from about into onto over under out off not nor you your yours our their his her its \
    them they she him who whom whose what which why how when where can could would will should shall may might \
    must are was were been being have has had does did done don doesn didn isn aren wasn won can't that this \
    these those there here then than some any all each every other another more most much many few very just \
    also only same own such too yes okay please thank thanks well now today tell give explain describe name list \
    say said ask know think want need like get got make made use used using work working job take put see look \
    keep one two three first second next last thing things way ways time day good best new different difference \
    between before after during again question answer example kind type food cook cooking kitchen chef
    """.split(whereSeparator: \.isWhitespace).map(String.init))

    /// One line, cut to `limit` characters.
    private static func clip(_ text: String, to limit: Int) -> String {
        let line = text.split(whereSeparator: \.isNewline).joined(separator: " ")
        return line.count <= limit ? line : line.prefix(limit - 1) + "…"
    }

    static func fileName(for date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.string(from: date) + ".jsonl"
    }
}
