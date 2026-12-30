import Foundation

// MARK: - Networking and lyrics providers (Paxsenix, BetterLyrics, Monochrome, LRCLIB)

struct HTTPTextResponse {
    var status: Int
    var ok: Bool
    var text: String
    var json: Any?
}

/// Thread-safe per-provider outcome tracker for a single lyrics search.
final class OnlineFailureTracker: @unchecked Sendable {
    private let lock = NSLock()
    private var successes: [String: Int] = [:]
    private var failures: [String: Int] = [:]

    func succeed(_ source: String) {
        lock.lock()
        successes[source, default: 0] += 1
        lock.unlock()
    }

    func fail(_ source: String) {
        lock.lock()
        failures[source, default: 0] += 1
        lock.unlock()
    }

    /// Sources whose requests all failed.
    var failedSources: [String] {
        lock.lock()
        defer { lock.unlock() }
        return failures.keys
            .filter { (successes[$0] ?? 0) == 0 && (failures[$0] ?? 0) > 0 }
            .sorted()
    }
}

enum OnlineLyricsAPI {
    static let lrclibGetURL = "https://lrclib.net/api/get"
    static let lrclibSearchURL = "https://lrclib.net/api/search"
    static let betterLyricsURL = "https://api.betterlyrics.org/getLyrics"
    static let betterLyricsProxyURL = "https://lyrics-api.boidu.dev/getLyrics"
    static let paxsenixURL = "https://lyrics.paxsenix.org/apple-music/lyrics"
    static let defaultTimeout: TimeInterval = 8.5

    static func makeURL(_ base: String, query: [(String, String)]) -> URL? {
        guard var comps = URLComponents(string: base) else { return nil }
        comps.queryItems = query.map { URLQueryItem(name: $0.0, value: $0.1) }
        return comps.url
    }

