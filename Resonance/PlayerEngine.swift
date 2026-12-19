import Foundation
import AVFoundation
import MediaPlayer
import UIKit
import Combine
import QuartzCore
import Darwin

/// AVAudioEngine playback engine with two AVAudioPlayerNode decks for gapless playback
/// and crossfades. Audio flows through a real-time Mid/Side vocal remover and an optional
/// 10-band AVAudioUnitEQ before the main mixer. When cached AI stems exist for a track,
/// two synchronized AVAudioPlayerNode instances play the vocal and instrumental stems
/// directly into the main mixer, bypassing the Mid/Side effect and EQ.
final class PlayerEngine: NSObject, ObservableObject {
    @Published var currentTrackId: String?
    @Published var isPlaying = false
    /// Current playback time. Not @Published on purpose: time ticks are sent through
    /// timePublisher so only views that display time re-render at the observer rate.
    private(set) var currentTime: Double = 0
    /// Publishes playback time on the main queue at 60 Hz.
    let timePublisher = PassthroughSubject<Double, Never>()
    @Published var duration: Double = 0
    @Published var shuffle = false
    @Published var eqEnabled = false
    @Published var eqGains: [Double] = Array(repeating: 0, count: 10)
    @Published var playbackError: String?
    @Published var isAirPlayActive = false
    /// True while the current track plays from cached AI stems.
    @Published private(set) var isUsingAIStems = false
    private(set) var isSeeking = false
    private let currentAudioURLStateLock = NSLock()
    private var storedCurrentAudioURL: URL?

    /// Thread-safe live URL that was successfully opened for the current track.
    var currentAudioURL: URL? {
        currentAudioURLStateLock.lock()
        defer { currentAudioURLStateLock.unlock() }
        return storedCurrentAudioURL
    }

    private func updateCurrentAudioURL(_ url: URL?) {
        currentAudioURLStateLock.lock()
        let changed = storedCurrentAudioURL != url
        storedCurrentAudioURL = url
        currentAudioURLStateLock.unlock()
        if changed {
            NSLog("[Playback] Live source URL: %@", url?.path ?? "nil")
        }
    }

    var tracksProvider: (() -> [Track]) = { [] }
    var audioURLProvider: ((Track) -> URL) = { $0.resolvedAudioURL }
    var artworkProvider: ((Track) -> UIImage?) = { _ in nil }
    var onTrackPlayed: ((String) -> Void)?

    var skipIntervalSeconds = 10
    var gaplessPlayback = true
    var crossfadeSeconds: Double = 0

    /// 0.0 = original stereo mix, 1.0 = full vocal removal.
    /// Kept on the engine so the value persists across track changes during the session.
    @Published private(set) var vocalReduction: Double = 0

    // MARK: AVAudioEngine graph

    private let engine = AVAudioEngine()
    private let playerNodes: [AVAudioPlayerNode] = [AVAudioPlayerNode(), AVAudioPlayerNode()]
    private let preMixer = AVAudioMixerNode()
    private let eqNode = AVAudioUnitEQ(numberOfBands: 10)
    private let vocalRemoverState: VocalRemoverState
    private let vocalEffectNode: VocalRemoverEffectNode
    private let engineFormat: AVAudioFormat
    private let stemDecks: [StemDeck] = [StemDeck(), StemDeck()]

    // MARK: Playback state

    private var activeDeck = 0
    private var activeStemDeck = 0
    private var usingStems = false
    private var loadedTrackId: String?
    private var standbyTrackId: String?
    private var standbyLoading = false
    private var standbyIsStems = false
    private var standbyStemDeckIndex = 1
    private var standbyDeckIndex = 1
    private var baseQueue: [String] = []
    private var activeQueue: [String] = []
    private var queueIndex = -1
    private var crossfadeStarted = false
    private var fadeTimer: Timer?
    private var displayLink: CADisplayLink?
    private var notificationTokens: [NSObjectProtocol] = []
    private var cancellables = Set<AnyCancellable>()
    private var lastNowPlayingUpdate = 0.0
    private var wasPlayingBeforeInterruption = false

    private var activeFile: AVAudioFile?
    private var standbyFile: AVAudioFile?
    private var standbyAudioURL: URL?
    private var activeFileSampleRate: Double = 44100
    private var activeFileFrameCount: AVAudioFramePosition = 0
    private var activeStemSampleRate: Double = 44100
    private var activeStemFrameCount: AVAudioFramePosition = 0
    private var activeStartFrame: AVAudioFramePosition = 0
    private var activeStartTime: Double = 0
    private var activeNodeScheduled = false
    private var nodeGenerations: [Int] = [0, 0]
    private var stemFadeFactor: [Float] = [1, 1]
    private var deckFadeFactor: [Float] = [1, 1]

