import Foundation

// MARK: - TTML builders and provider payload extraction

struct PaxsenixWord: Codable {
    var text: String?
    var timestamp: Double?
    var endtime: Double?
}

enum PaxsenixText: Codable {
    case words([PaxsenixWord])
    case plain(String)

    init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if let s = try? c.decode(String.self) {
            self = .plain(s)
        } else if let w = try? c.decode([PaxsenixWord].self) {
            self = .words(w)
        } else {
            self = .plain("")
        }
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .words(let w): try c.encode(w)
        case .plain(let s): try c.encode(s)
        }
    }
}

struct PaxsenixLine: Codable {
    var timestamp: Double?
    var endtime: Double?
    var background: Bool?
    var text: PaxsenixText?
}

/// Parsed Monochrome (lyricsplus.binimum.org) payload. `ttml` is always TTML XML,
/// either the raw response body or TTML built from the JSON syllable array.
struct MonochromeLyricsPayload {
    var ttml: String
    var title: String?
    var artist: String?
    var album: String?
    var source: String?
    var sourceUrl: String?
    var durationSec: Double?
    var isRawTtml: Bool
    var hasWordSync: Bool
}

extension LyricsParser {

    static func formatTtmlClockMs(_ ms: Double) -> String {
        let clamped = max(0, ms.rounded())
        let mins = Int(clamped) / 60000
        let secs = (Int(clamped) % 60000) / 1000
        let frac = Int(clamped) % 1000
        return String(format: "%02d:%02d.%03d", mins, secs, frac)
    }

    static func escapeXml(_ text: String) -> String {
        var s = text
        s = s.replacingOccurrences(of: "&", with: "&amp;")
        s = s.replacingOccurrences(of: "<", with: "&lt;")
        s = s.replacingOccurrences(of: ">", with: "&gt;")
        s = s.replacingOccurrences(of: "\"", with: "&quot;")
        s = s.replacingOccurrences(of: "'", with: "&apos;")
        return s
    }

    static func buildTtmlFromPaxsenixContent(_ lines: [PaxsenixLine]) -> String? {
        if lines.isEmpty { return nil }
        var pNodes: [String] = []

        for (i, line) in lines.enumerated() {
            var words: [PaxsenixWord] = []
            var plainLineText = ""
            switch line.text {
            case .words(let w): words = w
            case .plain(let s): plainLineText = s.trimmingCharacters(in: .whitespacesAndNewlines)
            case .none: break
            }

            let startCandidate: Double? = line.timestamp ?? words.first?.timestamp
            guard let startMs = startCandidate, startMs.isFinite else { continue }

            let nextLineStart = i + 1 < lines.count ? lines[i + 1].timestamp : nil
            let endMs: Double
            if let e = line.endtime, e.isFinite {
                endMs = e
            } else if let n = nextLineStart, n > startMs {
                endMs = n
            } else {
                endMs = startMs + 3000
            }

            let roleAttr = (line.background ?? false) ? " ttm:role=\"x-bg\"" : ""

            if !words.isEmpty {
                var spans: [String] = []
                for (wIdx, w) in words.enumerated() {
                    let wText = w.text ?? ""
                    if wText.isEmpty { continue }
                    let wStart: Double
                    if let t = w.timestamp, t.isFinite { wStart = t } else { wStart = startMs }
                    let nextWStart = wIdx + 1 < words.count ? words[wIdx + 1].timestamp : nil
                    let wEnd: Double
                    if let e = w.endtime, e.isFinite {
                        wEnd = e
                    } else if let n = nextWStart, n > wStart {
                        wEnd = n
                    } else {
                        wEnd = endMs
                    }
                    // Keep the word-ending space inside the last syllable span of
                    // each word. No whitespace is placed between span tags.
                    let hasTrailingSpace = wText.hasSuffix(" ")
                    let spacer = (wIdx < words.count - 1 && !hasTrailingSpace) ? " " : ""
                    let spanText = wText + spacer
                    if spanText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { continue }
                    let span = "<span begin=\"\(formatTtmlClockMs(wStart))\" end=\"\(formatTtmlClockMs(max(wStart, wEnd)))\">\(escapeXml(spanText))</span>"
                    spans.append(span)
                }
                let joined = spans.joined()
                if !joined.isEmpty {
                    pNodes.append("<p begin=\"\(formatTtmlClockMs(startMs))\" end=\"\(formatTtmlClockMs(max(startMs, endMs)))\"\(roleAttr)>\(joined)</p>")
                }
            } else if !plainLineText.isEmpty {
                pNodes.append("<p begin=\"\(formatTtmlClockMs(startMs))\" end=\"\(formatTtmlClockMs(max(startMs, endMs)))\"\(roleAttr)>\(escapeXml(plainLineText))</p>")
            }
        }

        if pNodes.isEmpty { return nil }
        return "<tt xmlns=\"http://www.w3.org/ns/ttml\" xmlns:itunes=\"http://music.apple.com/lyric-ttml-internal\" xmlns:ttm=\"http://www.w3.org/ns/ttml#metadata\" itunes:timing=\"Word\"><body><div>\(pNodes.joined())</div></body></tt>"
    }

