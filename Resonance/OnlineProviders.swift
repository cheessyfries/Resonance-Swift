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

    // MARK: Monochrome (LyricsPlus)

    static let monochromeBaseURLs = [
        "https://lyricsplus.binimum.org",
        "https://lyricsplus.prjktla.my.id"
    ]
    static let monochromeTTMLPath = "/v1/ttml/get"
    static let monochromeFallbackPath = "/v2/lyrics/get"
    static let monochromeSourceList = "apple,lyricsplus"

    /// Percent-encodes one query value. Spaces become %20, and & and + are escaped.
    static func encodeMonochromeQueryValue(_ value: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
    }

    static func monochromeLyricsURL(base: String, path: String, title: String, artist: String, album: String?, durationSec: Double) -> URL? {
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
        if durationSec.isFinite && durationSec > 0 {
            parts.append("duration=\(Int(durationSec.rounded()))")
        }
        parts.append("source=\(encodeMonochromeQueryValue(monochromeSourceList))")
        return URL(string: "\(base)\(path)?\(parts.joined(separator: "&"))")
    }

    /// Extracts TTML XML from a raw XML body or a JSON body with a `ttml` or
    /// `lyrics` string, including strings nested deeper in the JSON.
    static func extractMonochromeTtmlXml(_ rawText: String, _ data: Any?) -> String? {
        let trimmed = rawText.replacingOccurrences(of: "\u{FEFF}", with: "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let lower = trimmed.lowercased()
        if lower.hasPrefix("<?xml") || lower.contains("<tt") {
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
        let lower = trimmed.lowercased()
        if lower.hasPrefix("<?xml") || lower.contains("<tt") { return trimmed }
        return nil
    }

    private static func monochromeCandidate(
        response res: HTTPTextResponse,
        cleanTitle: String,
        cleanArtist: String,
        album: String?,
        durationSec: Double,
        isManualQuery: Bool
    ) -> OnlineCandidate? {
        let ttml: String
        var payload: MonochromeLyricsPayload?
        if let xml = extractMonochromeTtmlXml(res.text, res.json) {
            ttml = xml
        } else if let parsedPayload = LyricsParser.parseMonochromeLyricsResponse(res.text, res.json) {
            ttml = parsedPayload.ttml
            payload = parsedPayload
        } else {
            return nil
        }
        guard !ttml.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        let parsed = LyricsParser.detectAndParseLyrics(ttml, audioDurationSec: durationSec > 0 ? durationSec : nil)
        guard let synced = parsed.syncedLyrics, !synced.isEmpty else { return nil }

        let hasSpanWords = regexGroups(#"<span\b[^>]*\bbegin\s*="#, in: ttml, options: [.caseInsensitive]).first != nil
        let hasWordSync = (payload?.hasWordSync ?? false) || hasSpanWords || synced.contains { !($0.words ?? []).isEmpty }
        let displayTitle = (payload?.title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let displayArtist = (payload?.artist ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let displayAlbum = (payload?.album ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedTitle = displayTitle.isEmpty ? cleanTitle : displayTitle
        let resolvedArtist = displayArtist.isEmpty ? cleanArtist : displayArtist
        let resolvedAlbum = displayAlbum.isEmpty ? album : displayAlbum
        let metadataDuration = payload?.durationSec
        let candidateDuration: Double? = durationSec > 0 ? durationSec : metadataDuration
        let durationDiff: Double? = (durationSec > 0 && (metadataDuration ?? 0) > 0) ? abs((metadataDuration ?? 0) - durationSec) : nil

        let sourceName = (payload?.source ?? (payload?.isRawTtml == true ? "TTML" : "Apple")).trimmingCharacters(in: .whitespacesAndNewlines)
        let isAppleTtml = payload.map { $0.isRawTtml || (($0.source ?? "").lowercased() == "apple") } ?? true

        let slugBase = "\(sourceName.lowercased()) \(resolvedTitle) \(resolvedArtist)"
        var hash: UInt64 = 1469598103934665603
        for byte in slugBase.lowercased().utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 1099511628211
        }
        let hashTag = String(hash, radix: 16)
        let slugRaw = slugBase.lowercased().replacingOccurrences(of: #"[^a-z0-9]+"#, with: "-", options: .regularExpression)
        let slug = String(slugRaw.trimmingCharacters(in: CharacterSet(charactersIn: "-")).prefix(48))
        let durationTag = durationSec > 0 ? "\(Int(durationSec.rounded()))-" : ""
        let rawFile = "monochrome-\(durationTag)\(hashTag)-\(slug.isEmpty ? "lyrics" : slug).ttml"

        return OnlineCandidate(
            id: "monochrome:\(rawFile)",
            source: .monochrome,
            platformId: payload?.sourceUrl,
            rawLyricFile: rawFile,
            title: resolvedTitle,
            artists: [resolvedArtist],
            album: resolvedAlbum,
            duration: candidateDuration,
            durationDiffSec: durationDiff,
            matchType: isManualQuery ? "query" : "title+artist",
            isExplicit: false,
            trackExplicitness: nil,
            hasWordSync: hasWordSync,
            isSynced: true,
            score: hasWordSync ? 600 : 450,
            inlineTtml: ttml,
            inlineLrcOrPlain: nil,
            ttmlBadge: isAppleTtml ? "Apple / TTML" : nil
        )
    }

    /// Queries Monochrome's LyricsPlus backend for Apple Music TTML. It tries the
    /// primary base URL, then the fallback base URL, then /v2/lyrics/get.
    static func queryMonochromeLyrics(
        cleanTitle: String,
        cleanArtist: String,
        album: String?,
        durationSec: Double,
        isManualQuery: Bool,
        failureTracker: OnlineFailureTracker? = nil
    ) async -> [OnlineCandidate] {
        let titleValue = cleanTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        let artistValue = cleanArtist.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !titleValue.isEmpty || !artistValue.isEmpty else {
            failureTracker?.fail("Monochrome")
            return []
        }
        let paths = [monochromeTTMLPath, monochromeFallbackPath]
        var sawOKResponse = false
        for path in paths {
            for base in monochromeBaseURLs {
                guard let url = monochromeLyricsURL(base: base, path: path, title: cleanTitle, artist: cleanArtist, album: album, durationSec: durationSec) else { continue }
                guard let res = try? await get(url), res.ok, !res.text.isEmpty else { continue }
                sawOKResponse = true
                if let candidate = monochromeCandidate(
                    response: res,
                    cleanTitle: cleanTitle,
                    cleanArtist: cleanArtist,
                    album: album,
                    durationSec: durationSec,
                    isManualQuery: isManualQuery
                ) {
                    failureTracker?.succeed("Monochrome")
                    return [candidate]
                }
            }
        }
        if sawOKResponse {
            failureTracker?.succeed("Monochrome")
        } else {
            failureTracker?.fail("Monochrome")
        }
        return []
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

        func process(_ item: LrclibItem) {
            if seenIds.contains(item.id) { return }
            let title = (item.trackName ?? item.name ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let artist = (item.artistName ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if title.isEmpty || artist.isEmpty { return }
            if LyricsText.scoreArtistMatch(artist, cleanArtist) < 80 { return }
            if LyricsText.scoreTitleMatch(title, cleanTitle) < 80 { return }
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

        if !cq.isEmpty {
            if let url = makeURL(lrclibSearchURL, query: [("q", cq)]), let res = try? await get(url), res.ok {
                failureTracker?.succeed("LRCLIB")
                for item in lrclibItems(fromJSON: res.json) { process(item) }
            } else {
                failureTracker?.fail("LRCLIB")
            }
            return candidates
        }

        var sawOKResponse = false
        if !cleanTitle.isEmpty && !cleanArtist.isEmpty {
            var query: [(String, String)] = [("track_name", cleanTitle), ("artist_name", cleanArtist)]
            if durationSec > 0 { query.append(("duration", String(Int(durationSec.rounded())))) }
            if let url = makeURL(lrclibGetURL, query: query), let res = try? await get(url), res.ok {
                sawOKResponse = true
                let list = lrclibItems(fromJSON: res.json)
                if let first = list.first { process(first) }
            }
        }

        let q = [cleanTitle, cleanArtist].filter { !$0.isEmpty }.joined(separator: " ")
        if !q.isEmpty, let url = makeURL(lrclibSearchURL, query: [("q", q)]), let res = try? await get(url), res.ok {
            sawOKResponse = true
            for item in lrclibItems(fromJSON: res.json) { process(item) }
        }
        if sawOKResponse {
            failureTracker?.succeed("LRCLIB")
        } else {
            failureTracker?.fail("LRCLIB")
        }
        return candidates
    }
}
