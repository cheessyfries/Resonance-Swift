import Foundation
import AVFoundation
import MediaPlayer
import UIKit
import Combine

/// AVPlayer-based playback engine with two decks for gapless playback and crossfades,
/// Lock Screen / Dynamic Island metadata, remote commands, and the native equalizer tap.
final class PlayerEngine: NSObject, ObservableObject {
    @Published var currentTrackId: String?
    @Published var isPlaying = false
    /// Current playback time. Not @Published on purpose: time ticks are sent through
    /// timePublisher so only views that display time re-render at the observer rate.
    private(set) var currentTime: Double = 0
    /// Publishes playback time on the main queue at the AVPlayer observer cadence (~30 Hz).
    let timePublisher = PassthroughSubject<Double, Never>()
    @Published var duration: Double = 0
    @Published var shuffle = false
    @Published var eqEnabled = true
    @Published var eqGains: [Double] = Array(repeating: 0, count: 10)
    @Published var playbackError: String?
    @Published var isAirPlayActive = false
    private(set) var isSeeking = false

    var tracksProvider: (() -> [Track]) = { [] }
    var audioURLProvider: ((Track) -> URL) = { _ in URL(fileURLWithPath: "") }
    var artworkProvider: ((Track) -> UIImage?) = { _ in nil }
    var onTrackPlayed: ((String) -> Void)?

    var skipIntervalSeconds = 10
    var gaplessPlayback = true
    var crossfadeSeconds: Double = 0

    private let decks: [AVPlayer] = [AVPlayer(), AVPlayer()]
    private var activeDeck = 0
    private var loadedTrackId: String?
    private var standbyTrackId: String?
    private var standbyLoading = false
    private var baseQueue: [String] = []
    private var activeQueue: [String] = []
    private var queueIndex = -1
    private var loadGeneration = 0
    private var crossfadeStarted = false
    private var fadeTimer: Timer?
    private var timeObservers: [(player: AVPlayer, token: Any)] = []
    private var endTokens: [NSObjectProtocol?] = [nil, nil]
    private var failTokens: [NSObjectProtocol?] = [nil, nil]
    private var lastNowPlayingUpdate = 0.0
    private var wasPlayingBeforeInterruption = false
    private let eqState = EqualizerState()
    private let vocalRemoverState = VocalRemoverState()
    private var tapContexts: [AudioTapContext] = []
    /// 0.0 = normal stereo mix, 1.0 = maximum center-vocal cancellation.
    /// Kept on the engine so the value persists across track changes during the session.
    @Published private(set) var vocalReduction: Double = 0

    override init() {
        super.init()
        tapContexts = decks.map { _ in
            AudioTapContext(
                equalizer: eqState,
                vocal: VocalRemoverProcessor(state: vocalRemoverState)
            )
        }
        configureAudioSession()
        for deck in decks {
            deck.automaticallyWaitsToMinimizeStalling = false
            deck.actionAtItemEnd = .pause
        }
        registerTimeObservers()
        configureRemoteCommands()
        configureNotifications()
    }

    deinit {
        fadeTimer?.invalidate()
        for entry in timeObservers {
            entry.player.removeTimeObserver(entry.token)
        }
    }

    // MARK: Audio session and notifications