    static func unquoteYamlString(_ raw: String) -> String {
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.count >= 2 && s.hasPrefix("'") && s.hasSuffix("'") {
            return String(s.dropFirst().dropLast()).replacingOccurrences(of: "''", with: "'")
        }
        if s.count >= 2 && s.hasPrefix("\"") && s.hasSuffix("\"") {
            return String(s.dropFirst().dropLast())
                .replacingOccurrences(of: "\\\"", with: "\"")
                .replacingOccurrences(of: "\\\\", with: "\\")
                .replacingOccurrences(of: "\\n", with: " ")
        }
        return s
    }

    /// Converts LRCLIB word-synced `lyricsfile` YAML into W3C TTML XML.
    static func convertLrclibLyricsfileToTtml(_ yamlText: String) -> String? {
        if yamlText.isEmpty || !yamlText.contains("lines:") { return nil }
        let rawLines = yamlText.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n").components(separatedBy: "\n")
        guard let linesIdx = rawLines.firstIndex(where: { $0.trimmingCharacters(in: .whitespaces) == "lines:" }) else { return nil }

        struct YLine { var text: String; var startMs: Double = 0; var endMs: Double?; var words: [YWord] = [] }
        struct YWord { var text: String; var startMs: Double; var endMs: Double? }

        var parsedLines: [YLine] = []
        var currentLine: YLine?
        var currentWord: YWord?
        var inWords = false

        for line in rawLines[(linesIdx + 1)...] {
            if line.trimmingCharacters(in: .whitespaces).isEmpty { continue }

            if let m = regexGroups(#"^-\s+text:\s*(.*)$"#, in: line).first {
                if let w = currentWord, currentLine != nil {
                    currentLine?.words.append(w)
                    currentWord = nil
                }
                if let l = currentLine { parsedLines.append(l) }
                currentLine = YLine(text: unquoteYamlString(m[1]))
                inWords = false
                continue
            }

            guard currentLine != nil else { continue }

            if line.trimmingCharacters(in: .whitespaces) == "words:" {
                inWords = true
                continue
            }

            if inWords {
                if let m = regexGroups(#"^\s{2,}-\s+text:\s*(.*)$"#, in: line).first {
                    if let w = currentWord { currentLine?.words.append(w) }
                    currentWord = YWord(text: unquoteYamlString(m[1]), startMs: currentLine?.startMs ?? 0, endMs: nil)
                    continue
                }
                if let m = regexGroups(#"^\s{4,}start_ms:\s*(\d+)"#, in: line).first, let v = Double(m[1]), var w = currentWord {
                    w.startMs = v
                    currentWord = w
                    continue
                }
                if let m = regexGroups(#"^\s{4,}end_ms:\s*(\d+)"#, in: line).first, let v = Double(m[1]), var w = currentWord {
                    w.endMs = v
                    currentWord = w
                    continue
                }
            }

            if let m = regexGroups(#"^\s{2}start_ms:\s*(\d+)"#, in: line).first, let v = Double(m[1]) {
                currentLine?.startMs = v
                continue
            }
            if let m = regexGroups(#"^\s{2}end_ms:\s*(\d+)"#, in: line).first, let v = Double(m[1]) {
                currentLine?.endMs = v
            }
        }

        if let w = currentWord { currentLine?.words.append(w) }
        if let l = currentLine { parsedLines.append(l) }

        if parsedLines.isEmpty { return nil }

        var pNodes: [String] = []
        for (lIdx, line) in parsedLines.enumerated() {
            let nextLineStart: Double? = lIdx + 1 < parsedLines.count ? parsedLines[lIdx + 1].startMs : nil
            let lineEnd = line.endMs ?? nextLineStart ?? (line.startMs + 3000)
            let beginAttr = formatTtmlClockMs(line.startMs)
            let endAttr = formatTtmlClockMs(max(line.startMs, lineEnd))

            if !line.words.isEmpty {
                var spans: [String] = []
                for (wIdx, w) in line.words.enumerated() {
                    let nextWStart: Double? = wIdx + 1 < line.words.count ? line.words[wIdx + 1].startMs : nil
                    let wEnd = w.endMs ?? nextWStart ?? lineEnd
                    // Keep any trailing word-ending space from the source inside
                    // the span text, and put no whitespace between spans.
                    let spanText = w.text
                    if spanText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { continue }
                    let span = "<span begin=\"\(formatTtmlClockMs(w.startMs))\" end=\"\(formatTtmlClockMs(max(w.startMs, wEnd)))\">\(escapeXml(spanText))</span>"
                    spans.append(span)
                }
                pNodes.append("<p begin=\"\(beginAttr)\" end=\"\(endAttr)\">\(spans.joined())</p>")
            } else {
                pNodes.append("<p begin=\"\(beginAttr)\" end=\"\(endAttr)\">\(escapeXml(line.text))</p>")
            }
        }
        return "<tt xmlns=\"http://www.w3.org/ns/ttml\" xmlns:ttm=\"http://www.w3.org/ns/ttml#metadata\"><body><div>\(pNodes.joined())</div></body></tt>"
    }

