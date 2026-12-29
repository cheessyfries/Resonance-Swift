import Foundation

// MARK: - Regex helpers

func regexGroups(_ pattern: String, in text: String, options: NSRegularExpression.Options = []) -> [[String]] {
    guard let re = try? NSRegularExpression(pattern: pattern, options: options) else { return [] }
    let ns = text as NSString
    let matches = re.matches(in: text, options: [], range: NSRange(location: 0, length: ns.length))
    return matches.map { m in
        (0..<m.numberOfRanges).map { i in
            let r = m.range(at: i)
            return r.location == NSNotFound || r.length == 0 ? "" : ns.substring(with: r)
        }
    }
}

func regexReplace(_ pattern: String, in text: String, with template: String, options: NSRegularExpression.Options = [.caseInsensitive]) -> String {
    guard let re = try? NSRegularExpression(pattern: pattern, options: options) else { return text }
    let ns = text as NSString
    return re.stringByReplacingMatches(in: text, options: [], range: NSRange(location: 0, length: ns.length), withTemplate: template)
}

func decodeBasicXmlEntities(_ text: String) -> String {
    var s = text
    s = s.replacingOccurrences(of: "&lt;", with: "<")
    s = s.replacingOccurrences(of: "&gt;", with: ">")
    s = s.replacingOccurrences(of: "&quot;", with: "\"")
    s = s.replacingOccurrences(of: "&apos;", with: "'")
    if let re = try? NSRegularExpression(pattern: "&#(\\d+);") {
        let ns = s as NSString
        let matches = re.matches(in: s, options: [], range: NSRange(location: 0, length: ns.length)).reversed()
        for m in matches {
            if let code = Int(ns.substring(with: m.range(at: 1))), let scalar = UnicodeScalar(code) {
                s = (s as NSString).replacingCharacters(in: m.range, with: String(scalar))
            }
        }
    }
    if let re = try? NSRegularExpression(pattern: "&#x([0-9a-fA-F]+);") {
        let ns = s as NSString
        let matches = re.matches(in: s, options: [], range: NSRange(location: 0, length: ns.length)).reversed()
        for m in matches {
            if let code = Int(ns.substring(with: m.range(at: 1)), radix: 16), let scalar = UnicodeScalar(code) {
                s = (s as NSString).replacingCharacters(in: m.range, with: String(scalar))
            }
        }
    }
    return s.replacingOccurrences(of: "&amp;", with: "&")
}

// MARK: - Lyrics parser (TTML / LRC / plain)

struct ParsedLyrics {
    var lyricsRaw: String?
    var syncedLyrics: [LyricLine]?
    var format: LyricsFormat?
}

final class TTMLNode {
    let name: String
    var attrs: [String: String]
    var children: [TTMLChild] = []
    weak var parent: TTMLNode?

    init(name: String, attrs: [String: String], parent: TTMLNode?) {
        self.name = name
        self.attrs = attrs
        self.parent = parent
    }

    func attr(_ key: String) -> String? { attrs[key.lowercased()] }

    func attrAny(_ keys: [String]) -> String? {
        for k in keys {
            if let v = attrs[k.lowercased()], !v.isEmpty { return v }
        }
        return nil
    }
}

enum TTMLChild {
    case text(String)
    case node(TTMLNode)
}

final class TTMLXMLDelegate: NSObject, XMLParserDelegate {
    let root = TTMLNode(name: "document", attrs: [:], parent: nil)
    private var stack: [TTMLNode] = []
    var failed = false

