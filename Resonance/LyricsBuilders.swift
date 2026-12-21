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
                    var tokenText = wText
                    while let last = tokenText.last, last.isWhitespace {
                        tokenText.removeLast()
                    }
                    if tokenText.isEmpty { continue }
                    let span = "<span begin=\"\(formatTtmlClockMs(wStart))\" end=\"\(formatTtmlClockMs(max(wStart, wEnd)))\">\(escapeXml(tokenText))</span>"
                    spans.append(wIdx < words.count - 1 ? span + " " : span)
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
                    var core = w.text
                    var leadingSpace = false
                    var trailingSpace = false
                    while let first = core.first, first.isWhitespace {
                        leadingSpace = true
                        core.removeFirst()
                    }
                    while let last = core.last, last.isWhitespace {
                        trailingSpace = true
                        core.removeLast()
                    }
                    if core.isEmpty { continue }
                    var piece = ""
                    if leadingSpace { piece += " " }
                    piece += "<span begin=\"\(formatTtmlClockMs(w.startMs))\" end=\"\(formatTtmlClockMs(max(w.startMs, wEnd)))\">\(escapeXml(core))</span>"
                    if trailingSpace { piece += " " }
                    spans.append(piece)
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
}