    private static func paxsenixTtml(fromJSONObject obj: Any) -> String? {
        guard JSONSerialization.isValidJSONObject(obj),
              let d = try? JSONSerialization.data(withJSONObject: obj),
              let lines = try? JSONDecoder().decode([PaxsenixLine].self, from: d) else { return nil }
        return buildTtmlFromPaxsenixContent(lines)
    }

    static func extractTtmlXml(_ rawText: String, _ data: Any?) -> String? {
        let trimmed = rawText.replacingOccurrences(of: "\u{FEFF}", with: "").trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.hasPrefix("{") && !trimmed.hasPrefix("[") && (trimmed.contains("<tt") || trimmed.contains("begin=")) && isTtmlText(trimmed) {
            return trimmed
        }

        var json: [String: Any]?
        if let dict = data as? [String: Any] {
            json = dict
        } else if let arr = data as? [Any] {
            return paxsenixTtml(fromJSONObject: arr)
        } else if trimmed.hasPrefix("{") || trimmed.hasPrefix("[") {
            if let d = trimmed.data(using: .utf8), let parsed = try? JSONSerialization.jsonObject(with: d) {
                if let arr = parsed as? [Any] { return paxsenixTtml(fromJSONObject: arr) }
                if let dict = parsed as? [String: Any] { json = dict }
            }
        }

        guard let json else { return nil }
        let dataObj = json["data"] as? [String: Any]
        let candidates: [Any?] = [
            json["ttml"], dataObj?["ttml"],
            json["ttmlContent"], dataObj?["ttmlContent"],
            json["lyrics"], dataObj?["lyrics"],
            json["content"], dataObj?["content"]
        ]
        for c in candidates {
            if let s = c as? String {
                let cTrim = s.trimmingCharacters(in: .whitespacesAndNewlines)
                if (cTrim.contains("<tt") || cTrim.contains("begin=")) && isTtmlText(cTrim) {
                    return cTrim
                }
            }
        }
        if let content = json["content"] as? [Any] { return paxsenixTtml(fromJSONObject: content) }
        if let content = dataObj?["content"] as? [Any] { return paxsenixTtml(fromJSONObject: content) }
        if let arr = json["data"] as? [Any] { return paxsenixTtml(fromJSONObject: arr) }
        if let arr = json["results"] as? [Any] { return paxsenixTtml(fromJSONObject: arr) }
        return nil
    }

