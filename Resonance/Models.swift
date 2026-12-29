import Foundation

// MARK: - Document path resolution

/// Returns a path relative to the app's Documents directory.
/// Splits on `/Documents/` and keeps the last part so stale container prefixes
/// and repeated doubled prefixes are removed. Handles `file://` URLs,
/// URL-encoded paths, leading slashes and plain relative paths.
func normalizeStoredRelativePath(_ rawPath: String) -> String {
    var path = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !path.isEmpty else { return "" }

    if path.lowercased().hasPrefix("file://") {
        if let url = URL(string: path), url.isFileURL {
            path = url.path
        } else {
            let stripped = String(path.dropFirst("file://".count))
            path = stripped.removingPercentEncoding ?? stripped
        }
    } else if let decoded = path.removingPercentEncoding {
        path = decoded
    }

    path = path.replacingOccurrences(of: "\\", with: "/")

    let pieces = path.components(separatedBy: "/Documents/")
    let relativePath = pieces.last ?? path
    var cleanRelative = relativePath.hasPrefix("/") ? String(relativePath.dropFirst()) : relativePath
    if cleanRelative.lowercased().hasPrefix("documents/") {
        cleanRelative = String(cleanRelative.dropFirst("Documents/".count))
    }

    let components = cleanRelative.split(separator: "/")
        .map(String.init)
        .filter { !$0.isEmpty && $0 != "." && $0 != ".." }
    return components.joined(separator: "/")
}

/// Resolves a stored audio path against the current app container.
/// Always returns a URL inside the current Documents directory.
func resolveAudioURL(for storedPath: String) -> URL {
    let normalized = normalizeStoredRelativePath(storedPath)
    let relativePath = normalized.components(separatedBy: "/Documents/").last ?? normalized
    let cleanRelative = relativePath.hasPrefix("/") ? String(relativePath.dropFirst()) : relativePath
    let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    guard !cleanRelative.isEmpty else { return docs }
    return docs.appendingPathComponent(cleanRelative)
}

/// Converts a file URL inside Documents into a relative path for storage.
func storedRelativePath(for url: URL) -> String {
    let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].standardizedFileURL.path
    let full = url.standardizedFileURL.path
    if full == docs { return "" }
    let prefix = docs.hasSuffix("/") ? docs : docs + "/"
    if full.hasPrefix(prefix) {
        return String(full.dropFirst(prefix.count))
    }
    return normalizeStoredRelativePath(full)
}

// MARK: - Lyrics models

/// One timed syllable. `endsWord` is true when the span text ended with a
/// space inside the span, or when this is the last syllable on its line.
struct LyricSyllable: Hashable, Codable {
    var text: String
    var startTime: Double
    var endTime: Double?
    var endsWord: Bool = true

    private enum CodingKeys: String, CodingKey {
        case text, startTime, endTime, endsWord
        /// Older saved lyrics used `hasTrailingSpace`. Keep decoding it.
        case hasTrailingSpace
    }

    init(text: String, startTime: Double, endTime: Double?, endsWord: Bool = true) {
        self.text = text
        self.startTime = startTime
        self.endTime = endTime
        self.endsWord = endsWord
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        text = try c.decodeIfPresent(String.self, forKey: .text) ?? ""
        startTime = try c.decodeIfPresent(Double.self, forKey: .startTime) ?? 0
        endTime = try c.decodeIfPresent(Double.self, forKey: .endTime)
        if let endsWord = try c.decodeIfPresent(Bool.self, forKey: .endsWord) {
            self.endsWord = endsWord
        } else if let legacy = try c.decodeIfPresent(Bool.self, forKey: .hasTrailingSpace) {
            self.endsWord = legacy
        } else {
            self.endsWord = true
        }
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(text, forKey: .text)
        try c.encode(startTime, forKey: .startTime)
        try c.encodeIfPresent(endTime, forKey: .endTime)
        try c.encode(endsWord, forKey: .endsWord)
    }
}

/// A word made of one or more syllables. Syllables are drawn as one Text value,
/// so there is no gap and kerning stays native inside the word.
struct LyricWord: Hashable {
    var syllables: [LyricSyllable]

    var text: String {
        syllables.map(\.text).joined()
    }

    var startTime: Double {
        syllables.first?.startTime ?? 0
    }

    var endTime: Double? {
        syllables.last?.endTime
    }
}