    override init() {
        super.init()
        stack = [root]
    }

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
        let local = elementName.split(separator: ":").last.map(String.init)?.lowercased() ?? elementName.lowercased()
        var attrs: [String: String] = [:]
        for (k, v) in attributeDict {
            let lowerKey = k.lowercased()
            attrs[lowerKey] = v
            let localKey = lowerKey.split(separator: ":").last.map(String.init) ?? lowerKey
            if attrs[localKey] == nil { attrs[localKey] = v }
        }
        // Read ttm:agent and ttm:role with every key format, so they resolve
        // whatever XMLParser.shouldProcessNamespaces is set to. Agent IDs are
        // trimmed and lowercased.
        if let agent = LyricsParser.xmlAttributeValue(attributeDict, "agent") {
            let normalized = agent.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if !normalized.isEmpty {
                attrs["ttm:agent"] = normalized
                attrs["agent"] = normalized
            }
        }
        if let role = LyricsParser.xmlAttributeValue(attributeDict, "role") {
            let trimmed = role.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                attrs["ttm:role"] = trimmed
                attrs["role"] = trimmed
            }
        }
        let node = TTMLNode(name: local, attrs: attrs, parent: stack.last)
        stack.last?.children.append(.node(node))
        stack.append(node)
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        if stack.count > 1 {
            stack.removeLast()
        }
    }

    /// Keeps text exactly as received. Whitespace inside <span> is syllable text,
    /// including the trailing space that marks a word end.
    func parser(_ parser: XMLParser, foundCharacters string: String) {
        guard let current = stack.last else { return }
        if let last = current.children.last, case .text(let existing) = last {
            current.children[current.children.count - 1] = .text(existing + string)
        } else {
            current.children.append(.text(string))
        }
    }

    func parser(_ parser: XMLParser, parseErrorOccurred parseError: Error) {
        failed = true
    }
}

enum LyricsParser {