    override init() {
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .default, options: [])
        try? session.setActive(true)
        let rate = session.sampleRate > 0 ? session.sampleRate : 44100
        let format = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 2)
            ?? AVAudioFormat(standardFormatWithSampleRate: 44100, channels: 2)!
        let state = VocalRemoverState()
        vocalRemoverState = state
        engineFormat = format
        vocalEffectNode = VocalRemoverEffectNode(state: state, format: format)
        super.init()
        configureEngine()
        configureRemoteCommands()
        configureNotifications()
        startTimeUpdates()
        StemSeparationManager.shared.stemsReadyPublisher
            .receive(on: DispatchQueue.main)
            .sink { [weak self] trackId in
                self?.handleStemsReady(trackId)
            }
            .store(in: &cancellables)
    }

    deinit {
        displayLink?.invalidate()
        fadeTimer?.invalidate()
        for token in notificationTokens {
            NotificationCenter.default.removeObserver(token)
        }
    }

    // MARK: Engine setup

    private func configureEngine() {
        engine.attach(playerNodes[0])
        engine.attach(playerNodes[1])
        engine.attach(preMixer)
        engine.attach(vocalEffectNode)
        engine.attach(eqNode)
        for deck in stemDecks {
            engine.attach(deck.vocalNode)
            engine.attach(deck.instrumentalNode)
        }

        engine.connect(playerNodes[0], to: preMixer, format: engineFormat)
        engine.connect(playerNodes[1], to: preMixer, format: engineFormat)
        engine.connect(preMixer, to: vocalEffectNode, format: engineFormat)
        engine.connect(vocalEffectNode, to: eqNode, format: engineFormat)
        engine.connect(eqNode, to: engine.mainMixerNode, format: engineFormat)
        for deck in stemDecks {
            engine.connect(deck.vocalNode, to: engine.mainMixerNode, format: engineFormat)
            engine.connect(deck.instrumentalNode, to: engine.mainMixerNode, format: engineFormat)
        }

        configureEqualizer()
        engine.prepare()
    }

    private func configureEqualizer() {
        let freqs = eqFrequencies
        for (i, band) in eqNode.bands.enumerated() {
            band.filterType = .parametric
            band.frequency = Float(i < freqs.count ? freqs[i] : 1000)
            band.bandwidth = 1.0
            band.gain = 0
            band.bypass = true
        }
        eqNode.globalGain = 0
        applyEqualizer()
    }

    private func applyEqualizer() {
        let gains = Preferences.normalizeEqGains(eqGains)
        for (i, band) in eqNode.bands.enumerated() {
            let gain = (eqEnabled && i < gains.count) ? Float(gains[i]) : 0
            band.gain = gain
            band.bypass = !eqEnabled || gain == 0
        }
    }

    private func ensureEngineRunning() {
        if engine.isRunning { return }
        do {
            try AVAudioSession.sharedInstance().setActive(true)
            engine.prepare()
            try engine.start()
        } catch {
            playbackError = "Could not start audio playback: \(error.localizedDescription)"
            isPlaying = false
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
        notificationTokens.append(nc.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] note in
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
                    self.configureAudioSession()
                    self.resume()
                }
            }
        })
        notificationTokens.append(nc.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main) { [weak self] _ in
            self?.updateRouteState()
        })
        notificationTokens.append(nc.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification, object: nil, queue: .main) { [weak self] _ in
            self?.configureAudioSession()
            self?.updateRouteState()
            self?.handleEngineConfigurationChange()
        })
        notificationTokens.append(nc.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main) { [weak self] _ in
            self?.handleEngineConfigurationChange()
        })
        updateRouteState()
    }

    private func updateRouteState() {
        let outputs = AVAudioSession.sharedInstance().currentRoute.outputs
        isAirPlayActive = outputs.contains(where: { $0.portType == .airPlay })
    }

    private func handleEngineConfigurationChange() {
        updateRouteState()
        guard loadedTrackId != nil, isPlaying else { return }
        let wasRunning = engine.isRunning
        ensureEngineRunning()
        guard engine.isRunning else { return }
        if !wasRunning {
            if usingStems {
                rescheduleActiveStemsFromCurrentTime()
                startStemDeck(at: activeStemDeck)
            } else {
                rescheduleActiveFromCurrentTime()
                playerNodes[activeDeck].play()
            }
        }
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
        if duration > 0 && currentTime >= duration - 0.08 {
            seek(to: 0)
        }
        let wasRunning = engine.isRunning
        ensureEngineRunning()
        guard engine.isRunning else { return }
        if usingStems {
            if !wasRunning || !stemDecks[activeStemDeck].scheduled {
                rescheduleActiveStemsFromCurrentTime()
            }
            startStemDeck(at: activeStemDeck)
        } else {
            if !wasRunning || !activeNodeScheduled {
                rescheduleActiveFromCurrentTime()
            }
            playerNodes[activeDeck].play()
        }
        isPlaying = true
        updateNowPlaying()
    }

    func pause() {
        if usingStems {
            stemDecks[activeStemDeck].vocalNode.pause()
            stemDecks[activeStemDeck].instrumentalNode.pause()
        } else {
            playerNodes[activeDeck].pause()
        }
        isPlaying = false
        updateNowPlaying()
    }

    private func setCurrentTime(_ value: Double) {
        currentTime = value
        timePublisher.send(value)
    }

    func seek(to seconds: Double) {
        guard loadedTrackId != nil else { return }
        if let liveURL = currentAudioURL { updateCurrentAudioURL(liveURL) }
        let upper = duration > 0 ? duration : seconds
        let clamped = max(0, min(seconds, upper))
        vocalRemoverState.requestFilterReset()
        setCurrentTime(clamped)
        updateNowPlayingProgress(clamped)
        let wasPlaying = isPlaying
        if usingStems {
            stopStemDeck(activeStemDeck)
            let startFrame = framePosition(for: clamped)
            activeStartFrame = startFrame
            activeStartTime = Double(startFrame) / max(1, activeStemSampleRate)
            if startFrame >= activeStemFrameCount {
                isPlaying = false
                updateNowPlaying()
                return
            }
            scheduleStemDeck(index: activeStemDeck, startingFrame: startFrame)
            applyStemVolumes(index: activeStemDeck, factor: 1)
            if wasPlaying {
                ensureEngineRunning()
                if engine.isRunning { startStemDeck(at: activeStemDeck) }
            }
            return
        }
        guard let file = activeFile else { return }
        stopNode(activeDeck)
        activeNodeScheduled = false
        let startFrame = framePosition(for: clamped)
        activeStartFrame = startFrame
        activeStartTime = Double(startFrame) / max(1, activeFileSampleRate)
        if startFrame >= file.length {
            isPlaying = false
            updateNowPlaying()
            return
        }
        scheduleFile(file, onNode: activeDeck, startingFrame: startFrame)
        activeNodeScheduled = true
        if wasPlaying {
            ensureEngineRunning()
            if engine.isRunning {
                playerNodes[activeDeck].play()
            }
        }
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
        applyEqualizer()
    }

    /// Updates vocal reduction from 0.0 (original stereo) to 1.0 (full vocal removal).
    /// In AI-stem mode this changes only the vocal player node volume, without stopping playback.
    func setVocalReduction(_ value: Double) {
        let clamped = value.isFinite ? max(0, min(1, value)) : 0
        if vocalReduction != clamped {
            vocalReduction = clamped
        }
        vocalRemoverState.vocalReduction = clamped
        if usingStems {
            for index in 0..<stemDecks.count {
                applyStemVolumes(index: index, factor: stemFadeFactor[index])
            }
        }
    }

    func removeTrackFromEngine(trackId: String) {
        baseQueue.removeAll { $0 == trackId }
        activeQueue.removeAll { $0 == trackId }
        if loadedTrackId == trackId {
            cancelStandby()
            stopNode(activeDeck)
            stopStemDeck(0)
            stopStemDeck(1)
            activeNodeScheduled = false
            activeFile = nil
            updateCurrentAudioURL(nil)
            usingStems = false
            isUsingAIStems = false
            vocalRemoverState.requestFilterReset()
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
        for i in 0..<playerNodes.count {
            stopNode(i)
        }
        stopStemDeck(0)
        stopStemDeck(1)
        activeNodeScheduled = false
        activeFile = nil
        updateCurrentAudioURL(nil)
        usingStems = false
        isUsingAIStems = false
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

    // MARK: File loading and scheduling

    /// Resolves the playback URL and falls back to Documents/Resonance/Audio/<lastPathComponent>
    /// when the provider URL is gone.
    private func resolvedPlaybackURL(for track: Track) -> (url: URL?, primary: URL, fallback: URL) {
        let primary = audioURLProvider(track)
        let fallback = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Resonance/Audio")
            .appendingPathComponent(primary.lastPathComponent)
        var isDirectory: ObjCBool = false
        if FileManager.default.fileExists(atPath: primary.path, isDirectory: &isDirectory), !isDirectory.boolValue {
            return (primary, primary, fallback)
        }
        isDirectory = false
        if FileManager.default.fileExists(atPath: fallback.path, isDirectory: &isDirectory), !isDirectory.boolValue {
            return (fallback, primary, fallback)
        }
        return (nil, primary, fallback)
    }

    private func loadAndPlay(trackId: String, autoplay: Bool) {
        guard let track = track(withId: trackId) else {
            playbackError = "Track not found."
            return
        }
        let resolution = resolvedPlaybackURL(for: track)
        guard let url = resolution.url else {
            let storedPath = track.rawAudioStoredPath
            let cleanedRelativePath = track.canonicalAudioStoredPath
            let message = "Audio file is missing for \(track.title). Stored path: \(storedPath). Cleaned relative path: \(cleanedRelativePath). Primary URL: \(resolution.primary.path). Fallback URL: \(resolution.fallback.path). Re-import the track to restore it."
            playbackError = message
            NSLog("[Playback] %@", message)
            return
        }
        if url != resolution.primary {
            NSLog("[Playback] Using fallback audio URL for %@: %@ (primary was %@)", track.title, url.path, resolution.primary.path)
        }
        cancelStandby()
        let deckIdx = activeDeck
        vocalRemoverState.requestFilterReset()
        loadedTrackId = trackId
        currentTrackId = trackId
        setCurrentTime(0)
        duration = track.duration
        playbackError = nil
        crossfadeStarted = false
        queueIndex = activeQueue.firstIndex(of: trackId) ?? queueIndex

        let file: AVAudioFile
        do {
            file = try AVAudioFile(forReading: url)
        } catch {
            stopNode(deckIdx)
            stopStemDeck(0)
            stopStemDeck(1)
            activeNodeScheduled = false
            activeFile = nil
            updateCurrentAudioURL(nil)
            usingStems = false
            isUsingAIStems = false
            isPlaying = false
            playbackError = "Could not open \(track.title) at \(url.path): \(error.localizedDescription)"
            NSLog("[Playback] %@", playbackError ?? "")
            updateNowPlaying()
            return
        }
        let sampleRate = file.processingFormat.sampleRate > 0 ? file.processingFormat.sampleRate : 44100
        activeFile = file
        updateCurrentAudioURL(url)
        activeFileSampleRate = sampleRate
        activeFileFrameCount = file.length
        activeStartFrame = 0
        activeStartTime = 0
        vocalRemoverState.bypass = file.processingFormat.channelCount < 2
        if file.length > 0 {
            duration = Double(file.length) / sampleRate
        }
        stopNode(deckIdx)
        playerNodes[deckIdx].volume = 1
        stopStemDeck(activeStemDeck)
        stopStemDeck(1 - activeStemDeck)

        if StemSeparationManager.shared.hasStems(for: trackId) {
            do {
                try loadStemDeck(index: activeStemDeck, trackId: trackId, startFrame: 0, startTime: nil)
                usingStems = true
                isUsingAIStems = true
                updateCurrentAudioURL(url)
                activeNodeScheduled = false
                duration = Double(activeStemFrameCount) / max(1, activeStemSampleRate)
                applyStemVolumes(index: activeStemDeck, factor: 1)
                if autoplay {
                    ensureEngineRunning()
                    if engine.isRunning {
                        startStemDeck(at: activeStemDeck)
                        isPlaying = true
                        onTrackPlayed?(trackId)
                    } else {
                        isPlaying = false
                    }
                } else {
                    isPlaying = false
                }
                updateNowPlaying()
                return
            } catch {
                stopStemDeck(activeStemDeck)
            }
        }

        usingStems = false
        isUsingAIStems = false
        scheduleFile(file, onNode: deckIdx, startingFrame: 0)
        activeNodeScheduled = true
        if autoplay {
            ensureEngineRunning()
            if engine.isRunning {
                playerNodes[deckIdx].play()
                isPlaying = true
                onTrackPlayed?(trackId)
            } else {
                isPlaying = false
            }
        } else {
            isPlaying = false
        }
        updateNowPlaying()
    }

    private func scheduleFile(_ file: AVAudioFile, onNode index: Int, startingFrame: AVAudioFramePosition) {
        let node = playerNodes[index]
        nodeGenerations[index] += 1
        let gen = nodeGenerations[index]
        let totalFrames = file.length
        let remaining = max(0, totalFrames - startingFrame)
        guard remaining > 0 else { return }
        node.scheduleSegment(
            file,
            startingFrame: startingFrame,
            frameCount: AVAudioFrameCount(remaining),
            at: nil,
            completionCallbackType: .dataPlayedBack
        ) { [weak self] _ in
            DispatchQueue.main.async {
                guard let self else { return }
                guard self.nodeGenerations[index] == gen else { return }
                guard self.activeDeck == index, !self.usingStems else { return }
                self.activeNodeScheduled = false
                self.handleTrackEnded()
            }
        }
    }

    private func stopNode(_ index: Int) {
        nodeGenerations[index] += 1
        playerNodes[index].stop()
        playerNodes[index].volume = 1
        deckFadeFactor[index] = 1
    }

    private func framePosition(for seconds: Double) -> AVAudioFramePosition {
        if usingStems {
            let sr = activeStemSampleRate > 0 ? activeStemSampleRate : 44100
            let frame = AVAudioFramePosition((max(0, seconds) * sr).rounded())
            return max(0, min(frame, activeStemFrameCount))
        }
        let sr = activeFileSampleRate > 0 ? activeFileSampleRate : 44100
        let frame = AVAudioFramePosition((max(0, seconds) * sr).rounded())
        if let file = activeFile {
            return max(0, min(frame, file.length))
        }
        return max(0, frame)
    }

    private func rescheduleActiveFromCurrentTime() {
        guard let file = activeFile else { return }
        stopNode(activeDeck)
        let startFrame = framePosition(for: currentTime)
        activeStartFrame = startFrame
        activeStartTime = Double(startFrame) / max(1, activeFileSampleRate)
        scheduleFile(file, onNode: activeDeck, startingFrame: startFrame)
        activeNodeScheduled = true
    }

    private func rescheduleActiveStemsFromCurrentTime() {
        let deck = stemDecks[activeStemDeck]
        guard deck.vocalFile != nil, deck.instrumentalFile != nil else { return }
        stopStemDeck(activeStemDeck)
        let startFrame = framePosition(for: currentTime)
        activeStartFrame = startFrame
        activeStartTime = Double(startFrame) / max(1, activeStemSampleRate)
        scheduleStemDeck(index: activeStemDeck, startingFrame: startFrame)
    }

    // MARK: AI stem playback

    private func loadStemDeck(index: Int, trackId: String, startFrame: AVAudioFramePosition?, startTime: Double?) throws {
        let manager = StemSeparationManager.shared
        let vocalURL = manager.vocalsURL(for: trackId)
        let instrumentalURL = manager.instrumentsURL(for: trackId)
        guard FileManager.default.fileExists(atPath: vocalURL.path) else {
            let message = "Cached vocal stem is missing at \(vocalURL.path) for track \(trackId). Separate stems again for this track."
            NSLog("[Stems] %@", message)
            throw StemSeparationError.separationFailed(message)
        }
        guard FileManager.default.fileExists(atPath: instrumentalURL.path) else {
            let message = "Cached instrumental stem is missing at \(instrumentalURL.path) for track \(trackId). Separate stems again for this track."
            NSLog("[Stems] %@", message)
            throw StemSeparationError.separationFailed(message)
        }
        let vocalFile = try AVAudioFile(forReading: vocalURL)
        let instrumentalFile = try AVAudioFile(forReading: instrumentalURL)
        let sr = vocalFile.processingFormat.sampleRate > 0 ? vocalFile.processingFormat.sampleRate : 44100
        let frames = min(vocalFile.length, instrumentalFile.length)
        guard frames > 0 else {
            throw StemSeparationError.separationFailed("The cached stem files are empty.")
        }
        let deck = stemDecks[index]
        stopStemDeck(index)
        deck.vocalFile = vocalFile
        deck.instrumentalFile = instrumentalFile
        deck.trackId = trackId
        deck.sampleRate = sr
        deck.frameCount = frames
        let requested = startFrame ?? AVAudioFramePosition((max(0, startTime ?? 0) * sr).rounded())
        let start = max(0, min(requested, frames))
        scheduleStemDeck(index: index, startingFrame: start)
        if index == activeStemDeck {
            activeStemSampleRate = sr
            activeStemFrameCount = frames
            activeStartFrame = start
            activeStartTime = Double(start) / max(1, sr)
        }
    }

    private func scheduleStemDeck(index: Int, startingFrame: AVAudioFramePosition) {
        let deck = stemDecks[index]
        guard let vocalFile = deck.vocalFile, let instrumentalFile = deck.instrumentalFile else { return }
        deck.generation += 1
        let generation = deck.generation
        let remaining = max(0, deck.frameCount - startingFrame)
        guard remaining > 0 else { return }
        let count = AVAudioFrameCount(remaining)
        deck.vocalNode.scheduleSegment(
            vocalFile,
            startingFrame: startingFrame,
            frameCount: count,
            at: nil,
            completionCallbackType: .dataPlayedBack
        ) { [weak self] _ in
            DispatchQueue.main.async {
                guard let self else { return }
                guard self.stemDecks[index].generation == generation else { return }
                guard self.usingStems, self.activeStemDeck == index else { return }
                self.stemDecks[index].scheduled = false
                self.handleTrackEnded()
            }
        }
        deck.instrumentalNode.scheduleSegment(
            instrumentalFile,
            startingFrame: startingFrame,
            frameCount: count,
            at: nil,
            completionCallbackType: .dataPlayedBack
        ) { _ in }
        deck.scheduled = true
    }

    private func stopStemDeck(_ index: Int) {
        let deck = stemDecks[index]
        deck.generation += 1
        deck.vocalNode.stop()
        deck.instrumentalNode.stop()
        deck.vocalNode.volume = 1
        deck.instrumentalNode.volume = 1
        deck.scheduled = false
        stemFadeFactor[index] = 1
    }

    private func applyStemVolumes(index: Int, factor: Float) {
        let clampedFactor = max(0, min(1, factor))
        stemFadeFactor[index] = clampedFactor
        let deck = stemDecks[index]
        let reduction = Float(vocalReduction)
        deck.vocalNode.volume = max(0, min(1, (1 - reduction) * clampedFactor))
        deck.instrumentalNode.volume = clampedFactor
    }

    private func sharedStartTime() -> AVAudioTime {
        let hostTime = mach_absolute_time() + AVAudioTime.hostTime(forSeconds: 0.08)
        return AVAudioTime(hostTime: hostTime)
    }

    private func startStemDeck(at index: Int) {
        let deck = stemDecks[index]
        let startTime = sharedStartTime()
        applyStemVolumes(index: index, factor: 1)
        deck.vocalNode.play(at: startTime)
        deck.instrumentalNode.play(at: startTime)
    }

    private func handleStemsReady(_ trackId: String) {
        guard loadedTrackId == trackId, !usingStems else { return }
        switchToStemsForCurrentTrack()
    }

    private func switchToStemsForCurrentTrack() {
        guard let trackId = loadedTrackId,
              !usingStems,
              StemSeparationManager.shared.hasStems(for: trackId) else { return }
        let wasPlaying = isPlaying
        let time = currentTime
        let liveSourceURL = currentAudioURL
        cancelStandby()
        let oldDeck = activeDeck
        stopNode(oldDeck)
        activeNodeScheduled = false
        do {
            try loadStemDeck(index: activeStemDeck, trackId: trackId, startFrame: nil, startTime: time)
        } catch {
            if let file = activeFile {
                let startFrame = framePosition(for: time)
                activeStartFrame = startFrame
                activeStartTime = Double(startFrame) / max(1, activeFileSampleRate)
                scheduleFile(file, onNode: oldDeck, startingFrame: startFrame)
                activeNodeScheduled = true
                if wasPlaying {
                    ensureEngineRunning()
                    if engine.isRunning { playerNodes[oldDeck].play() }
                }
            }
            return
        }
        usingStems = true
        isUsingAIStems = true
        updateCurrentAudioURL(liveSourceURL)
        duration = Double(activeStemFrameCount) / max(1, activeStemSampleRate)
        applyStemVolumes(index: activeStemDeck, factor: 1)
        if wasPlaying {
            ensureEngineRunning()
            if engine.isRunning { startStemDeck(at: activeStemDeck) }
        }
        updateNowPlaying()
    }

    // MARK: Time updates, gapless and crossfade

    private func startTimeUpdates() {
        let link = CADisplayLink(target: self, selector: #selector(handleDisplayLink(_:)))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 30, maximum: 60, preferred: 60)
        link.add(to: .main, forMode: .common)
        displayLink = link
    }

    @objc private func handleDisplayLink(_ link: CADisplayLink) {
        guard isPlaying, loadedTrackId != nil else { return }
        updatePlaybackTime()
    }

    private func updatePlaybackTime() {
        let node = usingStems ? stemDecks[activeStemDeck].vocalNode : playerNodes[activeDeck]
        if let nodeTime = node.lastRenderTime, let playerTime = node.playerTime(forNodeTime: nodeTime) {
            let elapsed = Double(playerTime.sampleTime) / max(1, playerTime.sampleRate)
            let t = activeStartTime + elapsed
            let upper = duration > 0 ? duration : t
            setCurrentTime(max(0, min(t, upper)))
        }
        if abs(currentTime - lastNowPlayingUpdate) >= 1.0 {
            updateNowPlayingProgress(currentTime)
        }
        checkTransitions()
    }

    private func checkTransitions() {
        guard isPlaying, loadedTrackId != nil, !crossfadeStarted, duration > 0 else { return }
        let remaining = duration - currentTime
        guard nextTrackId() != nil else { return }
        let involvesStems = usingStems || standbyIsStems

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
                if involvesStems {
                    startCrossfade(duration: 0.15)
                } else {
                    completeTransition(toTrackId: nextTrackId() ?? loadedTrackId ?? "")
                }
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
                resume()
            } else {
                cancelStandby()
                queueIndex = activeQueue.firstIndex(of: nextId) ?? queueIndex
                loadAndPlay(trackId: nextId, autoplay: true)
            }
        } else {
            isPlaying = false
            setCurrentTime(duration)
            if usingStems {
                stemDecks[activeStemDeck].vocalNode.pause()
                stemDecks[activeStemDeck].instrumentalNode.pause()
            } else {
                playerNodes[activeDeck].pause()
            }
            activeNodeScheduled = false
            updateNowPlaying()
        }
    }

    private func prepareStandby() {
        guard !standbyLoading, let nextId = nextTrackId(), nextId != loadedTrackId else { return }
        if standbyTrackId == nextId { return }
        guard let track = track(withId: nextId) else { return }
        let resolution = resolvedPlaybackURL(for: track)

        if StemSeparationManager.shared.hasStems(for: nextId) {
            let standbyStemIdx = 1 - activeStemDeck
            do {
                try loadStemDeck(index: standbyStemIdx, trackId: nextId, startFrame: 0, startTime: nil)
                standbyTrackId = nextId
                standbyIsStems = true
                standbyStemDeckIndex = standbyStemIdx
                standbyDeckIndex = 1 - activeDeck
                standbyFile = nil
                standbyAudioURL = resolution.url
                return
            } catch {
                // Fall back to the original file for this track.
            }
        }

        guard let url = resolution.url else {
            NSLog(
                "[Playback] Standby audio file is missing for %@. Stored path: %@. Cleaned relative path: %@. Primary URL: %@. Fallback URL: %@",
                track.title,
                track.rawAudioStoredPath,
                track.canonicalAudioStoredPath,
                resolution.primary.path,
                resolution.fallback.path
            )
            return
        }
        if url != resolution.primary {
            NSLog("[Playback] Using fallback standby audio URL for %@: %@ (primary was %@)", track.title, url.path, resolution.primary.path)
        }
        let standbyIdx = 1 - activeDeck
        do {
            let file = try AVAudioFile(forReading: url)
            standbyFile = file
            standbyAudioURL = url
            standbyTrackId = nextId
            standbyIsStems = false
            standbyDeckIndex = standbyIdx
            stopNode(standbyIdx)
            playerNodes[standbyIdx].volume = 1
            scheduleFile(file, onNode: standbyIdx, startingFrame: 0)
        } catch {
            standbyFile = nil
            standbyAudioURL = nil
            standbyTrackId = nil
            standbyIsStems = false
        }
    }

    private func cancelStandby() {
        fadeTimer?.invalidate()
        fadeTimer = nil
        crossfadeStarted = false
        standbyLoading = false
        standbyTrackId = nil
        standbyFile = nil
        standbyAudioURL = nil
        standbyIsStems = false
        stopNode(1 - activeDeck)
        stopStemDeck(1 - activeStemDeck)
    }

    private func startCrossfade(duration: Double? = nil) {
        guard !crossfadeStarted, let standbyId = standbyTrackId, standbyId == nextTrackId() else { return }
        let oldIsStems = usingStems
        let newIsStems = standbyIsStems
        if newIsStems {
            let deck = stemDecks[standbyStemDeckIndex]
            guard deck.vocalFile != nil, deck.instrumentalFile != nil else { return }
        } else {
            guard standbyFile != nil else { return }
        }
        crossfadeStarted = true
        let fade = max(0.05, duration ?? max(0.3, crossfadeSeconds))
        ensureEngineRunning()
        guard engine.isRunning else {
            crossfadeStarted = false
            return
        }
        let startTime = sharedStartTime()
        if newIsStems {
            applyStemVolumes(index: standbyStemDeckIndex, factor: 0)
            stemDecks[standbyStemDeckIndex].vocalNode.play(at: startTime)
            stemDecks[standbyStemDeckIndex].instrumentalNode.play(at: startTime)
        } else {
            let newNode = playerNodes[standbyDeckIndex]
            newNode.volume = 0
            deckFadeFactor[standbyDeckIndex] = 0
            newNode.play(at: startTime)
        }
        let start = Date()
        fadeTimer?.invalidate()
        fadeTimer = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { [weak self] _ in
            guard let self else { return }
            let progress = Float(min(1, max(0, Date().timeIntervalSince(start) / fade)))
            let oldFactor = 1 - progress
            let newFactor = progress
            if oldIsStems {
                self.applyStemVolumes(index: self.activeStemDeck, factor: oldFactor)
            } else {
                self.playerNodes[self.activeDeck].volume = oldFactor
                self.deckFadeFactor[self.activeDeck] = oldFactor
            }
            if newIsStems {
                self.applyStemVolumes(index: self.standbyStemDeckIndex, factor: newFactor)
            } else {
                self.playerNodes[self.standbyDeckIndex].volume = newFactor
                self.deckFadeFactor[self.standbyDeckIndex] = newFactor
            }
            if progress >= 1 {
                self.fadeTimer?.invalidate()
                self.fadeTimer = nil
                self.completeTransition(toTrackId: standbyId)
            }
        }
    }

    private func completeTransition(toTrackId trackId: String) {
        guard let track = track(withId: trackId) else { return }
        let newAudioURL = standbyAudioURL
        fadeTimer?.invalidate()
        fadeTimer = nil
        let oldIsStems = usingStems
        let newIsStems = standbyIsStems
        let oldDeck = activeDeck
        let oldStemDeck = activeStemDeck
        let newDeck = standbyDeckIndex
        let newStemDeck = standbyStemDeckIndex
        ensureEngineRunning()

        if newIsStems {
            let deck = stemDecks[newStemDeck]
            if engine.isRunning && !deck.vocalNode.isPlaying {
                let startTime = sharedStartTime()
                applyStemVolumes(index: newStemDeck, factor: 1)
                deck.vocalNode.play(at: startTime)
                deck.instrumentalNode.play(at: startTime)
            } else {
                applyStemVolumes(index: newStemDeck, factor: 1)
            }
            if oldIsStems {
                stopStemDeck(oldStemDeck)
            } else {
                stopNode(oldDeck)
            }
            activeStemDeck = newStemDeck
            usingStems = true
            isUsingAIStems = true
            activeStemSampleRate = deck.sampleRate
            activeStemFrameCount = deck.frameCount
            activeFile = standbyFile
            standbyFile = nil
            duration = Double(deck.frameCount) / max(1, deck.sampleRate)
            activeStartFrame = 0
            activeStartTime = 0
            activeNodeScheduled = false
        } else {
            let newNode = playerNodes[newDeck]
            newNode.volume = 1
            deckFadeFactor[newDeck] = 1
            if engine.isRunning && !newNode.isPlaying {
                newNode.play()
            }
            if oldIsStems {
                stopStemDeck(oldStemDeck)
            } else {
                stopNode(oldDeck)
            }
            activeDeck = newDeck
            usingStems = false
            isUsingAIStems = false
            activeFile = standbyFile
            standbyFile = nil
            if let file = activeFile {
                let sr = file.processingFormat.sampleRate > 0 ? file.processingFormat.sampleRate : 44100
                activeFileSampleRate = sr
                activeFileFrameCount = file.length
                duration = Double(file.length) / sr
                vocalRemoverState.bypass = file.processingFormat.channelCount < 2
            } else {
                duration = track.duration > 0 ? track.duration : duration
            }
            activeStartFrame = 0
            activeStartTime = 0
            activeNodeScheduled = activeFile != nil
        }

        standbyTrackId = nil
        standbyLoading = false
        standbyAudioURL = nil
        standbyIsStems = false
        crossfadeStarted = false
        vocalRemoverState.requestFilterReset()
        queueIndex = activeQueue.firstIndex(of: trackId) ?? queueIndex
        loadedTrackId = trackId
        currentTrackId = trackId
        updateCurrentAudioURL(newAudioURL)
        setCurrentTime(0)
        isPlaying = true
        updateNowPlaying()
        onTrackPlayed?(trackId)
    }
}

/// One synchronized pair of stem player nodes.
private final class StemDeck {
    let vocalNode = AVAudioPlayerNode()
    let instrumentalNode = AVAudioPlayerNode()
    var vocalFile: AVAudioFile?
    var instrumentalFile: AVAudioFile?
    var trackId: String?
    var generation = 0
    var scheduled = false
    var sampleRate: Double = 44100
    var frameCount: AVAudioFramePosition = 0
}