struct LyricLine: Hashable {
    var text: String
    var startTime: Double
    var endTime: Double?
    var words: [LyricSyllable]?
    var stanzaBreakBefore: Bool = false
    var isBackgroundVocal: Bool = false
    /// TTML `ttm:agent` value for this line, for example v1, v2 or v1000.
    var agent: String? = nil
    /// True when the agent is a group-style agent, not a vocalist.
    var isGroupAgent: Bool = false
}

extension LyricLine {
    /// Groups consecutive syllables into words. A syllable with `endsWord == true`
    /// closes the current word. Any trailing syllables close at the line end.
    var wordGroups: [LyricWord] {
        (words ?? []).lyricWords
    }
}

// MARK: - Concurrent lyric activity

extension LyricSyllable {
    /// End time used by karaoke fill and active checks. The 50 ms floor matches
    /// the fill animation, so a syllable without an end time still lights briefly.
    var effectiveEndTime: Double {
        let floorEnd = startTime + 0.05
        return Swift.max(endTime ?? floorEnd, floorEnd)
    }

    func isActive(at time: Double) -> Bool {
        time >= startTime && time <= effectiveEndTime
    }
}

extension LyricWord {
    func isActive(at time: Double) -> Bool {
        syllables.contains { $0.isActive(at: time) }
    }
}

extension LyricLine {
    /// Latest end time across timed syllables, using the same floor as the fill.
    var timedWordsEnd: Double? {
        guard let words, !words.isEmpty else { return nil }
        return words.map(\.effectiveEndTime).max()
    }

    /// Latest explicit syllable end time, if any syllable has one.
    var latestWordEnd: Double? {
        guard let words, !words.isEmpty else { return nil }
        return words.compactMap(\.endTime).max()
    }

    /// True while the line is inside its own range or any word/syllable inside it
    /// is active. A word-timed line leaves the active state when its last word ends,
    /// even when the next line has already started.
    func isActive(at time: Double) -> Bool {
        if let words, !words.isEmpty {
            if words.contains(where: { $0.isActive(at: time) }) { return true }
            guard time >= startTime, let end = timedWordsEnd else { return false }
            return time <= end
        }
        guard time >= startTime else { return false }
        guard let end = endTime, end.isFinite else { return true }
        return time <= Swift.max(end, startTime)
    }

    /// Auto-scroll check: the line's own start and end range contains the time.
    func isScrollActive(at time: Double) -> Bool {
        guard time >= startTime else { return false }
        if let end = endTime, end.isFinite {
            return time <= Swift.max(end, startTime)
        }
        if let end = timedWordsEnd { return time <= end }
        return true
    }
}

extension Array where Element == LyricSyllable {
    /// Groups consecutive syllables into words using `endsWord`.
    var lyricWords: [LyricWord] {
        guard !isEmpty else { return [] }
        var groups: [LyricWord] = []
        var current: [LyricSyllable] = []
        for syllable in self {
            current.append(syllable)
            if syllable.endsWord {
                groups.append(LyricWord(syllables: current))
                current = []
            }
        }
        if !current.isEmpty {
            groups.append(LyricWord(syllables: current))
        }
        return groups
    }

    /// Joins words with single spaces and syllables inside a word with no space.
    var joinedLyricText: String {
        lyricWords.map(\.text).joined(separator: " ")
    }
}

enum LyricsSource: String, Codable {
    case embedded
    case lrc
    case ttml
    case manual
}

enum LyricsFormat: String {
    case ttml
    case lrc
    case plain
}

// MARK: - Track

struct Track: Codable, Identifiable, Hashable {
    var id: String
    var fileName: String
    var title: String
    var artist: String
    var albumArtist: String?
    var album: String
    var trackNumber: Int?
    var discNumber: Int?
    var duration: Double
    var format: String
    var bitrateKbps: Int
    var sampleRate: Int?
    var bitDepth: Int?
    var fileSize: Int
    var artworkName: String?
    var lyricsRaw: String?
    var lyricsSource: LyricsSource?
    var lyricsOffsetMs: Int?
    var appleTrackId: String?
    var isFavorite: Bool
    var addedAt: Double
    var lastPlayedAt: Double?
    var playCount: Int
    /// Relative audio path under Documents, e.g. `Resonance/Audio/<id>.m4a`.
    /// Optional so existing library files without this key still decode.
    var audioPath: String? = nil

