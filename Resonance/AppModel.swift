import Foundation
import SwiftUI
import Combine

enum Tab: String, CaseIterable, Identifiable {
    case library
    case favorites
    case settings

    var id: String { rawValue }

    var label: String {
        switch self {
        case .library: return "Library"
        case .favorites: return "Favorites"
        case .settings: return "Settings"
        }
    }

    var iconName: String {
        switch self {
        case .library: return "books.vertical"
        case .favorites: return "heart"
        case .settings: return "gearshape"
        }
    }
}

struct OptionsTarget: Identifiable {
    let id = UUID()
    let trackId: String
    let queueIds: [String]?
    let originAlbum: AlbumGroup?
}

final class AppModel: ObservableObject {
    @Published var tracks: [Track] = []
    @Published var isLoaded = false
    @Published var isImporting = false
    @Published var importStatus: String?
    @Published var selectedAlbumKey: String?
    @Published var playbackOriginAlbum: AlbumGroup?
    @Published var activeTab: Tab = .library
    @Published var prefs = Preferences()
    @Published var optionsTarget: OptionsTarget?
    @Published var showingNowPlaying = false
    @Published var lyricsOffsetMs = 0
    @Published var isSearchingLyrics = false
    @Published var loadingOnlineFile: String?
    @Published var onlineMatchesByTrack: [String: [OnlineCandidate]] = [:]
    @Published var activeOnlineFileByTrack: [String: String] = [:]
    @Published var onlineStatusMessage: String?
    @Published var onlineStatusTrackId: String?

    let store = LibraryStore.shared
    let player = PlayerEngine()
    private var cancellables = Set<AnyCancellable>()
    private var autoLyricsAttempted = Set<String>()
    private var moduleLyricsAttempted = Set<String>()
    private var moduleLyricsInFlight = Set<String>()

