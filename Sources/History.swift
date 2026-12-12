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

    static let days = 7
    /// Characters of digest items; with the note around them the prompt block stays under 3,000.
    static let digestLimit = 2500

    /// The last `days` of the log, oldest first.
    private(set) var entries: [Entry]
    private let directory: URL
    private let queue = DispatchQueue(label: "undertone.history", qos: .utility)

    init(directory: URL, now: Date = Date()) {
        self.directory = directory
        let oldest = Self.fileName(for: now.addingTimeInterval(-Double(Self.days) * 86_400))
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        // Days that have left the digest window are deleted; only files named by this store.
        let expired = names.filter {
            $0 < oldest && $0.range(of: #"^\d{4}-\d{2}-\d{2}\.jsonl$"#, options: .regularExpression) != nil
        }
        queue.async { expired.forEach { try? FileManager.default.removeItem(at: directory.appendingPathComponent($0)) } }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        entries = names.filter { $0.hasSuffix(".jsonl") && $0 >= oldest }.sorted().flatMap { name -> [Entry] in
            let text = (try? String(contentsOf: directory.appendingPathComponent(name), encoding: .utf8)) ?? ""
            // A line cut off by a crash is skipped, not fatal.
            return text.split(separator: "\n").compactMap { try? decoder.decode(Entry.self, from: Data($0.utf8)) }
        }
    }

    func add(_ entry: Entry) {
        entries.append(entry)
        let directory = directory
        queue.async {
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
        entries = []
        let directory = directory
        queue.async { try? FileManager.default.removeItem(at: directory) }
    }

    /// Waits for pending writes.
    func flush() { queue.sync {} }

    /// Newest first: one item per question from the last `days`, each with its day, at most `digestLimit` characters.
    /// Entries logged since `questionStart` answered pieces of the question being asked now: left out.
    func digest(before questionStart: Date, calendar: Calendar = .current) -> String {
        let oldest = questionStart.addingTimeInterval(-Double(Self.days) * 86_400)
        var kept: [(key: String, time: Date)] = []
        var text = ""
        for entry in entries.reversed() where entry.time < questionStart && entry.time >= oldest {
            let words = entry.heard.lowercased().split { !$0.isLetter && !$0.isNumber }
            let key = " " + words.joined(separator: " ") + " "
            // The same question again, or an earlier piece of a longer one heard within a minute.
            if kept.contains(where: { $0.key == key || ($0.key.contains(key) && $0.time.timeIntervalSince(entry.time) < 60) }) {
                continue
            }
            let age = calendar.dateComponents([.day], from: calendar.startOfDay(for: entry.time),
                                              to: calendar.startOfDay(for: questionStart)).day ?? 0
            let day = age == 0 ? "today" : age == 1 ? "yesterday" : "\(age) days ago"
            var item = "- (\(day)) Heard: " + Self.clip(entry.heard, to: 300)
            if !entry.answerEN.isEmpty { item += "\n  Answered: " + Self.clip(entry.answerEN, to: 400) }
            if text.count + item.count + 1 > Self.digestLimit { break }
            kept.append((key, entry.time))
            text += (text.isEmpty ? "" : "\n") + item
        }
        return text
    }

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