    static func defaultAudioStoredPath(id: String, fileExtension: String) -> String {
        let ext = fileExtension.lowercased()
        return ext.isEmpty ? "Resonance/Audio/\(id)" : "Resonance/Audio/\(id).\(ext)"
    }

    /// Original stored value before path normalization, used in error details.
    var rawAudioStoredPath: String {
        if let stored = audioPath?.trimmingCharacters(in: .whitespacesAndNewlines), !stored.isEmpty {
            return stored
        }
        return Track.defaultAudioStoredPath(id: id, fileExtension: fileExtension)
    }

    /// Clean relative path used for storage. Old absolute or doubled container paths are normalized on read.
    var canonicalAudioStoredPath: String {
        let normalized = normalizeStoredRelativePath(rawAudioStoredPath)
        return normalized.isEmpty ? Track.defaultAudioStoredPath(id: id, fileExtension: fileExtension) : normalized
    }

    /// Always resolves against the current container's Documents directory.
    var resolvedAudioURL: URL {
        resolveAudioURL(for: rawAudioStoredPath)
    }

    var fileExtension: String {
        let ext = (fileName as NSString).pathExtension.lowercased()
        return ext.isEmpty ? format.lowercased() : ext
    }

    var formatBadge: String {
        bitrateKbps > 0 ? "\(format) \(bitrateKbps) kbps" : format
    }
}

struct AlbumGroup: Identifiable, Hashable {
    var id: String { key }
    var key: String
    var name: String
    var artist: String
    var artworkName: String?
    var tracks: [Track]
}

// MARK: - Preferences

struct Preferences: Codable {
    var shuffle: Bool = false
    var lastTrackId: String?
    var gaplessPlayback: Bool = true
    var crossfadeSeconds: Double = 0
    var skipIntervalSeconds: Int = 10
    var lyricsOffsetMs: Int = 0
    var wordSyncEnabled: Bool = true

    init() {}

    enum CodingKeys: String, CodingKey {
        case shuffle, lastTrackId, gaplessPlayback
        case crossfadeSeconds, skipIntervalSeconds, lyricsOffsetMs, wordSyncEnabled
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        shuffle = (try? c.decodeIfPresent(Bool.self, forKey: .shuffle)) ?? false
        lastTrackId = try? c.decodeIfPresent(String.self, forKey: .lastTrackId)
        gaplessPlayback = (try? c.decodeIfPresent(Bool.self, forKey: .gaplessPlayback)) ?? true
        crossfadeSeconds = (try? c.decodeIfPresent(Double.self, forKey: .crossfadeSeconds)) ?? 0
        skipIntervalSeconds = (try? c.decodeIfPresent(Int.self, forKey: .skipIntervalSeconds)) ?? 10
        lyricsOffsetMs = (try? c.decodeIfPresent(Int.self, forKey: .lyricsOffsetMs)) ?? 0
        wordSyncEnabled = (try? c.decodeIfPresent(Bool.self, forKey: .wordSyncEnabled)) ?? true
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(shuffle, forKey: .shuffle)
        try c.encodeIfPresent(lastTrackId, forKey: .lastTrackId)
        try c.encode(gaplessPlayback, forKey: .gaplessPlayback)
        try c.encode(crossfadeSeconds, forKey: .crossfadeSeconds)
        try c.encode(skipIntervalSeconds, forKey: .skipIntervalSeconds)
        try c.encode(lyricsOffsetMs, forKey: .lyricsOffsetMs)
        try c.encode(wordSyncEnabled, forKey: .wordSyncEnabled)
    }
}

// MARK: - Helpers

func formatTime(_ seconds: Double) -> String {
    guard seconds.isFinite, seconds >= 0 else { return "0:00" }
    let total = Int(seconds)
    let hrs = total / 3600
    let mins = (total % 3600) / 60
    let secs = total % 60
    if hrs > 0 {
        return String(format: "%d:%02d:%02d", hrs, mins, secs)
    }
    return String(format: "%d:%02d", mins, secs)
}

/// Formats a lyrics sync offset in milliseconds with one decimal and a sign, e.g. "+0.3s", "-0.3s" or "+0.0s".
func formatOffset(_ ms: Int) -> String {
    let secs = Double(ms) / 1000.0
    return String(format: "%+.1fs", secs)
}