    static func isTtmlText(_ text: String) -> Bool {
        let trimmed = text.replacingOccurrences(of: "\u{FEFF}", with: "").trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || trimmed.hasPrefix("{") || trimmed.hasPrefix("[") { return false }
        return !regexGroups(#"<(?:[\w-]+:)?tt\b[^>]*>"#, in: trimmed, options: [.caseInsensitive]).isEmpty
            || !regexGroups(#"<(?:[\w-]+:)?p\b[^>]*\b(?:[\w-]+:)?begin\s*="#, in: trimmed, options: [.caseInsensitive]).isEmpty
            || !regexGroups(#"<(?:[\w-]+:)?span\b[^>]*\b(?:[\w-]+:)?begin\s*="#, in: trimmed, options: [.caseInsensitive]).isEmpty
    }

    // MARK: LRC

    static func parseLrc(_ lrcText: String) -> [LyricLine] {
        let lines = lrcText.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n").components(separatedBy: "\n")
        let tagPattern = #"\[(\d{1,3}):(\d{2})(?:[.:](\d{1,3}))?\]"#
        var parsed: [LyricLine] = []
        var sawBlankLine = false

        for rawLine in lines {
            let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                if !parsed.isEmpty { sawBlankLine = true }
                continue
            }
            let matches = regexGroups(tagPattern, in: rawLine)
            if matches.isEmpty { continue }
            var timestamps: [Double] = []
            for m in matches {
                let minutes = Double(m[1]) ?? 0
                let seconds = Double(m[2]) ?? 0
                let fracStr = m[3]
                let ms: Double
                if fracStr.count == 1 {
                    ms = (Double(fracStr) ?? 0) * 100
                } else if fracStr.count == 2 {
                    ms = (Double(fracStr) ?? 0) * 10
                } else if fracStr.count >= 3 {
                    ms = Double(String(fracStr.prefix(3))) ?? 0
                } else {
                    ms = 0
                }
                timestamps.append(minutes * 60000 + seconds * 1000 + ms)
            }
            let text = regexReplace(tagPattern, in: rawLine, with: "", options: []).trimmingCharacters(in: .whitespacesAndNewlines)
            for timeMs in timestamps {
                parsed.append(LyricLine(text: text, startTime: timeMs / 1000, endTime: nil, stanzaBreakBefore: sawBlankLine))
                sawBlankLine = false
            }
        }

        // Stable sort keeps lines with equal timestamps in document order.
        // Duplicate and overlapping lines stay as separate entries.
        let ordered = parsed.enumerated().sorted { lhs, rhs in
            if lhs.element.startTime != rhs.element.startTime {
                return lhs.element.startTime < rhs.element.startTime
            }
            return lhs.offset < rhs.offset
        }.map(\.element)

        var result = ordered
        for i in 0..<result.count {
            // A line ends at the next line start. Equal-timestamp duplicates share
            // the same end, taken from the next strictly later start.
            var nextStart: Double?
            var j = i + 1
            while j < result.count {
                if result[j].startTime > result[i].startTime {
                    nextStart = result[j].startTime
                    break
                }
                j += 1
            }
            // Never cut a line before its own latest word end.
            let latestWordEnd = result[i].latestWordEnd
            if let nextStart {
                result[i].endTime = Swift.max(nextStart, latestWordEnd ?? nextStart)
            } else {
                result[i].endTime = latestWordEnd
            }
        }
        return result
    }

    // MARK: Timestamps

    static func parseTtmlTimestamp(_ raw: String?, tickRate: Double = 1, frameRate: Double = 30, treatRawNumericAsMs: Bool = false, audioDurationSec: Double? = nil) -> Double? {
        guard var val = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !val.isEmpty else { return nil }
        if val.hasPrefix("+") { val.removeFirst() }
        let dur = audioDurationSec

        func normalizeSeconds(_ sec: Double) -> Double? {
            guard sec.isFinite else { return nil }
            if sec > 36000 && (dur == nil || (dur ?? 0) <= 36000) {
                return max(0, sec / 1000)
            }
            return max(0, sec)
        }

        if let m = regexGroups(#"^(\d+(?:[.,]\d+)?)(ms|s|m|h|t|f)$"#, in: val, options: [.caseInsensitive]).first {
            guard let num = Double(m[1].replacingOccurrences(of: ",", with: ".")) else { return nil }
            switch m[2].lowercased() {
            case "ms": return max(0, num / 1000)
            case "s": return normalizeSeconds(num)
            case "m": return normalizeSeconds(num * 60)
            case "h": return normalizeSeconds(num * 3600)
            case "t": return normalizeSeconds(num / (tickRate == 0 ? 1 : tickRate))
            case "f": return normalizeSeconds(num / (frameRate == 0 ? 30 : frameRate))
            default: break
            }
        }

        if regexGroups(#"^\d+(?:[.,]\d+)?$"#, in: val).first != nil {
            let hasDecimal = val.contains(".") || val.contains(",")
            guard let num = Double(val.replacingOccurrences(of: ",", with: ".")) else { return nil }
            if treatRawNumericAsMs { return max(0, num / 1000) }
            if !hasDecimal && num > 1000 && (dur == nil || (dur ?? 0) <= 0 || (dur ?? 0) < 1000 || num > (dur ?? 0) * 1.25) {
                return max(0, num / 1000)
            }
            return normalizeSeconds(num)
        }

        let parts = val.components(separatedBy: ":")
        func parseSec(_ s: String) -> Double? {
            let cleaned = s.replacingOccurrences(of: ",", with: ".").replacingOccurrences(of: #"[sS]$"#, with: "", options: .regularExpression)
            return Double(cleaned)
        }
        if parts.count == 3, let hrs = Double(parts[0]), let mins = Double(parts[1]), let secs = parseSec(parts[2]) {
            return normalizeSeconds(hrs * 3600 + mins * 60 + secs)
        }
        if parts.count == 2, let mins = Double(parts[0]), let secs = parseSec(parts[1]) {
            return normalizeSeconds(mins * 60 + secs)
        }
        if parts.count == 4, let hrs = Double(parts[0]), let mins = Double(parts[1]), let secs = Double(parts[2]), let frames = Double(parts[3]) {
            return normalizeSeconds(hrs * 3600 + mins * 60 + secs + frames / (frameRate == 0 ? 30 : frameRate))
        }
        return nil
    }

    // MARK: Detection

    static func detectAndParseLyrics(_ rawText: String?, audioDurationSec: Double? = nil) -> ParsedLyrics {
        guard let rawText else { return ParsedLyrics() }
        let trimmed = rawText.replacingOccurrences(of: "\u{FEFF}", with: "")
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return ParsedLyrics() }

        if isTtmlText(trimmed) {
            let ttml = parseTtml(trimmed, audioDurationSec: audioDurationSec)
            if !ttml.syncedLyrics.isEmpty {
                return ParsedLyrics(lyricsRaw: trimmed, syncedLyrics: ttml.syncedLyrics, format: .ttml)
            }
            if !ttml.plainText.isEmpty {
                return ParsedLyrics(lyricsRaw: ttml.plainText, syncedLyrics: nil, format: .plain)
            }
        }

        let synced = parseLrc(trimmed)
        if synced.count >= 2 {
            return ParsedLyrics(lyricsRaw: trimmed, syncedLyrics: synced, format: .lrc)
        }
        return ParsedLyrics(lyricsRaw: trimmed, syncedLyrics: nil, format: .plain)
    }
}
