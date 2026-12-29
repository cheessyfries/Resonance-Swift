import Foundation

// MARK: - Ranking, search pipeline, and permanent lyrics caching

extension OnlineLyricsAPI {

    static func candidateRankTier(_ c: OnlineCandidate) -> Int {
        let isCleaned = c.trackExplicitness == "cleaned"
        let isExplicit = c.isExplicit || c.trackExplicitness == "explicit"
        let isAppleTtmlSource = c.source == .paxsenix || c.source == .betterlyrics || c.source == .monochrome

        if isAppleTtmlSource {
            if isCleaned {
                return c.hasWordSync ? 2500 : (c.isSynced ? 2200 : 2000)
            }
            if isExplicit && c.hasWordSync { return 7000 }
            if isExplicit && c.isSynced { return 6000 }
            if isExplicit { return 5500 }
            if c.hasWordSync { return 5000 }
            if c.isSynced { return 4000 }
            return 3000
        }

        if c.source == .lrclib {
            if isCleaned { return c.isSynced ? 200 : 100 }
            return c.isSynced ? 1000 : 500
        }
        return 0
    }

    static func compareCandidates(_ a: OnlineCandidate, _ b: OnlineCandidate) -> Bool {
        let aMonochromeTTML = a.source == .monochrome && (a.inlineTtml.map { isValidMonochromeTtml($0) } ?? false)
        let bMonochromeTTML = b.source == .monochrome && (b.inlineTtml.map { isValidMonochromeTtml($0) } ?? false)
        if aMonochromeTTML != bMonochromeTTML { return bMonochromeTTML }

        let aExplicit = a.isExplicitCandidate ? 1 : 0
        let bExplicit = b.isExplicitCandidate ? 1 : 0
        if bExplicit != aExplicit { return (bExplicit - aExplicit) < 0 }

        let tierA = candidateRankTier(a)
        let tierB = candidateRankTier(b)
        if tierB != tierA { return (tierB - tierA) < 0 }

        if b.score != a.score { return (b.score - a.score) < 0 }

        let sourceOrder: (OnlineSource) -> Int = { s in
            switch s {
            case .paxsenix: return 3
            case .betterlyrics: return 2
            case .monochrome: return 1
            case .lrclib: return 0
            }
        }
        let srcDiff = sourceOrder(b.source) - sourceOrder(a.source)
        if srcDiff != 0 { return srcDiff < 0 }

        let diffA = a.durationDiffSec ?? 999
        let diffB = b.durationDiffSec ?? 999
        return diffA < diffB
    }

