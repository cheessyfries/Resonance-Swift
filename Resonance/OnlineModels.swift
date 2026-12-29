import Foundation

// MARK: - Online lyrics models, scoring, and persistent cache

enum OnlineSource: String, Codable {
    case betterlyrics
    case paxsenix
    case monochrome
    case lrclib
}

struct OnlineCandidate: Identifiable, Hashable {
    let id: String
    let source: OnlineSource
    let platformId: String?
    let rawLyricFile: String
    let title: String
    let artists: [String]
    let album: String?
    let duration: Double?
    let durationDiffSec: Double?
    let matchType: String
    let isExplicit: Bool
    let trackExplicitness: String?
    let hasWordSync: Bool
    let isSynced: Bool
    let score: Int
    let inlineTtml: String?
    let inlineLrcOrPlain: String?
    /// Extra badge text, for example "Apple / TTML" for Monochrome Apple TTML results.
    var ttmlBadge: String? = nil

    var sourceLabel: String {
        switch source {
        case .betterlyrics: return "BetterLyrics"
        case .paxsenix: return "Paxsenix"
        case .monochrome: return "Monochrome"
        case .lrclib: return "LRCLIB"
        }
    }

    var formatLabel: String {
        if source == .lrclib { return isSynced ? "Line / LRC" : "Text" }
        if hasWordSync { return "TTML / Word" }
        if isSynced { return "TTML / Line" }
        return "Text"
    }

    var badgeSourceLabel: String {
        source == .monochrome ? "MONOCHROME" : sourceLabel
    }

    var badgeFormatLabel: String {
        source == .monochrome ? "TTML / WORD" : formatLabel
    }

    var badgeWordSyncLabel: String {
        source == .monochrome ? "WORD-SYNCED" : "Word-Synced"
    }

    var matchLabel: String {
        switch matchType {
        case "title+artist+duration": return "Exact"
        case "title+artist": return "Title+Artist"
        case "query": return "Query"
        default: return "Title"
        }
    }

    var isExplicitCandidate: Bool {
        isExplicit || trackExplicitness == "explicit"
    }
}

struct OnlineSearchResult {
    var status: String
    var matches: [OnlineCandidate]
    var statusMessage: String
    var errors: [String]
    var failedSources: [String] = []
}

struct OnlineFetchResult {
    var status: String
    var lyricsRaw: String?
    var syncedLyrics: [LyricLine]?
    var lyricsFormat: LyricsFormat?
    var rawLyricFile: String
    var fromCache: Bool = false
    var message: String
    var errorDetail: String?
}

struct ItunesTrack: Codable {
    var trackId: Int
    var trackName: String?
    var artistName: String?
    var collectionName: String?
    var trackTimeMillis: Double?
    var trackExplicitness: String?
    var explicit: Bool?
}

struct LrclibItem: Codable {
    var id: Int
    var name: String?
    var trackName: String?
    var artistName: String?
    var albumName: String?
    var duration: Double?
    var hasWordSync: Bool?
    var plainLyrics: String?
    var syncedLyrics: String?
    var lyricsfile: String?
}

struct CachedLyricsRecord: Codable {
    var rawLyricFile: String
    var lyricsText: String
    var source: OnlineSource
    var hasWordSync: Bool
    var cachedAt: Double
}

// MARK: - Persistent local lyrics cache

final class LyricsCache {
    static let shared = LyricsCache()
    private let prefix = "lyrics_final_v3:"
    private var records: [String: CachedLyricsRecord] = [:]
    private let queue = DispatchQueue(label: "com.cheessyfries.resonance.lyrics-cache")