    init() {
        prefs = store.loadPreferences()
        tracks = store.loadTracks()
        lyricsOffsetMs = prefs.lyricsOffsetMs

        player.skipIntervalSeconds = prefs.skipIntervalSeconds
        player.gaplessPlayback = prefs.gaplessPlayback
        player.crossfadeSeconds = prefs.crossfadeSeconds
        player.shuffle = prefs.shuffle
        player.tracksProvider = { [weak self] in self?.tracks ?? [] }
        player.audioURLProvider = { [weak self] track in self?.store.audioURL(for: track) ?? URL(fileURLWithPath: "") }
        player.artworkProvider = { [weak self] track in self?.store.artworkImage(named: track.artworkName) }
        player.onTrackPlayed = { [weak self] id in self?.handleTrackPlayed(id) }
        player.setEQ(enabled: prefs.eqEnabled, gains: prefs.eqGains)

        if let last = prefs.lastTrackId, tracks.contains(where: { $0.id == last }) {
            let queue = tracks.sorted { $0.addedAt > $1.addedAt }.map { $0.id }
            player.restore(trackId: last, queueIds: queue, shuffle: prefs.shuffle)
            if let restored = tracks.first(where: { $0.id == last }) {
                lyricsOffsetMs = restored.lyricsOffsetMs ?? prefs.lyricsOffsetMs
            }
        }

        player.$currentTrackId
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] id in self?.handleCurrentTrackChanged(id) }
            .store(in: &cancellables)

        player.$isPlaying
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] playing in
                guard let self, playing, let id = self.player.currentTrackId else { return }
                Task { await self.autoLoadLyricsIfNeeded(trackId: id) }
            }
            .store(in: &cancellables)

        isLoaded = true
        repairMissingTrackNumbers()
    }

    func savePrefs() {
        store.savePreferences(prefs)
    }

    // MARK: Playback tracking

    private func handleTrackPlayed(_ id: String) {
        guard let idx = tracks.firstIndex(where: { $0.id == id }) else { return }
        tracks[idx].lastPlayedAt = Date().timeIntervalSince1970 * 1000
        tracks[idx].playCount += 1
        store.saveTracks(tracks)
        prefs.lastTrackId = id
        savePrefs()
    }

    private func handleCurrentTrackChanged(_ id: String?) {
        guard let id, let track = tracks.first(where: { $0.id == id }) else { return }
        lyricsOffsetMs = track.lyricsOffsetMs ?? 0
        if (track.lyricsRaw ?? "").isEmpty {
            Task { await self.autoLoadLyricsIfNeeded(trackId: id) }
        }
    }

    func playFromList(track: Track, queueIds: [String]?, originAlbum: AlbumGroup? = nil) {
        playbackOriginAlbum = originAlbum
        openNowPlaying()
        if track.id == player.currentTrackId {
            if !player.isPlaying { player.togglePlay() }
            return
        }
        player.play(trackId: track.id, queueIds: queueIds, autoplay: true)
    }

    func openNowPlaying() {
        showingNowPlaying = true
        if let id = player.currentTrackId {
            Task { await self.autoLoadLyricsIfNeeded(trackId: id) }
        }
    }

    func closeNowPlaying() {
        showingNowPlaying = false
    }

    func toggleShuffle() {
        player.toggleShuffle()
        prefs.shuffle = player.shuffle
        savePrefs()
    }

    // MARK: Library import

    func importPickedURLs(_ urls: [URL]) {
        if urls.isEmpty { return }
        let scoped: [(URL, Bool)] = urls.map { ($0, $0.startAccessingSecurityScopedResource()) }
        isImporting = true
        importStatus = nil

        Task {
            var files: [URL] = []
            for (url, _) in scoped {
                var isDir: ObjCBool = false
                if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue {
                    if let enumerator = FileManager.default.enumerator(at: url, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) {
                        for case let fileURL as URL in enumerator {
                            let ext = fileURL.pathExtension.lowercased()
                            if LibraryStore.supportedExtensions.contains(ext) || LibraryStore.lyricExtensions.contains(ext) {
                                files.append(fileURL)
                            }
                        }
                    }
                } else {
                    files.append(url)
                }
            }

            let audioCount = files.filter { LibraryStore.supportedExtensions.contains($0.pathExtension.lowercased()) }.count
            if audioCount == 0 {
                await MainActor.run {
                    self.finishImport(message: "No supported audio files found.")
                }
                for (url, didStart) in scoped where didStart { url.stopAccessingSecurityScopedResource() }
                return
            }

            let added = await self.store.importAudioFiles(files) { [weak self] msg in
                DispatchQueue.main.async { self?.importStatus = msg }
            }

            await MainActor.run {
                if added.isEmpty {
                    self.finishImport(message: "Could not import selected audio files.")
                } else {
                    self.tracks.insert(contentsOf: added, at: 0)
                    self.store.saveTracks(self.tracks)
                    self.finishImport(message: "Saved \(added.count) \(added.count == 1 ? "song" : "songs") offline")
                }
                for (url, didStart) in scoped where didStart { url.stopAccessingSecurityScopedResource() }
            }
        }
    }

    /// Imports one folder chosen with the system folder picker.
    /// Accepts the picked directory URL itself and does not require an audio extension on it.
    /// Holds security-scoped access while files are copied into the app sandbox, then releases it.
    func importFolderURL(_ url: URL) {
        let scopeStarted = url.startAccessingSecurityScopedResource()
        let readable = FileManager.default.isReadableFile(atPath: url.path)
        NSLog("[ImportFolder] start=%d readable=%d url=%@", scopeStarted ? 1 : 0, readable ? 1 : 0, url.absoluteString)
        guard scopeStarted || readable else {
            finishImport(message: "Could not access that folder. Check Files permissions and try again.")
            return
        }
        isImporting = true
        importStatus = "Scanning folder…"

        Task { [weak self] in
            guard let self else {
                if scopeStarted { url.stopAccessingSecurityScopedResource() }
                return
            }
            defer {
                if scopeStarted { url.stopAccessingSecurityScopedResource() }
            }

            let fm = FileManager.default
            var isDirFlag: ObjCBool = false
            let exists = fm.fileExists(atPath: url.path, isDirectory: &isDirFlag)
            let isDirectory = url.hasDirectoryPath || (exists && isDirFlag.boolValue)
            NSLog("[ImportFolder] exists=%d isDirectory=%d", exists ? 1 : 0, isDirectory ? 1 : 0)

            var files: [URL] = []
            var seen = Set<String>()
            var audioCount = 0

            func consider(_ fileURL: URL) {
                let ext = fileURL.pathExtension.lowercased()
                let path = fileURL.standardizedFileURL.path
                guard seen.insert(path).inserted else { return }
                if LibraryStore.supportedExtensions.contains(ext) {
                    files.append(fileURL)
                    audioCount += 1
                } else if LibraryStore.lyricExtensions.contains(ext) {
                    files.append(fileURL)
                }
            }

            if isDirectory {
                guard let enumerator = fm.enumerator(
                    at: url,
                    includingPropertiesForKeys: [.isRegularFileKey, .isDirectoryKey],
                    options: [.skipsHiddenFiles]
                ) else {
                    NSLog("[ImportFolder] enumerator failed for %@", url.lastPathComponent)
                    await MainActor.run {
                        self.finishImport(message: "Could not read the selected folder.")
                    }
                    return
                }
                for case let fileURL as URL in enumerator {
                    let values = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .isDirectoryKey])
                    if values?.isDirectory == true { continue }
                    consider(fileURL)
                }
            } else {
                // The picked URL is a single file, not a directory. Accept it if it is audio or lyrics.
                consider(url)
            }

            if audioCount == 0 {
                NSLog("[ImportFolder] no supported audio in %@ (files=%d)", url.lastPathComponent, files.count)
                await MainActor.run {
                    self.finishImport(message: "No supported audio files found in that folder.")
                }
                return
            }

            NSLog("[ImportFolder] importing %d audio and %d lyric files", audioCount, files.count - audioCount)
            let added = await self.store.importAudioFiles(files) { [weak self] msg in
                DispatchQueue.main.async { self?.importStatus = msg }
            }

            await MainActor.run {
                if added.isEmpty {
                    NSLog("[ImportFolder] importAudioFiles returned no tracks")
                    self.finishImport(message: "Could not import audio files from that folder.")
                } else {
                    self.tracks.insert(contentsOf: added, at: 0)
                    self.store.saveTracks(self.tracks)
                    self.finishImport(message: "Imported \(added.count) \(added.count == 1 ? "song" : "songs") from folder")
                }
            }
        }
    }

    func reportImportError(_ message: String) {
        finishImport(message: message)
    }

    private func finishImport(message: String) {
        isImporting = false
        importStatus = message
        DispatchQueue.main.asyncAfter(deadline: .now() + 4.0) { [weak self] in
            if self?.importStatus == message { self?.importStatus = nil }
        }
    }

    // MARK: Favorites, delete, clear

    func toggleFavorite(trackId: String) {
        guard let idx = tracks.firstIndex(where: { $0.id == trackId }) else { return }
        tracks[idx].isFavorite.toggle()
        store.saveTracks(tracks)
    }

    func deleteTrack(trackId: String) {
        guard let target = tracks.first(where: { $0.id == trackId }) else { return }
        player.removeTrackFromEngine(trackId: trackId)
        store.deleteFiles(for: target)
        tracks.removeAll { $0.id == trackId }
        store.saveTracks(tracks)
        if optionsTarget?.trackId == trackId { optionsTarget = nil }
        if selectedAlbumKey != nil {
            // Keep album selection in sync with the remaining library.
        }
    }

    func clearAllMusic() {
        if player.isPlaying { player.pause() }
        player.stopAndClear()
        store.clearAllFiles()
        tracks = []
        selectedAlbumKey = nil
        playbackOriginAlbum = nil
        showingNowPlaying = false
        prefs.lastTrackId = nil
        savePrefs()
        store.saveTracks(tracks)
    }

    func openOptions(track: Track, queueIds: [String]?, originAlbum: AlbumGroup? = nil) {
        optionsTarget = OptionsTarget(trackId: track.id, queueIds: queueIds, originAlbum: originAlbum)
    }

    // MARK: Lyrics persistence

    func saveLyrics(trackId: String, lyricsRaw: String, source: LyricsSource, rawLyricFile: String? = nil) {
        guard let idx = tracks.firstIndex(where: { $0.id == trackId }) else { return }
        let trimmed = lyricsRaw.trimmingCharacters(in: .whitespacesAndNewlines)
        tracks[idx].lyricsRaw = trimmed.isEmpty ? nil : trimmed
        tracks[idx].lyricsSource = trimmed.isEmpty ? nil : source
        tracks[idx].lyricsOffsetMs = lyricsOffsetMs
        store.saveTracks(tracks)
        _ = rawLyricFile
    }

    func clearLyrics(trackId: String) {
        saveLyrics(trackId: trackId, lyricsRaw: "", source: .manual)
        onlineMatchesByTrack[trackId] = nil
        activeOnlineFileByTrack[trackId] = nil
    }

    // MARK: Online lyrics

    private func autoLoadLyricsIfNeeded(trackId: String) async {
        guard let track = tracks.first(where: { $0.id == trackId }), (track.lyricsRaw ?? "").isEmpty else { return }
        let exactDuration: Double = (player.currentTrackId == trackId && player.duration > 0) ? player.duration : track.duration
        if await loadModuleLyricsIfNeeded(track: track, duration: exactDuration) {
            return
        }
        guard let latest = tracks.first(where: { $0.id == trackId }), (latest.lyricsRaw ?? "").isEmpty else { return }
        if let cached = OnlineLyricsAPI.loadCachedOfflineTrackTtml(title: track.title, artist: track.artist, duration: exactDuration) {
            await MainActor.run {
                let src: LyricsSource = cached.lyricsFormat == .lrc ? .lrc : (cached.lyricsFormat == .plain ? .manual : .ttml)
                self.saveLyrics(trackId: trackId, lyricsRaw: cached.lyricsRaw ?? "", source: src, rawLyricFile: cached.rawLyricFile)
                self.activeOnlineFileByTrack[trackId] = cached.rawLyricFile
            }
            return
        }
        guard player.isPlaying, !autoLyricsAttempted.contains(trackId) else { return }
        autoLyricsAttempted.insert(trackId)
        await performOnlineSearch(trackId: trackId, customQuery: nil, isAuto: true, forceRefresh: false)
    }

    /// Queries enabled lyrics modules once per track. Returns true when the request is
    /// finished or already running, so the caller stops instead of duplicating work.
    private func loadModuleLyricsIfNeeded(track: Track, duration: Double) async -> Bool {
        let manager = ModuleManager.shared
        let hasLyricsModules = await MainActor.run { !manager.enabledLyricsModuleIDs.isEmpty }
        guard hasLyricsModules else { return false }

        let trackId = track.id
        let state = await MainActor.run { () -> String in
            if moduleLyricsInFlight.contains(trackId) { return "busy" }
            if moduleLyricsAttempted.contains(trackId) { return "done" }
            moduleLyricsInFlight.insert(trackId)
            moduleLyricsAttempted.insert(trackId)
            return "started"
        }
        if state == "busy" { return true }
        if state == "done" { return false }

        let result = await manager.lyrics(title: track.title, artist: track.artist, duration: duration)

        return await MainActor.run { () -> Bool in
            self.moduleLyricsInFlight.remove(trackId)
            guard let result else { return false }
            let raw = result.lyrics.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !raw.isEmpty,
                  let idx = self.tracks.firstIndex(where: { $0.id == trackId }),
                  (self.tracks[idx].lyricsRaw ?? "").isEmpty else { return false }
            let source = LyricsImportContent.source(for: raw, fileExtension: result.format)
            self.saveLyrics(trackId: trackId, lyricsRaw: raw, source: source)
            return true
        }
    }

    func searchOnlineLyrics(track: Track, customQuery: String? = nil, forceRefresh: Bool = false) {
        Task { await self.performOnlineSearch(trackId: track.id, customQuery: customQuery, isAuto: false, forceRefresh: forceRefresh) }
    }

    private func performOnlineSearch(trackId: String, customQuery: String?, isAuto: Bool, forceRefresh: Bool) async {
        guard let track = tracks.first(where: { $0.id == trackId }) else { return }
        await MainActor.run {
            self.isSearchingLyrics = true
            self.onlineStatusTrackId = trackId
            if !isAuto { self.onlineStatusMessage = "Searching lyrics pipeline..." }
        }

        let exactDuration: Double = (player.currentTrackId == trackId && player.duration > 0) ? player.duration : track.duration
        let cq = customQuery?.trimmingCharacters(in: .whitespacesAndNewlines)
        if !forceRefresh && (cq == nil || cq?.isEmpty == true) {
            if let cached = OnlineLyricsAPI.loadCachedOfflineTrackTtml(title: track.title, artist: track.artist, duration: exactDuration) {
                await MainActor.run {
                    let src: LyricsSource = cached.lyricsFormat == .lrc ? .lrc : (cached.lyricsFormat == .plain ? .manual : .ttml)
                    self.saveLyrics(trackId: trackId, lyricsRaw: cached.lyricsRaw ?? "", source: src, rawLyricFile: cached.rawLyricFile)
                    self.activeOnlineFileByTrack[trackId] = cached.rawLyricFile
                    self.isSearchingLyrics = false
                    if !isAuto { self.onlineStatusMessage = "Loaded permanently saved lyrics." }
                }
                return
            }
        }

        let res = await OnlineLyricsAPI.searchOnlineTtmlMatches(
            title: track.title,
            artist: track.artist,
            album: track.album,
            duration: exactDuration,
            customQuery: customQuery,
            forceRefresh: forceRefresh,
            includeAlternatives: !isAuto,
            appleTrackId: track.appleTrackId,
            onStatus: { [weak self] msg in
                guard let self, !isAuto else { return }
                DispatchQueue.main.async { self.onlineStatusMessage = msg }
            }
        )

        await MainActor.run {
            self.onlineMatchesByTrack[trackId] = res.matches
            self.isSearchingLyrics = false
            if !isAuto { self.onlineStatusMessage = res.statusMessage }
        }

        if let top = res.matches.first {
            let hasLyrics = self.tracks.first(where: { $0.id == trackId })?.lyricsRaw?.isEmpty == false
            if !hasLyrics {
                await selectOnlineMatchAsync(trackId: trackId, candidate: top, isAuto: isAuto)
            }
        }
    }

    func selectOnlineMatch(track: Track, candidate: OnlineCandidate) {
        Task { await self.selectOnlineMatchAsync(trackId: track.id, candidate: candidate, isAuto: false) }
    }

    private func selectOnlineMatchAsync(trackId: String, candidate: OnlineCandidate, isAuto: Bool) async {
        guard let track = tracks.first(where: { $0.id == trackId }) else { return }
        await MainActor.run {
            self.loadingOnlineFile = candidate.rawLyricFile
            if !isAuto { self.onlineStatusMessage = "Loading “\(candidate.title)”…" }
        }
        let exactDuration: Double = (player.currentTrackId == trackId && player.duration > 0) ? player.duration : track.duration
        let res = await OnlineLyricsAPI.fetchAndParseOnlineLyrics(
            candidate: candidate,
            trackTitle: track.title,
            trackArtist: track.artist,
            trackDuration: exactDuration,
            forceRefresh: false
        )
        await MainActor.run {
            if self.loadingOnlineFile == candidate.rawLyricFile { self.loadingOnlineFile = nil }
            if res.status == "found", let raw = res.lyricsRaw, !raw.isEmpty {
                let src: LyricsSource = res.lyricsFormat == .lrc ? .lrc : (res.lyricsFormat == .plain ? .manual : .ttml)
                self.saveLyrics(trackId: trackId, lyricsRaw: raw, source: src, rawLyricFile: candidate.rawLyricFile)
                self.activeOnlineFileByTrack[trackId] = candidate.rawLyricFile
                if !isAuto { self.onlineStatusMessage = res.message }
            } else if !isAuto {
                self.onlineStatusMessage = res.message
            }
        }
    }

    func dismissOnlineStatus() {
        onlineStatusMessage = nil
    }

    // MARK: Preferences

    func toggleGapless() {
        prefs.gaplessPlayback.toggle()
        player.gaplessPlayback = prefs.gaplessPlayback
        savePrefs()
    }

    func changeCrossfade(_ seconds: Double) {
        prefs.crossfadeSeconds = seconds
        player.crossfadeSeconds = seconds
        savePrefs()
    }

    func changeSkipInterval(_ seconds: Int) {
        prefs.skipIntervalSeconds = seconds
        player.skipIntervalSeconds = seconds
        savePrefs()
    }

    func changeLyricsOffset(_ ms: Int) {
        let clamped = max(-10000, min(10000, ms))
        lyricsOffsetMs = clamped
        prefs.lyricsOffsetMs = clamped
        savePrefs()
        if let id = player.currentTrackId, let idx = tracks.firstIndex(where: { $0.id == id }) {
            tracks[idx].lyricsOffsetMs = clamped
            store.saveTracks(tracks)
        }
    }

    func toggleWordSync() {
        prefs.wordSyncEnabled.toggle()
        savePrefs()
    }

    func toggleEqEnabled() {
        prefs.eqEnabled.toggle()
        player.setEQ(enabled: prefs.eqEnabled, gains: prefs.eqGains)
        savePrefs()
    }

    func updateEqGains(_ gains: [Double]) {
        prefs.eqGains = Preferences.normalizeEqGains(gains)
        player.setEQ(enabled: prefs.eqEnabled, gains: prefs.eqGains)
        savePrefs()
    }

    var currentTrack: Track? {
        guard let id = player.currentTrackId else { return nil }
        return tracks.first(where: { $0.id == id })
    }
}

