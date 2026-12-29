import Foundation

// MARK: - Native TTML parsing (XMLParser + regex fallback)

/// One parsed TTML line with the metadata needed for stable ordering:
/// start time first, then document order, then append order.
private struct TTMLOrderedLine {
    var line: LyricLine
    let docOrder: Int
    let seq: Int
    var parentSeq: Int? = nil
}

extension LyricsParser {

    private static let nonLyricRoles: Set<String> = ["x-translation", "x-roman", "translation", "romanization"]

    /// Reads an XML attribute by ttm-prefixed, local, or any-prefixed key so
    /// ttm:agent and ttm:role resolve whatever XMLParser.shouldProcessNamespaces is set to.
    static func xmlAttributeValue(_ attributeDict: [String: String], _ localName: String) -> String? {
        attributeDict["ttm:\(localName)"]
            ?? attributeDict[localName]
            ?? attributeDict.first(where: { $0.key.lowercased().hasSuffix(":\(localName.lowercased())") })?.value
    }

    private static func isNonLyricRole(_ node: TTMLNode) -> Bool {
        let role = (node.attr("role") ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return nonLyricRoles.contains(role)
    }

    private static func isBackgroundRole(_ node: TTMLNode) -> Bool {
        let role = (node.attr("role") ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return role == "x-bg" || role == "bg"
    }

    /// True for a background vocal span nested inside a paragraph. These spans
    /// become their own timed lines and are never merged into the main line.
    private static func isBackgroundSpan(_ node: TTMLNode) -> Bool {
        node.name == "span" && isBackgroundRole(node)
    }

    /// True for a TTML group-style agent ID such as v1000. Group agents are not vocalists.
    static func isGroupAgentIdentifier(_ raw: String?) -> Bool {
        guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { return false }
        let lower = raw.lowercased()
        if lower.hasPrefix("v"), let number = Int(lower.dropFirst()), number >= 1000 {
            return true
        }
        return false
    }

    private static func normalizedAgent(_ raw: String?) -> String? {
        guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { return nil }
        return raw.lowercased()
    }

    private static func agentIsGroup(_ agent: String?, groupIDs: Set<String>) -> Bool {
        guard let agent else { return false }
        return isGroupAgentIdentifier(agent) || groupIDs.contains(agent)
    }

    private static func groupAgentIDs(in ttml: String) -> Set<String> {
        var ids = Set<String>()
        for match in regexGroups(#"<(?:[\w-]+:)?agent\b([^>]*)>"#, in: ttml, options: [.caseInsensitive]) {
            let attrs = match[1]
            let type = (parseAttrValue(attrs, "type") ?? "").lowercased()
            guard type == "group", let id = normalizedAgent(parseAttrValue(attrs, "id")) else { continue }
            ids.insert(id)
        }
        return ids
    }

    /// First agent on a non-background span inside a paragraph, used when the paragraph has none.
    private static func firstSpanAgent(in children: [TTMLChild]) -> String? {
        var found: String? = nil
        func walk(_ children: [TTMLChild]) {
            guard found == nil else { return }
            for child in children {
                guard case .node(let node) = child else { continue }
                if isNonLyricRole(node) || isBackgroundSpan(node) { continue }
                if node.name == "span", let agent = normalizedAgent(node.attr("agent") ?? node.attr("ttm:agent")) {
                    found = agent
                    return
                }
                walk(node.children)
                if found != nil { return }
            }
        }
        walk(children)
        return found
    }

    /// True when the whole line is only parenthesized background vocals, such
    /// as "(What?)" or "(Chicka-chicka)". Words outside the parentheses, as in
    /// "(Sittin' On) The Dock of the Bay", keep the line as a main vocal.
    static func isParenthesizedBackgroundVocal(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 2, trimmed.hasPrefix("("), trimmed.hasSuffix(")") else { return false }
        var depth = 0
        var sawLyricCharacter = false
        for ch in trimmed {
            if ch == "(" {
                depth += 1
            } else if ch == ")" {
                depth -= 1
                if depth < 0 { return false }
            } else if depth > 0 {
                if ch.isLetter || ch.isNumber { sawLyricCharacter = true }
            } else if !ch.isWhitespace {
                return false
            }
        }
        return depth == 0 && sawLyricCharacter
    }

    /// Exact trailing-space rule for raw <span> text:
    /// 1. Remove only trailing line breaks and indentation tabs (\n, \r, \t). Never remove ASCII spaces.
    /// 2. `endsWithSpace` is `hasSuffix(" ")` on that result.
    /// 3. Display text trims leading and trailing spaces, tabs and newlines. Internal spaces stay.
    /// This keeps a word-ending space that sits before an indentation newline or tab.
    static func parseSpanText(_ rawSpanText: String) -> (text: String, endsWithSpace: Bool) {
        var end = rawSpanText.endIndex
        while end > rawSpanText.startIndex {
            let prev = rawSpanText.index(before: end)
            let ch = rawSpanText[prev]
            if ch == "\n" || ch == "\r" || ch == "\t" {
                end = prev
            } else {
                break
            }
        }
        let stripped = String(rawSpanText[..<end])
        let endsWithSpace = stripped.hasSuffix(" ")
        let display = stripped.trimmingCharacters(in: .whitespacesAndNewlines)
        return (display, endsWithSpace)
    }

    /// Moves same-line spaces that sit between spans into the previous span's text.
    /// Older builds wrote `<span>word</span> <span>next</span>`; this parser ignores
    /// whitespace outside spans, so stored TTML from those builds is normalized.
    static func normalizeLegacyTtmlSpacing(_ raw: String) -> String {
        guard raw.contains("span") else { return raw }
        let pattern = #"</((?:[\w-]+:)?span)>[ \t]+(?=<(?:[\w-]+:)?span\b)"#
        guard let re = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return raw }
        let ns = raw as NSString
        let matches = re.matches(in: raw, options: [], range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else { return raw }
        var result = raw
        for m in matches.reversed() {
            let tag = ns.substring(with: m.range(at: 1))
            result = (result as NSString).replacingCharacters(in: m.range, with: " </\(tag)>")
        }
        return result
    }

    private static func collapseWhitespace(_ text: String) -> String {
        text.components(separatedBy: .whitespacesAndNewlines).filter { !$0.isEmpty }.joined(separator: " ")
    }

    private static func collectText(_ children: [TTMLChild], includeBackground: Bool = false) -> String {
        var out = ""
        for child in children {
            switch child {
            case .text(let t):
                out += t
            case .node(let n):
                if isNonLyricRole(n) { continue }
                if !includeBackground && isBackgroundSpan(n) { continue }
                if n.name == "br" {
                    out += " "
                } else {
                    out += collectText(n.children, includeBackground: includeBackground)
                }
            }
        }
        return out
    }

    private static func collectText(_ node: TTMLNode, includeBackground: Bool = false) -> String {
        collectText(node.children, includeBackground: includeBackground)
    }

    private static func extractText(_ children: [TTMLChild]) -> String {
        collapseWhitespace(collectText(children))
    }

    private static func extractText(_ node: TTMLNode) -> String {
        collapseWhitespace(collectText(node.children))
    }

    private static func hasAnyText(_ children: [TTMLChild]) -> Bool {
        !collapseWhitespace(collectText(children, includeBackground: true)).isEmpty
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

    private static func splitParagraphLines(_ children: [TTMLChild]) -> [[TTMLChild]] {
        var lines: [[TTMLChild]] = [[]]
        for child in children {
            if case .node(let n) = child, n.name == "br" {
                lines.append([])
            } else {
                lines[lines.count - 1].append(child)
            }
        }
        return lines
    }

    private static func hasTimedSpan(in children: [TTMLChild]) -> Bool {
        for child in children {
            guard case .node(let n) = child else { continue }
            if isNonLyricRole(n) { continue }
            if isBackgroundSpan(n) { continue }
            if n.name == "span" && n.attr("begin") != nil { return true }
            if hasTimedSpan(in: n.children) { return true }
        }
        return false
    }

    /// All background vocal spans inside a paragraph in document order.
    private static func backgroundSpans(in children: [TTMLChild]) -> [TTMLNode] {
        var result: [TTMLNode] = []
        func walk(_ children: [TTMLChild]) {
            for child in children {
                guard case .node(let n) = child else { continue }
                if isNonLyricRole(n) { continue }
                if isBackgroundSpan(n) {
                    result.append(n)
                }
                walk(n.children)
            }
        }
        walk(children)
        return result
    }

    /// Places each background vocal line directly after its preceding main line.
    /// Background lines keep their own timing so concurrent highlighting still works.
    private static func groupedBackgroundVocalLines(_ items: [TTMLOrderedLine]) -> [LyricLine] {
        let mains = items.filter { !$0.line.isBackgroundVocal }
        guard !mains.isEmpty else { return items.map(\.line) }
        let mainSeqs = Set(mains.map(\.seq))
        var childrenByParent: [Int: [TTMLOrderedLine]] = [:]
        var orphans: [TTMLOrderedLine] = []
        for item in items where item.line.isBackgroundVocal {
            if let parent = item.parentSeq, mainSeqs.contains(parent) {
                childrenByParent[parent, default: []].append(item)
            } else {
                orphans.append(item)
            }
        }
        for item in orphans {
            let target = mains.last(where: { $0.line.startTime <= item.line.startTime }) ?? mains[0]
            childrenByParent[target.seq, default: []].append(item)
        }
        var result: [LyricLine] = []
        for main in mains {
            result.append(main.line)
            let children = (childrenByParent[main.seq] ?? []).sorted { lhs, rhs in
                if lhs.line.startTime != rhs.line.startTime { return lhs.line.startTime < rhs.line.startTime }
                if lhs.docOrder != rhs.docOrder { return lhs.docOrder < rhs.docOrder }
                return lhs.seq < rhs.seq
            }
            result.append(contentsOf: children.map(\.line))
        }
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
        let declaredGroupAgents = groupAgentIDs(in: ttmlText)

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

        var orderedLines: [TTMLOrderedLine] = []
        var lineSeq = 0
        let nodePositions: [ObjectIdentifier: Int] = Dictionary(
            uniqueKeysWithValues: nodes.enumerated().map { (ObjectIdentifier($1), $0) }
        )
        var plainLines: [String] = []
        var prevDiv: TTMLNode?
        var seqCursorSec = 0.0
        var lastMainSeq: Int? = nil

        for p in paragraphs {
            let paragraphLines = splitParagraphLines(p.children).filter { hasAnyText($0) }
            if paragraphLines.isEmpty { continue }
            let pDocOrder = nodePositions[ObjectIdentifier(p)] ?? 0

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
            let pAgent = normalizedAgent(p.attr("agent") ?? p.attr("ttm:agent"))

            for (lineIndex, lineChildren) in paragraphLines.enumerated() {
                let preliminaryText = extractText(lineChildren)
                let hasTimed = hasTimedSpan(in: lineChildren)
                let words: [LyricSyllable] = hasTimed
                    ? extractTtmlWords(
                        children: lineChildren,
                        tickRate: tickRate,
                        frameRate: frameRate,
                        inheritedBeginSec: pBeginSec,
                        inheritedEndSec: pEndSec,
                        treatRawNumericAsMs: treatRawNumericAsMs,
                        audioDurationSec: audioDurationSec
                    )
                    : []
                let text: String
                if words.isEmpty {
                    text = preliminaryText
                } else {
                    text = words.joinedLyricText.trimmingCharacters(in: .whitespacesAndNewlines)
                }

                if !text.isEmpty {
                    plainLines.append(text)
                    let lineStartSec: Double?
                    if paragraphLines.count > 1, let firstWordStart = words.first?.startTime {
                        lineStartSec = firstWordStart
                    } else {
                        lineStartSec = pBeginSec ?? words.first?.startTime
                    }
                    let resolvedEndSec: Double? = {
                        if let e = pEndSec, e.isFinite { return e }
                        return words.last?.endTime
                    }()

                    if let start = lineStartSec, start.isFinite {
                        let flaggedBackground = isBackground || isParenthesizedBackgroundVocal(text)
                        let lineAgent = pAgent ?? firstSpanAgent(in: lineChildren)
                        let currentSeq = lineSeq
                        orderedLines.append(TTMLOrderedLine(
                            line: LyricLine(
                                text: text,
                                startTime: start,
                                endTime: resolvedEndSec,
                                words: words.isEmpty ? nil : words,
                                stanzaBreakBefore: stanzaBreakBefore && lineIndex == 0,
                                isBackgroundVocal: flaggedBackground,
                                agent: lineAgent,
                                isGroupAgent: agentIsGroup(lineAgent, groupIDs: declaredGroupAgents)
                            ),
                            docOrder: pDocOrder,
                            seq: currentSeq,
                            parentSeq: flaggedBackground ? lastMainSeq : nil
                        ))
                        if !flaggedBackground { lastMainSeq = currentSeq }
                        lineSeq += 1
                    }
                }

                // Nested <span ttm:role="x-bg"> lines keep their own real begin and
                // end times. The main line above keeps its own text and full range.
                for bg in backgroundSpans(in: lineChildren) {
                    let bgBegin = parseTtmlTimestamp(bg.attr("begin"), tickRate: tickRate, frameRate: frameRate, treatRawNumericAsMs: treatRawNumericAsMs, audioDurationSec: audioDurationSec)
                    let bgDur = parseTtmlTimestamp(bg.attr("dur"), tickRate: tickRate, frameRate: frameRate, treatRawNumericAsMs: treatRawNumericAsMs, audioDurationSec: audioDurationSec)
                    var bgEnd: Double? = parseTtmlTimestamp(bg.attr("end"), tickRate: tickRate, frameRate: frameRate, treatRawNumericAsMs: treatRawNumericAsMs, audioDurationSec: audioDurationSec)
                    if bgEnd == nil, let b = bgBegin ?? pBeginSec, let d = bgDur { bgEnd = b + d }
                    let bgInheritedBegin = bgBegin ?? pBeginSec
                    let bgInheritedEnd = bgEnd ?? pEndSec
                    let bgWords: [LyricSyllable] = hasTimedSpan(in: bg.children)
                        ? extractTtmlWords(
                            children: bg.children,
                            tickRate: tickRate,
                            frameRate: frameRate,
                            inheritedBeginSec: bgInheritedBegin,
                            inheritedEndSec: bgInheritedEnd,
                            treatRawNumericAsMs: treatRawNumericAsMs,
                            audioDurationSec: audioDurationSec
                        )
                        : []
                    let bgText: String
                    if bgWords.isEmpty {
                        bgText = extractText(bg)
                    } else {
                        bgText = bgWords.joinedLyricText.trimmingCharacters(in: .whitespacesAndNewlines)
                    }
                    let bgStart = bgBegin ?? bgWords.first?.startTime ?? bgInheritedBegin
                    let bgFinalEnd = bgEnd ?? bgWords.last?.endTime ?? pEndSec
                    let bgAgent = normalizedAgent(bg.attr("agent") ?? bg.attr("ttm:agent") ?? p.attr("agent") ?? p.attr("ttm:agent") ?? firstSpanAgent(in: lineChildren))
                    if let start = bgStart, start.isFinite, !bgText.isEmpty {
                        plainLines.append(bgText)
                        orderedLines.append(TTMLOrderedLine(
                            line: LyricLine(
                                text: bgText,
                                startTime: start,
                                endTime: bgFinalEnd,
                                words: bgWords.isEmpty ? nil : bgWords,
                                stanzaBreakBefore: false,
                                isBackgroundVocal: true,
                                agent: bgAgent,
                                isGroupAgent: agentIsGroup(bgAgent, groupIDs: declaredGroupAgents)
                            ),
                            docOrder: nodePositions[ObjectIdentifier(bg)] ?? pDocOrder,
                            seq: lineSeq,
                            parentSeq: lastMainSeq
                        ))
                        lineSeq += 1
                    }
                }
            }
        }

        if orderedLines.isEmpty && paragraphs.isEmpty {
            for sp in allSpans {
                let sBegin = parseTtmlTimestamp(sp.attr("begin"), tickRate: tickRate, frameRate: frameRate, treatRawNumericAsMs: treatRawNumericAsMs, audioDurationSec: audioDurationSec)
                let sDur = parseTtmlTimestamp(sp.attr("dur"), tickRate: tickRate, frameRate: frameRate, treatRawNumericAsMs: treatRawNumericAsMs, audioDurationSec: audioDurationSec)
                var sEnd: Double? = parseTtmlTimestamp(sp.attr("end"), tickRate: tickRate, frameRate: frameRate, treatRawNumericAsMs: treatRawNumericAsMs, audioDurationSec: audioDurationSec)
                if sEnd == nil, let b = sBegin, let d = sDur { sEnd = b + d }
                let text = extractText(sp)
                if !text.isEmpty { plainLines.append(text) }
                if let begin = sBegin, begin.isFinite, !text.isEmpty {
                    let flaggedBackground = isBackgroundRole(sp) || isParenthesizedBackgroundVocal(text)
                    let spAgent = normalizedAgent(sp.attr("agent") ?? sp.attr("ttm:agent"))
                    let currentSeq = lineSeq
                    orderedLines.append(TTMLOrderedLine(
                        line: LyricLine(
                            text: text,
                            startTime: begin,
                            endTime: sEnd,
                            words: nil,
                            isBackgroundVocal: flaggedBackground,
                            agent: spAgent,
                            isGroupAgent: agentIsGroup(spAgent, groupIDs: declaredGroupAgents)
                        ),
                        docOrder: nodePositions[ObjectIdentifier(sp)] ?? 0,
                        seq: currentSeq,
                        parentSeq: flaggedBackground ? lastMainSeq : nil
                    ))
                    if !flaggedBackground { lastMainSeq = currentSeq }
                    lineSeq += 1
                }
            }
        }

        if orderedLines.isEmpty {
            let res = parseTtmlRegexFallback(ttmlText, tickRate: tickRate, frameRate: frameRate, treatRawNumericAsMs: treatRawNumericAsMs, audioDurationSec: audioDurationSec)
            if !res.syncedLyrics.isEmpty {
                for (index, line) in res.syncedLyrics.enumerated() {
                    orderedLines.append(TTMLOrderedLine(line: line, docOrder: index, seq: lineSeq))
                    lineSeq += 1
                }
                if plainLines.isEmpty { plainLines.append(contentsOf: res.plainLines) }
            }
        }

        // Order by start time. Lines that start together stay in document order.
        let sortedItems = orderedLines.sorted { lhs, rhs in
            if lhs.line.startTime != rhs.line.startTime {
                return lhs.line.startTime < rhs.line.startTime
            }
            if lhs.docOrder != rhs.docOrder { return lhs.docOrder < rhs.docOrder }
            return lhs.seq < rhs.seq
        }
        var sortedLyrics = sortedItems.map(\.line)

        for i in 0..<sortedLyrics.count {
            let line = sortedLyrics[i]
            // Keep explicit end times as written, even when the next line starts earlier.
            if let e = line.endTime, e.isFinite, e > line.startTime { continue }
            // Missing or invalid end: use the next strictly later start, but never
            // cut the line before its own latest word end.
            var nextStart: Double?
            var j = i + 1
            while j < sortedLyrics.count {
                if sortedLyrics[j].startTime > line.startTime {
                    nextStart = sortedLyrics[j].startTime
                    break
                }
                j += 1
            }
            var fallbackEnd = nextStart
            if let latestWordEnd = line.latestWordEnd {
                fallbackEnd = Swift.max(fallbackEnd ?? latestWordEnd, latestWordEnd)
            }
            if let fallbackEnd, fallbackEnd > line.startTime {
                sortedLyrics[i].endTime = fallbackEnd
            }
        }

        var timedItems = sortedItems
        for i in timedItems.indices where i < sortedLyrics.count {
            timedItems[i].line = sortedLyrics[i]
        }
        let syncedLyrics = groupedBackgroundVocalLines(timedItems)

        return (syncedLyrics, plainLines.joined(separator: "\n"))
    }

    private static func extractTtmlWords(
        children: [TTMLChild],
        tickRate: Double,
        frameRate: Double,
        inheritedBeginSec: Double?,
        inheritedEndSec: Double?,
        treatRawNumericAsMs: Bool,
        audioDurationSec: Double?
    ) -> [LyricSyllable] {
        var syllables: [LyricSyllable] = []

        func closeLastWord() {
            if !syllables.isEmpty {
                syllables[syllables.count - 1].endsWord = true
            }
        }

        func appendOutsideText(_ rawText: String, startTime: Double?, endTime: Double?) {
            // Whitespace outside <span> is XML indentation. Ignore it completely.
            let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return }
            let normalized = regexReplace(#"[ \t\r\n]+"#, in: trimmed, with: " ", options: [])
            if let begin = startTime {
                syllables.append(LyricSyllable(text: normalized, startTime: begin, endTime: endTime, endsWord: false))
            } else if !syllables.isEmpty {
                syllables[syllables.count - 1].text += normalized
            } else {
                let start = inheritedBeginSec ?? -1
                syllables.append(LyricSyllable(text: normalized, startTime: start, endTime: inheritedEndSec, endsWord: false))
            }
        }

        func walk(_ children: [TTMLChild], _ curBegin: Double?, _ curEnd: Double?) {
            for child in children {
                switch child {
                case .text(let rawText):
                    appendOutsideText(rawText, startTime: curBegin, endTime: curEnd)
                case .node(let el):
                    if isNonLyricRole(el) { continue }
                    if isBackgroundSpan(el) { continue }
                    if el.name == "br" {
                        closeLastWord()
                        continue
                    }
                    let elBegin = parseTtmlTimestamp(el.attr("begin"), tickRate: tickRate, frameRate: frameRate, treatRawNumericAsMs: treatRawNumericAsMs, audioDurationSec: audioDurationSec) ?? curBegin
                    let elDur = parseTtmlTimestamp(el.attr("dur"), tickRate: tickRate, frameRate: frameRate, treatRawNumericAsMs: treatRawNumericAsMs, audioDurationSec: audioDurationSec)
                    var elEnd: Double? = parseTtmlTimestamp(el.attr("end"), tickRate: tickRate, frameRate: frameRate, treatRawNumericAsMs: treatRawNumericAsMs, audioDurationSec: audioDurationSec)
                    if elEnd == nil, let b = elBegin, let d = elDur { elEnd = b + d }
                    if elEnd == nil { elEnd = curEnd }

                    let hasNestedTimedSpan = el.name == "span" && hasTimedSpan(in: el.children)
                    if el.name == "span" && !hasNestedTimedSpan {
                        let raw = collectText(el)
                        let (display, endsWithSpace) = parseSpanText(raw)
                        if display.isEmpty {
                            if endsWithSpace { closeLastWord() }
                        } else {
                            let start = elBegin ?? inheritedBeginSec ?? -1
                            syllables.append(LyricSyllable(
                                text: display,
                                startTime: start,
                                endTime: elEnd,
                                endsWord: endsWithSpace
                            ))
                        }
                    } else {
                        walk(el.children, elBegin, elEnd)
                    }
                }
            }
        }

        walk(children, nil, nil)
        closeLastWord()

        guard let firstTimed = syllables.first(where: { $0.startTime >= 0 }) else { return [] }
        for i in syllables.indices where syllables[i].startTime < 0 {
            syllables[i].startTime = firstTimed.startTime
        }
        if !syllables.isEmpty {
            let lastIdx = syllables.count - 1
            if syllables[lastIdx].endTime == nil, let inheritedEndSec, inheritedEndSec.isFinite, inheritedEndSec > syllables[lastIdx].startTime {
                syllables[lastIdx].endTime = inheritedEndSec
            }
        }
        let nonEmpty = syllables.filter { !$0.text.isEmpty }
        guard !nonEmpty.isEmpty else { return [] }
        var result = nonEmpty
        result[result.count - 1].endsWord = true
        return result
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
        let brRegex = #"<(?:[\w-]+:)?br\b[^>]*\/?>"#

        func ts(_ raw: String?) -> Double? {
            parseTtmlTimestamp(raw, tickRate: tickRate, frameRate: frameRate, treatRawNumericAsMs: treatRawNumericAsMs, audioDurationSec: audioDurationSec)
        }

        func splitBrs(_ inner: String) -> [String] {
            guard let re = try? NSRegularExpression(pattern: brRegex, options: [.caseInsensitive]) else { return [inner] }
            let ns = inner as NSString
            let matches = re.matches(in: inner, options: [], range: NSRange(location: 0, length: ns.length))
            guard !matches.isEmpty else { return [inner] }
            var parts: [String] = []
            var cursor = 0
            for m in matches {
                let range = m.range
                if range.location >= cursor {
                    parts.append(ns.substring(with: NSRange(location: cursor, length: range.location - cursor)))
                }
                cursor = range.location + range.length
            }
            if cursor <= ns.length {
                parts.append(ns.substring(with: NSRange(location: cursor, length: ns.length - cursor)))
            }
            return parts
        }

        let declaredGroupAgents = groupAgentIDs(in: ttmlText)

        // Keep nested background vocal spans as their own timed lines.
        let bgSpanRegex = #"<((?:[\w-]+:)?span)\b([^>]*)>([\s\S]*?)<\/\1>"#
        if let re = try? NSRegularExpression(pattern: bgSpanRegex, options: [.caseInsensitive]) {
            let ns = ttmlText as NSString
            for m in re.matches(in: ttmlText, options: [], range: NSRange(location: 0, length: ns.length)) {
                let spAttrs = ns.substring(with: m.range(at: 2))
                let spRole = (parseAttrValue(spAttrs, "role") ?? "").lowercased()
                guard spRole == "x-bg" || spRole == "bg" else { continue }
                let innerRaw = decodeBasicXmlEntities(regexReplace(#"<[^>]+>"#, in: ns.substring(with: m.range(at: 3)), with: "", options: []))
                let text = collapseWhitespace(innerRaw)
                guard !text.isEmpty else { continue }
                let begin = ts(parseAttrValue(spAttrs, "begin"))
                let dur = ts(parseAttrValue(spAttrs, "dur"))
                var end: Double? = ts(parseAttrValue(spAttrs, "end"))
                if end == nil, let b = begin, let d = dur { end = b + d }
                guard let start = begin, start.isFinite else { continue }
                let bgAgent = normalizedAgent(parseAttrValue(spAttrs, "agent"))
                plainLines.append(text)
                syncedLyrics.append(LyricLine(
                    text: text,
                    startTime: start,
                    endTime: end,
                    words: nil,
                    isBackgroundVocal: true,
                    agent: bgAgent,
                    isGroupAgent: agentIsGroup(bgAgent, groupIDs: declaredGroupAgents)
                ))
            }
        }

        for match in regexGroups(pRegex, in: ttmlText, options: [.caseInsensitive]) {
            let attrs = match[2]
            let inner = match[3]
            let segments = splitBrs(inner)

            let pBegin = ts(parseAttrValue(attrs, "begin"))
            let pDur = ts(parseAttrValue(attrs, "dur"))
            var pEnd: Double? = ts(parseAttrValue(attrs, "end"))
            if pEnd == nil, let b = pBegin, let d = pDur { pEnd = b + d }
            let roleAttr = (parseAttrValue(attrs, "role") ?? "").lowercased()
            let isBackground = roleAttr == "x-bg" || roleAttr == "bg"
            let pAgent = normalizedAgent(parseAttrValue(attrs, "agent"))

            for segment in segments {
                var syllables: [LyricSyllable] = []
                var previousSyllableIndex: Int? = nil
                var previousSpanEnd = 0
                let ns = segment as NSString

                if let re = try? NSRegularExpression(pattern: spanRegex, options: [.caseInsensitive]) {
                    for m in re.matches(in: segment, options: [], range: NSRange(location: 0, length: ns.length)) {
                        let fullRange = m.range
                        let spAttrs = ns.substring(with: m.range(at: 2))
                        let spRole = (parseAttrValue(spAttrs, "role") ?? "").lowercased()
                        if nonLyricRoles.contains(spRole) || spRole == "x-bg" || spRole == "bg" {
                            previousSpanEnd = fullRange.location + fullRange.length
                            continue
                        }

                        if let previousSyllableIndex, fullRange.location >= previousSpanEnd {
                            let gapRaw = ns.substring(with: NSRange(location: previousSpanEnd, length: fullRange.location - previousSpanEnd))
                            let decodedGap = decodeBasicXmlEntities(regexReplace(#"<[^>]+>"#, in: gapRaw, with: "", options: []))
                            // Whitespace between spans is indentation only. Keep non-whitespace text without adding a space.
                            let gapTrimmed = decodedGap.trimmingCharacters(in: .whitespacesAndNewlines)
                            if !gapTrimmed.isEmpty {
                                let normalizedGap = regexReplace(#"[ \t\r\n]+"#, in: gapTrimmed, with: " ", options: [])
                                syllables[previousSyllableIndex].text += normalizedGap
                            }
                        }

                        let spInnerRaw = decodeBasicXmlEntities(regexReplace(#"<[^>]+>"#, in: ns.substring(with: m.range(at: 3)), with: "", options: []))
                        let (displayText, endsWithSpace) = parseSpanText(spInnerRaw)
                        let spBegin = ts(parseAttrValue(spAttrs, "begin"))
                        let spDur = ts(parseAttrValue(spAttrs, "dur"))
                        var spEnd: Double? = ts(parseAttrValue(spAttrs, "end"))
                        if spEnd == nil, let b = spBegin, let d = spDur { spEnd = b + d }
                        if !displayText.isEmpty, let begin = spBegin {
                            syllables.append(LyricSyllable(text: displayText, startTime: begin, endTime: spEnd, endsWord: endsWithSpace))
                            previousSyllableIndex = syllables.count - 1
                        } else if displayText.isEmpty && endsWithSpace, let pi = previousSyllableIndex {
                            syllables[pi].endsWord = true
                        }
                        previousSpanEnd = fullRange.location + fullRange.length
                    }
                }

                if let last = syllables.indices.last {
                    syllables[last].endsWord = true
                }

                var stripped = regexReplace(#"<(?:[\w-]+:)?span\b[^>]*\b(?:[\w-]+:)?role\s*=\s*(?:"(?:x-translation|x-roman|translation|romanization|x-bg|bg)"|'(?:x-translation|x-roman|translation|romanization|x-bg|bg)')[^>]*>[\s\S]*?<\/(?:[\w-]+:)?span>"#, in: segment, with: "", options: [.caseInsensitive])
                stripped = regexReplace(brRegex, in: stripped, with: " ", options: [.caseInsensitive])
                stripped = regexReplace(#"<[^>]+>"#, in: stripped, with: "", options: [])
                let fallbackText = collapseWhitespace(decodeBasicXmlEntities(stripped))
                let text: String
                if syllables.isEmpty {
                    text = fallbackText
                } else {
                    text = syllables.joinedLyricText.trimmingCharacters(in: .whitespacesAndNewlines)
                }
                if text.isEmpty { continue }
                plainLines.append(text)

                let lineStart: Double?
                if segments.count > 1, let firstWordStart = syllables.first?.startTime {
                    lineStart = firstWordStart
                } else {
                    lineStart = pBegin ?? syllables.first?.startTime
                }
                let lineEnd: Double? = pEnd ?? syllables.last?.endTime
                if let start = lineStart, start.isFinite {
                    syncedLyrics.append(LyricLine(
                        text: text,
                        startTime: start,
                        endTime: lineEnd,
                        words: syllables.isEmpty ? nil : syllables,
                        isBackgroundVocal: isBackground || isParenthesizedBackgroundVocal(text),
                        agent: pAgent,
                        isGroupAgent: agentIsGroup(pAgent, groupIDs: declaredGroupAgents)
                    ))
                }
            }
        }

        return (syncedLyrics, plainLines)
    }
}