    static func searchOnlineTtmlMatches(
        title: String,
        artist: String,
        album: String? = nil,
        duration: Double = 0,
        customQuery: String? = nil,
        forceRefresh: Bool = false,
        includeAlternatives: Bool = true,
        appleTrackId: String? = nil,
        onStatus: ((String) -> Void)? = nil
    ) async -> OnlineSearchResult {
        let durationSec = (duration.isFinite && duration > 0) ? duration.rounded() : 0
        let cleanTitle = LyricsText.cleanTrackTitle(title)
        let cleanArtist = LyricsText.cleanArtistName(artist)
        let fullArtist = LyricsQueryNormalizer.cleanArtistFull(artist)
        let trimmedQuery = customQuery?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let isManualQuery = !trimmedQuery.isEmpty
        let allowInstrumental = regexGroups(#"\binstrumental\b"#, in: title, options: [.caseInsensitive]).first != nil
            || regexGroups(#"\binstrumental\b"#, in: customQuery ?? "", options: [.caseInsensitive]).first != nil

        onStatus?("Searching Monochrome, Paxsenix, BetterLyrics & LRCLIB...")

        let failureTracker = OnlineFailureTracker()
        var itunesTracks = await resolveAppleMusicTracks(
            cleanTitle: cleanTitle,
            cleanArtist: cleanArtist,
            customQuery: customQuery,
            allowInstrumental: allowInstrumental,
            targetDurationSec: durationSec,
            failureTracker: failureTracker
        )

        if let appleTrackId, regexGroups(#"^\d+$"#, in: appleTrackId).first != nil, let numId = Int(appleTrackId) {
            if !itunesTracks.contains(where: { $0.trackId == numId }) {
                itunesTracks.insert(ItunesTrack(
                    trackId: numId,
                    trackName: title.isEmpty ? cleanTitle : title,
                    artistName: artist.isEmpty ? cleanArtist : artist,
                    collectionName: album,
                    trackTimeMillis: durationSec > 0 ? durationSec * 1000 : nil,
                    trackExplicitness: "explicit",
                    explicit: true
                ), at: 0)
            }
        }

        async let paxTask = queryPaxsenixTracks(tracks: itunesTracks, targetDurationSec: durationSec, cleanTitle: cleanTitle, cleanArtist: cleanArtist, isManualQuery: isManualQuery, failureTracker: failureTracker)
        async let blTask = queryBetterLyricsTracks(tracks: itunesTracks, targetDurationSec: durationSec, cleanTitle: cleanTitle, cleanArtist: cleanArtist, isManualQuery: isManualQuery, failureTracker: failureTracker)
        async let monochromeTask = queryMonochromeLyrics(cleanTitle: cleanTitle, cleanArtist: artist, album: album, durationSec: durationSec, displayTitle: title, customQuery: customQuery, isManualQuery: isManualQuery, appleTrackId: appleTrackId, failureTracker: failureTracker)
        async let lrclibTask = queryLrclibBackup(cleanTitle: cleanTitle, cleanArtist: artist, durationSec: durationSec, customQuery: customQuery, failureTracker: failureTracker)
        let (paxCandidates, blCandidates, monochromeCandidates, lrclibCandidates) = await (paxTask, blTask, monochromeTask, lrclibTask)

        let manualTarget = trimmedQuery.isEmpty ? nil : LyricsQueryNormalizer.parseTitleArtist(trimmedQuery)
        let gateTitle = manualTarget?.title ?? cleanTitle
        let gateArtist = manualTarget?.artist ?? (fullArtist.isEmpty ? cleanArtist : fullArtist)
        let gateTitles = LyricsQueryNormalizer.titleVariants(gateTitle)
        let gateArtists = LyricsQueryNormalizer.artistVariants(gateArtist)

        func passesStrictGate(_ m: OnlineCandidate) -> Bool {
            if !allowInstrumental && isInstrumentalTitle(m.title) { return false }
            let titleOK = gateTitles.contains { LyricsText.scoreTitleMatch(m.title, $0) >= 80 }
            if !titleOK { return false }
            let artistScore: Int
            if m.artists.isEmpty {
                artistScore = 80
            } else {
                artistScore = m.artists.map { candidateArtist in
                    gateArtists.map { LyricsText.scoreArtistMatch(candidateArtist, $0) }.max() ?? 0
                }.max() ?? 0
            }
            if artistScore < 80 { return false }
            return true
        }

        let paxsenixMatches = paxCandidates.filter(passesStrictGate)
        let betterLyricsMatches = blCandidates.filter(passesStrictGate)
        let monochromeMatches = monochromeCandidates.filter(passesStrictGate)
        let lrclibMatches = lrclibCandidates.filter(passesStrictGate)

        let appleMatches = (paxsenixMatches + betterLyricsMatches + monochromeMatches).sorted(by: compareCandidates)
        let sortedLrclibMatches = lrclibMatches.sorted(by: compareCandidates)
        let allMatches = deduplicateCandidates(appleMatches + sortedLrclibMatches)

        let paxCount = allMatches.filter { $0.source == .paxsenix }.count
        let blCount = allMatches.filter { $0.source == .betterlyrics }.count
        let monoCount = allMatches.filter { $0.source == .monochrome }.count
        let lrclibCount = allMatches.filter { $0.source == .lrclib }.count
        let topCandidate = allMatches.first

        let topFormat: String
        if topCandidate?.source == .lrclib {
            topFormat = (topCandidate?.isSynced ?? false) ? "Line / LRC" : "Plain"
        } else if topCandidate?.hasWordSync == true {
            topFormat = "Word TTML"
        } else if topCandidate?.isSynced == true {
            topFormat = "Line TTML"
        } else {
            topFormat = "Plain"
        }
        _ = includeAlternatives
        _ = forceRefresh

        let failed = failureTracker.failedSources
        let allSourcesFailed = (failed.contains("Paxsenix") && failed.contains("BetterLyrics") && failed.contains("Monochrome") && failed.contains("LRCLIB"))
            || (failed.contains("iTunes") && failed.contains("Monochrome") && failed.contains("LRCLIB"))

        let summary: String
        let status: String
        if !allMatches.isEmpty {
            var s = "Paxsenix: \(paxCount) • BetterLyrics: \(blCount) • Monochrome: \(monoCount) • LRCLIB: \(lrclibCount)"
            if let top = topCandidate {
                s += " (Top: \(top.sourceLabel) - \(topFormat))"
            }
            summary = s
            status = "ok"
        } else if allSourcesFailed {
            summary = "All lyrics sources failed. Check your connection and try again."
            status = "error"
        } else {
            summary = "No lyrics found"
            status = "empty"
        }
        onStatus?(summary)

        let errors: [String]
        if allMatches.isEmpty && allSourcesFailed {
            errors = failed.map { "\($0) request failed" }
        } else {
            errors = []
        }

        return OnlineSearchResult(
            status: status,
            matches: allMatches,
            statusMessage: summary,
            errors: errors,
            failedSources: failed
        )
    }

    /// Removes identical results returned by more than one source, keeping the best ranked one.
    static func deduplicateCandidates(_ candidates: [OnlineCandidate]) -> [OnlineCandidate] {
        var seen = Set<String>()
        var result: [OnlineCandidate] = []
        for candidate in candidates {
            let titleKey = LyricsText.normalizeQuery(LyricsText.cleanTrackTitle(candidate.title), stripBrackets: true)
            let artistKey = candidate.artists
                .map { LyricsText.normalizeQuery(LyricsText.cleanArtistName($0), stripBrackets: true) }
                .filter { !$0.isEmpty }
                .joined(separator: ",")
            let durationKey: String
            if let duration = candidate.duration, duration.isFinite, duration > 0 {
                durationKey = String(Int(duration.rounded()))
            } else {
                durationKey = "na"
            }
            let key = "\(titleKey)|\(artistKey)|\(durationKey)|\(candidate.isSynced ? "synced" : "plain")"
            if seen.insert(key).inserted {
                result.append(candidate)
            }
        }
        return result
    }

    static func fetchAndParseOnlineLyrics(
        candidate: OnlineCandidate,
        trackTitle: String,
        trackArtist: String,
        trackDuration: Double?,
        forceRefresh: Bool = false
    ) async -> OnlineFetchResult {
        let cacheId = candidate.rawLyricFile.isEmpty ? candidate.id : candidate.rawLyricFile
        let fileCacheKey = LyricsCache.shared.fileKey(cacheId)
        let trackCacheKey = LyricsCache.shared.trackKey(title: trackTitle, artist: trackArtist, durationSec: trackDuration)

        var textToParse = candidate.inlineTtml ?? candidate.inlineLrcOrPlain
        var fromCache = false

        if textToParse == nil || forceRefresh {
            if let cached = LyricsCache.shared.get(fileCacheKey), !cached.lyricsText.isEmpty {
                textToParse = cached.lyricsText
                fromCache = true
            }
        }

        if textToParse == nil, candidate.source == .monochrome {
            textToParse = await fetchMonochromeTtmlXml(
                candidate: candidate,
                trackTitle: trackTitle,
                trackArtist: trackArtist,
                trackDuration: trackDuration
            )
            fromCache = false
        }

        guard let text = textToParse, !text.isEmpty else {
            let detail = "No lyrics text available for \(cacheId)."
            return OnlineFetchResult(status: "error", lyricsRaw: nil, syncedLyrics: nil, lyricsFormat: nil, rawLyricFile: cacheId, fromCache: false, message: detail, errorDetail: detail)
        }

        let parsed = LyricsParser.detectAndParseLyrics(text, audioDurationSec: trackDuration)
        guard let lyricsRaw = parsed.lyricsRaw, !lyricsRaw.isEmpty else {
            let detail = "Parser returned no lyric lines for \(cacheId)."
            return OnlineFetchResult(status: "error", lyricsRaw: nil, syncedLyrics: nil, lyricsFormat: nil, rawLyricFile: cacheId, fromCache: false, message: detail, errorDetail: detail)
        }

        let record = CachedLyricsRecord(
            rawLyricFile: cacheId,
            lyricsText: text,
            source: candidate.source,
            hasWordSync: candidate.hasWordSync,
            cachedAt: Date().timeIntervalSince1970 * 1000
        )
        LyricsCache.shared.set(fileCacheKey, record)
        LyricsCache.shared.set(trackCacheKey, record)

        let sourceLabel: String
        switch candidate.source {
        case .paxsenix: sourceLabel = "Apple Music TTML (Paxsenix)"
        case .betterlyrics: sourceLabel = "Apple Music TTML (BetterLyrics)"
        case .monochrome: sourceLabel = "Monochrome TTML"
        case .lrclib: sourceLabel = (parsed.syncedLyrics?.isEmpty == false) ? "LRCLIB synced lyrics" : "LRCLIB plain lyrics"
        }

        let message: String
        if let synced = parsed.syncedLyrics, !synced.isEmpty {
            message = "Loaded \(sourceLabel) (\(synced.count) lines)\(fromCache ? " from cache" : "")."
        } else {
            message = "Loaded \(sourceLabel)\(fromCache ? " from cache" : "")."
        }

        return OnlineFetchResult(
            status: "found",
            lyricsRaw: lyricsRaw,
            syncedLyrics: parsed.syncedLyrics,
            lyricsFormat: parsed.format,
            rawLyricFile: cacheId,
            fromCache: fromCache,
            message: message,
            errorDetail: nil
        )
    }

    static func loadCachedOfflineTrackTtml(title: String, artist: String, duration: Double?) -> OnlineFetchResult? {
        let key = LyricsCache.shared.trackKey(title: title, artist: artist, durationSec: duration)
        guard let cached = LyricsCache.shared.get(key), !cached.lyricsText.isEmpty else { return nil }
        let parsed = LyricsParser.detectAndParseLyrics(cached.lyricsText, audioDurationSec: duration)
        guard let raw = parsed.lyricsRaw, !raw.isEmpty else { return nil }
        return OnlineFetchResult(
            status: "found",
            lyricsRaw: raw,
            syncedLyrics: parsed.syncedLyrics,
            lyricsFormat: parsed.format,
            rawLyricFile: cached.rawLyricFile,
            fromCache: true,
            message: "Loaded cached synced lyrics.",
            errorDetail: nil
        )
    }
}