extension AppModel {
    /// Re-reads track and disc numbers from audio files for songs imported before trkn/disk parsing was fixed.
    func repairMissingTrackNumbers() {
        let targets = tracks.filter { $0.trackNumber == nil || $0.discNumber == nil }
        guard !targets.isEmpty else { return }
        Task { [weak self] in
            guard let self else { return }
            var updates: [String: (Int?, Int?)] = [:]
            for track in targets {
                let url = self.store.audioURL(for: track)
                guard FileManager.default.fileExists(atPath: url.path) else { continue }
                let numbers = await AudioMetadataReader.readTrackDiscNumbers(url: url)
                let fallback = AudioMetadataReader.fallbackFromFileName(track.fileName)
                let newTrack = track.trackNumber ?? numbers.track ?? fallback.trackNumber
                let newDisc = track.discNumber ?? numbers.disc
                if newTrack != track.trackNumber || newDisc != track.discNumber {
                    updates[track.id] = (newTrack, newDisc)
                }
            }
            guard !updates.isEmpty else { return }
            for i in self.tracks.indices {
                guard let u = updates[self.tracks[i].id] else { continue }
                if self.tracks[i].trackNumber == nil { self.tracks[i].trackNumber = u.0 }
                if self.tracks[i].discNumber == nil { self.tracks[i].discNumber = u.1 }
            }
            self.store.saveTracks(self.tracks)
        }
    }
}
