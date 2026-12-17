import Foundation

// MARK: - Native TTML parsing (XMLParser + regex fallback)

extension LyricsParser {

    private static let nonLyricRoles: Set<String> = ["x-translation", "x-roman", "translation", "romanization"]

    private static func isNonLyricRole(_ node: TTMLNode) -> Bool {
        let role = (node.attr("role") ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return nonLyricRoles.contains(role)
    }

    private static func collapseWhitespace(_ text: String) -> String {
        text.components(separatedBy: .whitespacesAndNewlines).filter { !$0.isEmpty }.joined(separator: " ")
    }

    private static func collectText(_ node: TTMLNode) -> String {
        var out = ""
        for child in node.children {
            switch child {
            case .text(let t):
                out += t
            case .node(let n):
                if isNonLyricRole(n) { continue }
                if n.name == "br" {
                    out += " "
                } else {
                    out += collectText(n)
                }
            }
        }
        return out
    }

    private static func extractText(_ node: TTMLNode) -> String {
        collapseWhitespace(collectText(node))
    }

    private static func allNodes(_ root: TTMLNode) -> [TTMLNode] {
        var result: [TTMLNode] = []
        func walk(_ node: TTMLNode) {
            for child in node.children {
                if case .node(let n) = child {
                    result.append(n)
                    walk(n)
                }
            }
        }
        walk(root)
        return result
    }

    private static func preparedXML(_ ttmlText: String) -> String {
        var s = ttmlText.replacingOccurrences(of: "\u{FEFF}", with: "").trimmingCharacters(in: .whitespacesAndNewlines)
        s = regexReplace(#"&(?!(?:amp|lt|gt|quot|apos|#\d+|#x[0-9a-fA-F]+);)"#, in: s, with: "&amp;", options: [.caseInsensitive])

        let known: [String: String] = [
            "tt": "http://www.w3.org/ns/ttml",
            "ttp": "http://www.w3.org/ns/ttml#parameter",
            "tts": "http://www.w3.org/ns/ttml#styling",
            "ttm": "http://www.w3.org/ns/ttml#metadata",
            "itunes": "http://music.apple.com/lyric-ttml-internal"
        ]
        var prefixes = Set(known.keys)
        for m in regexGroups(#"<\/?([\w-]+):[\w-]+|\s([\w-]+):[\w-]+\s*="#, in: s) {
            let p = (m[1].isEmpty ? (m.count > 2 ? m[2] : "") : m[1]).trimmingCharacters(in: .whitespaces).lowercased()
            if !p.isEmpty && p != "xml" && p != "xmlns" { prefixes.insert(p) }
        }

        guard let re = try? NSRegularExpression(pattern: #"<((?:[\w-]+:)?tt)\b([^>]*)>"#, options: [.caseInsensitive]) else { return s }
        let ns = s as NSString
        guard let match = re.firstMatch(in: s, options: [], range: NSRange(location: 0, length: ns.length)) else { return s }
        let tagName = ns.substring(with: match.range(at: 1))
        let attrs = ns.substring(with: match.range(at: 2))
        var extra = ""
        for p in prefixes {
            let decl = "xmlns:\(p)"
            let hasDecl = attrs.range(of: "\\b\(decl)\\s*=", options: [.regularExpression, .caseInsensitive]) != nil
            if !hasDecl {
                extra += " \(decl)=\"\(known[p.lowercased()] ?? "urn:ttml:\(p)")\""
            }
        }
        if extra.isEmpty { return s }
        let replacement = "<\(tagName)\(attrs)\(extra)>"
        return ns.replacingCharacters(in: match.range, with: replacement)
    }

    static func parseTtml(_ ttmlText: String, audioDurationSec: Double? = nil) -> (syncedLyrics: [LyricLine], plainText: String) {
        let xml = preparedXML(ttmlText)
        var root: TTMLNode?

        if let data = xml.data(using: .utf8) {
            let delegate = TTMLXMLDelegate()
            let parser = XMLParser(data: data)
            parser.delegate = delegate
            parser.shouldProcessNamespaces = false
            parser.shouldResolveExternalEntities = false
            if parser.parse(), !delegate.root.children.isEmpty {
                root = delegate.root
            }
        }

        guard let docRoot = root else {
            let fallback = parseTtmlRegexFallback(ttmlText, tickRate: 1, frameRate: 30, treatRawNumericAsMs: false, audioDurationSec: audioDurationSec)
            return (fallback.syncedLyrics, fallback.plainLines.joined(separator: "\n"))
        }

        let nodes = allNodes(docRoot)
        let ttNode = nodes.first(where: { $0.name == "tt" }) ?? (docRoot.name == "tt" ? docRoot : nil)
        let tickRate = ttNode.flatMap { $0.attrAny(["tickRate", "ttp:tickRate"]) }.flatMap { Double($0) } ?? 1
        let frameRate = ttNode.flatMap { $0.attrAny(["frameRate", "ttp:frameRate"]) }.flatMap { Double($0) } ?? 30

        let paragraphs = nodes.filter { $0.name == "p" }
        let allSpans = nodes.filter { $0.name == "span" }

        var maxRawNumeric = 0.0
        var maxRawInteger = 0.0
        var sawRawDecimal = false
        for el in paragraphs + allSpans {
            for attrName in ["begin", "end", "dur"] {
                guard let rawAttr = el.attr(attrName)?.trimmingCharacters(in: .whitespacesAndNewlines),
                      regexGroups(#"^\d+(?:[.,]\d+)?$"#, in: rawAttr).first != nil else { continue }
                let hasDecimal = rawAttr.contains(".") || rawAttr.contains(",")
                if hasDecimal { sawRawDecimal = true }
                if let val = Double(rawAttr.replacingOccurrences(of: ",", with: ".")), val.isFinite {
                    if val > maxRawNumeric { maxRawNumeric = val }
                    if !hasDecimal && val > maxRawInteger { maxRawInteger = val }
                }
            }
        }
        let treatRawNumericAsMs =
            (maxRawNumeric > 36000 && (audioDurationSec == nil || (audioDurationSec ?? 0) <= 36000)) ||
            (!sawRawDecimal && maxRawInteger > 1000 &&
                (audioDurationSec == nil || (audioDurationSec ?? 0) <= 0 || (audioDurationSec ?? 0) < 1000 || maxRawInteger > (audioDurationSec ?? 0) * 1.25))

        var syncedLyrics: [LyricLine] = []
        var plainLines: [String] = []
        var prevDiv: TTMLNode?
        var seqCursorSec = 0.0

        for p in paragraphs {
            let text = extractText(p)
            if text.isEmpty { continue }
            plainLines.append(text)

            var pBeginSec = parseTtmlTimestamp(p.attr("begin"), tickRate: tickRate, frameRate: frameRate, treatRawNumericAsMs: treatRawNumericAsMs, audioDurationSec: audioDurationSec)
            let pDurSec = parseTtmlTimestamp(p.attr("dur"), tickRate: tickRate, frameRate: frameRate, treatRawNumericAsMs: treatRawNumericAsMs, audioDurationSec: audioDurationSec)

            var divAncestor: TTMLNode? = p.parent
            while let d = divAncestor {
                if d.name == "div" { break }
                divAncestor = d.parent
            }

            let parentSeq = (p.parent?.attr("timeContainer") ?? "").lowercased() == "seq"
            let divSeq = (divAncestor?.attr("timeContainer") ?? "").lowercased() == "seq"
            if pBeginSec == nil && (parentSeq || divSeq) {
                pBeginSec = seqCursorSec
            }

            var pEndSec: Double? = parseTtmlTimestamp(p.attr("end"), tickRate: tickRate, frameRate: frameRate, treatRawNumericAsMs: treatRawNumericAsMs, audioDurationSec: audioDurationSec)
            if pEndSec == nil, let b = pBeginSec, let d = pDurSec { pEndSec = b + d }

            if let end = pEndSec {
                seqCursorSec = max(seqCursorSec, end)
            }

            let stanzaBreakBefore = prevDiv != nil && divAncestor != nil && divAncestor !== prevDiv
            if let d = divAncestor { prevDiv = d }

            let roleAttr = (p.attr("role") ?? "").lowercased()
            let isBackground = roleAttr == "x-bg" || roleAttr == "bg"

            let spanNodes = allNodes(p).filter { $0.name == "span" }
            let hasTimedSpan = spanNodes.contains { $0.attr("begin") != nil }
            let words: [LyricWord] = hasTimedSpan
                ? extractTtmlWords(p, tickRate: tickRate, frameRate: frameRate, inheritedBeginSec: pBeginSec, inheritedEndSec: pEndSec, treatRawNumericAsMs: treatRawNumericAsMs, audioDurationSec: audioDurationSec)
                : []

            let lineStartSec = pBeginSec ?? words.first?.startTime
            let resolvedEndSec: Double? = {
                if let e = pEndSec, e.isFinite { return e }
                return words.last?.endTime
            }()

            if let start = lineStartSec, start.isFinite {
                syncedLyrics.append(LyricLine(
                    text: text,
                    startTime: start,
                    endTime: resolvedEndSec,
                    words: words.isEmpty ? nil : words,
                    stanzaBreakBefore: stanzaBreakBefore,
                    isBackground: isBackground
                ))
            }
        }

        if syncedLyrics.isEmpty && paragraphs.isEmpty {
            for sp in allSpans {
                let sBegin = parseTtmlTimestamp(sp.attr("begin"), tickRate: tickRate, frameRate: frameRate, treatRawNumericAsMs: treatRawNumericAsMs, audioDurationSec: audioDurationSec)
                let sDur = parseTtmlTimestamp(sp.attr("dur"), tickRate: tickRate, frameRate: frameRate, treatRawNumericAsMs: treatRawNumericAsMs, audioDurationSec: audioDurationSec)
                var sEnd: Double? = parseTtmlTimestamp(sp.attr("end"), tickRate: tickRate, frameRate: frameRate, treatRawNumericAsMs: treatRawNumericAsMs, audioDurationSec: audioDurationSec)
                if sEnd == nil, let b = sBegin, let d = sDur { sEnd = b + d }
                let text = extractText(sp)
                if !text.isEmpty { plainLines.append(text) }
                if let begin = sBegin, begin.isFinite, !text.isEmpty {
                    syncedLyrics.append(LyricLine(text: text, startTime: begin, endTime: sEnd, words: nil))
                }
            }
        }

        if syncedLyrics.isEmpty {
            let res = parseTtmlRegexFallback(ttmlText, tickRate: tickRate, frameRate: frameRate, treatRawNumericAsMs: treatRawNumericAsMs, audioDurationSec: audioDurationSec)
            if !res.syncedLyrics.isEmpty {
                syncedLyrics.append(contentsOf: res.syncedLyrics)
                if plainLines.isEmpty { plainLines.append(contentsOf: res.plainLines) }
            }
        }

        syncedLyrics.sort { $0.startTime < $1.startTime }
        for i in 0..<syncedLyrics.count {
            if let e = syncedLyrics[i].endTime, e.isFinite, e > syncedLyrics[i].startTime { continue }
            if i + 1 < syncedLyrics.count, syncedLyrics[i + 1].startTime > syncedLyrics[i].startTime {
                syncedLyrics[i].endTime = syncedLyrics[i + 1].startTime
            }
        }

        return (syncedLyrics, plainLines.joined(separator: "\n"))
    }

    private static func extractTtmlWords(
        _ root: TTMLNode,
        tickRate: Double,
        frameRate: Double,
        inheritedBeginSec: Double?,
        inheritedEndSec: Double?,
        treatRawNumericAsMs: Bool,
        audioDurationSec: Double?
    ) -> [LyricWord] {
        var tokens: [LyricWord] = []

        func appendSpaceToLast() {
            if !tokens.isEmpty && !(tokens[tokens.count - 1].text.hasSuffix(" ")) {
                tokens[tokens.count - 1].text += " "
            }
        }

        func walk(_ node: TTMLNode, _ curBegin: Double?, _ curEnd: Double?) {
            for child in node.children {
                switch child {
                case .text(let rawText):
                    let raw = regexReplace(#"[\r\n\t]+"#, in: rawText, with: " ", options: [])
                    if raw.isEmpty { continue }
                    if raw.trimmingCharacters(in: .whitespaces).isEmpty {
                        appendSpaceToLast()
                        continue
                    }
                    let normalized = regexReplace(#"\s{2,}"#, in: raw, with: " ", options: [])
                    if let begin = curBegin {
                        tokens.append(LyricWord(text: normalized, startTime: begin, endTime: curEnd))
                    } else if !tokens.isEmpty {
                        tokens[tokens.count - 1].text += normalized
                    } else {
                        let start = inheritedBeginSec ?? -1
                        tokens.append(LyricWord(text: normalized, startTime: start, endTime: inheritedEndSec))
                    }
                case .node(let el):
                    if isNonLyricRole(el) { continue }
                    if el.name == "br" {
                        appendSpaceToLast()
                        continue
                    }
                    let elBegin = parseTtmlTimestamp(el.attr("begin"), tickRate: tickRate, frameRate: frameRate, treatRawNumericAsMs: treatRawNumericAsMs, audioDurationSec: audioDurationSec) ?? curBegin
                    let elDur = parseTtmlTimestamp(el.attr("dur"), tickRate: tickRate, frameRate: frameRate, treatRawNumericAsMs: treatRawNumericAsMs, audioDurationSec: audioDurationSec)
                    var elEnd: Double? = parseTtmlTimestamp(el.attr("end"), tickRate: tickRate, frameRate: frameRate, treatRawNumericAsMs: treatRawNumericAsMs, audioDurationSec: audioDurationSec)
                    if elEnd == nil, let b = elBegin, let d = elDur { elEnd = b + d }
                    if elEnd == nil { elEnd = curEnd }
                    walk(el, elBegin, elEnd)
                }
            }
        }

        walk(root, nil, nil)

        guard let firstTimed = tokens.first(where: { $0.startTime >= 0 }) else { return [] }
        for i in tokens.indices where tokens[i].startTime < 0 {
            tokens[i].startTime = firstTimed.startTime
        }
        if !tokens.isEmpty {
            tokens[0].text = regexReplace(#"^\s+"#, in: tokens[0].text, with: "", options: [])
            tokens[tokens.count - 1].text = regexReplace(#"\s+$"#, in: tokens[tokens.count - 1].text, with: "", options: [])
            let lastIdx = tokens.count - 1
            if tokens[lastIdx].endTime == nil, let inheritedEndSec, inheritedEndSec.isFinite, inheritedEndSec > tokens[lastIdx].startTime {
                tokens[lastIdx].endTime = inheritedEndSec
            }
        }
        return tokens.filter { !$0.text.isEmpty }
    }

    private static func parseAttrValue(_ attrs: String, _ name: String) -> String? {
        let pattern = "(?:^|\\s)(?:[\\w-]+:)?\(name)\\s*=\\s*(?:\"([^\"]*)\"|'([^']*)')"
        guard let m = regexGroups(pattern, in: attrs, options: [.caseInsensitive]).first else { return nil }
        return m[1].isEmpty ? m[2] : m[1]
    }

    static func parseTtmlRegexFallback(
        _ ttmlText: String,
        tickRate: Double,
        frameRate: Double,
        treatRawNumericAsMs: Bool,
        audioDurationSec: Double?
    ) -> (syncedLyrics: [LyricLine], plainLines: [String]) {
        var syncedLyrics: [LyricLine] = []
        var plainLines: [String] = []
        let pRegex = #"<((?:[\w-]+:)?p)\b([^>]*)>([\s\S]*?)<\/\1>"#
        let spanRegex = #"<((?:[\w-]+:)?span)\b([^>]*)>([\s\S]*?)<\/\1>"#

        func ts(_ raw: String?) -> Double? {
            parseTtmlTimestamp(raw, tickRate: tickRate, frameRate: frameRate, treatRawNumericAsMs: treatRawNumericAsMs, audioDurationSec: audioDurationSec)
        }

        for match in regexGroups(pRegex, in: ttmlText, options: [.caseInsensitive]) {
            let attrs = match[2]
            let inner = match[3]
            var words: [LyricWord] = []

            for sm in regexGroups(spanRegex, in: inner, options: [.caseInsensitive]) {
                let spAttrs = sm[2]
                let spRole = (parseAttrValue(spAttrs, "role") ?? "").lowercased()
                if nonLyricRoles.contains(spRole) { continue }
                let spTextRaw = decodeBasicXmlEntities(regexReplace(#"<[^>]+>"#, in: sm[3], with: "", options: []))
                let spText = regexReplace(#"\s{2,}"#, in: regexReplace(#"[\r\n\t]+"#, in: spTextRaw, with: " ", options: []), with: " ", options: [])
                let spBegin = ts(parseAttrValue(spAttrs, "begin"))
                let spDur = ts(parseAttrValue(spAttrs, "dur"))
                var spEnd: Double? = ts(parseAttrValue(spAttrs, "end"))
                if spEnd == nil, let b = spBegin, let d = spDur { spEnd = b + d }
                if let begin = spBegin, !spText.trimmingCharacters(in: .whitespaces).isEmpty {
                    var text = spText
                    if !words.isEmpty, !text.hasPrefix(" "), !(words.last?.text.hasSuffix(" ") ?? true) {
                        text = " " + text
                    }
                    words.append(LyricWord(text: text, startTime: begin, endTime: spEnd))
                }
            }

            var stripped = regexReplace(#"<(?:[\w-]+:)?span\b[^>]*\b(?:[\w-]+:)?role\s*=\s*(?:"(?:x-translation|x-roman|translation|romanization)"|'(?:x-translation|x-roman|translation|romanization)')[^>]*>[\s\S]*?<\/(?:[\w-]+:)?span>"#, in: inner, with: "", options: [.caseInsensitive])
            stripped = regexReplace(#"<(?:[\w-]+:)?br\b[^>]*\/?>"#, in: stripped, with: " ", options: [.caseInsensitive])
            stripped = regexReplace(#"<[^>]+>"#, in: stripped, with: "", options: [])
            let text = collapseWhitespace(decodeBasicXmlEntities(stripped))
            if text.isEmpty { continue }
            plainLines.append(text)

            let pBegin = ts(parseAttrValue(attrs, "begin"))
            let pDur = ts(parseAttrValue(attrs, "dur"))
            var pEnd: Double? = ts(parseAttrValue(attrs, "end"))
            if pEnd == nil, let b = pBegin, let d = pDur { pEnd = b + d }
            let lineStart = pBegin ?? words.first?.startTime
            let lineEnd: Double? = pEnd ?? words.last?.endTime
            let roleAttr = (parseAttrValue(attrs, "role") ?? "").lowercased()

            if let start = lineStart, start.isFinite {
                syncedLyrics.append(LyricLine(
                    text: text,
                    startTime: start,
                    endTime: lineEnd,
                    words: words.isEmpty ? nil : words,
                    isBackground: roleAttr == "x-bg" || roleAttr == "bg"
                ))
            }
        }

        return (syncedLyrics, plainLines)
    }
}
