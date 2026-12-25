import Foundation
import AVFoundation
import UIKit
import ImageIO

struct AudioFileMetadata {
    var title: String?
    var artist: String?
    var albumArtist: String?
    var album: String?
    var trackNumber: Int?
    var discNumber: Int?
    var duration: Double = 0
    var lyricsRaw: String?
    var artworkData: Data?
    var sampleRate: Int?
    var bitDepth: Int?
    var bitrateKbps: Int?
}

enum AudioMetadataReader {

    static func read(url: URL, fileName: String) async -> AudioFileMetadata {
        var meta = AudioFileMetadata()
        let asset = AVURLAsset(url: url)

        if let d = try? await asset.load(.duration) {
            let s = CMTimeGetSeconds(d)
            if s.isFinite && s > 0 { meta.duration = s }
        }

        if let audioTracks = try? await asset.loadTracks(withMediaType: .audio) {
            for audioTrack in audioTracks {
                if let rate = try? await audioTrack.load(.estimatedDataRate), rate.isFinite, rate > 0 {
                    let kbps = Int((rate / 1000.0).rounded())
                    if kbps > 0 {
                        meta.bitrateKbps = kbps
                        break
                    }
                }
            }
        }

        if let items = try? await asset.load(.metadata) {
            for item in items {
                let key = (item.commonKey?.rawValue ?? "").lowercased()
                let ident = (item.identifier?.rawValue ?? "").lowercased()
                let str: String? = try? await item.load(.stringValue)
                let data: Data? = try? await item.load(.dataValue)
                let num: NSNumber? = try? await item.load(.numberValue)

                if key == "title" || ident == "title" || ident == "©nam" || ident.contains("tit2") {
                    if let s = str, !s.isEmpty { meta.title = s }
                } else if key == "artist" || ident == "artist" || ident == "©art" || ident.contains("tpe1") {
                    if let s = str, !s.isEmpty { meta.artist = s }
                } else if key == "albumname" || ident == "albumname" || ident == "©alb" || ident.contains("talb") {
                    if let s = str, !s.isEmpty { meta.album = s }
                } else if key == "albumartist" || ident.contains("albumartist") || ident.contains("tpe2") || ident.contains("aart") {
                    if let s = str, !s.isEmpty { meta.albumArtist = s }
                } else if key == "artwork" || ident.contains("covr") || ident.contains("apic") {
                    if let d = data, !d.isEmpty, meta.artworkData == nil { meta.artworkData = d }
                } else if ident.contains("lyric") || ident.contains("uslt") || ident.contains("sylt") || ident.contains("©lyr") || key.contains("lyric") {
                    if let s = str, !s.isEmpty {
                        meta.lyricsRaw = s
                    } else if let d = data, let decoded = decodeTextData(d), !decoded.isEmpty {
                        meta.lyricsRaw = decoded
                    }
                }

                let isDiscItem = ident.contains("disk") || ident.contains("tpos") || ident.contains("partofset")
                let isTrackItem = !isDiscItem && (ident.contains("trkn") || ident.contains("trck") || ident.contains("tracknumber") || ident.contains("track_number") || ident.contains("track number"))
                if isTrackItem {
                    if let n = parseTrackOrDiscNumber(str: str, data: data, num: num, isITunesPair: ident.contains("trkn")) {
                        meta.trackNumber = n
                    }
                } else if isDiscItem {
                    if let n = parseTrackOrDiscNumber(str: str, data: data, num: num, isITunesPair: ident.contains("disk")) {
                        meta.discNumber = n
                    }
                }
            }
        }

        if let audioFile = try? AVAudioFile(forReading: url) {
            let sr = audioFile.fileFormat.sampleRate
            if sr > 0 {
                meta.sampleRate = Int(sr.rounded())
                if meta.duration <= 0 { meta.duration = Double(audioFile.length) / sr }
            }
        }

        let fallback = fallbackFromFileName(fileName)
        if meta.title == nil { meta.title = fallback.title }
        if meta.artist == nil { meta.artist = fallback.artist }
        if meta.trackNumber == nil { meta.trackNumber = fallback.trackNumber }
        if meta.album == nil || meta.album?.isEmpty == true { meta.album = "Single / Unknown Album" }
        return meta
    }

