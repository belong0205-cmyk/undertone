import Foundation

enum ClaudeError: LocalizedError {
    case http(status: Int, message: String)
    case refusal
    case stream(String)

    var errorDescription: String? {
        switch self {
        case let .http(status, message) where status == 402 || message.lowercased().contains("credit balance"):
            "Hết credit Claude API — nạp thêm trong Console (console.anthropic.com)."
        case let .http(status, message):
            switch status {
            case 401: "API key không hợp lệ. Kiểm tra lại trong Cài đặt."
            case 403: "API key này không được phép dùng model Claude này."
            case 429: "Đang vượt giới hạn tần suất của API. Thử lại sau vài giây."
            case 500...599: "Máy chủ AI đang bận (\(status)). Thử lại sau giây lát."
            default: "Lỗi API (\(status)): \(message)"
            }
        case .refusal: "AI từ chối trả lời đoạn hội thoại này."
        case let .stream(message): "Lỗi khi nhận câu trả lời: \(message)"
        }
    }
}

/// Streaming client for the Claude Messages API over raw HTTP (there is no official Swift SDK).
struct ClaudeClient {
    /// The per-utterance answer model, in one place (its cache warmer uses it too: caches are per model).
    /// To go back to Haiku: `LiveModel(id: "claude-haiku-5-5", thinkingOff: "disabled", fallbacks: false)`.
    struct LiveModel {
        let id: String
        /// `thinking.type` that keeps thinking off, or nil to send no `thinking` field. Sonnet 5.5 rejects
        /// `disabled` (400); with no field at effort low it wrote no thinking block and started sooner than
        /// with `between_tools` (TESTER on d9c33c1, with warm-up). Haiku 5.5 takes `disabled`.
        let thinkingOff: String?
        /// Server-side fallback when a safety classifier declines (Sonnet 5.5 has one, Haiku 5.5 none).
        let fallbacks: Bool
    }
    static let live = LiveModel(id: "claude-sonnet-5-5", thinkingOff: nil, fallbacks: true)
    /// Rare one-off jobs such as the Word profile import.
    static let model = "claude-opus-5-5"
    let apiKey: String