    // MARK: Monochrome (lyricsplus.binimum.org)

    /// Parses metadata durations such as "3:21.570" and "00:03:30.706".
    static func parseMonochromeDuration(_ raw: String) -> Double? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        func secondsPart(_ s: String) -> Double? {
            Double(s.replacingOccurrences(of: ",", with: "."))
        }
        let parts = trimmed.components(separatedBy: ":")
        if parts.count == 3, let h = Double(parts[0]), let m = Double(parts[1]), let s = secondsPart(parts[2]) {
            let total = h * 3600 + m * 60 + s
            return total.isFinite && total >= 0 ? total : nil
        }
        if parts.count == 2, let m = Double(parts[0]), let s = secondsPart(parts[1]) {
            let total = m * 60 + s
            return total.isFinite && total >= 0 ? total : nil
        }
        if let value = Double(trimmed.replacingOccurrences(of: ",", with: ".")), value.isFinite, value >= 0 {
            return value
        }
        return nil
    }

    private static func monochromeNumber(_ value: Any?) -> Double? {
        if let n = value as? NSNumber { return n.doubleValue }
        if let s = value as? String { return Double(s.replacingOccurrences(of: ",", with: ".")) }
        return nil
    }

    /// Converts a Monochrome response to TTML XML. Accepts raw TTML bodies and JSON
    /// (`type`, `metadata`, `lyrics` with optional `syllabus` millisecond tokens).
    /// The generated TTML keeps each token's trailing space inside its span, so the
    /// existing TTML parser sets `endsWord` and multi-syllable words stay together.
    static func parseMonochromeLyricsResponse(_ rawText: String, _ data: Any?) -> MonochromeLyricsPayload? {
        let trimmed = rawText.replacingOccurrences(of: "\u{FEFF}", with: "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let lower = trimmed.lowercased()
        let looksLikeTtml = lower.hasPrefix("<?xml") || lower.hasPrefix("<tt") || lower.contains("<tt xmlns") || isTtmlText(trimmed)
        if looksLikeTtml {
            let parsed = detectAndParseLyrics(trimmed, audioDurationSec: nil)
            guard let synced = parsed.syncedLyrics, !synced.isEmpty else { return nil }
            let hasWord = synced.contains { !($0.words ?? []).isEmpty }
            return MonochromeLyricsPayload(
                ttml: trimmed,
                title: nil,
                artist: nil,
                album: nil,
                source: nil,
                sourceUrl: nil,
                durationSec: nil,
                isRawTtml: true,
                hasWordSync: hasWord
            )
        }

        var dict: [String: Any]?
        if let d = data as? [String: Any] {
            dict = d
        } else if let d = trimmed.data(using: .utf8), let obj = try? JSONSerialization.jsonObject(with: d) {
            dict = obj as? [String: Any]
        }
        guard let obj = dict else { return nil }

        let metadata = obj["metadata"] as? [String: Any] ?? [:]
        let rawLines = obj["lyrics"] as? [[String: Any]] ?? []
        guard !rawLines.isEmpty else { return nil }

        func monoString(_ value: Any?) -> String? {
            guard let s = value as? String else { return nil }
            let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        func monoAgent(_ value: Any?) -> String? {
            monoString(value)?.lowercased()
        }
        func monoBool(_ value: Any?) -> Bool {
            if let b = value as? Bool { return b }
            if let n = value as? NSNumber { return n.boolValue }
            if let s = value as? String {
                let lower = s.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                return lower == "true" || lower == "1" || lower == "yes"
            }
            return false
        }
        func monoBackgroundRole(_ value: Any?) -> Bool {
            guard let lower = monoString(value)?.lowercased() else { return false }
            return lower == "x-bg" || lower == "bg"
        }

        // metadata.agents lists vocalist and group agents, for example
        // "v1000": {"type": "group"}. Declare them so the TTML parser ignores
        // group agents when it counts vocalists.
        let metadataAgents = metadata["agents"] as? [String: Any] ?? [:]
        var agentDeclarations: [String] = []
        for (key, value) in metadataAgents {
            let info = value as? [String: Any] ?? [:]
            let id = monoAgent(info["id"] ?? info["alias"] ?? key) ?? key.lowercased()
            let type = (monoString(info["type"]) ?? "person").lowercased()
            agentDeclarations.append("<ttm:agent xml:id=\"\(escapeXml(id))\" type=\"\(escapeXml(type))\"/>")
        }
        agentDeclarations.sort()

        // Live /v2/lyrics/get values are milliseconds. TTML clock times are
        // mm:ss.mmm, so millisecond values convert directly to seconds there.
        struct MonoToken {
            var timeMs: Double
            var endMs: Double?
            var text: String
            var isBackground: Bool
        }
        struct MonoLine {
            var timeMs: Double
            var endMs: Double?
            var text: String
            var tokens: [MonoToken]
            var agent: String?
            var isBackground: Bool
        }

        var lines: [MonoLine] = []
        for raw in rawLines {
            guard let time = monochromeNumber(raw["time"]), time.isFinite else { continue }
            let element = raw["element"] as? [String: Any] ?? [:]
            let duration = monochromeNumber(raw["duration"])
            let end: Double? = (duration != nil && (duration ?? 0) > 0) ? time + (duration ?? 0) : nil
            let text = (raw["text"] as? String) ?? ""
            let agent = monoAgent(raw["agent"])
                ?? monoAgent(raw["singer"])
                ?? monoAgent(element["agent"])
                ?? monoAgent(element["singer"])
            let lineBackground = monoBool(raw["isBackground"])
                || monoBool(raw["background"])
                || monoBool(element["isBackground"])
                || monoBool(element["background"])
                || monoBackgroundRole(raw["role"])
                || monoBackgroundRole(raw["ttm:role"])
                || monoBackgroundRole(element["role"])
                || monoBackgroundRole(element["ttm:role"])
            let rawSyllabus = (raw["syllabus"] as? [[String: Any]]) ?? (raw["syllables"] as? [[String: Any]]) ?? []
            var tokens: [MonoToken] = []
            for rawToken in rawSyllabus {
                let tokenText = (rawToken["text"] as? String) ?? ""
                if tokenText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { continue }
                let tokenTime = monochromeNumber(rawToken["time"]) ?? time
                let tokenDuration = monochromeNumber(rawToken["duration"])
                let tokenEnd: Double? = (tokenDuration != nil && (tokenDuration ?? 0) > 0) ? tokenTime + (tokenDuration ?? 0) : nil
                let tokenBackground = monoBool(rawToken["isBackground"])
                    || monoBool(rawToken["background"])
                    || monoBackgroundRole(rawToken["role"])
                    || monoBackgroundRole(rawToken["ttm:role"])
                tokens.append(MonoToken(
                    timeMs: max(0, tokenTime),
                    endMs: tokenEnd,
                    text: tokenText,
                    isBackground: tokenBackground
                ))
            }
            lines.append(MonoLine(
                timeMs: max(0, time),
                endMs: end,
                text: text,
                tokens: tokens,
                agent: agent,
                isBackground: lineBackground
            ))
        }
        guard !lines.isEmpty else { return nil }
        lines.sort { $0.timeMs < $1.timeMs }

        func spanRun(_ run: [MonoToken], fallbackEndMs: Double) -> String {
            var spans: [String] = []
            for (j, token) in run.enumerated() {
                // Keep the token text exactly as sent, including its trailing space.
                // The TTML parser checks hasSuffix(" ") before trimming display text.
                let nextTokenTime: Double? = j + 1 < run.count ? run[j + 1].timeMs : nil
                let tokenEnd: Double
                if let e = token.endMs, e.isFinite, e > token.timeMs {
                    tokenEnd = e
                } else if let n = nextTokenTime, n > token.timeMs {
                    tokenEnd = n
                } else {
                    tokenEnd = fallbackEndMs
                }
                spans.append("<span begin=\"\(formatTtmlClockMs(token.timeMs))\" end=\"\(formatTtmlClockMs(max(token.timeMs, tokenEnd)))\">\(escapeXml(token.text))</span>")
            }
            return spans.joined()
        }

        func attributePair(_ name: String, _ value: String) -> String {
            " \(name)=\"\(escapeXml(value))\""
        }

        var pNodes: [String] = []
        var sawWordSpans = false
        for (i, line) in lines.enumerated() {
            let nextLineTime: Double? = i + 1 < lines.count ? lines[i + 1].timeMs : nil
            let lineEnd: Double
            if let e = line.endMs, e.isFinite, e > line.timeMs {
                lineEnd = e
            } else if let n = nextLineTime, n > line.timeMs {
                lineEnd = n
            } else {
                lineEnd = line.timeMs + 3000
            }
            let beginAttr = formatTtmlClockMs(line.timeMs)
            let endAttr = formatTtmlClockMs(max(line.timeMs, lineEnd))
            var attrs = ""
            if let agent = line.agent {
                attrs += attributePair("ttm:agent", agent)
            }

            let allTokensBackground = !line.tokens.isEmpty && line.tokens.allSatisfy { $0.isBackground || line.isBackground }
            if allTokensBackground {
                attrs += attributePair("ttm:role", "x-bg")
                sawWordSpans = true
                pNodes.append("<p begin=\"\(beginAttr)\" end=\"\(endAttr)\"\(attrs)>\(spanRun(line.tokens, fallbackEndMs: lineEnd))</p>")
                continue
            }

            if !line.tokens.isEmpty {
                let tokens = line.tokens
                var mainSpans: [String] = []
                var nestedBackgroundSpans: [String] = []
                var index = 0
                while index < tokens.count {
                    let isBg = tokens[index].isBackground
                    let runStart = tokens[index].timeMs
                    var run: [MonoToken] = []
                    while index < tokens.count && tokens[index].isBackground == isBg {
                        run.append(tokens[index])
                        index += 1
                    }
                    let runLast = run[run.count - 1]
                    let runEnd: Double
                    if let e = runLast.endMs, e.isFinite, e > runLast.timeMs {
                        runEnd = e
                    } else if index < tokens.count, tokens[index].timeMs > runLast.timeMs {
                        runEnd = tokens[index].timeMs
                    } else {
                        runEnd = lineEnd
                    }
                    if isBg {
                        let begin = formatTtmlClockMs(max(0, runStart))
                        let end = formatTtmlClockMs(max(runStart, runEnd))
                        nestedBackgroundSpans.append("<span ttm:role=\"x-bg\" begin=\"\(begin)\" end=\"\(end)\">\(spanRun(run, fallbackEndMs: lineEnd))</span>")
                    } else {
                        mainSpans.append(spanRun(run, fallbackEndMs: lineEnd))
                    }
                }
                let joined = mainSpans.joined() + nestedBackgroundSpans.joined()
                if !joined.isEmpty {
                    sawWordSpans = true
                    if line.isBackground {
                        attrs += attributePair("ttm:role", "x-bg")
                    }
                    pNodes.append("<p begin=\"\(beginAttr)\" end=\"\(endAttr)\"\(attrs)>\(joined)</p>")
                }
            } else {
                let plainText = line.text.trimmingCharacters(in: .whitespacesAndNewlines)
                let displayText = plainText.isEmpty ? "♪" : plainText
                if line.isBackground {
                    attrs += attributePair("ttm:role", "x-bg")
                }
                pNodes.append("<p begin=\"\(beginAttr)\" end=\"\(endAttr)\"\(attrs)>\(escapeXml(displayText))</p>")
            }
        }
        guard !pNodes.isEmpty else { return nil }

        let head = agentDeclarations.isEmpty ? "" : "<head><metadata>\(agentDeclarations.joined())</metadata></head>"
        let ttml = "<tt xmlns=\"http://www.w3.org/ns/ttml\" xmlns:itunes=\"http://music.apple.com/lyric-ttml-internal\" xmlns:ttm=\"http://www.w3.org/ns/ttml#metadata\" itunes:timing=\"Word\">\(head)<body><div>\(pNodes.joined())</div></body></tt>"
        let totalDurationRaw = metadata["totalDuration"] as? String
        let durationSec = parseMonochromeDuration(totalDurationRaw ?? "")
        return MonochromeLyricsPayload(
            ttml: ttml,
            title: metadata["title"] as? String,
            artist: metadata["artist"] as? String,
            album: metadata["album"] as? String,
            source: metadata["source"] as? String,
            sourceUrl: metadata["sourceUrl"] as? String,
            durationSec: durationSec,
            isRawTtml: false,
            hasWordSync: sawWordSpans
        )
    }
}