    /// Reads only track and disc numbers from an audio file. Used to repair songs imported before trkn/disk parsing was fixed.
    static func readTrackDiscNumbers(url: URL) async -> (track: Int?, disc: Int?) {
        var trackNumber: Int?
        var discNumber: Int?
        let asset = AVURLAsset(url: url)
        if let items = try? await asset.load(.metadata) {
            for item in items {
                let ident = (item.identifier?.rawValue ?? "").lowercased()
                let key = (item.commonKey?.rawValue ?? "").lowercased()
                let isDiscItem = ident.contains("disk") || ident.contains("tpos") || ident.contains("partofset")
                let isTrackItem = !isDiscItem && (ident.contains("trkn") || ident.contains("trck") || ident.contains("tracknumber") || ident.contains("track_number") || ident.contains("track number") || key == "tracknumber")
                guard isTrackItem || isDiscItem else { continue }
                let str: String? = try? await item.load(.stringValue)
                let data: Data? = try? await item.load(.dataValue)
                let num: NSNumber? = try? await item.load(.numberValue)
                if isTrackItem, trackNumber == nil,
                   let n = parseTrackOrDiscNumber(str: str, data: data, num: num, isITunesPair: ident.contains("trkn")) {
                    trackNumber = n
                } else if isDiscItem, discNumber == nil,
                          let n = parseTrackOrDiscNumber(str: str, data: data, num: num, isITunesPair: ident.contains("disk")) {
                    discNumber = n
                }
            }
        }
        return (trackNumber, discNumber)
    }

    static func decodeTextData(_ data: Data) -> String? {
        if let s = String(data: data, encoding: .utf8) { return s.trimmingCharacters(in: CharacterSet(charactersIn: "\0")) }
        if let s = String(data: data, encoding: .utf16) { return s.trimmingCharacters(in: CharacterSet(charactersIn: "\0")) }
        if let s = String(data: data, encoding: .isoLatin1) { return s }
        return nil
    }

    /// Reads a track or disc number from iTunes binary pairs (trkn / disk), ID3 text ("3/12"), or a numeric value.
    static func parseTrackOrDiscNumber(str: String?, data: Data?, num: NSNumber?, isITunesPair: Bool) -> Int? {
        if let d = data, !d.isEmpty {
            if isITunesPair && d.count >= 4 {
                let bytes = [UInt8](d)
                let value = (Int(bytes[2]) << 8) | Int(bytes[3])
                if value > 0 { return value }
            }
            if let text = String(data: d, encoding: .utf8) ?? String(data: d, encoding: .ascii) {
                let cleaned = text.trimmingCharacters(in: CharacterSet(charactersIn: "\0 "))
                if let n = parseLeadingInt(cleaned) { return n }
            }
        }
        if let s = str, let n = parseLeadingInt(s) { return n }
        if let n = num?.intValue, n > 0 { return n }
        return nil
    }

    static func parseLeadingInt(_ raw: String) -> Int? {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        let firstPart = text.components(separatedBy: "/").first ?? text
        let digits = firstPart.prefix { $0.isNumber }
        if let n = Int(digits), n > 0 { return n }
        if let m = regexGroups(#"(\d{1,4})"#, in: text).first, let n = Int(m[1]), n > 0 { return n }
        return nil
    }

    static func fallbackFromFileName(_ fileName: String) -> (title: String, artist: String, trackNumber: Int?) {
        let base = ((fileName as NSString).deletingPathExtension).trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = base.components(separatedBy: " - ")
        if parts.count >= 2 {
            let first = parts[0].trimmingCharacters(in: .whitespacesAndNewlines)
            let rest = parts.dropFirst().joined(separator: " - ").trimmingCharacters(in: .whitespacesAndNewlines)
            if let n = Int(first), first.count <= 3 {
                return (rest.isEmpty ? base : rest, "Unknown Artist", n)
            }
            return (rest.isEmpty ? base : rest, first.isEmpty ? "Unknown Artist" : first, nil)
        }
        if let m = regexGroups(#"^(\d{1,3})[.\s_-]+(.+)$"#, in: base).first, let n = Int(m[1]) {
            return (m[2].trimmingCharacters(in: .whitespacesAndNewlines), "Unknown Artist", n)
        }
        return (base.isEmpty ? "Untitled Track" : base, "Unknown Artist", nil)
    }
}

final class LibraryStore {
    static let shared = LibraryStore()

    static let supportedExtensions: Set<String> = ["mp3", "m4a", "mp4", "aac", "alac", "flac", "wav", "wave", "aiff", "aif", "aifc", "ogg", "oga", "opus", "webm"]
    static let lyricExtensions: Set<String> = ["lrc", "ttml"]

