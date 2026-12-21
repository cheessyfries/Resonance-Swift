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

struct LyricWord: Hashable {
    var text: String
    var startTime: Double
    var endTime: Double?
    /// True when the source has word-separating whitespace after this token.
    /// Defaults to true so older and non-TTML sources keep normal word spacing.
    var hasTrailingSpace: Bool = true
}

struct LyricWordGroup: Hashable {
    var syllables: [LyricWord]

    var text: String {
        syllables.map(\.text).joined()
    }

    var hasTrailingSpace: Bool {
        syllables.last?.hasTrailingSpace ?? false
    }
}

struct LyricLine: Hashable {
    var text: String
    var startTime: Double
    var endTime: Double?
    var words: [LyricWord]?
    var stanzaBreakBefore: Bool = false
    var isBackground: Bool = false
}

extension LyricLine {
    /// Groups consecutive syllables that belong to the same word.
    /// A syllable with `hasTrailingSpace == true` ends its word group.
    var wordGroups: [LyricWordGroup] {
        guard let words, !words.isEmpty else { return [] }
        var groups: [LyricWordGroup] = []
        var current: [LyricWord] = []
        for word in words {
            current.append(word)
            if word.hasTrailingSpace {
                groups.append(LyricWordGroup(syllables: current))
                current = []
            }
        }
        if !current.isEmpty {
            groups.append(LyricWordGroup(syllables: current))
        }
        return groups
    }
}

extension Array where Element == LyricWord {
    /// Joins syllable text and inserts a space only after tokens with recorded trailing whitespace.
    var joinedLyricText: String {
        var result = ""
        for (index, word) in enumerated() {
            result += word.text
            if word.hasTrailingSpace && index < count - 1 {
                if !(result.last?.isWhitespace ?? false) {
                    result += " "
                }
            }
        }
        return result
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

/// Formats a lyrics sync offset in milliseconds, e.g. "+0.3s" or "0.0s".
func formatOffset(_ ms: Int) -> String {
    if ms == 0 { return "0.0s" }
    let secs = Double(ms) / 1000.0
    return String(format: "%@%.1fs", ms > 0 ? "+" : "", secs)
}