    private var fileURL: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Resonance", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("lyrics_cache.json")
    }

    private init() {
        if let data = try? Data(contentsOf: fileURL),
           let decoded = try? JSONDecoder().decode([String: CachedLyricsRecord].self, from: data) {
            records = decoded
        }
    }

    func get(_ key: String) -> CachedLyricsRecord? {
        queue.sync { records[key] }
    }

    func set(_ key: String, _ value: CachedLyricsRecord) {
        queue.sync {
            records[key] = value
            if let data = try? JSONEncoder().encode(records) {
                try? data.write(to: fileURL, options: .atomic)
            }
        }
    }

    func fileKey(_ cacheId: String) -> String { "\(prefix)file:\(cacheId)" }

    func trackKey(title: String, artist: String, durationSec: Double?) -> String {
        let t = LyricsText.normalizeQuery(title, stripBrackets: true)
        let tFallback = t.isEmpty ? LyricsText.normalizeQuery(title, stripBrackets: false) : t
        let a = LyricsText.normalizeQuery(artist, stripBrackets: true)
        let aFallback = a.isEmpty ? LyricsText.normalizeQuery(artist, stripBrackets: false) : a
        let d: Int
        if let durationSec, durationSec.isFinite, durationSec > 0 {
            d = Int(durationSec.rounded())
        } else {
            d = 0
        }
        return "\(prefix)\(tFallback)::\(aFallback)::\(d)"
    }
}

// MARK: - Text cleaning and match scoring (ported from onlineLyrics.ts)

enum LyricsText {