    private let fm = FileManager.default
    let baseDir: URL
    let audioDir: URL
    let artworkDir: URL
    private let imageCache = NSCache<NSString, UIImage>()
    private let thumbnailCache = NSCache<NSString, UIImage>()

    private init() {
        let appSupport = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        baseDir = appSupport.appendingPathComponent("Resonance", isDirectory: true)
        audioDir = resolveAudioURL(for: "Resonance/Audio")
        artworkDir = resolveAudioURL(for: "Resonance/Artwork")
        for dir in [baseDir, audioDir, artworkDir] {
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }
    }

    private var libraryURL: URL { baseDir.appendingPathComponent("library.json") }
    private var prefsURL: URL { baseDir.appendingPathComponent("preferences.json") }

    func audioURL(for track: Track) -> URL {
        track.resolvedAudioURL
    }

    private static func looksLikeStoredPath(_ value: String) -> Bool {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let lower = trimmed.lowercased()
        return trimmed.contains("/") || lower.hasPrefix("file://") || trimmed.contains("\\") || lower.contains("%2f")
    }

    private static func lastPathComponent(ofStoredPath value: String) -> String {
        let normalized = normalizeStoredRelativePath(value)
        guard !normalized.isEmpty else { return "" }
        return (normalized as NSString).lastPathComponent
    }

    /// Normalizes a track for storage: keeps only relative audio paths, fixes legacy
    /// absolute container paths and cleans path-like legacy artwork names.
    private static func normalizedTrack(_ track: Track) -> Track {
        var result = track
        let fileNameIsPath = looksLikeStoredPath(track.fileName)
        if fileNameIsPath {
            let currentPath = result.audioPath?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if currentPath.isEmpty {
                let legacyPath = normalizeStoredRelativePath(track.fileName)
                if !legacyPath.isEmpty { result.audioPath = legacyPath }
            }
            let cleanName = lastPathComponent(ofStoredPath: track.fileName)
            if !cleanName.isEmpty { result.fileName = cleanName }
        }
        if let stored = result.audioPath?.trimmingCharacters(in: .whitespacesAndNewlines), !stored.isEmpty {
            let normalized = normalizeStoredRelativePath(stored)
            result.audioPath = normalized.isEmpty
                ? Track.defaultAudioStoredPath(id: result.id, fileExtension: result.fileExtension)
                : normalized
        } else {
            result.audioPath = Track.defaultAudioStoredPath(id: result.id, fileExtension: result.fileExtension)
        }
        if let art = result.artworkName, looksLikeStoredPath(art) {
            let cleanArt = lastPathComponent(ofStoredPath: art)
            if !cleanArt.isEmpty { result.artworkName = cleanArt }
        }
        return result
    }

    private func artworkURL(named name: String) -> URL {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if Self.looksLikeStoredPath(trimmed) {
            let relative = normalizeStoredRelativePath(trimmed)
            if !relative.isEmpty { return resolveAudioURL(for: relative) }
        }
        return artworkDir.appendingPathComponent(trimmed)
    }

    func artworkImage(named name: String?) -> UIImage? {
        guard let name, !name.isEmpty else { return nil }
        if let cached = imageCache.object(forKey: name as NSString) { return cached }
        let url = artworkURL(named: name)
        guard let image = UIImage(contentsOfFile: url.path) else { return nil }
        imageCache.setObject(image, forKey: name as NSString)
        return image
    }

    /// Returns a downsampled, cached artwork image for lists and small UI.
    /// Uses ImageIO so full-resolution covers are never decoded on the scroll path.
    func artworkThumbnail(named name: String?, maxPixelSize: CGFloat = 160) -> UIImage? {
        guard let name, !name.isEmpty else { return nil }
        let pixelSize = max(32, maxPixelSize.rounded())
        let key = "\(name)@\(Int(pixelSize))" as NSString
        if let cached = thumbnailCache.object(forKey: key) { return cached }
        let url = artworkURL(named: name)
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: pixelSize,
            kCGImageSourceShouldCacheImmediately: true
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        let image = UIImage(cgImage: cgImage)
        thumbnailCache.setObject(image, forKey: key)
        return image
    }