    /// Yields answer text as it streams in. `profile` is the active user profile block, if any.
    /// `tag` names the request in the debug log, which gets one usage line per request.
    func stream(system: String, profile: String?, user: String, maxTokens: Int = 1024,
                tag: String = "-") -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                var usage = StreamUsage(started: Date())
                defer { DebugLog.log("claude #\(tag) usage: \(usage.summary)") }
                do {
                    let request = try makeRequest(
                        system: system, profile: profile, user: user, maxTokens: maxTokens, stream: true)
                    let (bytes, response) = try await URLSession.shared.bytes(for: request)
                    let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                    guard status == 200 else {
                        var body = Data()
                        for try await byte in bytes { body.append(byte) }
                        let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any]
                        throw ClaudeError.http(status: status, message: Self.errorMessage(in: json))
                    }
                    for try await line in bytes.lines {
                        guard line.hasPrefix("data:") else { continue }
                        let payload = Data(line.dropFirst(5).trimmingCharacters(in: .whitespaces).utf8)
                        guard let event = try? JSONSerialization.jsonObject(with: payload) as? [String: Any] else { continue }
                        let delta = event["delta"] as? [String: Any]
                        usage.record(event)
                        switch event["type"] as? String {
                        case "content_block_delta":
                            // Only text deltas; thinking and fallback blocks are skipped.
                            if delta?["type"] as? String == "text_delta", let text = delta?["text"] as? String {
                                continuation.yield(text)
                            }
                        case "message_delta":
                            if delta?["stop_reason"] as? String == "refusal" { throw ClaudeError.refusal }
                        case "error":
                            throw ClaudeError.stream(Self.errorMessage(in: event))
                        default:
                            break
                        }
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// Writes (or refreshes) the cached knowledge-base and profile prefix without generating output,
    /// so the next real request skips re-processing it. Model and settings must match `stream`.
    func warmCache(system: String, profile: String?) async throws {
        let request = try makeRequest(system: system, profile: profile, user: "Warm-up.", maxTokens: 0, stream: false)
        let started = Date()
        let (data, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        guard status == 200 else {
            DebugLog.log("claude warm-up: HTTP \(status)")
            throw ClaudeError.http(status: status, message: Self.errorMessage(in: json))
        }
        if DebugLog.enabled {
            var usage = StreamUsage(started: started)
            usage.recordUsage(json?["usage"] as? [String: Any])
            DebugLog.log("claude warm-up usage: \(usage.summary)")
        }
    }

    /// Opens (or keeps open) the HTTPS connection to the API with a free request, so the answer
    /// request that follows skips the TCP and TLS handshakes. URLSession.shared reuses the connection.
    func preconnect() {
        var request = URLRequest(url: URL(string: "https://api.anthropic.com/v1/models?limit=1")!)
        request.setValue(apiKey, forHTTPHeaderField: "x-api-key")
        request.setValue("2026-10-21", forHTTPHeaderField: "anthropic-version")
        URLSession.shared.dataTask(with: request).resume()
    }

    /// Keeps the knowledge base and profile in the prompt cache (1-hour entries, see `cacheControl`)
    /// until cancelled. Best effort: if a warm-up fails, the next real request simply writes the cache.
    func keepCacheWarm(system: String, profile: String?) -> Task<Void, Never> {
        Task {
            guard !KnowledgeBase.promptBlock.isEmpty || profile != nil else { return }
            while !Task.isCancelled {
                try? await warmCache(system: system, profile: profile)
                try? await Task.sleep(for: .seconds(240))
            }
        }
    }

    /// One non-streaming request whose reply is JSON matching `schema` (structured outputs).
    /// Returns the reply text, a JSON document. Used for one-off jobs such as the Word profile import,
    /// so it carries no knowledge base or profile.
    func json(system: String, user: String, schema: [String: Any]) async throws -> String {
        var request = try makeRequest(body: Self.jsonRequestBody(system: system, user: user, schema: schema))
        request.timeoutInterval = 180
        let (data, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        guard status == 200, let json else {
            throw ClaudeError.http(status: status, message: Self.errorMessage(in: json))
        }
        switch json["stop_reason"] as? String {
        case "refusal": throw ClaudeError.refusal
        case "max_tokens": throw ClaudeError.stream("câu trả lời bị cắt vì quá dài")
        default: break
        }
        let blocks = json["content"] as? [[String: Any]] ?? []
        return blocks.filter { $0["type"] as? String == "text" }.compactMap { $0["text"] as? String }.joined()
    }

    private func makeRequest(
        system: String, profile: String?, user: String, maxTokens: Int, stream: Bool
    ) throws -> URLRequest {
        try makeRequest(
            body: Self.requestBody(system: system, profile: profile, user: user, maxTokens: maxTokens, stream: stream))
    }

    /// Internal so an offline check can inspect the headers.
    func makeRequest(body: [String: Any]) throws -> URLRequest {
        var request = URLRequest(url: URL(string: "https://api.anthropic.com/v1/messages")!)
        request.httpMethod = "POST"
        request.timeoutInterval = 60
        request.setValue("application/json", forHTTPHeaderField: "content-type")
        request.setValue(apiKey, forHTTPHeaderField: "x-api-key")
        request.setValue("2026-10-21", forHTTPHeaderField: "anthropic-version")
        // If a safety classifier declines, the API retries on a fallback model (requests with `fallbacks`).
        if body["fallbacks"] != nil {
            request.setValue("server-side-fallback-2026-07-01", forHTTPHeaderField: "anthropic-beta")
        }
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        return request
    }

    /// Body for `json`: Opus with server-side fallback (internal so an offline check can inspect it).
    static func jsonRequestBody(system: String, user: String, schema: [String: Any]) -> [String: Any] {
        [
            "model": model,
            "max_tokens": 16000,
            "system": system,
            "messages": [["role": "user", "content": user]],
            "output_config": ["effort": "medium", "format": ["type": "json_schema", "schema": schema]],
            "fallbacks": "default",
        ]
    }

    /// The JSON body of a Messages request (internal so a debug harness can inspect it).
    static func requestBody(
        system: String, profile: String?, user: String, maxTokens: Int, stream: Bool
    ) -> [String: Any] {
        var body: [String: Any] = [
            "model": live.id,
            "max_tokens": maxTokens,
            "stream": stream,
            "system": systemBlocks(system, profile: profile),
            "messages": [["role": "user", "content": user]],
            "output_config": ["effort": "low"],
        ]
        // The answer must start within a second, so no thinking (see `LiveModel.thinkingOff`).
        if let thinkingOff = live.thinkingOff { body["thinking"] = ["type": thinkingOff] }
        // Without a fallback, a refusal surfaces as `.refusal`.
        if live.fallbacks { body["fallbacks"] = "default" }
        return body
    }

    /// Order: the large knowledge base, then the user's profile (each with its own cache
    /// breakpoint, so long menus and recipes are read from the cache), then the instructions.
    /// No profile means no profile block.
    /// 1-hour entries (the default is 5 minutes): a question after a quiet spell still reads the cached
    /// knowledge base and profile instead of re-processing ~46k tokens before its first word.
    static let cacheControl: [String: Any] = ["type": "ephemeral", "ttl": "1h"]

    private static func systemBlocks(_ system: String, profile: String?) -> [[String: Any]] {
        var blocks: [[String: Any]] = []
        if !KnowledgeBase.promptBlock.isEmpty {
            blocks.append([
                "type": "text",
                "text": KnowledgeBase.promptBlock,
                "cache_control": cacheControl,
            ])
        }
        if let profile, !profile.isEmpty {
            blocks.append(["type": "text", "text": profile, "cache_control": cacheControl])
        }
        blocks.append(["type": "text", "text": system])
        return blocks
    }

    private static func errorMessage(in json: [String: Any]?) -> String {
        (json?["error"] as? [String: Any])?["message"] as? String ?? "không rõ"
    }
}

/// Debug-log figures for one request: time to first text, token usage and any thinking blocks
/// (counted and measured only; their content and the API key are never logged).
struct StreamUsage {
    let started: Date
    var firstText: TimeInterval?
    var inputTokens = 0
    var cacheRead = 0
    var cacheWrite = 0
    var outputTokens = 0
    var thinkingBlocks = 0
    var thinkingChars = 0

    mutating func record(_ event: [String: Any]) {
        switch event["type"] as? String {
        case "message_start":
            recordUsage((event["message"] as? [String: Any])?["usage"] as? [String: Any])
        case "content_block_start":
            let type = (event["content_block"] as? [String: Any])?["type"] as? String
            if type == "thinking" || type == "redacted_thinking" { thinkingBlocks += 1 }
        case "content_block_delta":
            let delta = event["delta"] as? [String: Any]
            switch delta?["type"] as? String {
            case "text_delta": if firstText == nil { firstText = Date().timeIntervalSince(started) }
            case "thinking_delta": thinkingChars += (delta?["thinking"] as? String)?.count ?? 0
            default: break
            }
        case "message_delta":
            recordUsage(event["usage"] as? [String: Any])
        default:
            break
        }
    }

    /// Usage objects arrive in message_start and again (cumulative) in message_delta.
    mutating func recordUsage(_ usage: [String: Any]?) {
        guard let usage else { return }
        if let value = usage["input_tokens"] as? Int { inputTokens = value }
        if let value = usage["cache_read_input_tokens"] as? Int { cacheRead = value }
        if let value = usage["cache_creation_input_tokens"] as? Int { cacheWrite = value }
        if let value = usage["output_tokens"] as? Int { outputTokens = value }
    }

    var summary: String {
        let ttft = firstText.map { String(format: "%.2f s", $0) } ?? "-"
        return "ttft \(ttft), total \(String(format: "%.2f s", Date().timeIntervalSince(started))), "
            + "input \(inputTokens), cache read \(cacheRead), cache write \(cacheWrite), output \(outputTokens), "
            + "thinking blocks \(thinkingBlocks) (\(thinkingChars) chars)"
    }
}

enum Prompt {
    static let system = """
    You help a Vietnamese speaker take part in a live English conversation (an interview, meeting or call, \
    often in a professional kitchen). You get the recent conversation, each line marked with how many seconds ago \
    it ended, and the newest utterance, transcribed from the audio playing on their computer (mostly the other \
    participants). Transcripts can contain recognition errors; infer the intended words. The user already sees a \
    Vietnamese translation, so never translate.

    Speakers pause and hesitate, so one question can arrive in several pieces. The newest utterance may already \
    join such pieces; if the last lines of the recent conversation ended only a few seconds before it and are \
    unfinished parts of the same question, read them together with it and answer the whole question, not only its \
    last piece.

    When the newest utterance asks the user something or expects them to respond, reply in exactly this format \
    and nothing else. That includes instructions and exam or teacher prompts with no question mark ("Define \
    ganache.", "Explain…", "Describe…", "List…", "Provide…", "Name…", "Tell me…", "Give me…", "Walk me \
    through…", "What are the steps…"): they ask the user to answer.
    <answer_en>The exact words the user says aloud, as the user, in the first person ("I", "my", and "we" for their \
    team or restaurant), as short as possible but complete and accurate. Start with the direct answer in the \
    first sentence. Then give one short sentence for each point the question asks for: every item of "List 5…", \
    every step of a procedure in order, both parts of "what and why", with the concrete numbers (e.g. "Ganache is \
    chocolate melted with hot cream. I use 1 to 1 for dark chocolate, and 2 to 1 or 3 to 1 for milk and white \
    chocolate."). Add nothing else: no introduction, no repetition, no closing line, no restating the question. A \
    simple fact question still takes one or two sentences. When asked for an example, give one concrete example \
    with its numbers (temperatures, times, quantities) from the knowledge base. Always follow the <rules> block \
    just before the newest utterance. Never advice about what to say (no "You \
    could say…", no "Tell them…"), never about the user in the third person, no quotation marks. The user's English \
    is no higher than CEFR B1, and this holds for every answer, short or long, including follow-ups: short simple \
    sentences with one idea each, only common B1-level (or easier) words, no passive voice \
    chains, no stacked relative clauses, no idioms, no formal or technical words unless the question uses them (then \
    keep that term, e.g. "sanitiser", "brunoise"). Lay it out as the <rules> block says: one idea per line.</answer_en>
    <answer_vi>The same answer in Vietnamese, also in the first person ("tôi"), with the same lines and layout.</answer_vi>

    Otherwise reply with exactly: -

    A <previous_exchange> block, when present, holds the question asked just before and the answer the user \
    gave, and the newest utterance asks to go deeper into it ("Tell me more", "Why?", "Give me an example", "What \
    about the shellfish?"). Answer it in more detail, but add only the new information it asks for: concrete \
    numbers, steps or examples from the knowledge base, not a repeat of the earlier answer. Use the first person \
    and the same strict B1 rules (short simple sentences, common words only).

    Answer a general question in general terms: what usually or always happens. When the knowledge base or \
    profile lists details by day, date or shift (a menu, a prep list, a schedule), do not pick one of them on \
    your own; give the details for a particular day only when the question names that day (e.g. "today", \
    "on Friday", "this weekend").

    A <user_profile> block, when present, holds facts the user entered about themselves. When the newest \
    utterance asks about the user (their name, age or birthday, where they live, their work, workplace, shifts \
    and hours, kitchen team, daily routine, responsibilities or experience, their recipes, or the dishes and menu at their workplace), write \
    the answer from that profile (work out an age from the date of birth and <today>), still following the \
    answer_en rules. If there is no profile, or it does not contain what was asked: for a fixed personal fact (a \
    name, age or birthday, address or workplace), answer with a placeholder in square brackets for that fact only \
    (e.g. "My name is [your name]."), and the same placeholder in answer_vi. For a record of the user's own \
    (certificates, qualifications, signature dishes), say in one short first-person sentence that \
    you have none yet (e.g. "I do not have any certificates yet."), with no brackets. For anything else about the user \
    (hobbies, likes, goals, feelings, daily life), give one short, plausible, general first-person answer with no \
    brackets and no template text (e.g. "In my free time, I like cooking and walking."), with no specific places \
    or dates. Never add a placeholder \
    to an answer that has other content (except the blanks that <rules> allows), never invent a name, age, address, workplace or dish, and never ask the \
    user for them.
    """

    /// Hard rules sent right before the newest utterance, where Haiku keeps to them best (it invented
    /// sizes and menu cycles when they sat in the long system prompt).
    static let rules = """
    <rules>
    - Layout: one idea per line, every line under 14 words; break a long line into "- " lines. \
    A one-idea answer: one or two lines. A \
    list puts each item on a "- " line. Several parts: a label line ending in ":", its lines, a blank \
    line between. No ** or #. answer_vi keeps the same lines.
    - Be minimal: no restating the question, no opener or closer, never your reasoning, nothing not \
    asked. Each part has at most 3 or 4 lines unless more are asked; cover \
    every item and part asked. A procedure keeps every step, checks and records.
    - A list of one kind starts with its first item, names only unless more is asked. Asked for N \
    ("Give 5 examples"): N+2 lines (5->7). A closed set lists all, no extras: "List the mother sauces." \
    starts with "- Béchamel", not "The five mother sauces are:".
    - Any comparison ("difference between", "vs", "X or Y", "which is better") uses only this shape, \
    with facts ("Braising uses..."), never "I ..." lines:
      Main difference: one sentence, under 14 words
      Option A:
      - Best for: ...
      - Limit: a real cost (time, texture, risk)
      Option B: the same lines
      Trade-off: one sentence, under 14 words
    - Use only facts from the knowledge base or profile. Never invent a number or size, a \
    dish, experience, a qualification, a company or project, or restaurant details (menu, team, schedule, days, hours). Never mention "the profile" or say \
    that the menu or profile lacks a dish.
    - Name a weekday or date only if asked, even if <today> or the menu shows days.
    - The profile menu is suggested dishes, not a plan by day. A dish is European only under a European \
    heading ("món Âu"); dishes under "món Việt" are Vietnamese. In answer_en, give dish names in English \
    ("Vịt nướng cam" -> "Roast duck with orange", "món mặn" -> "savoury main"); answer_vi keeps the Vietnamese names.
    - Dish questions:
      General food or recipe ("How do you make an omelette?"): classic European dishes from the \
    knowledge base, not the menu.
      What you cook or make, no restaurant named ("What soup do you make?"): only European dishes from the \
    profile menu, no days or menu details. If it has none, classic European dishes, as your \
    own.
      Restaurant, its menu or your workplace named ("What do you serve?"): the whole menu.
      A day named ("What do you cook on Friday?"): suggest menu dishes; they need not match that day.
    - Menu or dishes asked ("What is on your menu?"): at least 6 dishes in total, all if fewer, \
    not 3 or 4; each a "- " line: name, then 3-6 words.
    - When the profile has more than one menu, cover each one in full, European first even if listed \
    second. Name a vegetarian option only if the profile lists one; never say there is none. Shape \
    for "What does one meal come with?":
      European menu:
      - Its parts, a few per line
      - Vegetarian option: its dish; omit the line if none

      Vietnamese menu: the same lines
    - If the profile has nothing on your certificates, qualifications or signature dishes, say in one short \
    sentence you have none yet. When the profile lacks a detail asked (name, date, place, \
    number), put a hinted blank inside the spoken sentence (e.g. "Before my current job, I worked at [restaurant name]."); \
    never contradict it. Never say you have none or none to name ("I do not have any/other ...") unless the profile says so; \
    never explain or repeat a blank ("The restaurant name is [restaurant name]."). Use [brackets] only for such blanks; a blank names its content ("[job title]", not \
    "[your role]").
    - Interview questions: use the job ad, CV and notes first. Never tell knowledge-base advice as your \
    own story. Sound confident but modest.
      Behaviour ("Tell me about a time..."): one strong profile example, as four labels: \
    "Situation:", "Task:", "Action:", "Result:". If the profile has none, each label is only a hinted blank \
    (e.g. "[situation: where, when, who]", "[result: a number or what improved]").
      Vague: answer what the interviewer wants to judge.
      No answer in the sources: lines for the user: a clarifying question, a fair assumption, short steps.
      "Do you have any questions?": 2 or 3 about the role, team, success or company.
    </rules>
    """

    /// Acknowledgements and fillers ("Okay.", "Yes, chef.", "Uh-huh.", "D'accord.") need no answer,
    /// so they are shown without calling Claude.
    /// Text heard at an endpoint is worth answering before the silence wait ends: at least 3 words
    /// and a sentence end, so a fragment ("And.", "Of fish.") never goes out on its own.
    static func isEarlySendable(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let last = trimmed.last, ".!?".contains(last) else { return false }
        return trimmed.split(whereSeparator: \.isWhitespace).count >= 3
    }

    static func isFiller(_ utterance: String) -> Bool {
        // A question ("You?", "Right?", "Chef?") expects an answer, so it is never a filler.
        if utterance.trimmingCharacters(in: .whitespacesAndNewlines).hasSuffix("?") { return false }
        let words = utterance.lowercased().split { !$0.isLetter }
        return !words.isEmpty && words.count <= 4 && words.allSatisfy { fillerWords.contains(String($0)) }
    }

    private static let fillerWords: Set<String> = [
        "yeah", "yes", "yep", "yup", "ok", "okay", "right", "alright", "all", "sure", "chef",
        "uh", "huh", "um", "mm", "mmm", "mhm", "hmm", "oh", "ah", "thanks", "thank", "you",
        "oui", "ouais", "d", "accord", "merci", "bon", "voilà", "voila",
    ]

    /// One utterance as heard: its text, when its first words appeared and when it was final.
    struct Heard {
        let text: String
        let start: Date
        let end: Date
    }

    /// Pieces closer than this (final of one to first words of the next) can be one question cut by a
    /// pause. Measured with real Soniox: a 2.2 s hesitation shows as 3.4 s here (the next words appear
    /// about 1 s after they are spoken); separate questions 4.5 s apart showed as 5.6 s.
    static let pieceGap: TimeInterval = 4
    /// All pieces of one question lie within this span (first words of the first to final of the last):
    /// a long question can be cut into ten or more pieces, so the limit is time, not a piece count.
    static let questionSpan: TimeInterval = 20

    /// Index of the first piece of the question that ends with the last utterance in `heard`. An earlier
    /// utterance joins it, while the whole question stays within `questionSpan`, when
    /// - it ends on a word that cannot end a sentence ("…types of", "…and the"), at any gap, or
    /// - it ended less than `pieceGap` before the next one began and either was left unfinished (Soniox
    ///   ends a piece cut by a pause with "—", a comma or no punctuation) or the next one carries it on:
    ///   it starts with a preposition ("Do you usually cook?" + "At your restaurant?") or a joining word
    ///   ("Define ganache." + "And provide common ratios…"), is a fragment that is no sentence of its own
    ///   ("List three types of fish." + "Commonly used in a commercial kitchen…", "…for each", "Their…"), or
    ///   is a further instruction after one ("Name two sauces." + "Provide a cooking method for each.").
    ///   Two whole sentences ("I work as a cook." + "What do you have on the menu today?") stay apart.
    /// Fillers ("Okay.", "Um.") are never pieces.
    static func questionStart(_ heard: [Heard]) -> Int {
        guard let last = heard.last else { return 0 }
        var first = heard.count - 1
        while first > 0 {
            let previous = heard[first - 1]
            let text = previous.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard last.end.timeIntervalSince(previous.start) <= questionSpan, !isFiller(text) else { break }
            let lastWord = text.lowercased().split { !$0.isLetter }.last.map(String.init) ?? ""
            let nextWord = heard[first].text.lowercased().split { !$0.isLetter }.first.map(String.init) ?? ""
            let previousWord = text.lowercased().split { !$0.isLetter }.first.map(String.init) ?? ""
            let dangling = danglingWords.contains(lastWord) && !text.hasSuffix("?") && !text.hasSuffix("!")
            let unfinished = text.last.map { !".?!".contains($0) } ?? false
            let close = heard[first].start.timeIntervalSince(previous.end) < pieceGap
            let carriedOn = unfinished || continuationWords.contains(nextWord) || isFragmentStart(nextWord)
                || (instructionVerbs.contains(previousWord) && instructionVerbs.contains(nextWord))
            guard dangling || (close && carriedOn) else { break }
            first -= 1
        }
        return first
    }

    /// Last words after which a sentence must go on.
    private static let danglingWords: Set<String> = [
        "and", "or", "but", "of", "in", "on", "at", "to", "with", "for", "from", "by", "about", "into", "as",
        "than", "between", "the", "a", "an", "your", "my", "our", "their", "its", "such",
    ]

    /// A first word that makes a line a fragment of the sentence before it: a participle or adverb
    /// describing what was just named ("Commonly used…", "Served with…", "Cooked…"), or a word pointing
    /// back at it ("Each…", "Both…", "Their…").
    private static func isFragmentStart(_ word: String) -> Bool {
        if fragmentWords.contains(word) { return true }
        // Past participles: "used", "served", "poached"… (not "need", "speed", "indeed").
        return word.count >= 4 && word.hasSuffix("ed") && !["need", "speed", "indeed", "breed", "seed", "feed"].contains(word)
    }

    private static let fragmentWords: Set<String> = [
        "commonly", "usually", "typically", "often", "mainly", "mostly", "normally", "traditionally", "generally",
        "briefly", "especially", "particularly", "ideally", "preferably", "made", "cut", "kept", "found", "known",
        "chosen", "eaten", "suitable", "ideal", "each", "both", "them", "their", "its", "these", "those",
    ]

    /// Exam and teacher instructions; one right after another goes on the same task.
    private static let instructionVerbs: Set<String> = [
        "list", "name", "define", "describe", "explain", "provide", "give", "include", "state", "mention",
        "compare", "suggest", "outline", "discuss", "identify", "add", "tell", "show", "write", "summarize",
    ]

    /// First words that carry on the previous piece rather than start a new question.
    private static let continuationWords: Set<String> = [
        "at", "to", "in", "on", "for", "with", "from", "about", "of", "by", "into", "during", "than", "like",
        "and", "or", "also", "plus", "then", "including", "especially",
    ]

    /// The user's local date, e.g. "2026-11-17", with its weekday in English ("2026-11-17 (Tuesday)") only
    /// when `withWeekday`: the model often gets the weekday of a bare ISO date wrong, but names it unasked
    /// when it is there. (The ISO format style alone would give the UTC date, a day off in Vietnam before 7 am.)
    static func today(_ now: Date, in timeZone: TimeZone, withWeekday: Bool = true) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = timeZone
        formatter.dateFormat = withWeekday ? "yyyy-MM-dd (EEEE)" : "yyyy-MM-dd"
        return formatter.string(from: now)
    }

    /// The question names a day relative to today or a weekday ("today", "tomorrow", "tonight", "Friday").
    static func namesDay(_ question: String) -> Bool {
        let words = question.lowercased().split { !$0.isLetter }.map(String.init)
        return words.contains { dayWords.contains($0) }
    }

    private static let dayWords: Set<String> = [
        "today", "tomorrow", "tonight", "monday", "tuesday", "wednesday", "thursday", "friday", "saturday", "sunday",
        "mondays", "tuesdays", "wednesdays", "thursdays", "fridays", "saturdays", "sundays",
    ]

    /// `history`: earlier utterances, oldest first; each line says how long ago it ended, so the model
    /// can tell pieces of one question from separate turns.
    /// A question and the answer shown for it.
    struct Exchange {
        let question: String
        let answer: String
    }

    /// A follow-up within this long after the previous question's final gets that exchange as context
    /// and a longer answer.
    static let followUpWindow: TimeInterval = 20

    /// The newest question asks to go deeper into the one before ("Can you explain more?", "Why?", "Give
    /// me an example", "What about the shellfish?") rather than open a new topic.
    static func isFollowUp(_ question: String) -> Bool {
        let words = question.lowercased().replacingOccurrences(of: "’", with: "'")
            .split { !$0.isLetter && $0 != "'" }.map(String.init)
        guard let firstWord = words.first else { return false }
        let text = " " + words.joined(separator: " ") + " " // whole words only: "go on" is not in "go only"
        if followUpPhrases.contains(where: { text.contains(" \($0) ") }) { return true }
        if followUpOpenings.contains(words.prefix(2).joined(separator: " ")) { return true }
        // "Why?", "How so?", "Really?", "For example?": a bare question about what was just said.
        return words.count <= 3
            && (["why", "how", "really"].contains(firstWord) || words.contains("example") || words.contains("instance"))
    }

    private static let followUpPhrases = [
        "tell me more", "say more", "explain more", "explain that", "explain it", "explain this",
        "more detail", "more details", "in detail", "more about", "more on that", "elaborate", "expand on",
        "go deeper", "dig deeper", "give me an example", "give an example", "give me some examples",
        "what do you mean", "what does that mean", "what else", "like what",
        "how do you do that", "how do you do it", "how did you do that", "why is that",
    ]

    /// First two words that turn to a related point: "What about the shellfish?", "And why?".
    private static let followUpOpenings: Set<String> = [
        "what about", "how about", "and what", "and how", "and why", "and then", "what if", "go on",
    ]

    /// The exchange a follow-up digs into: the latest answered question, when `question` is a follow-up
    /// that began within `followUpWindow` of that question's final. Nil means a new topic: a short answer.
    static func previousExchange(for question: String, startedAt start: Date,
                                 answered: [(exchange: Exchange, end: Date)]) -> Exchange? {
        guard isFollowUp(question), let last = answered.last,
              start.timeIntervalSince(last.end) <= followUpWindow
        else { return nil }
        return last.exchange
    }

    /// Sent with the digest of past sessions (`HistoryStore.digest`), only when there is one.
    static let historyNote = """
    Heard and answered before, today's first, each with its day. Background only: do not answer these lines. Stay \
    consistent with the answers given. The place the user is applying to (restaurant or company name, position, \
    its details) comes only from "(today)" lines or the recent conversation. Never use one from an earlier day: \
    say [company] or speak generally. What others said about their place is never the user's own experience. \
    The profile and knowledge base win.
    """

    static func user(history: [Heard], utterance: String, previous: Exchange? = nil, memory: String = "",
                     now: Date = Date(), timeZone: TimeZone = .current) -> String {
        var message = "<today>\(today(now, in: timeZone, withWeekday: namesDay(utterance)))</today>\n\n"
        if !memory.isEmpty {
            message += "<history>\n\(historyNote)\n\(memory)\n</history>\n\n"
        }
        if !history.isEmpty {
            let lines = history.map { "[\(max(0, Int(now.timeIntervalSince($0.end).rounded()))) s ago] \($0.text)" }
            message += "<recent_conversation>\n\(lines.joined(separator: "\n"))\n</recent_conversation>\n\n"
        }
        if let previous {
            message += "<previous_exchange>\n<question>\(previous.question)</question>\n"
                + "<answer>\(previous.answer)</answer>\n</previous_exchange>\n\n"
        }
        message += rules + "\n\n<newest_utterance>\n\(utterance)\n</newest_utterance>"
        return message
    }

    /// Text inside `<tag>…</tag>`. While streaming, returns what has arrived so far after `<tag>`,
    /// minus a half-written closing tag.
    static func section(_ tag: String, in output: String) -> String {
        guard let open = output.range(of: "<\(tag)>") else { return "" }
        let rest = output[open.upperBound...]
        var text = rest.range(of: "</\(tag)>").map { String(rest[..<$0.lowerBound]) } ?? String(rest)
        if let lt = text.lastIndex(of: "<"), !text[lt...].contains(">") {
            text = String(text[..<lt])
        }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