    static func get(_ url: URL, timeout: TimeInterval = defaultTimeout, headers: [String: String] = [:]) async throws -> HTTPTextResponse {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
        request.setValue("Resonance/1.0", forHTTPHeaderField: "User-Agent")
        request.setValue("application/json, text/xml, application/ttml+xml, text/plain, */*", forHTTPHeaderField: "Accept")
        for (key, value) in headers {
            request.setValue(value, forHTTPHeaderField: key)
        }
        let (data, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        let text = String(data: data, encoding: .utf8) ?? ""
        let json: Any? = try? JSONSerialization.jsonObject(with: data, options: [])
        return HTTPTextResponse(status: status, ok: status >= 200 && status < 300, text: text, json: json)
    }

    // MARK: iTunes helpers

    static func itunesTracks(fromJSON json: Any?) -> [ItunesTrack] {
        guard let dict = json as? [String: Any], let arr = dict["results"] as? [[String: Any]] else { return [] }
        return arr.compactMap { obj in
            guard let id = (obj["trackId"] as? NSNumber)?.intValue else { return nil }
            return ItunesTrack(
                trackId: id,
                trackName: obj["trackName"] as? String,
                artistName: obj["artistName"] as? String,
                collectionName: obj["collectionName"] as? String,
                trackTimeMillis: (obj["trackTimeMillis"] as? NSNumber)?.doubleValue,
                trackExplicitness: obj["trackExplicitness"] as? String,
                explicit: obj["explicit"] as? Bool
            )
        }
    }

    static func lrclibItems(fromJSON json: Any?) -> [LrclibItem] {
        var dicts: [[String: Any]] = []
        if let list = json as? [[String: Any]] {
            dicts = list
        } else if let d = json as? [String: Any] {
            dicts = [d]
        }
        return dicts.compactMap { obj in
            guard let id = (obj["id"] as? NSNumber)?.intValue else { return nil }
            return LrclibItem(
                id: id,
                name: obj["name"] as? String,
                trackName: obj["trackName"] as? String,
                artistName: obj["artistName"] as? String,
                albumName: obj["albumName"] as? String,
                duration: (obj["duration"] as? NSNumber)?.doubleValue,
                hasWordSync: obj["hasWordSync"] as? Bool,
                plainLyrics: obj["plainLyrics"] as? String,
                syncedLyrics: obj["syncedLyrics"] as? String,
                lyricsfile: obj["lyricsfile"] as? String
            )
        }
    }

    static func isInstrumentalTitle(_ title: String) -> Bool {
        regexGroups(#"\binstrumental\b"#, in: title, options: [.caseInsensitive]).first != nil
    }

    /// Discovers true Explicit Apple Music track IDs from music.apple.com.
    static func discoverExplicitAppleMusicTracks(searchTerm: String) async -> [ItunesTrack] {
        guard let url = makeURL("https://music.apple.com/us/search", query: [("term", searchTerm)]) else { return [] }
        do {
            let res = try await get(url, timeout: 6, headers: [
                "Accept": "text/html,application/xhtml+xml",
                "User-Agent": "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36"
            ])
            guard res.ok, !res.text.isEmpty else { return [] }
            guard let match = regexGroups(#"id="serialized-server-data"[^>]*>([\s\S]*?)<\/script>"#, in: res.text, options: [.caseInsensitive]).first,
                  !match[1].isEmpty,
                  let data = match[1].data(using: .utf8),
                  let json = try? JSONSerialization.jsonObject(with: data) else { return [] }

            var explicitIds: [String] = []
            var seen = Set<String>()

            func walk(_ node: Any) {
                if let arr = node as? [Any] {
                    for item in arr { walk(item) }
                    return
                }
                guard let obj = node as? [String: Any] else { return }
                let desc = obj["contentDescriptor"] as? [String: Any]
                let ids = desc?["identifiers"] as? [String: Any]
                let adamId = (ids?["storeAdamID"] as? String) ?? ""
                let kind = (desc?["kind"] as? String) ?? ""
                let isExplicit = (obj["showExplicitBadge"] as? Bool) ?? false
                if !adamId.isEmpty && adamId.allSatisfy({ $0.isNumber }) && (kind.isEmpty || kind == "song") && isExplicit && !seen.contains(adamId) {
                    seen.insert(adamId)
                    explicitIds.append(adamId)
                }
                for (_, value) in obj { walk(value) }
            }
            walk(json)

            if explicitIds.isEmpty { return [] }
            let lookupQuery = [("id", explicitIds.prefix(8).joined(separator: ","))]
            guard let lookupURL = makeURL("https://itunes.apple.com/lookup", query: lookupQuery) else { return [] }
            let lookupRes = try await get(lookupURL, timeout: 5.5)
            guard lookupRes.ok else { return [] }
            return itunesTracks(fromJSON: lookupRes.json)
        } catch {
            return []
        }
    }

    static func resolveAppleMusicTracks(
        cleanTitle: String,
        cleanArtist: String,
        customQuery: String?,
        allowInstrumental: Bool,
        targetDurationSec: Double,
        failureTracker: OnlineFailureTracker? = nil
    ) async -> [ItunesTrack] {
        let trimmedQuery = customQuery?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let searchTerm = trimmedQuery.isEmpty ? [cleanTitle, cleanArtist].filter { !$0.isEmpty }.joined(separator: " ") : trimmedQuery
        if searchTerm.isEmpty {
            failureTracker?.fail("iTunes")
            return []
        }

        var itunesItems: [ItunesTrack] = []
        if let itunesURL = makeURL("https://itunes.apple.com/search", query: [
            ("term", searchTerm), ("entity", "song"), ("country", "us"), ("limit", "15")
        ]) {
            if let res = try? await get(itunesURL), res.ok {
                itunesItems = itunesTracks(fromJSON: res.json)
                failureTracker?.succeed("iTunes")
            } else {
                failureTracker?.fail("iTunes")
            }
        } else {
            failureTracker?.fail("iTunes")
        }
        let explicitDiscovered = await discoverExplicitAppleMusicTracks(searchTerm: searchTerm)

        var seenIds = Set<Int>()
        var combined: [ItunesTrack] = []
        for item in explicitDiscovered + itunesItems {
            if seenIds.contains(item.trackId) { continue }
            seenIds.insert(item.trackId)
            combined.append(item)
        }

        let filtered = combined.filter { item in
            guard let name = item.trackName, let artist = item.artistName, !name.isEmpty, !artist.isEmpty else { return false }
            if !allowInstrumental && isInstrumentalTitle(name) { return false }
            if LyricsText.scoreArtistMatch(artist, cleanArtist) < 80 { return false }
            if LyricsText.scoreTitleMatch(name, cleanTitle) < 80 { return false }
            return true
        }

        let cleanTitleLower = cleanTitle.lowercased()
        func isAlternateMix(_ t: ItunesTrack) -> Bool {
            let s = "\(t.trackName ?? "") \(t.collectionName ?? "")".lowercased()
            for tag in ["mixed", "dj mix", "live", "remix", "slowed", "reverb", "sped up"] {
                if s.contains(tag) && !cleanTitleLower.contains(tag) { return true }
            }
            return false
        }
        func explicitTier(_ t: ItunesTrack) -> Int {
            if t.trackExplicitness == "explicit" || t.explicit == true { return 2 }
            if t.trackExplicitness == "cleaned" { return 0 }
            return 1
        }

        return filtered.sorted { a, b in
            let tierDiff = explicitTier(b) - explicitTier(a)
            if tierDiff != 0 { return tierDiff < 0 }
            let altDiff = (isAlternateMix(a) ? 1 : 0) - (isAlternateMix(b) ? 1 : 0)
            if altDiff != 0 { return altDiff < 0 }
            let scoreDiff = LyricsText.scoreTitleMatch(b.trackName ?? "", cleanTitle) - LyricsText.scoreTitleMatch(a.trackName ?? "", cleanTitle)
            if scoreDiff != 0 { return scoreDiff < 0 }
            if targetDurationSec > 0, let at = a.trackTimeMillis, let bt = b.trackTimeMillis, at > 0, bt > 0 {
                return abs(at / 1000 - targetDurationSec) < abs(bt / 1000 - targetDurationSec)
            }
            return false
        }
    }

    // MARK: Paxsenix

    static func queryPaxsenixTracks(
        tracks: [ItunesTrack],
        targetDurationSec: Double,
        cleanTitle: String,
        cleanArtist: String,
        isManualQuery: Bool,
        failureTracker: OnlineFailureTracker? = nil
    ) async -> [OnlineCandidate] {
        let topTracks = Array(tracks.prefix(5))
        return await withTaskGroup(of: OnlineCandidate?.self) { group in
            for track in topTracks {
                group.addTask {
                    await paxsenixCandidate(for: track, targetDurationSec: targetDurationSec, cleanTitle: cleanTitle, cleanArtist: cleanArtist, isManualQuery: isManualQuery, failureTracker: failureTracker)
                }
            }
            var results: [OnlineCandidate] = []
            for await candidate in group {
                if let candidate { results.append(candidate) }
            }
            return results
        }
    }

    private static func paxsenixCandidate(
        for t: ItunesTrack,
        targetDurationSec: Double,
        cleanTitle: String,
        cleanArtist: String,
        isManualQuery: Bool,
        failureTracker: OnlineFailureTracker? = nil
    ) async -> OnlineCandidate? {
        guard let trackName = t.trackName, let artistName = t.artistName, !trackName.isEmpty, !artistName.isEmpty else { return nil }
        if LyricsText.scoreArtistMatch(artistName, cleanArtist) < 80 { return nil }
        if LyricsText.scoreTitleMatch(trackName, cleanTitle) < 80 { return nil }

        let trackId = String(t.trackId)
        let durationSec: Double = {
            if let ms = t.trackTimeMillis, ms > 0 { return (ms / 1000).rounded() }
            return targetDurationSec
        }()
        let isAppleExplicit = t.trackExplicitness == "explicit" || t.explicit == true

        let endpoints = [
            makeURL(paxsenixURL, query: [("id", trackId), ("ttml", "true"), ("v", "2")]),
            makeURL(paxsenixURL, query: [("id", trackId), ("ttml", "true")]),
            makeURL(paxsenixURL, query: [("id", trackId)])
        ].compactMap { $0 }

        var sawOKResponse = false
        for url in endpoints {
            guard let res = try? await get(url), res.ok else { continue }
            sawOKResponse = true
            guard let ttml = LyricsParser.extractTtmlXml(res.text, res.json) else { continue }
            let parsed = LyricsParser.detectAndParseLyrics(ttml, audioDurationSec: durationSec > 0 ? durationSec : nil)
            guard let synced = parsed.syncedLyrics, !synced.isEmpty else { continue }

            let hasWordSync = regexGroups(#"<span\b[^>]*\bbegin\s*="#, in: ttml, options: [.caseInsensitive]).first != nil
            let maskedCount = LyricsText.countMaskedProfanity(ttml)
            let isCleanEdition = t.trackExplicitness == "cleaned" || regexGroups(#"\b(?:clean|radio\s+edit|edited|censored)\b"#, in: "\(trackName) \(t.collectionName ?? "")", options: [.caseInsensitive]).first != nil
            let isCensoredOrCleaned = maskedCount > 0 || isCleanEdition
            let isUncensoredExplicit = isAppleExplicit && !isCensoredOrCleaned
            let explicitAdjustment = isCensoredOrCleaned ? -1000 : (isUncensoredExplicit ? 500 : 0)
            let score = (hasWordSync ? 600 : 450) + explicitAdjustment

            failureTracker?.succeed("Paxsenix")
            return OnlineCandidate(
                id: "paxsenix:\(trackId)",
                source: .paxsenix,
                platformId: trackId,
                rawLyricFile: "paxsenix-\(trackId)\(hasWordSync ? "" : "-line").ttml",
                title: trackName,
                artists: [artistName],
                album: t.collectionName,
                duration: durationSec > 0 ? durationSec : nil,
                durationDiffSec: targetDurationSec > 0 && durationSec > 0 ? abs(durationSec - targetDurationSec) : nil,
                matchType: isManualQuery ? "query" : "title+artist",
                isExplicit: isUncensoredExplicit,
                trackExplicitness: isCensoredOrCleaned ? "cleaned" : (isUncensoredExplicit ? "explicit" : t.trackExplicitness),
                hasWordSync: hasWordSync,
                isSynced: true,
                score: score,
                inlineTtml: ttml,
                inlineLrcOrPlain: nil
            )
        }
        if sawOKResponse {
            failureTracker?.succeed("Paxsenix")
        } else {
            failureTracker?.fail("Paxsenix")
        }
        return nil
    }

    // MARK: BetterLyrics

    static func queryBetterLyricsTracks(
        tracks: [ItunesTrack],
        targetDurationSec: Double,
        cleanTitle: String,
        cleanArtist: String,
        isManualQuery: Bool,
        failureTracker: OnlineFailureTracker? = nil
    ) async -> [OnlineCandidate] {
        let topTracks = Array(tracks.prefix(5))
        return await withTaskGroup(of: OnlineCandidate?.self) { group in
            for track in topTracks {
                group.addTask {
                    await betterLyricsCandidate(for: track, targetDurationSec: targetDurationSec, cleanTitle: cleanTitle, cleanArtist: cleanArtist, isManualQuery: isManualQuery, failureTracker: failureTracker)
                }
            }
            var results: [OnlineCandidate] = []
            for await candidate in group {
                if let candidate { results.append(candidate) }
            }
            return results
        }
    }

    private static func betterLyricsCandidate(
        for t: ItunesTrack,
        targetDurationSec: Double,
        cleanTitle: String,
        cleanArtist: String,
        isManualQuery: Bool,
        failureTracker: OnlineFailureTracker? = nil
    ) async -> OnlineCandidate? {
        guard let trackName = t.trackName, let artistName = t.artistName, !trackName.isEmpty, !artistName.isEmpty else { return nil }
        if LyricsText.scoreArtistMatch(artistName, cleanArtist) < 80 { return nil }
        if LyricsText.scoreTitleMatch(trackName, cleanTitle) < 80 { return nil }

        let trackId = String(t.trackId)
        let durationSec: Double = {
            if let ms = t.trackTimeMillis, ms > 0 { return (ms / 1000).rounded() }
            return targetDurationSec
        }()
        let isAppleExplicit = t.trackExplicitness == "explicit" || t.explicit == true

        let query: [(String, String)] = [
            ("s", trackName), ("a", artistName), ("al", t.collectionName ?? ""), ("d", String(Int(durationSec)))
        ]
        let endpoints = [
            makeURL(betterLyricsURL, query: query),
            makeURL(betterLyricsProxyURL, query: query)
        ].compactMap { $0 }

        var sawOKResponse = false
        for url in endpoints {
            guard let res = try? await get(url), res.ok else { continue }
            sawOKResponse = true
            guard let ttml = LyricsParser.extractTtmlXml(res.text, res.json) else { continue }
            let parsed = LyricsParser.detectAndParseLyrics(ttml, audioDurationSec: durationSec > 0 ? durationSec : nil)
            guard let synced = parsed.syncedLyrics, !synced.isEmpty else { continue }

            let hasWordSync = regexGroups(#"<span\b[^>]*\bbegin\s*="#, in: ttml, options: [.caseInsensitive]).first != nil
            let maskedCount = LyricsText.countMaskedProfanity(ttml)
            let isCleanEdition = t.trackExplicitness == "cleaned" || regexGroups(#"\b(?:clean|radio\s+edit|edited|censored)\b"#, in: "\(trackName) \(t.collectionName ?? "")", options: [.caseInsensitive]).first != nil
            let isCensoredOrCleaned = maskedCount > 0 || isCleanEdition
            let isUncensoredExplicit = isAppleExplicit && !isCensoredOrCleaned
            let explicitAdjustment = isCensoredOrCleaned ? -1000 : (isUncensoredExplicit ? 500 : 0)
            let score = (hasWordSync ? 600 : 450) + explicitAdjustment

            failureTracker?.succeed("BetterLyrics")
            return OnlineCandidate(
                id: "betterlyrics:\(trackId)",
                source: .betterlyrics,
                platformId: trackId,
                rawLyricFile: "betterlyrics-\(trackId)\(hasWordSync ? "" : "-line").ttml",
                title: trackName,
                artists: [artistName],
                album: t.collectionName,
                duration: durationSec > 0 ? durationSec : nil,
                durationDiffSec: targetDurationSec > 0 ? abs(durationSec - targetDurationSec) : nil,
                matchType: isManualQuery ? "query" : "title+artist",
                isExplicit: isUncensoredExplicit,
                trackExplicitness: isUncensoredExplicit ? "explicit" : (isCensoredOrCleaned ? "cleaned" : t.trackExplicitness),
                hasWordSync: hasWordSync,
                isSynced: true,
                score: score,
                inlineTtml: ttml,
                inlineLrcOrPlain: nil
            )
        }
        if sawOKResponse {
            failureTracker?.succeed("BetterLyrics")
        } else {
            failureTracker?.fail("BetterLyrics")
        }
        return nil
    }

    // MARK: Monochrome (exact catalog match + Apple TTML)

    static let monochromeSearchBaseURLs = [
        "https://api.monochrome.tf/search/",
        "https://triton.squid.wtf/search/"
    ]
    static let monochromeTTMLBaseURLs = [
        "https://lyricsplus.binimum.org",
        "https://lyricsplus.atomix.one"
    ]
    /// LyricsPlus v2 lyrics payload first (syllables + vocalist agents), then raw Apple TTML.
    static let monochromeLyricsPaths = [
        "/v2/lyrics/get",
        "/v1/ttml/get"
    ]
    static let monochromePaxsenixSearchURL = "https://lyrics.paxsenix.org/apple-music/search"
    static let monochromePaxsenixLyricsURL = "https://lyrics.paxsenix.org/apple-music/lyrics"
    static let monochromeItunesSearchURL = "https://itunes.apple.com/search"
    static let monochromeTTMLPath = "/v2/lyrics/get"
    static let monochromeTTMLSource = "apple,lyricsplus"
    static let monochromeRawPath = "/v1/raw/get"
    static let monochromeRawSource = "apple"
    static let monochromeBrowserUserAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15"
    /// Monochrome Origin and Referer headers, so LyricsPlus returns the same TTML files as Monochrome.
    static let monochromeRequestHeaders = [
        "User-Agent": monochromeBrowserUserAgent,
        "Origin": "https://monochrome.tf",
        "Referer": "https://monochrome.tf/"
    ]

    /// Percent-encodes one query value. Spaces become %20, and & and + are escaped.
    static func encodeMonochromeQueryValue(_ value: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
    }

    private static func monochromeDurationValue(_ seconds: Double) -> String {
        let millis = Int((seconds * 1000).rounded())
        let whole = millis / 1000
        let fraction = millis % 1000
        if fraction == 0 { return String(whole) }
        var fractionText = String(format: "%03d", fraction)
        while fractionText.hasSuffix("0") { fractionText.removeLast() }
        return "\(whole).\(fractionText)"
    }

    static func monochromeLyricsURL(base: String, path: String = monochromeTTMLPath, source: String = monochromeTTMLSource, includeDuration: Bool = true, title: String, artist: String, album: String?, durationSec: Double) -> URL? {
        let titleValue = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let artistValue = artist.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !titleValue.isEmpty || !artistValue.isEmpty else { return nil }
        var parts: [String] = [
            "title=\(encodeMonochromeQueryValue(titleValue))",
            "artist=\(encodeMonochromeQueryValue(artistValue))"
        ]
        let albumValue = album?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !albumValue.isEmpty {
            parts.append("album=\(encodeMonochromeQueryValue(albumValue))")
        }
        if includeDuration && durationSec.isFinite && durationSec > 0 {
            parts.append("duration=\(encodeMonochromeQueryValue(monochromeDurationValue(durationSec)))")
        }
        parts.append("source=\(encodeMonochromeQueryValue(source))")
        return URL(string: "\(base)\(path)?\(parts.joined(separator: "&"))")
    }

    /// True for a valid raw TTML XML response: it starts with `<?xml` or contains a `<tt` tag.
    static func isValidMonochromeTtml(_ text: String) -> Bool {
        let trimmed = text.replacingOccurrences(of: "\u{FEFF}", with: "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let lower = trimmed.lowercased()
        if lower.hasPrefix("<?xml") { return true }
        return regexGroups(#"<(?:[\w-]+:)?tt\b"#, in: trimmed, options: [.caseInsensitive]).first != nil
    }

    /// Extracts TTML XML from a raw XML body or a JSON body with a `ttml` or
    /// `lyrics` string, including strings nested deeper in the JSON.
    static func extractMonochromeTtmlXml(_ rawText: String, _ data: Any?) -> String? {
        let trimmed = rawText.replacingOccurrences(of: "\u{FEFF}", with: "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if isValidMonochromeTtml(trimmed) {
            return trimmed
        }
        let json: Any?
        if let data {
            json = data
        } else if let d = trimmed.data(using: .utf8) {
            json = try? JSONSerialization.jsonObject(with: d, options: [])
        } else {
            json = nil
        }
        return findMonochromeTtmlString(in: json)
    }

    private static func findMonochromeTtmlString(in node: Any?) -> String? {
        guard let node else { return nil }
        if let dict = node as? [String: Any] {
            for key in ["ttml", "lyrics"] {
                if let value = dict[key], let xml = ttmlXmlString(from: value) { return xml }
            }
            for (key, value) in dict where key != "ttml" && key != "lyrics" {
                if let xml = findMonochromeTtmlString(in: value) { return xml }
            }
            return nil
        }
        if let arr = node as? [Any] {
            for item in arr {
                if let xml = findMonochromeTtmlString(in: item) { return xml }
            }
        }
        return nil
    }

    private static func ttmlXmlString(from value: Any?) -> String? {
        guard let s = value as? String else { return nil }
        let trimmed = s.replacingOccurrences(of: "\u{FEFF}", with: "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if isValidMonochromeTtml(trimmed) { return trimmed }
        return nil
    }

    private struct MonochromeCatalogTrack {
        let trackId: String?
        let title: String
        let artists: [String]
        let primaryArtist: String
        let album: String?
        let durationSec: Double?
    }

    private static func monochromeTrackId(from dictionary: [String: Any]) -> String? {
        let keys = ["trackId", "track_id", "adamId", "adam_id", "appleMusicId", "apple_music_id", "id"]
        for key in keys {
            guard let value = dictionary[key] else { continue }
            if let number = value as? NSNumber {
                let intValue = number.int64Value
                if intValue > 0 { return String(intValue) }
            } else if let raw = monochromeTrimmedString(value), !raw.isEmpty, raw.allSatisfy({ $0.isNumber }) {
                return raw
            }
        }
        return nil
    }

    private static func monochromeTrimmedString(_ value: Any?) -> String? {
        guard let string = value as? String else { return nil }
        let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func monochromeString(in dictionary: [String: Any], keys: [String]) -> String? {
        for key in keys {
            if let value = monochromeTrimmedString(dictionary[key]) { return value }
        }
        return nil
    }

    private static func monochromeNames(from value: Any?) -> [String] {
        if let direct = monochromeTrimmedString(value) { return [direct] }
        if let dictionary = value as? [String: Any] {
            if let name = monochromeString(in: dictionary, keys: ["name", "displayName", "display_name", "title", "artistName", "artist_name"]) {
                return [name]
            }
            return []
        }
        if let array = value as? [Any] {
            var names: [String] = []
            for item in array {
                for name in monochromeNames(from: item) where !names.contains(name) {
                    names.append(name)
                }
            }
            return names
        }
        return []
    }

    private static func monochromeArtists(from dictionary: [String: Any]) -> [String] {
        let keys = ["artists", "artist", "artistNames", "artist_names", "artistName", "artist_name", "performer", "performers", "primaryArtist", "primary_artist", "singer"]
        for key in keys {
            if let value = dictionary[key] {
                let names = monochromeNames(from: value)
                if !names.isEmpty { return names }
            }
        }
        return []
    }

    private static func monochromeAlbum(from dictionary: [String: Any]) -> String? {
        let keys = ["album", "albumName", "album_name", "release", "collectionName", "collection_name", "releaseTitle", "release_title"]
        for key in keys {
            guard let value = dictionary[key] else { continue }
            if let direct = monochromeTrimmedString(value) { return direct }
            if let albumDictionary = value as? [String: Any],
               let title = monochromeString(in: albumDictionary, keys: ["title", "name", "displayName", "display_name"]) {
                return title
            }
        }
        return nil
    }

    private static func monochromeNumericValue(_ value: Any?) -> Double? {
        if let number = value as? NSNumber { return number.doubleValue }
        guard let raw = monochromeTrimmedString(value) else { return nil }
        if let clock = LyricsParser.parseMonochromeDuration(raw) { return clock }
        return Double(raw.replacingOccurrences(of: ",", with: "."))
    }

    private static func monochromeDurationSec(from dictionary: [String: Any]) -> Double? {
        let millisecondKeys = ["durationMs", "duration_ms", "durationMillis", "duration_millis", "trackTimeMillis", "track_time_millis"]
        for key in millisecondKeys {
            if let raw = monochromeNumericValue(dictionary[key]), raw.isFinite, raw > 0 {
                return raw / 1000.0
            }
        }
        let secondKeys = ["duration", "durationSeconds", "duration_seconds", "durationSec", "duration_sec", "trackDuration", "track_duration", "length"]
        for key in secondKeys {
            if let raw = monochromeNumericValue(dictionary[key]), raw.isFinite, raw > 0 {
                return raw
            }
        }
        return nil
    }

    private static func monochromeTrack(from dictionary: [String: Any]) -> MonochromeCatalogTrack? {
        let attributes = dictionary["attributes"] as? [String: Any]
        let titleKeys = ["title", "trackTitle", "track_title", "trackName", "track_name", "songTitle", "song_title", "name"]
        guard let title = monochromeString(in: dictionary, keys: titleKeys)
            ?? attributes.flatMap({ monochromeString(in: $0, keys: titleKeys) }) else {
            return nil
        }
        let directArtists = monochromeArtists(from: dictionary)
        let artists = directArtists.isEmpty ? (attributes.map { monochromeArtists(from: $0) } ?? []) : directArtists
        guard let primaryArtist = artists.first else { return nil }
        return MonochromeCatalogTrack(
            trackId: monochromeTrackId(from: dictionary) ?? attributes.flatMap { monochromeTrackId(from: $0) },
            title: title,
            artists: artists,
            primaryArtist: primaryArtist,
            album: monochromeAlbum(from: dictionary) ?? attributes.flatMap { monochromeAlbum(from: $0) },
            durationSec: monochromeDurationSec(from: dictionary) ?? attributes.flatMap { monochromeDurationSec(from: $0) }
        )
    }

    private static func monochromeCatalogTracks(from json: Any?) -> [MonochromeCatalogTrack] {
        guard let json else { return [] }
        var tracks: [MonochromeCatalogTrack] = []
        func walk(_ node: Any, depth: Int) {
            guard depth < 12 else { return }
            if let dictionary = node as? [String: Any] {
                if let track = monochromeTrack(from: dictionary) {
                    tracks.append(track)
                    return
                }
                for (_, value) in dictionary {
                    if value is [Any] || value is [String: Any] {
                        walk(value, depth: depth + 1)
                    }
                }
            } else if let array = node as? [Any] {
                for item in array {
                    if let dictionary = item as? [String: Any], let track = monochromeTrack(from: dictionary) {
                        tracks.append(track)
                    } else if item is [Any] || item is [String: Any] {
                        walk(item, depth: depth + 1)
                    }
                }
            }
        }
        walk(json, depth: 0)
        return tracks
    }

    private static func monochromeNormalized(_ value: String) -> String {
        value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    private static func monochromeDurationDiff(_ catalogDuration: Double?, _ targetDuration: Double) -> Double {
        guard let catalogDuration, catalogDuration.isFinite, catalogDuration > 0 else { return .greatestFiniteMagnitude }
        return abs(catalogDuration - targetDuration)
    }

    private static func monochromeBestMatch(
        in tracks: [MonochromeCatalogTrack],
        title: String,
        artist: String,
        durationSec: Double
    ) -> MonochromeCatalogTrack? {
        let rawTargetTitle = monochromeNormalized(title)
        let rawTargetArtist = monochromeNormalized(artist)
        let cleanTargetTitle = monochromeNormalized(LyricsText.cleanTrackTitle(title))
        let cleanTargetArtist = monochromeNormalized(LyricsText.cleanArtistName(artist))
        guard !cleanTargetTitle.isEmpty, !cleanTargetArtist.isEmpty else { return nil }
        let exact = tracks.filter { track in
            guard monochromeNormalized(track.title) == rawTargetTitle else { return false }
            return track.artists.contains { monochromeNormalized($0) == rawTargetArtist }
        }
        var matches: [MonochromeCatalogTrack]
        if !exact.isEmpty {
            matches = exact
        } else {
            matches = tracks.filter { track in
                guard monochromeNormalized(LyricsText.cleanTrackTitle(track.title)) == cleanTargetTitle else { return false }
                return track.artists.contains {
                    monochromeNormalized(LyricsText.cleanArtistName($0)) == cleanTargetArtist
                }
            }
        }
        if matches.isEmpty {
            matches = tracks.filter { track in
                guard LyricsText.scoreTitleMatch(track.title, title) >= 80 else { return false }
                return track.artists.contains { LyricsText.scoreArtistMatch($0, artist) >= 80 }
            }
        }
        guard !matches.isEmpty else { return nil }
        guard durationSec.isFinite, durationSec > 0 else { return matches.first }
        var best = matches[0]
        var bestDiff = monochromeDurationDiff(best.durationSec, durationSec)
        for track in matches.dropFirst() {
            let diff = monochromeDurationDiff(track.durationSec, durationSec)
            if diff < bestDiff {
                best = track
                bestDiff = diff
            }
        }
        return best
    }

    /// Builds a Monochrome result card with the downloaded TTML stored on it.
    private static func monochromeCandidate(
        matchedTitle: String,
        matchedArtist: String,
        album: String?,
        matchedDurationSec: Double?,
        displayTitle: String,
        targetDurationSec: Double,
        isManualQuery: Bool,
        inlineTtml: String,
        trackId: String? = nil
    ) -> OnlineCandidate {
        let candidateDuration = matchedDurationSec ?? (targetDurationSec > 0 ? targetDurationSec : nil)
        let durationDiff: Double? = {
            guard let duration = matchedDurationSec, targetDurationSec > 0 else { return nil }
            return abs(duration - targetDurationSec)
        }()

        let slugBase = "apple \(matchedTitle) \(matchedArtist)"
        var hash: UInt64 = 1469598103934665603
        for byte in slugBase.lowercased().utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 1099511628211
        }
        let hashTag = String(hash, radix: 16)
        let slugRaw = slugBase.lowercased().replacingOccurrences(of: #"[^a-z0-9]+"#, with: "-", options: .regularExpression)
        let slug = String(slugRaw.trimmingCharacters(in: CharacterSet(charactersIn: "-")).prefix(48))
        let durationTag = candidateDuration.map { "\(Int($0.rounded()))-" } ?? ""
        let rawFile = "monochrome-\(durationTag)\(hashTag)-\(slug.isEmpty ? "lyrics" : slug).ttml"
        let shownTitle = displayTitle.trimmingCharacters(in: .whitespacesAndNewlines)

        return OnlineCandidate(
            id: "monochrome:\(rawFile)",
            source: .monochrome,
            platformId: trackId,
            rawLyricFile: rawFile,
            title: shownTitle.isEmpty ? matchedTitle : shownTitle,
            artists: [matchedArtist],
            album: album,
            duration: candidateDuration,
            durationDiffSec: durationDiff,
            matchType: isManualQuery ? "query" : "title+artist",
            isExplicit: false,
            trackExplicitness: nil,
            hasWordSync: true,
            isSynced: true,
            score: 600,
            inlineTtml: inlineTtml,
            inlineLrcOrPlain: nil,
            ttmlBadge: nil
        )
    }

    /// Parses search results from the Paxsenix Apple Music search or the iTunes
    /// Search API into catalog tracks that carry an Apple Music track ID.
    private static func monochromeSearchTracks(fromJSON json: Any?) -> [MonochromeCatalogTrack] {
        var tracks: [MonochromeCatalogTrack] = []
        var seenIds = Set<String>()
        for item in itunesTracks(fromJSON: json) {
            guard let name = monochromeTrimmedString(item.trackName),
                  let artistName = monochromeTrimmedString(item.artistName) else { continue }
            let id = String(item.trackId)
            if seenIds.contains(id) { continue }
            seenIds.insert(id)
            let durationSec: Double? = item.trackTimeMillis.flatMap { $0 > 0 ? $0 / 1000.0 : nil }
            tracks.append(MonochromeCatalogTrack(
                trackId: id,
                title: name,
                artists: [artistName],
                primaryArtist: artistName,
                album: monochromeTrimmedString(item.collectionName),
                durationSec: durationSec
            ))
        }
        if tracks.isEmpty {
            for track in monochromeCatalogTracks(from: json) {
                guard let id = track.trackId, seenIds.insert(id).inserted else { continue }
                tracks.append(track)
            }
        }
        return tracks
    }

    /// Resolves an Apple Music track ID for the Monochrome provider. It queries
    /// Paxsenix first, then the iTunes Search API, and picks the best match by
    /// title, artist and closest duration.
    private static func monochromeResolveTrackId(
        title: String,
        artist: String,
        durationSec: Double
    ) async -> String? {
        let query = [title, artist]
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        guard !query.isEmpty else { return nil }

        var paxsenixTracks: [MonochromeCatalogTrack] = []
        if let url = makeURL(monochromePaxsenixSearchURL, query: [("q", query)]) {
            if let res = try? await get(url, timeout: 5.5), res.ok, !res.text.isEmpty {
                paxsenixTracks = monochromeSearchTracks(fromJSON: res.json).filter { $0.trackId != nil }
            }
        }
        if let best = monochromeBestMatch(in: paxsenixTracks, title: title, artist: artist, durationSec: durationSec) {
            return best.trackId
        }

        var itunesTracksResult: [MonochromeCatalogTrack] = []
        if let url = makeURL(monochromeItunesSearchURL, query: [("term", query), ("entity", "song"), ("limit", "5")]) {
            if let res = try? await get(url, timeout: 5.5), res.ok, !res.text.isEmpty {
                itunesTracksResult = monochromeSearchTracks(fromJSON: res.json).filter { $0.trackId != nil }
            }
        }
        if let best = monochromeBestMatch(in: itunesTracksResult, title: title, artist: artist, durationSec: durationSec) {
            return best.trackId
        }
        return nil
    }

    /// Fetches raw Apple TTML by Apple Music track ID from Paxsenix.
    private static func monochromePaxsenixLookup(trackId: String) async -> (xml: String?, sawOK: Bool) {
        let cleanId = trackId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanId.isEmpty, cleanId.allSatisfy({ $0.isNumber }), let url = makeURL(monochromePaxsenixLyricsURL, query: [("id", cleanId)]) else {
            return (nil, false)
        }
        guard let res = try? await get(url, timeout: 6), res.ok, !res.text.isEmpty else { return (nil, false) }
        if let xml = extractMonochromeTtmlXml(res.text, res.json), isValidMonochromeTtml(xml) {
            return (xml, true)
        }
        if let xml = LyricsParser.extractTtmlXml(res.text, res.json), isValidMonochromeTtml(xml) {
            return (xml, true)
        }
        return (nil, true)
    }

    /// Resolves a manual or automatic Monochrome query through LyricsPlus song search.
    private static func monochromeSonglistResults(query: String) async -> [MonochromeCatalogTrack] {
        let encodedQuery = encodeMonochromeQueryValue(query)
        for base in monochromeTTMLBaseURLs {
            guard let url = URL(string: "\(base)/v1/songlist/search?q=\(encodedQuery)") else { continue }
            guard let res = try? await get(url, timeout: 7, headers: monochromeRequestHeaders), res.ok, !res.text.isEmpty else { continue }
            let json: Any?
            if let parsedJSON = res.json {
                json = parsedJSON
            } else if let data = res.text.data(using: .utf8) {
                json = try? JSONSerialization.jsonObject(with: data, options: [])
            } else {
                json = nil
            }
            let tracks = monochromeCatalogTracks(from: json)
            if !tracks.isEmpty { return tracks }
        }
        return []
    }

    /// True when TTML carries a vocalist agent on at least one paragraph or span.
    private static func monochromeTtmlHasAgent(_ ttml: String) -> Bool {
        regexGroups(#"<(?:p|span)\b[^>]*\b(?:[\w-]+:)?agent\s*="#, in: ttml, options: [.caseInsensitive]).first != nil
    }

    /// Picks the best LyricsPlus songlist result for a free-text search query.
    private static func monochromeBestSonglistMatch(
        in tracks: [MonochromeCatalogTrack],
        query: String,
        durationSec: Double
    ) -> MonochromeCatalogTrack? {
        guard !tracks.isEmpty else { return nil }
        let queryTitle = LyricsQueryNormalizer.cleanTitle(query)
        let variants = Set(LyricsQueryNormalizer.titleVariants(queryTitle).map { monochromeNormalized($0) })
        let rawQuery = monochromeNormalized(query)
        var matches = tracks.filter { track in
            let cleanTitle = monochromeNormalized(LyricsText.cleanTrackTitle(track.title))
            return variants.contains(cleanTitle) || cleanTitle == rawQuery
        }
        if matches.isEmpty, !queryTitle.isEmpty {
            matches = tracks.filter { LyricsText.scoreTitleMatch($0.title, queryTitle) >= 80 }
        }
        guard !matches.isEmpty else { return tracks.first }
        guard durationSec.isFinite, durationSec > 0 else { return matches.first }
        var best = matches[0]
        var bestDiff = monochromeDurationDiff(best.durationSec, durationSec)
        for track in matches.dropFirst() {
            let diff = monochromeDurationDiff(track.durationSec, durationSec)
            if diff < bestDiff {
                best = track
                bestDiff = diff
            }
        }
        return best
    }

    /// Fetches Monochrome lyrics for one track. It tries LyricsPlus /v2/lyrics/get
    /// with Monochrome Origin headers first, so syllable timing and vocalist agents
    /// stay intact. When /v2 has no vocalist agent data, it tries /v1/raw/get for
    /// the untouched Apple Music TTML. If that also fails, it resolves the Apple
    /// Music track ID and tries Paxsenix raw TTML. It tries the primary query first,
    /// then numeral and full-artist fallbacks.
    private static func monochromeLookup(
        pairs: [LyricsQueryNormalizer.TrackQuery],
        album: String?,
        durationSec: Double,
        preferredTrackId: String? = nil
    ) async -> (xml: String?, query: LyricsQueryNormalizer.TrackQuery?, trackId: String?, sawOK: Bool) {
        guard !pairs.isEmpty else { return (nil, nil, nil, false) }
        var sawOK = false
        let preferred = preferredTrackId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let validPreferredId: String? = (!preferred.isEmpty && preferred.allSatisfy({ $0.isNumber })) ? preferred : nil

        for pair in pairs {
            var fallbackXml: String? = nil
            for base in monochromeTTMLBaseURLs {
                var needsRawFallback = false
                // The primary /v2 request leaves out duration, so small local file
                // length differences still match. Retry with duration only if empty.
                for includeDuration in [false, true] {
                    guard let url = monochromeLyricsURL(
                        base: base,
                        path: monochromeTTMLPath,
                        includeDuration: includeDuration,
                        title: pair.title,
                        artist: pair.artist,
                        album: album,
                        durationSec: durationSec
                    ), let res = try? await get(url, timeout: 7, headers: monochromeRequestHeaders), res.ok, !res.text.isEmpty else { continue }
                    sawOK = true
                    if let payload = LyricsParser.parseMonochromeLyricsResponse(res.text, res.json), isValidMonochromeTtml(payload.ttml) {
                        if payload.isRawTtml || monochromeTtmlHasAgent(payload.ttml) {
                            return (payload.ttml, pair, validPreferredId, sawOK)
                        }
                        fallbackXml = payload.ttml
                        needsRawFallback = true
                        break
                    }
                    if let xml = extractMonochromeTtmlXml(res.text, res.json), isValidMonochromeTtml(xml) {
                        if monochromeTtmlHasAgent(xml) {
                            return (xml, pair, validPreferredId, sawOK)
                        }
                        fallbackXml = xml
                        needsRawFallback = true
                        break
                    }
                }
                if needsRawFallback,
                   let rawURL = monochromeLyricsURL(
                       base: base,
                       path: monochromeRawPath,
                       source: monochromeRawSource,
                       title: pair.title,
                       artist: pair.artist,
                       album: album,
                       durationSec: durationSec
                   ),
                   let rawRes = try? await get(rawURL, timeout: 7, headers: monochromeRequestHeaders), rawRes.ok, !rawRes.text.isEmpty {
                    sawOK = true
                    if let rawPayload = LyricsParser.parseMonochromeLyricsResponse(rawRes.text, rawRes.json), isValidMonochromeTtml(rawPayload.ttml) {
                        if monochromeTtmlHasAgent(rawPayload.ttml) {
                            return (rawPayload.ttml, pair, validPreferredId, sawOK)
                        }
                        fallbackXml = rawPayload.ttml
                    } else if let rawXml = extractMonochromeTtmlXml(rawRes.text, rawRes.json), isValidMonochromeTtml(rawXml) {
                        if monochromeTtmlHasAgent(rawXml) {
                            return (rawXml, pair, validPreferredId, sawOK)
                        }
                        fallbackXml = rawXml
                    }
                }
            }
            if let fallbackXml {
                return (fallbackXml, pair, validPreferredId, sawOK)
            }

            let trackId: String?
            if let validPreferredId {
                trackId = validPreferredId
            } else {
                trackId = await monochromeResolveTrackId(
                    title: pair.title,
                    artist: pair.artist,
                    durationSec: durationSec
                )
            }
            if let trackId {
                let pax = await monochromePaxsenixLookup(trackId: trackId)
                if pax.sawOK { sawOK = true }
                if let xml = pax.xml {
                    return (xml, pair, trackId, true)
                }
            }
        }
        return (nil, nil, nil, sawOK)
    }

    /// Fetches and caches raw Apple TTML on the Monochrome result card.
    static func queryMonochromeLyrics(
        cleanTitle: String,
        cleanArtist: String,
        album: String?,
        durationSec: Double,
        displayTitle: String? = nil,
        customQuery: String? = nil,
        isManualQuery: Bool,
        appleTrackId: String? = nil,
        failureTracker: OnlineFailureTracker? = nil
    ) async -> [OnlineCandidate] {
        let rawQuery = customQuery?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let manualParsed = rawQuery.isEmpty ? nil : LyricsQueryNormalizer.parseTitleArtist(rawQuery)
        let shownTitle = manualParsed?.title ?? displayTitle ?? cleanTitle
        var lookupAlbum = album?.trimmingCharacters(in: .whitespacesAndNewlines)
        var lookupDuration = durationSec
        var pairs: [LyricsQueryNormalizer.TrackQuery] = []

        if !rawQuery.isEmpty {
            let songlist = await monochromeSonglistResults(query: rawQuery)
            let catalog: MonochromeCatalogTrack? = manualParsed.map {
                monochromeBestMatch(in: songlist, title: $0.title, artist: $0.artist, durationSec: lookupDuration)
            } ?? monochromeBestSonglistMatch(in: songlist, query: rawQuery, durationSec: lookupDuration)
            if let catalog {
                pairs = LyricsQueryNormalizer.queryPairs(title: catalog.title, artist: catalog.primaryArtist)
                if let catalogAlbum = catalog.album, !catalogAlbum.isEmpty { lookupAlbum = catalogAlbum }
                if let catalogDuration = catalog.durationSec, catalogDuration.isFinite, catalogDuration > 0 {
                    lookupDuration = catalogDuration
                }
            } else if let parsed = manualParsed {
                pairs = LyricsQueryNormalizer.queryPairs(title: parsed.title, artist: parsed.artist)
            } else {
                pairs = LyricsQueryNormalizer.queryPairs(title: rawQuery, artist: cleanArtist)
            }
        } else {
            pairs = LyricsQueryNormalizer.queryPairs(title: cleanTitle, artist: cleanArtist)
        }

        guard !pairs.isEmpty else {
            failureTracker?.fail("Monochrome")
            return []
        }
        let result = await monochromeLookup(pairs: pairs, album: lookupAlbum, durationSec: lookupDuration, preferredTrackId: appleTrackId)
        guard let xml = result.xml, let matched = result.query else {
            if result.sawOK {
                failureTracker?.succeed("Monochrome")
            } else {
                failureTracker?.fail("Monochrome")
            }
            return []
        }
        failureTracker?.succeed("Monochrome")
        let matchedDuration = lookupDuration.isFinite && lookupDuration > 0 ? lookupDuration : nil
        return [monochromeCandidate(
            matchedTitle: matched.title,
            matchedArtist: matched.artist,
            album: lookupAlbum,
            matchedDurationSec: matchedDuration,
            displayTitle: shownTitle,
            targetDurationSec: durationSec,
            isManualQuery: isManualQuery,
            inlineTtml: xml,
            trackId: result.trackId
        )]
    }

    /// Fetches the raw Apple TTML for a Monochrome card that has no cached XML.
    static func fetchMonochromeTtmlXml(
        candidate: OnlineCandidate,
        trackTitle: String,
        trackArtist: String,
        trackDuration: Double?
    ) async -> String? {
        let titleSource = candidate.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? trackTitle : candidate.title
        let artistSource = trackArtist.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? (candidate.artists.first ?? "") : trackArtist
        let pairs = LyricsQueryNormalizer.queryPairs(title: titleSource, artist: artistSource)
        let albumValue = candidate.album?.trimmingCharacters(in: .whitespacesAndNewlines)
        let durationValue = candidate.duration ?? trackDuration ?? 0
        let result = await monochromeLookup(pairs: pairs, album: albumValue, durationSec: durationValue, preferredTrackId: candidate.platformId)
        return result.xml
    }

    // MARK: LRCLIB

    static func queryLrclibBackup(
        cleanTitle: String,
        cleanArtist: String,
        durationSec: Double,
        customQuery: String?,
        failureTracker: OnlineFailureTracker? = nil
    ) async -> [OnlineCandidate] {
        var candidates: [OnlineCandidate] = []
        var seenIds = Set<Int>()
        let cq = customQuery?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let manualParts = cq.isEmpty ? nil : LyricsQueryNormalizer.parseTitleArtist(cq)
        let targetTitle = manualParts?.title ?? LyricsQueryNormalizer.cleanTitle(cleanTitle)
        let targetArtistFull = manualParts?.artist ?? LyricsQueryNormalizer.cleanArtistFull(cleanArtist)
        let targetTitles = LyricsQueryNormalizer.titleVariants(targetTitle)
        let targetArtists = LyricsQueryNormalizer.artistVariants(targetArtistFull)
        let targetPairs = LyricsQueryNormalizer.queryPairs(title: targetTitle, artist: targetArtistFull)

        func process(_ item: LrclibItem) {
            if seenIds.contains(item.id) { return }
            let title = (item.trackName ?? item.name ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let artist = (item.artistName ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if title.isEmpty || artist.isEmpty { return }
            let artistOK = targetArtists.contains { LyricsText.scoreArtistMatch(artist, $0) >= 80 }
            let titleOK = targetTitles.contains { LyricsText.scoreTitleMatch(title, $0) >= 80 }
            if !artistOK || !titleOK { return }
            seenIds.insert(item.id)

            let ttmlFromWordSync = (item.hasWordSync == true && item.lyricsfile != nil) ? LyricsParser.convertLrclibLyricsfileToTtml(item.lyricsfile ?? "") : nil
            let syncedLrc = (item.syncedLyrics ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let plainText = (item.plainLyrics ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let hasSyncedLrc = !syncedLrc.isEmpty
            let hasPlain = !plainText.isEmpty

            if ttmlFromWordSync == nil && !hasSyncedLrc && !hasPlain { return }

            let payloadText = ttmlFromWordSync ?? (hasSyncedLrc ? syncedLrc : plainText)
            let maskedCount = LyricsText.countMaskedProfanity(payloadText)
            let isCleanTagged = regexGroups(#"\b(?:clean|radio\s+edit|edited|censored)\b"#, in: "\(title) \(item.albumName ?? "")", options: [.caseInsensitive]).first != nil
            let isCensoredOrCleaned = maskedCount > 0 || isCleanTagged

            let isSynced = hasSyncedLrc || ttmlFromWordSync != nil
            let baseScore = isSynced ? 250 : 100
            let score = baseScore + (isCensoredOrCleaned ? -1000 : 0)

            let candidate = OnlineCandidate(
                id: "lrclib:\(item.id)",
                source: .lrclib,
                platformId: String(item.id),
                rawLyricFile: "lrclib-\(item.id).\(isSynced ? "lrc" : "txt")",
                title: title,
                artists: [artist],
                album: item.albumName?.trimmingCharacters(in: .whitespacesAndNewlines),
                duration: item.duration != nil ? (item.duration ?? 0).rounded() : nil,
                durationDiffSec: durationSec > 0 && item.duration != nil ? abs((item.duration ?? 0).rounded() - durationSec) : nil,
                matchType: cq.isEmpty ? "title+artist" : "query",
                isExplicit: false,
                trackExplicitness: isCensoredOrCleaned ? "cleaned" : nil,
                hasWordSync: false,
                isSynced: isSynced,
                score: score,
                inlineTtml: hasSyncedLrc ? nil : ttmlFromWordSync,
                inlineLrcOrPlain: hasSyncedLrc ? syncedLrc : (ttmlFromWordSync != nil ? nil : plainText)
            )
            candidates.append(candidate)
        }

        var sawOKResponse = false
        if !cq.isEmpty {
            let queryVariants: [String]
            if manualParts != nil {
                queryVariants = targetPairs.map { "\($0.title) \($0.artist)" }
            } else {
                queryVariants = LyricsQueryNormalizer.searchQueryVariants(cq)
            }
            for qText in queryVariants {
                guard let url = makeURL(lrclibSearchURL, query: [("q", qText)]) else { continue }
                if let res = try? await get(url), res.ok {
                    sawOKResponse = true
                    for item in lrclibItems(fromJSON: res.json) { process(item) }
                    if !candidates.isEmpty { break }
                }
            }
            if sawOKResponse {
                failureTracker?.succeed("LRCLIB")
            } else {
                failureTracker?.fail("LRCLIB")
            }
            return candidates
        }

        // Auto lookup: primary title/artist first, then numeral and full-artist fallbacks.
        for pair in targetPairs {
            var query: [(String, String)] = [("track_name", pair.title), ("artist_name", pair.artist)]
            if durationSec > 0 { query.append(("duration", String(Int(durationSec.rounded())))) }
            guard let url = makeURL(lrclibGetURL, query: query) else { continue }
            if let res = try? await get(url), res.ok {
                sawOKResponse = true
                for item in lrclibItems(fromJSON: res.json) { process(item) }
                if !candidates.isEmpty { break }
            }
        }

        if candidates.isEmpty {
            for pair in targetPairs {
                let q = [pair.title, pair.artist].filter { !$0.isEmpty }.joined(separator: " ")
                guard !q.isEmpty, let url = makeURL(lrclibSearchURL, query: [("q", q)]) else { continue }
                if let res = try? await get(url), res.ok {
                    sawOKResponse = true
                    for item in lrclibItems(fromJSON: res.json) { process(item) }
                    if !candidates.isEmpty { break }
                }
            }
        }
        if sawOKResponse {
            failureTracker?.succeed("LRCLIB")
        } else {
            failureTracker?.fail("LRCLIB")
        }
        return candidates
    }
}