    private func configureAudioSession() {
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .default, options: [])
        try? session.setActive(true)
    }

    private func configureNotifications() {
        let nc = NotificationCenter.default
        nc.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] note in
            guard let self,
                  let info = note.userInfo,
                  let raw = info[AVAudioSessionInterruptionTypeKey] as? UInt,
                  let type = AVAudioSession.InterruptionType(rawValue: raw) else { return }
            if type == .began {
                self.wasPlayingBeforeInterruption = self.isPlaying
                if self.isPlaying { self.pause() }
            } else if type == .ended {
                if let optRaw = info[AVAudioSessionInterruptionOptionKey] as? UInt,
                   AVAudioSession.InterruptionOptions(rawValue: optRaw).contains(.shouldResume),
                   self.wasPlayingBeforeInterruption {
                    self.resume()
                }
            }
        }
        nc.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main) { [weak self] _ in
            self?.updateRouteState()
        }
        nc.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification, object: nil, queue: .main) { [weak self] _ in
            self?.configureAudioSession()
            self?.updateRouteState()
        }
        updateRouteState()
    }

    private func updateRouteState() {
        let outputs = AVAudioSession.sharedInstance().currentRoute.outputs
        isAirPlayActive = outputs.contains(where: { $0.portType == .airPlay })
    }

    // MARK: Remote commands and Now Playing

    private func configureRemoteCommands() {
        let cc = MPRemoteCommandCenter.shared()
        cc.playCommand.isEnabled = true
        cc.playCommand.addTarget { [weak self] _ in
            DispatchQueue.main.async { self?.resume() }
            return .success
        }
        cc.pauseCommand.isEnabled = true
        cc.pauseCommand.addTarget { [weak self] _ in
            DispatchQueue.main.async { self?.pause() }
            return .success
        }
        cc.togglePlayPauseCommand.isEnabled = true
        cc.togglePlayPauseCommand.addTarget { [weak self] _ in
            DispatchQueue.main.async { self?.togglePlay() }
            return .success
        }
        cc.nextTrackCommand.isEnabled = true
        cc.nextTrackCommand.addTarget { [weak self] _ in
            DispatchQueue.main.async { self?.next() }
            return .success
        }
        cc.previousTrackCommand.isEnabled = true
        cc.previousTrackCommand.addTarget { [weak self] _ in
            DispatchQueue.main.async { self?.prev() }
            return .success
        }
        cc.changePlaybackPositionCommand.isEnabled = true
        cc.changePlaybackPositionCommand.addTarget { [weak self] event in
            guard let e = event as? MPChangePlaybackPositionCommandEvent else { return .commandFailed }
            DispatchQueue.main.async { self?.seek(to: e.positionTime) }
            return .success
        }
        cc.skipForwardCommand.isEnabled = true
        cc.skipForwardCommand.preferredIntervals = [NSNumber(value: 10)]
        cc.skipForwardCommand.addTarget { [weak self] _ in
            DispatchQueue.main.async {
                guard let self else { return }
                self.skipBy(Double(self.skipIntervalSeconds))
            }
            return .success
        }
        cc.skipBackwardCommand.isEnabled = true
        cc.skipBackwardCommand.preferredIntervals = [NSNumber(value: 10)]
        cc.skipBackwardCommand.addTarget { [weak self] _ in
            DispatchQueue.main.async {
                guard let self else { return }
                self.skipBy(-Double(self.skipIntervalSeconds))
            }
            return .success
        }
        cc.seekForwardCommand.isEnabled = false
        cc.seekBackwardCommand.isEnabled = false
    }

    private func updateNowPlaying() {
        guard let track = track(withId: currentTrackId) else {
            MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
            if #available(iOS 13.0, *) {
                MPNowPlayingInfoCenter.default().playbackState = .stopped
            }
            return
        }
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: track.title,
            MPMediaItemPropertyArtist: track.artist,
            MPMediaItemPropertyAlbumTitle: track.album,
            MPMediaItemPropertyPlaybackDuration: duration > 0 ? duration : track.duration,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: currentTime,
            MPNowPlayingInfoPropertyPlaybackRate: isPlaying ? 1.0 : 0.0,
            MPNowPlayingInfoPropertyDefaultPlaybackRate: 1.0
        ]
        if let artwork = artworkProvider(track) {
            info[MPMediaItemPropertyArtwork] = MPMediaItemArtwork(boundsSize: artwork.size) { _ in artwork }
        }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
        if #available(iOS 13.0, *) {
            MPNowPlayingInfoCenter.default().playbackState = isPlaying ? .playing : .paused
        }
        lastNowPlayingUpdate = currentTime
    }

    private func updateNowPlayingProgress(_ time: Double) {
        guard var info = MPNowPlayingInfoCenter.default().nowPlayingInfo else { return }
        info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = time
        info[MPNowPlayingInfoPropertyPlaybackRate] = isPlaying ? 1.0 : 0.0
        if duration > 0 { info[MPMediaItemPropertyPlaybackDuration] = duration }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }

    // MARK: Track lookups and queues

    private func allTracks() -> [Track] { tracksProvider() }

    private func track(withId id: String?) -> Track? {
        guard let id else { return nil }
        return allTracks().first(where: { $0.id == id })
    }

    private func buildShuffledQueue(from base: [String], keepingFirst current: String?) -> [String] {
        var rest = base.filter { $0 != current }
        rest.shuffle()
        if let current, base.contains(current) { return [current] + rest }
        return rest
    }

    private func nextTrackId() -> String? {
        let valid = activeQueue.filter { track(withId: $0) != nil }
        guard !valid.isEmpty else { return nil }
        if let cur = loadedTrackId, let idx = valid.firstIndex(of: cur) {
            if idx + 1 < valid.count { return valid[idx + 1] }
            if shuffle { return valid.first(where: { $0 != cur }) ?? valid[0] }
            if valid.count > 1 { return valid[0] }
        }
        return valid.first
    }

    // MARK: Public transport API

    func restore(trackId: String, queueIds: [String], shuffle: Bool) {
        self.shuffle = shuffle
        baseQueue = queueIds.contains(trackId) ? queueIds : [trackId] + queueIds
        activeQueue = shuffle ? buildShuffledQueue(from: baseQueue, keepingFirst: trackId) : baseQueue
        queueIndex = activeQueue.firstIndex(of: trackId) ?? 0
        loadAndPlay(trackId: trackId, autoplay: false)
    }

    func play(trackId: String, queueIds: [String]? = nil, autoplay: Bool = true) {
        if let queueIds, !queueIds.isEmpty {
            baseQueue = queueIds.contains(trackId) ? queueIds : [trackId] + queueIds
            activeQueue = shuffle ? buildShuffledQueue(from: baseQueue, keepingFirst: trackId) : baseQueue
            queueIndex = activeQueue.firstIndex(of: trackId) ?? 0
        } else if activeQueue.isEmpty {
            baseQueue = [trackId]
            activeQueue = [trackId]
            queueIndex = 0
        } else if let idx = activeQueue.firstIndex(of: trackId) {
            queueIndex = idx
        } else {
            baseQueue.append(trackId)
            activeQueue.append(trackId)
            queueIndex = activeQueue.count - 1
        }
        cancelStandby()
        loadAndPlay(trackId: trackId, autoplay: autoplay)
    }

    func togglePlay() {
        guard loadedTrackId != nil else { return }
        if isPlaying {
            pause()
        } else {
            resume()
        }
    }

    func resume() {
        guard loadedTrackId != nil, !isPlaying else { return }
        if let d = decks[activeDeck].currentItem?.duration {
            let s = CMTimeGetSeconds(d)
            if s.isFinite && s > 0 { duration = s }
        }
        if duration > 0 && currentTime >= duration - 0.08 {
            decks[activeDeck].seek(to: .zero, toleranceBefore: .zero, toleranceAfter: .zero)
            vocalRemoverState.requestFilterReset()
            setCurrentTime(0)
        }
        try? AVAudioSession.sharedInstance().setActive(true)
        decks[activeDeck].play()
        isPlaying = true
        updateNowPlaying()
    }

    func pause() {
        decks[activeDeck].pause()
        isPlaying = false
        updateNowPlaying()
    }

    private func setCurrentTime(_ value: Double) {
        currentTime = value
        timePublisher.send(value)
    }

    func seek(to seconds: Double) {
        guard loadedTrackId != nil else { return }
        let upper = duration > 0 ? duration : seconds
        let clamped = max(0, min(seconds, upper))
        vocalRemoverState.requestFilterReset()
        setCurrentTime(clamped)
        let time = CMTime(seconds: clamped, preferredTimescale: 600)
        decks[activeDeck].seek(to: time, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
            DispatchQueue.main.async {
                self?.updateNowPlayingProgress(clamped)
            }
        }
        updateNowPlayingProgress(clamped)
    }

    func skipBy(_ delta: Double) {
        let maxTime = duration > 0 ? duration : (currentTime + delta)
        seek(to: max(0, min(currentTime + delta, maxTime)))
    }

    func next() {
        guard let nextId = nextTrackId(), nextId != loadedTrackId else { return }
        cancelStandby()
        queueIndex = activeQueue.firstIndex(of: nextId) ?? queueIndex
        loadAndPlay(trackId: nextId, autoplay: true)
    }

    func prev() {
        if currentTime > 3 {
            seek(to: 0)
            return
        }
        let valid = activeQueue.filter { track(withId: $0) != nil }
        guard !valid.isEmpty else { return }
        if let cur = loadedTrackId, let idx = valid.firstIndex(of: cur), idx > 0 {
            let prevId = valid[idx - 1]
            cancelStandby()
            queueIndex = activeQueue.firstIndex(of: prevId) ?? queueIndex
            loadAndPlay(trackId: prevId, autoplay: true)
        } else {
            seek(to: 0)
        }
    }

    func toggleShuffle() {
        shuffle.toggle()
        let current = loadedTrackId
        activeQueue = shuffle ? buildShuffledQueue(from: baseQueue, keepingFirst: current) : baseQueue
        if let current, let idx = activeQueue.firstIndex(of: current) {
            queueIndex = idx
        }
        if standbyTrackId != nil && standbyTrackId != nextTrackId() {
            cancelStandby()
        }
    }

    func queuePlayNext(_ trackId: String) {
        activeQueue.removeAll { $0 == trackId }
        baseQueue.removeAll { $0 == trackId }
        if let cur = loadedTrackId, let curIdx = activeQueue.firstIndex(of: cur) {
            activeQueue.insert(trackId, at: min(curIdx + 1, activeQueue.count))
            queueIndex = curIdx
        } else {
            activeQueue.insert(trackId, at: 0)
            queueIndex = 0
        }
        if let cur = loadedTrackId, let curBase = baseQueue.firstIndex(of: cur) {
            baseQueue.insert(trackId, at: min(curBase + 1, baseQueue.count))
        } else {
            baseQueue.insert(trackId, at: 0)
        }
        if standbyTrackId != nil && standbyTrackId != nextTrackId() {
            cancelStandby()
        }
    }

    func setEQ(enabled: Bool, gains: [Double]) {
        eqEnabled = enabled
        eqGains = Preferences.normalizeEqGains(gains.isEmpty ? eqGains : gains)
        eqState.update(enabled: enabled, gains: eqGains)
    }

    /// Updates vocal reduction from 0.0 (full stereo mix) to 1.0 (maximum center-vocal removal).
    /// The change is applied on the next audio buffer without stopping playback.
    func setVocalReduction(_ value: Double) {
        let clamped = value.isFinite ? max(0, min(1, value)) : 0
        if vocalReduction != clamped {
            vocalReduction = clamped
        }
        vocalRemoverState.vocalReduction = clamped
    }

    func removeTrackFromEngine(trackId: String) {
        baseQueue.removeAll { $0 == trackId }
        activeQueue.removeAll { $0 == trackId }
        if loadedTrackId == trackId {
            cancelStandby()
            loadGeneration += 1
            decks[activeDeck].pause()
            decks[activeDeck].replaceCurrentItem(with: nil)
            vocalRemoverState.requestFilterReset()
            clearEndObservers(forDeck: activeDeck)
            loadedTrackId = nil
            currentTrackId = nil
            isPlaying = false
            setCurrentTime(0)
            duration = 0
            crossfadeStarted = false
            updateNowPlaying()
        } else if standbyTrackId == trackId {
            cancelStandby()
        }
        queueIndex = loadedTrackId.flatMap { activeQueue.firstIndex(of: $0) } ?? -1
    }

    func stopAndClear() {
        cancelStandby()
        loadGeneration += 1
        for (i, deck) in decks.enumerated() {
            deck.pause()
            deck.replaceCurrentItem(with: nil)
            deck.volume = 1
            clearEndObservers(forDeck: i)
        }
        vocalRemoverState.requestFilterReset()
        loadedTrackId = nil
        currentTrackId = nil
        isPlaying = false
        setCurrentTime(0)
        duration = 0
        baseQueue = []
        activeQueue = []
        queueIndex = -1
        playbackError = nil
        updateNowPlaying()
    }

    // MARK: Loading and item observers

    private func registerTimeObservers() {
        let interval = CMTime(seconds: 1.0 / 30.0, preferredTimescale: 600)
        for (index, player) in decks.enumerated() {
            let token = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] time in
                guard let self, self.activeDeck == index else { return }
                self.handleTimeUpdate(time)
            }
            timeObservers.append((player, token))
        }
    }

    private func clearEndObservers(forDeck index: Int) {
        if let token = endTokens[index] {
            NotificationCenter.default.removeObserver(token)
            endTokens[index] = nil
        }
        if let token = failTokens[index] {
            NotificationCenter.default.removeObserver(token)
            failTokens[index] = nil
        }
    }

    private func registerEndObservers(for item: AVPlayerItem, deck index: Int) {
        clearEndObservers(forDeck: index)
        endTokens[index] = NotificationCenter.default.addObserver(forName: .AVPlayerItemDidPlayToEndTime, object: item, queue: .main) { [weak self] _ in
            guard let self, self.activeDeck == index else { return }
            self.handleTrackEnded()
        }
        failTokens[index] = NotificationCenter.default.addObserver(forName: .AVPlayerItemFailedToPlayToEndTime, object: item, queue: .main) { [weak self] note in
            guard let self, self.activeDeck == index else { return }
            let err = note.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? Error
            self.playbackError = err?.localizedDescription ?? "Playback failed."
            self.isPlaying = false
            self.updateNowPlaying()
        }
    }

    private func makeItem(for track: Track, deck index: Int) async -> AVPlayerItem {
        let url = audioURLProvider(track)
        let asset = AVURLAsset(url: url)
        let item = AVPlayerItem(asset: asset)
        if tapContexts.indices.contains(index),
           let mix = await VocalRemoverTap.makeAudioMix(for: asset, context: tapContexts[index]) {
            item.audioMix = mix
        }
        return item
    }

    private func loadAndPlay(trackId: String, autoplay: Bool) {
        guard let track = track(withId: trackId) else {
            playbackError = "Track not found."
            return
        }
        let url = audioURLProvider(track)
        guard FileManager.default.fileExists(atPath: url.path) else {
            playbackError = "Audio file not found for \(track.title)."
            return
        }
        loadGeneration += 1
        let gen = loadGeneration
        let deckIdx = activeDeck
        let player = decks[deckIdx]
        standbyTrackId = nil
        vocalRemoverState.requestFilterReset()
        loadedTrackId = trackId
        currentTrackId = trackId
        setCurrentTime(0)
        duration = track.duration
        playbackError = nil
        crossfadeStarted = false
        queueIndex = activeQueue.firstIndex(of: trackId) ?? queueIndex

        Task { [weak self] in
            guard let self else { return }
            let item = await self.makeItem(for: track, deck: deckIdx)
            await MainActor.run {
                guard gen == self.loadGeneration else { return }
                self.clearEndObservers(forDeck: deckIdx)
                player.replaceCurrentItem(with: item)
                player.volume = 1
                self.registerEndObservers(for: item, deck: deckIdx)
                if autoplay {
                    try? AVAudioSession.sharedInstance().setActive(true)
                    player.play()
                    self.isPlaying = true
                    self.onTrackPlayed?(trackId)
                } else {
                    self.isPlaying = false
                }
                self.updateNowPlaying()
            }
        }
    }

    // MARK: Time updates, gapless and crossfade

    private func handleTimeUpdate(_ time: CMTime) {
        let t = CMTimeGetSeconds(time)
        guard t.isFinite else { return }

        if let itemDuration = decks[activeDeck].currentItem?.duration {
            let s = CMTimeGetSeconds(itemDuration)
            if s.isFinite && s > 0 && abs(duration - s) > 0.05 {
                duration = s
            }
        }
        setCurrentTime(Swift.max(0, min(t, duration > 0 ? Swift.max(duration, t) : t)))

        if abs(currentTime - lastNowPlayingUpdate) >= 1.0 && isPlaying {
            updateNowPlayingProgress(currentTime)
        }

        guard isPlaying, loadedTrackId != nil, !crossfadeStarted, duration > 0 else { return }
        let remaining = duration - currentTime
        guard nextTrackId() != nil else { return }

        if crossfadeSeconds > 0 {
            if remaining <= crossfadeSeconds && remaining > 0.05 {
                if standbyTrackId == nextTrackId() {
                    startCrossfade()
                } else {
                    prepareStandby()
                }
            } else if remaining <= crossfadeSeconds + 1.5 {
                prepareStandby()
            }
        } else if gaplessPlayback {
            if remaining <= 0.18 && standbyTrackId == nextTrackId() {
                completeTransition(toTrackId: nextTrackId() ?? loadedTrackId ?? "")
            } else if remaining <= 1.2 {
                prepareStandby()
            }
        }
    }

    private func handleTrackEnded() {
        if crossfadeStarted { return }
        if let standbyId = standbyTrackId, standbyId == nextTrackId(), (gaplessPlayback || crossfadeSeconds > 0) {
            completeTransition(toTrackId: standbyId)
            return
        }
        if let nextId = nextTrackId(), nextId != loadedTrackId || activeQueue.count == 1 {
            if nextId == loadedTrackId {
                seek(to: 0)
                decks[activeDeck].play()
                isPlaying = true
                updateNowPlaying()
            } else {
                cancelStandby()
                queueIndex = activeQueue.firstIndex(of: nextId) ?? queueIndex
                loadAndPlay(trackId: nextId, autoplay: true)
            }
        } else {
            isPlaying = false
            setCurrentTime(duration)
            decks[activeDeck].pause()
            updateNowPlaying()
        }
    }

    private func prepareStandby() {
        guard !standbyLoading, let nextId = nextTrackId(), nextId != loadedTrackId else { return }
        if standbyTrackId == nextId { return }
        guard let track = track(withId: nextId) else { return }
        let url = audioURLProvider(track)
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        let deckIdx = 1 - activeDeck
        standbyLoading = true
        let gen = loadGeneration

        Task { [weak self] in
            guard let self else { return }
            let item = await self.makeItem(for: track, deck: deckIdx)
            await MainActor.run {
                self.standbyLoading = false
                guard gen == self.loadGeneration else { return }
                guard self.nextTrackId() == nextId else { return }
                let standby = self.decks[deckIdx]
                self.clearEndObservers(forDeck: deckIdx)
                standby.replaceCurrentItem(with: item)
                standby.volume = 1
                self.registerEndObservers(for: item, deck: deckIdx)
                self.standbyTrackId = nextId
            }
        }
    }

    private func cancelStandby() {
        fadeTimer?.invalidate()
        fadeTimer = nil
        crossfadeStarted = false
        standbyLoading = false
        standbyTrackId = nil
        let standbyIdx = 1 - activeDeck
        let standby = decks[standbyIdx]
        standby.pause()
        standby.replaceCurrentItem(with: nil)
        standby.volume = 1
        clearEndObservers(forDeck: standbyIdx)
    }

    private func startCrossfade() {
        guard !crossfadeStarted, let standbyId = standbyTrackId, standbyId == nextTrackId() else { return }
        crossfadeStarted = true
        let oldIdx = activeDeck
        let newIdx = 1 - oldIdx
        let oldPlayer = decks[oldIdx]
        let newPlayer = decks[newIdx]
        let fade = Swift.max(0.3, crossfadeSeconds)
        newPlayer.volume = 0
        newPlayer.seek(to: .zero, toleranceBefore: .zero, toleranceAfter: .zero)
        newPlayer.play()
        let start = Date()
        fadeTimer?.invalidate()
        fadeTimer = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { [weak self] _ in
            guard let self else { return }
            let progress = min(1, max(0, Date().timeIntervalSince(start) / fade))
            newPlayer.volume = Float(progress)
            oldPlayer.volume = Float(1 - progress)
            if progress >= 1 {
                self.fadeTimer?.invalidate()
                self.fadeTimer = nil
                self.completeTransition(toTrackId: standbyId)
            }
        }
    }

    private func completeTransition(toTrackId trackId: String) {
        guard let track = track(withId: trackId) else { return }
        fadeTimer?.invalidate()
        fadeTimer = nil
        let oldIdx = activeDeck
        let newIdx = 1 - oldIdx
        let oldPlayer = decks[oldIdx]
        let newPlayer = decks[newIdx]
        newPlayer.volume = 1
        if newPlayer.timeControlStatus != .playing { newPlayer.play() }
        oldPlayer.pause()
        oldPlayer.volume = 1
        oldPlayer.replaceCurrentItem(with: nil)
        clearEndObservers(forDeck: oldIdx)
        activeDeck = newIdx
        standbyTrackId = nil
        standbyLoading = false
        crossfadeStarted = false
        vocalRemoverState.requestFilterReset()
        queueIndex = activeQueue.firstIndex(of: trackId) ?? queueIndex
        loadedTrackId = trackId
        currentTrackId = trackId
        setCurrentTime(0)
        duration = track.duration > 0 ? track.duration : duration
        isPlaying = true
        updateNowPlaying()
        onTrackPlayed?(trackId)
    }
}