    func loadTracks() -> [Track] {
        guard let data = try? Data(contentsOf: libraryURL) else { return [] }
        guard let decoded = try? JSONDecoder().decode([Track].self, from: data) else { return [] }
        let pathNormalized = decoded.map { Self.normalizedTrack($0) }
        var migratedCount = 0
        var tracks: [Track] = []
        for (old, pathFixed) in zip(decoded, pathNormalized) {
            var track = pathFixed
            if let raw = track.lyricsRaw, LyricsParser.isTtmlText(raw) {
                let fixed = LyricsParser.normalizeLegacyTtmlSpacing(raw)
                if fixed != raw {
                    track.lyricsRaw = fixed
                }
            }
            if old != track {
                migratedCount += 1
                if old.audioPath != track.audioPath || old.fileName != track.fileName {
                    NSLog("[LibraryStore] Migrated track path for %@ -> %@", old.id, track.audioPath ?? "nil")
                }
            }
            tracks.append(track)
        }
        if migratedCount > 0 {
            NSLog("[LibraryStore] Normalized %d track(s) on load", migratedCount)
            saveTracks(tracks)
        }
        return tracks
    }

    func saveTracks(_ tracks: [Track]) {
        let normalized = tracks.map { Self.normalizedTrack($0) }
        guard let data = try? JSONEncoder().encode(normalized) else { return }
        try? data.write(to: libraryURL, options: .atomic)
    }

    func loadPreferences() -> Preferences {
        guard let data = try? Data(contentsOf: prefsURL),
              let decoded = try? JSONDecoder().decode(Preferences.self, from: data) else {
            return Preferences()
        }
        return decoded
    }

    func savePreferences(_ prefs: Preferences) {
        guard let data = try? JSONEncoder().encode(prefs) else { return }
        try? data.write(to: prefsURL, options: .atomic)
    }

    private func baseName(_ fileName: String) -> String {
        ((fileName as NSString).deletingPathExtension).lowercased()
    }

    private func readTextFile(_ url: URL) -> String? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        let bytes = [UInt8](data.prefix(2))
        if bytes.count >= 2 && bytes[0] == 0xFF && bytes[1] == 0xFE {
            return String(data: data.dropFirst(2), encoding: .utf16LittleEndian)
        }
        if bytes.count >= 2 && bytes[0] == 0xFE && bytes[1] == 0xFF {
            return String(data: data.dropFirst(2), encoding: .utf16BigEndian)
        }
        return String(data: data, encoding: .utf8)?.replacingOccurrences(of: "\u{FEFF}", with: "")
    }

    /// Imports audio files and sidecar .lrc/.ttml files. Caller must hold security-scoped access.
    func importAudioFiles(_ fileURLs: [URL], progress: @escaping (String) -> Void) async -> [Track] {
        var audioFiles: [URL] = []
        var sidecarByBase: [String: (text: String, ext: String)] = [:]

        for url in fileURLs {
            let ext = url.pathExtension.lowercased()
            if Self.supportedExtensions.contains(ext) {
                audioFiles.append(url)
            } else if Self.lyricExtensions.contains(ext) {
                if let text = readTextFile(url) {
                    sidecarByBase[baseName(url.lastPathComponent)] = (text, ext)
                }
            }
        }
        if audioFiles.isEmpty { return [] }

        var newlyAdded: [Track] = []
        for (i, url) in audioFiles.enumerated() {
            let msg = "Copying to device (\(i + 1) of \(audioFiles.count))…"
            DispatchQueue.main.async { progress(msg) }
            if let track = await importOne(url: url, sidecar: sidecarByBase[baseName(url.lastPathComponent)]) {
                newlyAdded.append(track)
            }
        }
        return newlyAdded
    }