    static func cleanTrackTitle(_ title: String) -> String {
        if title.isEmpty { return "" }
        var s = title
        s = regexReplace(#"\s*[\(\[\uFF08\u3010][^\)\]\uFF09\u3011]*(?:feat\.?|ft\.?|featuring|with|remaster|explicit|clean|deluxe|version|edit|live|mono|stereo)[^\)\]\uFF09\u3011]*[\)\]\uFF09\u3011]"#, in: s, with: " ")
        s = regexReplace(#"\s+-\s+(?:remaster(?:ed)?(?:\s+\d{4})?|single(?:\s+version)?|album\s+version|live(?:\s+at\s+.+)?|radio\s+edit|explicit|clean|instrumental|deluxe).*$"#, in: s, with: " ")
        s = regexReplace(#"\s+(?:feat\.?|ft\.?|featuring)\s+.+$"#, in: s, with: " ")
        s = regexReplace(#"\b(?:explicit|clean|deluxe|remaster(?:ed)?)\b"#, in: s, with: " ")
        s = regexReplace(#"\s+"#, in: s, with: " ")
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func cleanArtistName(_ artist: String) -> String {
        if artist.isEmpty { return "" }
        let cleaned = regexReplace(#"\s*[\(\[]\s*(?:feat\.?|ft\.?|featuring|with)\b[^\)\]]*[\)\]]"#, in: artist, with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let split = cleaned.components(regex: #"\s*(?:,|;|/|\bfeat\.?\b|\bft\.?\b|\bfeaturing\b|\bwith\b|\band\b|&)\s*"#)
        let first = split.first ?? cleaned
        let result = first.trimmingCharacters(in: .whitespacesAndNewlines)
        return result.isEmpty ? cleaned : result
    }

    static func stripFeaturedArtists(_ artist: String) -> String {
        var cleaned = artist.trimmingCharacters(in: .whitespacesAndNewlines)
        cleaned = regexReplace(#"\s*[\(\[]\s*(?:feat\.?|ft\.?|featuring|with)\b[^\)\]]*[\)\]]"#, in: cleaned, with: "")
        cleaned = regexReplace(#"\s+(?:feat\.?|ft\.?|featuring|with)\b.*$"#, in: cleaned, with: "")
        cleaned = regexReplace(#"[\s,;/&+\-\u00B7\u2022]+$"#, in: cleaned, with: "")
        cleaned = cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? artist.trimmingCharacters(in: .whitespacesAndNewlines) : cleaned
    }

    static func normalizeQuery(_ input: String, stripBrackets: Bool = true) -> String {
        var s = input.precomposedStringWithCompatibilityMapping
        s = s.replacingOccurrences(of: "\u{2018}", with: "'")
        s = s.replacingOccurrences(of: "\u{2019}", with: "'")
        s = s.replacingOccurrences(of: "\u{02BC}", with: "'")
        s = s.replacingOccurrences(of: "`", with: "'")
        s = s.replacingOccurrences(of: "\u{201C}", with: "\"")
        s = s.replacingOccurrences(of: "\u{201D}", with: "\"")
        s = regexReplace("[\u{2010}-\u{2015}\u{2212}]", in: s, with: "-", options: [])
        s = s.lowercased()
        s = s.decomposedStringWithCompatibilityMapping
        s = regexReplace("[\u{0300}-\u{036F}]", in: s, with: "", options: [])
        s = s.trimmingCharacters(in: .whitespacesAndNewlines)

        if stripBrackets {
            s = regexReplace(#"\s*[\(\[\uFF08\u3010][^\)\]\uFF09\u3011]*[\)\]\uFF09\u3011]"#, in: s, with: " ")
            s = regexReplace(#"\s+-\s+(?:remaster(?:ed)?(?:\s+\d{4})?|single(?:\s+version)?|album\s+version|live(?:\s+at\s+.+)?|radio\s+edit|explicit|clean|instrumental|acoustic).*$"#, in: s, with: " ")
            s = regexReplace(#"\s+(?:feat\.?|ft\.?|featuring)\s+.+$"#, in: s, with: " ")
        }

        s = regexReplace(#"[^\p{L}\p{N}\s']"#, in: s, with: " ")
        s = s.replacingOccurrences(of: "'", with: "")
        s = regexReplace(#"\s+"#, in: s, with: " ")
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func scoreTitleMatch(_ candidateTitle: String, _ targetTitle: String) -> Int {
        if candidateTitle.isEmpty || targetTitle.isEmpty { return 0 }
        let cRaw = normalizeQuery(candidateTitle, stripBrackets: false)
        let tRaw = normalizeQuery(targetTitle, stripBrackets: false)
        if !cRaw.isEmpty && cRaw == tRaw { return 100 }

        let cClean = normalizeQuery(cleanTrackTitle(candidateTitle), stripBrackets: true)
        let tClean = normalizeQuery(cleanTrackTitle(targetTitle), stripBrackets: true)
        if cClean.isEmpty || tClean.isEmpty { return 0 }
        if cClean == tClean { return 100 }

        let cBare = cClean.replacingOccurrences(of: " ", with: "")
        let tBare = tClean.replacingOccurrences(of: " ", with: "")
        if !cBare.isEmpty && cBare == tBare { return 100 }

        if tClean.count >= 3 && (cClean.hasPrefix(tClean) || cClean.hasSuffix(tClean)) { return 90 }

        let tTokens = tClean.split(separator: " ").map(String.init).filter { $0.count >= 2 }
        let cTokens = cClean.split(separator: " ").map(String.init).filter { $0.count >= 2 }
        if !tTokens.isEmpty && !cTokens.isEmpty {
            let matched = tTokens.filter { cTokens.contains($0) }
            if matched.count == tTokens.count {
                if tTokens.count >= 2 || (tTokens.count == 1 && tTokens[0].count >= 4 && cTokens.count <= 2) {
                    return 85
                }
            }
        }
        return 0
    }

    static func scoreArtistMatch(_ candidateArtist: String, _ targetArtist: String) -> Int {
        if candidateArtist.isEmpty || targetArtist.isEmpty { return 0 }
        let cRaw = normalizeQuery(candidateArtist, stripBrackets: false)
        let tRaw = normalizeQuery(targetArtist, stripBrackets: false)
        if !cRaw.isEmpty && cRaw == tRaw { return 100 }

        let cClean = normalizeQuery(cleanArtistName(candidateArtist), stripBrackets: true)
        let tClean = normalizeQuery(cleanArtistName(targetArtist), stripBrackets: true)
        if cClean.isEmpty || tClean.isEmpty { return 0 }
        if tClean == "unknown artist" || tClean == "unknown" { return 80 }
        if cClean == tClean { return 100 }
        if cClean.contains(tClean) || tClean.contains(cClean) { return 90 }

        let splitPattern = #"\s*(?:,|;|/|\band\b|&|\bfeat\.?\b|\bft\.?\b|\bfeaturing\b|\bwith\b|\bx\b)\s*"#
        let tParts = candidateParts(targetArtist, pattern: splitPattern)
        let cParts = candidateParts(candidateArtist, pattern: splitPattern)
        for tp in tParts where tp.count >= 2 {
            for cp in cParts where cp.count >= 2 {
                if tp == cp || cp.contains(tp) || tp.contains(cp) { return 85 }
            }
        }
        return 0
    }

    private static func candidateParts(_ artist: String, pattern: String) -> [String] {
        artist.components(regex: pattern)
            .map { normalizeQuery($0, stripBrackets: true) }
            .filter { !$0.isEmpty }
    }

    static func countMaskedProfanity(_ text: String) -> Int {
        if text.isEmpty { return 0 }
        let plain = regexReplace(#"<[^>]+>"#, in: text, with: " ", options: [])
        let asterisks = regexGroups(#"\*+"#, in: plain, options: []).count
        let blanks = regexGroups(#"_{3,}|\[(?:censored|redacted|bleep)\]"#, in: plain, options: [.caseInsensitive]).count
        return asterisks + blanks
    }
}

// MARK: - Smart title and artist query normalization (Monochrome and LRCLIB)

enum LyricsQueryNormalizer {
    struct TrackQuery: Hashable {
        let title: String
        let artist: String
    }

    static func cleanTitle(_ title: String) -> String {
        var s = title.replacingOccurrences(of: "\u{FEFF}", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return "" }
        s = regexReplace(#"\s*[\(\[\uFF08\u3010][^\)\]\uFF09\u3011]*\b(?:feat\.?|ft\.?|featuring|with)\b[^\)\]\uFF09\u3011]*[\)\]\uFF09\u3011]"#, in: s, with: " ")
        s = regexReplace(#"\s*[\(\[\uFF08\u3010]\s*(?:remaster(?:ed)?(?:\s+\d{4})?|explicit|clean)\s*[\)\]\uFF09\u3011]"#, in: s, with: " ")
        s = regexReplace(#"\s*-\s*remaster(?:ed)?(?:\s+\d{4})?\s*$"#, in: s, with: " ")
        s = regexReplace(#"\s+(?:feat\.?|ft\.?|featuring)\s+.+$"#, in: s, with: " ")
        s = regexReplace(#"\s+"#, in: s, with: " ")
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func cleanArtistFull(_ artist: String) -> String {
        var s = artist.replacingOccurrences(of: "\u{FEFF}", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return "" }
        s = regexReplace(#"\s*[\(\[]\s*(?:feat\.?|ft\.?|featuring|with)\b[^\)\]]*[\)\]]"#, in: s, with: " ")
        s = regexReplace(#"\s+(?:feat\.?|ft\.?|featuring|with)\b.*$"#, in: s, with: " ")
        s = regexReplace(#"[\s,;/&+\-\u00B7\u2022]+$"#, in: s, with: "")
        s = regexReplace(#"\s+"#, in: s, with: " ")
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func primaryArtist(_ artist: String) -> String {
        let full = cleanArtistFull(artist)
        guard !full.isEmpty else { return "" }
        let first = full.components(regex: #"\s*(?:,|&|;)\s*"#).first ?? full
        let trimmed = first.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? full : trimmed
    }

    static func artistVariants(_ artist: String) -> [String] {
        let full = cleanArtistFull(artist)
        guard !full.isEmpty else { return [] }
        let primary = primaryArtist(full)
        var result: [String] = []
        for value in [primary, full] where !value.isEmpty {
            if !result.contains(where: { $0.lowercased() == value.lowercased() }) {
                result.append(value)
            }
        }
        return result
    }

    /// Converts standalone 2, 3, 4, 5 to II, III, IV, V, or the reverse.
    static func alternateTitle(_ title: String) -> String? {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let numberMap = ["2": "II", "3": "III", "4": "IV", "5": "V"]
        let romanMap = ["II": "2", "III": "3", "IV": "4", "V": "5"]

        func replaceTokens(pattern: String, map: [String: String], caseInsensitive: Bool) -> String? {
            let options: NSRegularExpression.Options = caseInsensitive ? [.caseInsensitive] : []
            guard let re = try? NSRegularExpression(pattern: pattern, options: options) else { return nil }
            let ns = trimmed as NSString
            let matches = re.matches(in: trimmed, options: [], range: NSRange(location: 0, length: ns.length)).reversed()
            var result = trimmed
            var changed = false
            for match in matches {
                let raw = ns.substring(with: match.range)
                if let replacement = map[raw.uppercased()] ?? map[raw] {
                    result = (result as NSString).replacingCharacters(in: match.range, with: replacement)
                    changed = true
                }
            }
            return changed ? result : nil
        }

        if let alternate = replaceTokens(
            pattern: #"(?<![A-Za-z0-9])(?:2|3|4|5)(?![A-Za-z0-9])"#,
            map: numberMap,
            caseInsensitive: false
        ) { return alternate }
        return replaceTokens(
            pattern: #"(?<![A-Za-z0-9])(?:III|II|IV|V)(?![A-Za-z0-9])"#,
            map: romanMap,
            caseInsensitive: true
        )
    }

    static func titleVariants(_ title: String) -> [String] {
        let cleaned = cleanTitle(title)
        guard !cleaned.isEmpty else { return [] }
        var result = [cleaned]
        if let alternate = alternateTitle(cleaned), !result.contains(where: { $0.lowercased() == alternate.lowercased() }) {
            result.append(alternate)
        }
        return result
    }

    /// Primary title + primary artist first; numeral variant and full artist string as fallbacks.
    static func queryPairs(title: String, artist: String) -> [TrackQuery] {
        let titles = titleVariants(title)
        let artists = artistVariants(artist)
        guard !titles.isEmpty, !artists.isEmpty else { return [] }
        var result: [TrackQuery] = []
        var seen = Set<String>()
        for artistValue in artists {
            for titleValue in titles {
                let key = "\(titleValue.lowercased())|\(artistValue.lowercased())"
                if seen.insert(key).inserted {
                    result.append(TrackQuery(title: titleValue, artist: artistValue))
                }
            }
        }
        return result
    }

    static func prefill(title: String, artist: String) -> String {
        let cleanedTitle = cleanTitle(title)
        let artistValue = primaryArtist(artist)
        if !cleanedTitle.isEmpty && !artistValue.isEmpty {
            return "\(cleanedTitle) - \(artistValue)"
        }
        return cleanedTitle.isEmpty ? artistValue : cleanedTitle
    }

    static func parseTitleArtist(_ raw: String) -> (title: String, artist: String)? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let range = trimmed.range(of: " - ", options: .backwards) else { return nil }
        let title = cleanTitle(String(trimmed[..<range.lowerBound]))
        let artist = cleanArtistFull(String(trimmed[range.upperBound...]))
        guard !title.isEmpty, !artist.isEmpty else { return nil }
        return (title, artist)
    }

    static func searchQueryVariants(_ raw: String) -> [String] {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        if let parsed = parseTitleArtist(trimmed) {
            return queryPairs(title: parsed.title, artist: parsed.artist).map { "\($0.title) \($0.artist)" }
        }
        let cleaned = cleanTitle(trimmed)
        guard !cleaned.isEmpty else { return [] }
        var result = [cleaned]
        if let alternate = alternateTitle(cleaned), !result.contains(where: { $0.lowercased() == alternate.lowercased() }) {
            result.append(alternate)
        }
        return result
    }
}

extension String {
    func components(regex: String) -> [String] {
        guard let re = try? NSRegularExpression(pattern: regex, options: [.caseInsensitive]) else { return [self] }
        let ns = self as NSString
        var result: [String] = []
        var lastEnd = 0
        for m in re.matches(in: self, options: [], range: NSRange(location: 0, length: ns.length)) {
            let r = ns.substring(with: NSRange(location: lastEnd, length: m.range.location - lastEnd))
            result.append(r)
            lastEnd = m.range.location + m.range.length
        }
        result.append(ns.substring(from: lastEnd))
        return result
    }
}