    private func importOne(url: URL, sidecar: (text: String, ext: String)?) async -> Track? {
        let ext = url.pathExtension.lowercased()
        guard Self.supportedExtensions.contains(ext) else { return nil }
        let id = UUID().uuidString
        let relativePath = Track.defaultAudioStoredPath(id: id, fileExtension: ext)
        let dest = resolveAudioURL(for: relativePath)
        do {
            try fm.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
            if fm.fileExists(atPath: dest.path) { try fm.removeItem(at: dest) }
            try fm.copyItem(at: url, to: dest)
        } catch {
            return nil
        }
        guard let attrs = try? fm.attributesOfItem(atPath: dest.path),
              let fileSize = (attrs[.size] as? NSNumber)?.intValue else {
            try? fm.removeItem(at: dest)
            return nil
        }

        let meta = await AudioMetadataReader.read(url: dest, fileName: url.lastPathComponent)

        var lyricsRaw: String?
        var syncedLyrics: [LyricLine]?
        var lyricsSource: LyricsSource?
        var lyricsOffsetMs: Int?

        if let sidecar {
            let parsed = LyricsParser.detectAndParseLyrics(sidecar.text, audioDurationSec: meta.duration > 0 ? meta.duration : nil)
            lyricsRaw = parsed.lyricsRaw
            syncedLyrics = parsed.syncedLyrics
            lyricsSource = (sidecar.ext == "ttml" || parsed.format == .ttml) ? .ttml : .lrc
        } else if let raw = meta.lyricsRaw {
            let parsed = LyricsParser.detectAndParseLyrics(raw, audioDurationSec: meta.duration > 0 ? meta.duration : nil)
            lyricsRaw = parsed.lyricsRaw
            syncedLyrics = parsed.syncedLyrics
            lyricsSource = .embedded
        }

        let title = meta.title ?? "Untitled Track"
        let artist = meta.artist ?? "Unknown Artist"

        if lyricsRaw == nil {
            let key = LyricsCache.shared.trackKey(title: title, artist: artist, durationSec: meta.duration > 0 ? meta.duration : nil)
            if let cached = LyricsCache.shared.get(key) {
                let parsed = LyricsParser.detectAndParseLyrics(cached.lyricsText, audioDurationSec: meta.duration > 0 ? meta.duration : nil)
                lyricsRaw = parsed.lyricsRaw
                syncedLyrics = parsed.syncedLyrics
                switch cached.source {
                case .lrclib: lyricsSource = parsed.syncedLyrics != nil ? .lrc : .manual
                default: lyricsSource = .ttml
                }
            }
        }
        _ = syncedLyrics
        if let raw = lyricsRaw, LyricsParser.isTtmlText(raw) {
            lyricsRaw = LyricsParser.normalizeLegacyTtmlSpacing(raw)
        }

        var artworkName: String?
        if let art = meta.artworkData, !art.isEmpty {
            let name = "\(id).jpg"
            let artURL = artworkDir.appendingPathComponent(name)
            if (try? art.write(to: artURL, options: .atomic)) != nil {
                artworkName = name
            }
        }

        let bitrate: Int
        if let estimated = meta.bitrateKbps, estimated > 0 {
            bitrate = estimated
        } else if meta.duration > 0 {
            bitrate = Int((Double(fileSize) * 8 / meta.duration / 1000).rounded())
        } else {
            bitrate = 0
        }

        return Track(
            id: id,
            fileName: url.lastPathComponent,
            title: title,
            artist: artist,
            albumArtist: meta.albumArtist,
            album: meta.album ?? "Single / Unknown Album",
            trackNumber: meta.trackNumber,
            discNumber: meta.discNumber,
            duration: meta.duration,
            format: url.pathExtension.uppercased(),
            bitrateKbps: bitrate,
            sampleRate: meta.sampleRate,
            bitDepth: meta.bitDepth,
            fileSize: fileSize,
            artworkName: artworkName,
            lyricsRaw: lyricsRaw,
            lyricsSource: lyricsSource,
            lyricsOffsetMs: lyricsOffsetMs,
            appleTrackId: nil,
            isFavorite: false,
            addedAt: Date().timeIntervalSince1970 * 1000 + Double(newlyAddedOffset()),
            lastPlayedAt: nil,
            playCount: 0,
            audioPath: relativePath
        )
    }

    private func newlyAddedOffset() -> Int { Int.random(in: 0...999) }

    /// True only for paths inside this app's sandbox container.
    private func isInsideAppSandbox(_ url: URL) -> Bool {
        let home = URL(fileURLWithPath: NSHomeDirectory()).standardizedFileURL.path
        let path = url.standardizedFileURL.path
        let prefix = home.hasSuffix("/") ? home : home + "/"
        return path.hasPrefix(prefix)
    }

    /// Deletes imported copies stored in the app sandbox. Files that live in
    /// the user's own folders outside the sandbox are never removed.
    func deleteFiles(for track: Track) {
        let audio = audioURL(for: track)
        if isInsideAppSandbox(audio) {
            try? fm.removeItem(at: audio)
        }
        if let name = track.artworkName {
            let art = artworkURL(named: name)
            if isInsideAppSandbox(art) {
                try? fm.removeItem(at: art)
            }
            imageCache.removeObject(forKey: name as NSString)
            thumbnailCache.removeAllObjects()
        }
    }

    func clearAllFiles() {
        try? fm.removeItem(at: audioDir)
        try? fm.removeItem(at: artworkDir)
        try? fm.createDirectory(at: audioDir, withIntermediateDirectories: true)
        try? fm.createDirectory(at: artworkDir, withIntermediateDirectories: true)
        imageCache.removeAllObjects()
        thumbnailCache.removeAllObjects()
    }
}
