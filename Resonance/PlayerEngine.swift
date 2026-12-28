import Foundation
import CoreFoundation
import AVFoundation
import MediaPlayer
import UIKit
import SwiftUI
import Combine
import QuartzCore
import Darwin

/// AVAudioEngine playback engine with two AVAudioPlayerNode decks for gapless playback
/// and crossfades. Both decks feed a shared 10-band AVAudioUnitEQ and then the main mixer,
/// with each player node using the source file format.
final class PlayerEngine: NSObject, ObservableObject {
    @Published var currentTrackId: String? {
        didSet {
            if oldValue != currentTrackId {
                publishSharedPlaybackState()
                refreshDynamicAccentColor()
            }
        }
    }
    /// Accent color taken from the current artwork. Defaults to the system accent.
    @Published var dynamicAccentColor: Color = .accentColor
    @Published var isPlaying = false {
        didSet {
            if oldValue != isPlaying { publishSharedPlaybackState() }
        }
    }
    /// Current playback time. Not @Published on purpose: time ticks are sent through
    /// timePublisher so only views that display time re-render at the observer rate.
    private(set) var currentTime: Double = 0
    /// Publishes playback time on the main queue at 60 Hz.
    let timePublisher = PassthroughSubject<Double, Never>()
    @Published var duration: Double = 0
    @Published var shuffle = false
    /// Playback speed, clamped to 0.5...2.0. Applied live by timePitch with pitch kept natural.
    @Published var playbackRate: Float = 1.0 {
        didSet {
            let clamped = PlayerEngine.clampedPlaybackRate(playbackRate)
            if clamped != playbackRate {
                playbackRate = clamped
                return
            }
            timePitch.rate = clamped
            updateNowPlayingPlaybackState()
        }
    }
    @Published var playbackError: String?
    @Published var isAirPlayActive = false
    @Published var vocalVolume: Float = 1.0 {
        didSet {
            let clamped = max(0, min(1, vocalVolume))
            if clamped != vocalVolume { vocalVolume = clamped }
            vocalPlayerNode.volume = PlayerEngine.perceptualVocalGain(clamped)
        }
    }
    @Published var isSingModeActive = false
    private(set) var isSeeking = false

    var tracksProvider: (() -> [Track]) = { [] }
    var audioURLProvider: ((Track) -> URL) = { $0.resolvedAudioURL }
    var artworkProvider: ((Track) -> UIImage?) = { _ in nil }
    var onTrackPlayed: ((String) -> Void)?

    var skipIntervalSeconds = 10
    var gaplessPlayback = true
    var crossfadeSeconds: Double = 0

    // MARK: AVAudioEngine graph

    private let engine = AVAudioEngine()
    private let playerNodes: [AVAudioPlayerNode] = [AVAudioPlayerNode(), AVAudioPlayerNode()]
    // An effect node has one input, so a small deck mixer sums both decks into it:
    // playerNode -> deckMixer -> timePitch -> eqNode -> engine.mainMixerNode.
    // Stem playback (stemMixer -> makeup gain) joins at deckMixer bus 2, so both
    // single-file and Sing playback share the time pitch and EQ chain.
    private let deckMixer = AVAudioMixerNode()
    private let timePitch = AVAudioUnitTimePitch()
    private let eqNode = AVAudioUnitEQ(numberOfBands: 10)

    static func clampedPlaybackRate(_ rate: Float) -> Float {
        guard rate.isFinite else { return 1.0 }
        return max(0.5, min(2.0, rate))
    }
    private var connectedFormats: [AVAudioFormat?] = [nil, nil]

    // Dual sample-locked stem path. Both stem nodes feed stemMixer, a +6 dB
    // makeup gain node, then the existing deckMixer -> eqNode -> mainMixer path.
    private let vocalPlayerNode = AVAudioPlayerNode()
    private let instrumentalPlayerNode = AVAudioPlayerNode()
    private let stemMixer = AVAudioMixerNode()
    private let stemMakeupGain = AVAudioUnitEQ(numberOfBands: 1)
    private var stemConnectedFormat: AVAudioFormat?
    private var vocalStemFile: AVAudioFile?
    private var instrumentalStemFile: AVAudioFile?
    private var stemGeneration = 0
    private var stemNodesScheduled = false
    private var hasActivatedSingOnce = false

    // MARK: Playback state

    private var activeDeck = 0
    private var loadedTrackId: String?
    private var standbyTrackId: String?
    private var standbyLoading = false
    private var standbyDeckIndex = 1
    private var baseQueue: [String] = []
    private var activeQueue: [String] = []
    private var queueIndex = -1
    private var crossfadeStarted = false
    private var fadeTimer: Timer?
    private var displayLink: CADisplayLink?
    private var notificationTokens: [NSObjectProtocol] = []
    private var lastNowPlayingUpdate = 0.0
    private var wasPlayingBeforeInterruption = false
    private var nowPlayingTrackId: String?
    private var resolvedArtwork: [String: UIImage] = [:]
    private var artworkLoadTask: Task<Void, Never>?
    private let accentExtractionQueue = DispatchQueue(label: "com.cheessyfries.resonance.artwork-accent", qos: .userInitiated)
    private var accentExtractionGeneration: UInt64 = 0
    private var widgetCommandTimer: Timer?
    private var sharedArtworkTrackId: String?
    private var sharedArtworkData: Data?

    private var activeFile: AVAudioFile?
    private var standbyFile: AVAudioFile?
    private var activeFileSampleRate: Double = 44100
    private var activeFileFrameCount: AVAudioFramePosition = 0
    private var activeStartFrame: AVAudioFramePosition = 0
    private var activeStartTime: Double = 0
    private var activeNodeScheduled = false
    private var nodeGenerations: [Int] = [0, 0]
    private var deckFadeFactor: [Float] = [1, 1]

    override init() {
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .default, options: [])
        try? session.setActive(true)
        super.init()
        // Touch the shared separator at launch so it removes leftover
        // compressed .m4a stems in the background once.
        _ = StemSeparatorService.shared
        configureEngine()
        configureRemoteCommands()
        configureNotifications()
        startWidgetCommandObservation()
        startTimeUpdates()
        publishSharedPlaybackState()
    }

    deinit {
        artworkLoadTask?.cancel()
        displayLink?.invalidate()
        fadeTimer?.invalidate()
        widgetCommandTimer?.invalidate()
        CFNotificationCenterRemoveObserver(
            CFNotificationCenterGetDarwinNotifyCenter(),
            Unmanaged.passUnretained(self).toOpaque(),
            CFNotificationName(rawValue: WidgetSyncStore.commandDarwinNotification as CFString),
            nil
        )
        for token in notificationTokens {
            NotificationCenter.default.removeObserver(token)
        }
    }

    // MARK: Engine setup

    private func configureEngine() {
        engine.attach(playerNodes[0])
        engine.attach(playerNodes[1])
        engine.attach(deckMixer)
        engine.attach(timePitch)
        engine.attach(eqNode)
        engine.attach(vocalPlayerNode)
        engine.attach(instrumentalPlayerNode)
        engine.attach(stemMixer)
        engine.attach(stemMakeupGain)
        configureEqualizerBands()
        stemMakeupGain.globalGain = 6.0
        if let band = stemMakeupGain.bands.first {
            band.bypass = true
        }
        stemMakeupGain.bypass = false

        let mixerFormat = engine.mainMixerNode.outputFormat(forBus: 0)
        let graphFormat: AVAudioFormat
        if mixerFormat.sampleRate > 0, mixerFormat.channelCount > 0 {
            graphFormat = mixerFormat
        } else if let standard = AVAudioFormat(standardFormatWithSampleRate: 44100, channels: 2) {
            graphFormat = standard
        } else {
            graphFormat = mixerFormat
        }
        timePitch.rate = PlayerEngine.clampedPlaybackRate(playbackRate)
        timePitch.pitch = 0
        engine.connect(deckMixer, to: timePitch, format: graphFormat)
        engine.connect(timePitch, to: eqNode, format: graphFormat)
        engine.connect(eqNode, to: engine.mainMixerNode, format: graphFormat)
        engine.connect(stemMixer, to: stemMakeupGain, format: graphFormat)
        engine.connect(stemMakeupGain, to: deckMixer, fromBus: 0, toBus: 2, format: graphFormat)
    }

    private func configureEqualizerBands() {
        for (index, band) in eqNode.bands.enumerated() where index < EqualizerBand.frequencies.count {
            band.filterType = .parametric
            band.frequency = EqualizerBand.frequencies[index]
            band.bandwidth = 1.0
            band.gain = 0
            band.bypass = false
        }
        eqNode.bypass = true
        eqNode.globalGain = 0
    }

    /// Routes a player node into the shared deck mixer using the source file format.
    /// The deck mixer feeds the 10-band EQ, which feeds the main mixer.
    private func connectPlayerNode(_ index: Int, format: AVAudioFormat) {
        let node = playerNodes[index]
        if let connected = connectedFormats[index],
           connected.sampleRate == format.sampleRate,
           connected.channelCount == format.channelCount,
           connected.commonFormat == format.commonFormat,
           connected.isInterleaved == format.isInterleaved {
            return
        }
        engine.disconnectNodeOutput(node)
        engine.connect(
            node,
            to: deckMixer,
            fromBus: 0,
            toBus: AVAudioNodeBus(index),
            format: format
        )
        connectedFormats[index] = format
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
            if isSingModeActive {
                rescheduleStemsFromCurrentTime(autoplay: true)
            } else {
                rescheduleActiveFromCurrentTime()
                playerNodes[activeDeck].play()
            }
        }
    }

    // MARK: Widget shared state

    /// Writes the current playback state into the App Group store and reloads widgets.
    private func publishSharedPlaybackState() {
        guard let track = track(withId: currentTrackId) else {
            sharedArtworkTrackId = nil
            sharedArtworkData = nil
            WidgetSyncStore.savePlaybackState(
                title: "",
                artist: "",
                album: "",
                isPlaying: false,
                trackId: nil,
                artworkData: nil
            )
            return
        }
        let candidate = resolvedArtwork[track.id] ?? artworkProvider(track)
        // The lock screen placeholder must not be saved as widget artwork.
        // Missing source artwork saves nil so the widget shows its placeholder.
        let image: UIImage? = (candidate === PlayerEngine.placeholderArtwork) ? nil : candidate
        if sharedArtworkTrackId != track.id || (sharedArtworkData == nil && image != nil) {
            sharedArtworkData = WidgetSyncStore.compressedArtworkJPEG(from: image)
            sharedArtworkTrackId = track.id
        }
        WidgetSyncStore.savePlaybackState(
            title: track.title,
            artist: track.artist,
            album: track.album,
            isPlaying: isPlaying,
            trackId: track.id,
            artworkData: sharedArtworkData
        )
    }

    /// Polls the shared command channel while active, listens for the Darwin
    /// notification posted by widget buttons, and reads pending commands when
    /// the app becomes active so button taps reach the player right away.
    private func startWidgetCommandObservation() {
        widgetCommandTimer?.invalidate()
        let timer = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
            self?.processPendingWidgetCommand()
        }
        RunLoop.main.add(timer, forMode: .common)
        widgetCommandTimer = timer
        CFNotificationCenterAddObserver(
            CFNotificationCenterGetDarwinNotifyCenter(),
            Unmanaged.passUnretained(self).toOpaque(),
            PlayerEngine.darwinCommandCallback,
            WidgetSyncStore.commandDarwinNotification as CFString,
            nil,
            .deliverImmediately
        )
        notificationTokens.append(NotificationCenter.default.addObserver(
            forName: UIApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.processPendingWidgetCommand()
        })
        DispatchQueue.main.async { [weak self] in
            self?.processPendingWidgetCommand()
        }
    }

    /// C callback for the Darwin notification. It hops to the main queue and
    /// runs the pending widget command in this engine at once.
    private static let darwinCommandCallback: CFNotificationCallback = { _, observer, _, _, _ in
        guard let observer else { return }
        let engine = Unmanaged<PlayerEngine>.fromOpaque(UnsafeRawPointer(observer)).takeUnretainedValue()
        DispatchQueue.main.async {
            engine.processPendingWidgetCommand()
        }
    }

    /// Runs a widget toggle/next command for the expected track. Stale or idle
    /// commands are dropped safely so the app never crashes.
    func processPendingWidgetCommand() {
        guard let command = WidgetSyncStore.loadPendingCommand() else { return }
        guard let expected = command.expectedTrackId else {
            WidgetSyncStore.markCommandHandled(timestamp: command.timestamp)
            return
        }
        guard let current = currentTrackId ?? loadedTrackId else {
            // The app may still be restoring the last track. Leave the command pending.
            return
        }
        guard expected == current else {
            WidgetSyncStore.markCommandHandled(timestamp: command.timestamp)
            return
        }
        switch command.action {
        case .togglePlayPause:
            togglePlay()
        case .next:
            next()
        }
        WidgetSyncStore.markCommandHandled(timestamp: command.timestamp)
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
            // positionTime is media time. seek(to:) maps it to source frames, so it
            // stays correct at any playback rate.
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

    /// Writes the full Now Playing info set when a track starts or the displayed
    /// track changes. Always includes the static artwork (cached, or a placeholder
    /// that is replaced in place once artwork resolution completes).
    private func updateNowPlaying() {
        guard let track = track(withId: currentTrackId) else {
            nowPlayingTrackId = nil
            MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
            if #available(iOS 13.0, *) {
                MPNowPlayingInfoCenter.default().playbackState = .stopped
            }
            return
        }
        nowPlayingTrackId = track.id
        let artwork = resolvedArtwork[track.id] ?? PlayerEngine.placeholderArtwork
        let info: [String: Any] = [
            MPMediaItemPropertyTitle: track.title,
            MPMediaItemPropertyArtist: track.artist,
            MPMediaItemPropertyAlbumTitle: track.album,
            MPMediaItemPropertyPlaybackDuration: duration > 0 ? duration : track.duration,
            MPMediaItemPropertyArtwork: MPMediaItemArtwork(boundsSize: artwork.size) { _ in artwork },
            MPNowPlayingInfoPropertyElapsedPlaybackTime: currentTime,
            MPNowPlayingInfoPropertyPlaybackRate: isPlaying ? Double(playbackRate) : 0.0,
            MPNowPlayingInfoPropertyDefaultPlaybackRate: Double(playbackRate)
        ]
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
        if #available(iOS 13.0, *) {
            MPNowPlayingInfoCenter.default().playbackState = isPlaying ? .playing : .paused
        }
        lastNowPlayingUpdate = currentTime
        if resolvedArtwork[track.id] == nil {
            resolveArtwork(for: track)
        }
    }

    /// Updates play/pause state in place so the existing artwork is kept.
    private func updateNowPlayingPlaybackState() {
        guard let track = track(withId: currentTrackId) else {
            updateNowPlaying()
            return
        }
        if nowPlayingTrackId == track.id,
           var info = MPNowPlayingInfoCenter.default().nowPlayingInfo {
            info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = currentTime
            info[MPNowPlayingInfoPropertyPlaybackRate] = isPlaying ? Double(playbackRate) : 0.0
            info[MPNowPlayingInfoPropertyDefaultPlaybackRate] = Double(playbackRate)
            info[MPMediaItemPropertyPlaybackDuration] = duration > 0 ? duration : track.duration
            MPNowPlayingInfoCenter.default().nowPlayingInfo = info
            if #available(iOS 13.0, *) {
                MPNowPlayingInfoCenter.default().playbackState = isPlaying ? .playing : .paused
            }
            lastNowPlayingUpdate = currentTime
        } else {
            updateNowPlaying()
        }
    }

    /// Periodic progress update. Modifies only elapsed time, duration, rate and
    /// playback state in the existing dictionary so artwork is never wiped.
    private func updateNowPlayingProgress(_ time: Double) {
        guard var info = MPNowPlayingInfoCenter.default().nowPlayingInfo else { return }
        info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = time
        info[MPNowPlayingInfoPropertyPlaybackRate] = isPlaying ? Double(playbackRate) : 0.0
        info[MPNowPlayingInfoPropertyDefaultPlaybackRate] = Double(playbackRate)
        if duration > 0 { info[MPMediaItemPropertyPlaybackDuration] = duration }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
        if #available(iOS 13.0, *) {
            MPNowPlayingInfoCenter.default().playbackState = isPlaying ? .playing : .paused
        }
        lastNowPlayingUpdate = time
    }

    // MARK: Lock Screen artwork resolution

    /// Resolves static artwork in this order: embedded artwork from AVAsset
    /// common metadata, artwork extracted at import, folder cover image
    /// (cover.jpg or cover.png), then a clean placeholder image.
    private func resolveArtwork(for track: Track) {
        let trackId = track.id
        let audioURL = resolvedPlaybackURL(for: track).url ?? track.resolvedAudioURL
        let extracted = artworkProvider(track)
        artworkLoadTask?.cancel()
        artworkLoadTask = Task { @MainActor [weak self] in
            var image: UIImage? = await PlayerEngine.embeddedArtwork(from: audioURL)
            guard !Task.isCancelled else { return }
            if image == nil {
                image = extracted
            }
            if image == nil {
                image = PlayerEngine.folderCoverArtwork(for: audioURL)
            }
            guard !Task.isCancelled else { return }
            let resolved = image ?? PlayerEngine.placeholderArtwork
            self?.resolvedArtwork[trackId] = resolved
            guard let self, self.currentTrackId == trackId else { return }
            self.applyArtwork(resolved)
            self.publishSharedPlaybackState()
            self.refreshDynamicAccentColor()
        }
    }

    /// Extracts a readable accent color from the current track's artwork off the main
    /// thread. Stale work is dropped when the track changes or playback is cleared.
    private func refreshDynamicAccentColor() {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { [weak self] in self?.refreshDynamicAccentColor() }
            return
        }
        accentExtractionGeneration &+= 1
        let generation = accentExtractionGeneration
        guard let track = track(withId: currentTrackId) else {
            dynamicAccentColor = .accentColor
            return
        }
        let trackId = track.id
        let artworkName = track.artworkName
        let resolved = resolvedArtwork[trackId]
        let resolvedImage: UIImage? = (resolved === PlayerEngine.placeholderArtwork) ? nil : resolved
        accentExtractionQueue.async { [weak self] in
            var sourceImage: UIImage?
            if let artworkName, !artworkName.isEmpty {
                sourceImage = LibraryStore.shared.artworkThumbnail(named: artworkName, maxPixelSize: 64)
            }
            if sourceImage == nil, let resolvedImage {
                sourceImage = resolvedImage
            }
            let extracted = sourceImage.flatMap { ArtworkColorExtractor.accentColor(from: $0) }
            DispatchQueue.main.async { [weak self] in
                guard let self,
                      self.accentExtractionGeneration == generation,
                      self.currentTrackId == trackId else { return }
                self.dynamicAccentColor = extracted.map { Color(uiColor: $0) } ?? Color.accentColor
            }
        }
    }

    /// Replaces artwork in the existing Now Playing dictionary without rebuilding it.
    private func applyArtwork(_ image: UIImage) {
        guard var info = MPNowPlayingInfoCenter.default().nowPlayingInfo else { return }
        info[MPMediaItemPropertyArtwork] = MPMediaItemArtwork(boundsSize: image.size) { _ in image }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }

    private static func embeddedArtwork(from url: URL) async -> UIImage? {
        let asset = AVURLAsset(url: url)
        guard let metadata = try? await asset.load(.commonMetadata) else { return nil }
        for item in metadata {
            let identifier = item.identifier?.rawValue.lowercased() ?? ""
            let commonKey = item.commonKey?.rawValue.lowercased() ?? ""
            let isArtwork = identifier == "common/artwork"
                || identifier.contains("artwork")
                || identifier.contains("covr")
                || commonKey == "artwork"
            guard isArtwork else { continue }
            if let data = try? await item.load(.dataValue), let image = UIImage(data: data) {
                return image
            }
        }
        return nil
    }

    private static func folderCoverArtwork(for audioURL: URL) -> UIImage? {
        let directory = audioURL.deletingLastPathComponent()
        let fm = FileManager.default
        for name in ["cover.jpg", "cover.png"] {
            let url = directory.appendingPathComponent(name)
            if fm.fileExists(atPath: url.path), let image = UIImage(contentsOfFile: url.path) {
                return image
            }
        }
        guard let entries = try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) else {
            return nil
        }
        for name in ["cover.jpg", "cover.png"] {
            if let match = entries.first(where: { $0.lastPathComponent.lowercased() == name }),
               let image = UIImage(contentsOfFile: match.path) {
                return image
            }
        }
        return nil
    }

    private static let placeholderArtwork: UIImage = makePlaceholderArtwork()

    private static func makePlaceholderArtwork() -> UIImage {
        let size = CGSize(width: 640, height: 640)
        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 1
        format.opaque = true
        let renderer = UIGraphicsImageRenderer(size: size, format: format)
        return renderer.image { context in
            let cg = context.cgContext
            let colors = [
                UIColor(red: 0.23, green: 0.25, blue: 0.34, alpha: 1).cgColor,
                UIColor(red: 0.07, green: 0.08, blue: 0.12, alpha: 1).cgColor
            ] as CFArray
            if let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors, locations: [0, 1]) {
                cg.drawLinearGradient(
                    gradient,
                    start: .zero,
                    end: CGPoint(x: size.width, y: size.height),
                    options: []
                )
            }
            let config = UIImage.SymbolConfiguration(pointSize: 220, weight: .semibold)
            if let symbol = UIImage(systemName: "music.note", withConfiguration: config)?
                .withTintColor(UIColor(white: 1, alpha: 0.5), renderingMode: .alwaysOriginal) {
                let rect = CGRect(
                    x: (size.width - symbol.size.width) / 2,
                    y: (size.height - symbol.size.height) / 2,
                    width: symbol.size.width,
                    height: symbol.size.height
                )
                symbol.draw(in: rect)
            }
        }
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

    // MARK: Equalizer

    /// Applies the master switch and all 10 band gains on the main thread.
    /// Bypassed or Flat settings leave the audio path untouched.
    func setEQ(enabled: Bool, gains: [Double]) {
        let normalized = EqualizerBand.normalized(gains)
        if Thread.isMainThread {
            applyEqualizer(enabled: enabled, gains: normalized)
        } else {
            DispatchQueue.main.async { [weak self] in
                self?.applyEqualizer(enabled: enabled, gains: normalized)
            }
        }
    }

    private func applyEqualizer(enabled: Bool, gains: [Double]) {
        let normalized = EqualizerBand.normalized(gains)
        let hasNonZeroGain = normalized.contains { abs($0) >= 0.001 }
        let shouldProcess = enabled && hasNonZeroGain

        if shouldProcess {
            eqNode.globalGain = Float(EqualizerBand.preampGain(for: normalized))
            for (index, band) in eqNode.bands.enumerated() where index < normalized.count {
                band.gain = Float(normalized[index])
            }
            eqNode.bypass = false
        } else {
            eqNode.bypass = true
            eqNode.globalGain = 0
            for (index, band) in eqNode.bands.enumerated() where index < normalized.count {
                band.gain = Float(normalized[index])
            }
        }
    }

    // MARK: Sing mode (dual stem playback)

    private static func perceptualVocalGain(_ normalized: Float) -> Float {
        let x = max(0, min(1, normalized))
        return x * x * (3 - 2 * x)
    }

    private func applyVocalVolume() {
        vocalPlayerNode.volume = PlayerEngine.perceptualVocalGain(vocalVolume)
    }

    /// Routes the two stem nodes into the stem mixer using the stem file format.
    /// Vocal goes to bus 0 and instrumental goes to bus 1. The stem mixer feeds
    /// the +6 dB makeup node, which feeds the existing deckMixer -> 10-band EQ
    /// -> main mixer chain.
    private func connectStemNodes(format: AVAudioFormat) {
        if let connected = stemConnectedFormat,
           connected.sampleRate == format.sampleRate,
           connected.channelCount == format.channelCount,
           connected.commonFormat == format.commonFormat,
           connected.isInterleaved == format.isInterleaved {
            return
        }
        engine.disconnectNodeOutput(vocalPlayerNode)
        engine.disconnectNodeOutput(instrumentalPlayerNode)
        engine.connect(vocalPlayerNode, to: stemMixer, fromBus: 0, toBus: 0, format: format)
        engine.connect(instrumentalPlayerNode, to: stemMixer, fromBus: 0, toBus: 1, format: format)
        stemConnectedFormat = format
    }

    private enum StemOpenError: LocalizedError {
        case unreadable(String, String)
        case empty(String)

        var errorDescription: String? {
            switch self {
            case .unreadable(let file, let message):
                return "Could not read the separated stem file \(file): \(message)"
            case .empty(let file):
                return "The separated stem file \(file) is empty."
            }
        }
    }

    /// Opens vocals.caf and instrumental.caf with AVAudioFile. Throws with the
    /// real CoreAudio error when either file cannot be read.
    private func openStemFiles(_ stems: StemSeparatorService.StemPaths) throws -> (vocal: AVAudioFile, instrumental: AVAudioFile) {
        let vocal: AVAudioFile
        let instrumental: AVAudioFile
        do {
            vocal = try AVAudioFile(forReading: stems.vocals)
        } catch {
            throw StemOpenError.unreadable(stems.vocals.lastPathComponent, error.localizedDescription)
        }
        do {
            instrumental = try AVAudioFile(forReading: stems.instrumental)
        } catch {
            throw StemOpenError.unreadable(stems.instrumental.lastPathComponent, error.localizedDescription)
        }
        guard vocal.length > 0 else { throw StemOpenError.empty(stems.vocals.lastPathComponent) }
        guard instrumental.length > 0 else { throw StemOpenError.empty(stems.instrumental.lastPathComponent) }
        return (vocal, instrumental)
    }

    private func stopStemNodes() {
        stemGeneration += 1
        vocalPlayerNode.stop()
        instrumentalPlayerNode.stop()
        stemNodesScheduled = false
    }

    /// Schedules both stems for the same frame range. Both nodes are started
    /// with the same future host time in startStemNodesPlaying().
    private func scheduleStemNodes(fromFrame startFrame: AVAudioFramePosition) -> Bool {
        guard let vocalFile = vocalStemFile, let instFile = instrumentalStemFile else { return false }
        let vocalRemaining = max(0, vocalFile.length - startFrame)
        let instRemaining = max(0, instFile.length - startFrame)
        let frames = min(vocalRemaining, instRemaining)
        guard frames > 0 else { return false }
        stemGeneration += 1
        let generation = stemGeneration
        let frameCount = AVAudioFrameCount(frames)
        vocalPlayerNode.scheduleSegment(
            vocalFile,
            startingFrame: startFrame,
            frameCount: frameCount,
            at: nil,
            completionCallbackType: .dataPlayedBack,
            completionHandler: nil
        )
        instrumentalPlayerNode.scheduleSegment(
            instFile,
            startingFrame: startFrame,
            frameCount: frameCount,
            at: nil,
            completionCallbackType: .dataPlayedBack
        ) { [weak self] _ in
            DispatchQueue.main.async {
                guard let self else { return }
                guard self.stemGeneration == generation else { return }
                guard self.isSingModeActive, self.stemNodesScheduled else { return }
                self.stemNodesScheduled = false
                self.activeNodeScheduled = false
                self.handleTrackEnded()
            }
        }
        stemNodesScheduled = true
        return true
    }

    private func startStemNodesPlaying() {
        guard stemNodesScheduled else { return }
        ensureEngineRunning()
        guard engine.isRunning else {
            isPlaying = false
            return
        }
        let startTime = sharedStartTime()
        vocalPlayerNode.play(at: startTime)
        instrumentalPlayerNode.play(at: startTime)
        isPlaying = true
    }

    private func startDualStemPlayback(
        files: (vocal: AVAudioFile, instrumental: AVAudioFile),
        at time: Double,
        autoplay: Bool
    ) -> Bool {
        vocalStemFile = files.vocal
        instrumentalStemFile = files.instrumental
        let format = files.instrumental.processingFormat
        connectStemNodes(format: format)
        vocalPlayerNode.volume = PlayerEngine.perceptualVocalGain(vocalVolume)
        instrumentalPlayerNode.volume = 1.0
        let sr = format.sampleRate > 0 ? format.sampleRate : 44100
        activeFileSampleRate = sr
        activeFileFrameCount = files.instrumental.length
        let limit = min(files.vocal.length, files.instrumental.length)
        let stemDuration = Double(limit) / sr
        if stemDuration > 0 { duration = stemDuration }
        let clamped = max(0, min(time, stemDuration > 0 ? stemDuration : time))
        setCurrentTime(clamped)
        stopStemNodes()
        let startFrame = stemFramePosition(for: clamped, limit: limit)
        activeStartFrame = startFrame
        activeStartTime = Double(startFrame) / max(1, sr)
        guard startFrame < limit else {
            isPlaying = false
            updateNowPlayingPlaybackState()
            return true
        }
        guard scheduleStemNodes(fromFrame: startFrame) else { return false }
        if autoplay {
            startStemNodesPlaying()
        } else {
            isPlaying = false
        }
        return true
    }

    private func stemFramePosition(for seconds: Double, limit: AVAudioFramePosition?) -> AVAudioFramePosition {
        let sr = activeFileSampleRate > 0 ? activeFileSampleRate : 44100
        let frame = AVAudioFramePosition((max(0, seconds) * sr).rounded())
        let upper = limit ?? instrumentalStemFile?.length ?? frame
        return max(0, min(frame, upper))
    }

    private func rescheduleStemsFromCurrentTime(autoplay: Bool) {
        guard let vocalFile = vocalStemFile, let instFile = instrumentalStemFile else { return }
        stopStemNodes()
        let limit = min(vocalFile.length, instFile.length)
        let startFrame = stemFramePosition(for: currentTime, limit: limit)
        activeStartFrame = startFrame
        activeStartTime = Double(startFrame) / max(1, activeFileSampleRate)
        guard startFrame < limit else {
            isPlaying = false
            updateNowPlayingPlaybackState()
            return
        }
        guard scheduleStemNodes(fromFrame: startFrame) else { return }
        if autoplay {
            startStemNodesPlaying()
        } else {
            isPlaying = false
        }
    }

    private func restoreSinglePlayback(at time: Double, autoplay: Bool) {
        guard let file = activeFile else {
            isPlaying = false
            return
        }
        let sr = file.processingFormat.sampleRate > 0 ? file.processingFormat.sampleRate : 44100
        activeFileSampleRate = sr
        activeFileFrameCount = file.length
        if file.length > 0 { duration = Double(file.length) / sr }
        let clamped = max(0, min(time, duration > 0 ? duration : time))
        setCurrentTime(clamped)
        stopNode(activeDeck)
        activeNodeScheduled = false
        let startFrame = framePosition(for: clamped)
        activeStartFrame = startFrame
        activeStartTime = Double(startFrame) / max(1, sr)
        guard startFrame < file.length else {
            isPlaying = false
            return
        }
        connectPlayerNode(activeDeck, format: file.processingFormat)
        scheduleFile(file, onNode: activeDeck, startingFrame: startFrame)
        activeNodeScheduled = true
        if autoplay {
            ensureEngineRunning()
            if engine.isRunning {
                playerNodes[activeDeck].play()
                isPlaying = true
            } else {
                isPlaying = false
            }
        } else {
            isPlaying = false
        }
    }

    /// Current timestamp from the active node when possible, so Sing mode
    /// switches keep the exact playback position.
    private func exactCurrentTimestamp() -> Double {
        let node: AVAudioPlayerNode = isSingModeActive ? instrumentalPlayerNode : playerNodes[activeDeck]
        if let nodeTime = node.lastRenderTime, let playerTime = node.playerTime(forNodeTime: nodeTime) {
            return clampedSourceTime(sourceTime(from: playerTime))
        }
        return currentTime
    }

    /// Turns Sing mode on for the current track when cached stems exist.
    @discardableResult
    func activateSingMode() -> Bool {
        guard let track = track(withId: currentTrackId) else { return false }
        // cachedStems validates both .caf stems and removes a corrupt folder.
        guard let stems = StemSeparatorService.shared.cachedStems(for: track) else { return false }
        if isSingModeActive { return true }
        let files: (vocal: AVAudioFile, instrumental: AVAudioFile)
        do {
            files = try openStemFiles(stems)
        } catch {
            // Never surface the CoreAudio read error. Delete the bad stems and
            // keep normal playback running; a mic tap will separate again.
            NSLog("[Sing] %@", error.localizedDescription)
            StemSeparatorService.shared.deleteStemCache(for: track)
            return false
        }
        let timestamp = exactCurrentTimestamp()
        let wasPlaying = isPlaying
        cancelStandby()
        stopNode(activeDeck)
        activeNodeScheduled = false
        isSingModeActive = true
        let started = startDualStemPlayback(files: files, at: timestamp, autoplay: wasPlaying)
        if !started {
            isSingModeActive = false
            stopStemNodes()
            vocalStemFile = nil
            instrumentalStemFile = nil
            restoreSinglePlayback(at: timestamp, autoplay: wasPlaying)
            return false
        }
        if !hasActivatedSingOnce {
            hasActivatedSingOnce = true
            vocalVolume = 0.15
        } else {
            applyVocalVolume()
        }
        updateNowPlayingPlaybackState()
        return true
    }

    /// Turns Sing mode off and returns to single-file playback at the same timestamp.
    func deactivateSingMode() {
        guard isSingModeActive else { return }
        let timestamp = exactCurrentTimestamp()
        let wasPlaying = isPlaying
        stopStemNodes()
        vocalStemFile = nil
        instrumentalStemFile = nil
        isSingModeActive = false
        restoreSinglePlayback(at: timestamp, autoplay: wasPlaying)
        updateNowPlayingPlaybackState()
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
        if isSingModeActive {
            rescheduleStemsFromCurrentTime(autoplay: true)
            updateNowPlayingPlaybackState()
            return
        }
        if !wasRunning || !activeNodeScheduled {
            rescheduleActiveFromCurrentTime()
        }
        playerNodes[activeDeck].play()
        isPlaying = true
        updateNowPlayingPlaybackState()
    }

    func pause() {
        if isSingModeActive {
            vocalPlayerNode.pause()
            instrumentalPlayerNode.pause()
        } else {
            playerNodes[activeDeck].pause()
        }
        isPlaying = false
        updateNowPlayingPlaybackState()
    }

    private func setCurrentTime(_ value: Double) {
        currentTime = value
        timePublisher.send(value)
    }

    func seek(to seconds: Double) {
        guard loadedTrackId != nil else { return }
        let upper = duration > 0 ? duration : seconds
        let clamped = max(0, min(seconds, upper))
        setCurrentTime(clamped)
        updateNowPlayingProgress(clamped)
        let wasPlaying = isPlaying
        if isSingModeActive {
            guard vocalStemFile != nil, instrumentalStemFile != nil else { return }
            rescheduleStemsFromCurrentTime(autoplay: wasPlaying)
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
            updateNowPlayingPlaybackState()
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

    func removeTrackFromEngine(trackId: String) {
        baseQueue.removeAll { $0 == trackId }
        activeQueue.removeAll { $0 == trackId }
        if loadedTrackId == trackId {
            cancelStandby()
            stopNode(activeDeck)
            stopStemNodes()
            vocalStemFile = nil
            instrumentalStemFile = nil
            isSingModeActive = false
            activeNodeScheduled = false
            activeFile = nil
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
        stopStemNodes()
        vocalStemFile = nil
        instrumentalStemFile = nil
        isSingModeActive = false
        StemSeparatorService.shared.cancel()
        activeNodeScheduled = false
        activeFile = nil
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
        StemSeparatorService.shared.cancelIfTrackChanged(to: trackId)
        let deckIdx = activeDeck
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
            activeNodeScheduled = false
            activeFile = nil
            isPlaying = false
            playbackError = "Could not open \(track.title) at \(url.path): \(error.localizedDescription)"
            NSLog("[Playback] %@", playbackError ?? "")
            updateNowPlaying()
            return
        }
        let sampleRate = file.processingFormat.sampleRate > 0 ? file.processingFormat.sampleRate : 44100
        activeFile = file
        activeFileSampleRate = sampleRate
        activeFileFrameCount = file.length
        activeStartFrame = 0
        activeStartTime = 0
        if file.length > 0 {
            duration = Double(file.length) / sampleRate
        }
        stopStemNodes()
        vocalStemFile = nil
        instrumentalStemFile = nil
        activeNodeScheduled = false
        if isSingModeActive {
            if let stems = StemSeparatorService.shared.cachedStems(for: track) {
                do {
                    let files = try openStemFiles(stems)
                    stopNode(deckIdx)
                    let started = startDualStemPlayback(files: files, at: 0, autoplay: autoplay)
                    if started {
                        if autoplay && isPlaying { onTrackPlayed?(trackId) }
                        updateNowPlaying()
                        return
                    }
                } catch {
                    // Bad stem files: remove them and fall back to normal playback.
                    NSLog("[Sing] %@", error.localizedDescription)
                    StemSeparatorService.shared.deleteStemCache(for: track)
                }
            }
            // No usable cached stems: fall back cleanly to single-file playback.
            isSingModeActive = false
            stopStemNodes()
            vocalStemFile = nil
            instrumentalStemFile = nil
            activeFileSampleRate = sampleRate
            activeFileFrameCount = file.length
            activeStartFrame = 0
            activeStartTime = 0
            if file.length > 0 { duration = Double(file.length) / sampleRate }
        }
        stopNode(deckIdx)
        connectPlayerNode(deckIdx, format: file.processingFormat)
        playerNodes[deckIdx].volume = 1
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
                guard self.activeDeck == index else { return }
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

    private func sharedStartTime() -> AVAudioTime {
        let hostTime = mach_absolute_time() + AVAudioTime.hostTime(forSeconds: 0.08)
        return AVAudioTime(hostTime: hostTime)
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

    /// Converts a player node time into heard source-media seconds. The time pitch
    /// node pulls source frames from the player at the current rate, so the player's
    /// sample time is already in media time and advances at the playback rate. That
    /// keeps elapsed, remaining duration, lyrics and Lock Screen time on one clock.
    private func sourceTime(from playerTime: AVAudioTime) -> Double {
        let elapsed = max(0, Double(playerTime.sampleTime) / max(1, playerTime.sampleRate))
        return activeStartTime + elapsed
    }

    private func clampedSourceTime(_ t: Double) -> Double {
        let upper = duration > 0 ? duration : t
        return max(0, min(t, upper))
    }

    private func updatePlaybackTime() {
        let node: AVAudioPlayerNode = isSingModeActive ? instrumentalPlayerNode : playerNodes[activeDeck]
        if let nodeTime = node.lastRenderTime, let playerTime = node.playerTime(forNodeTime: nodeTime) {
            setCurrentTime(clampedSourceTime(sourceTime(from: playerTime)))
        }
        if abs(currentTime - lastNowPlayingUpdate) >= 1.0 {
            updateNowPlayingProgress(currentTime)
        }
        checkTransitions()
    }

    private func checkTransitions() {
        guard isPlaying, loadedTrackId != nil, !crossfadeStarted, duration > 0, !isSingModeActive else { return }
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
                resume()
            } else {
                cancelStandby()
                queueIndex = activeQueue.firstIndex(of: nextId) ?? queueIndex
                loadAndPlay(trackId: nextId, autoplay: true)
            }
        } else {
            isPlaying = false
            setCurrentTime(duration)
            if isSingModeActive {
                vocalPlayerNode.pause()
                instrumentalPlayerNode.pause()
            } else {
                playerNodes[activeDeck].pause()
            }
            activeNodeScheduled = false
            stemNodesScheduled = false
            updateNowPlayingPlaybackState()
        }
    }

    private func prepareStandby() {
        guard !standbyLoading, let nextId = nextTrackId(), nextId != loadedTrackId else { return }
        if standbyTrackId == nextId { return }
        guard let track = track(withId: nextId) else { return }
        let resolution = resolvedPlaybackURL(for: track)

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
            standbyTrackId = nextId
            standbyDeckIndex = standbyIdx
            stopNode(standbyIdx)
            connectPlayerNode(standbyIdx, format: file.processingFormat)
            playerNodes[standbyIdx].volume = 1
            scheduleFile(file, onNode: standbyIdx, startingFrame: 0)
        } catch {
            standbyFile = nil
            standbyTrackId = nil
        }
    }

    private func cancelStandby() {
        fadeTimer?.invalidate()
        fadeTimer = nil
        crossfadeStarted = false
        standbyLoading = false
        standbyTrackId = nil
        standbyFile = nil
        stopNode(1 - activeDeck)
    }

    private func startCrossfade(duration: Double? = nil) {
        guard !crossfadeStarted,
              let standbyId = standbyTrackId,
              standbyId == nextTrackId(),
              standbyFile != nil else { return }
        crossfadeStarted = true
        let fade = max(0.05, duration ?? max(0.3, crossfadeSeconds))
        ensureEngineRunning()
        guard engine.isRunning else {
            crossfadeStarted = false
            return
        }
        let newNode = playerNodes[standbyDeckIndex]
        newNode.volume = 0
        deckFadeFactor[standbyDeckIndex] = 0
        newNode.play(at: sharedStartTime())
        let start = Date()
        fadeTimer?.invalidate()
        fadeTimer = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { [weak self] _ in
            guard let self else { return }
            let progress = Float(min(1, max(0, Date().timeIntervalSince(start) / fade)))
            let oldFactor = 1 - progress
            let newFactor = progress
            self.playerNodes[self.activeDeck].volume = oldFactor
            self.deckFadeFactor[self.activeDeck] = oldFactor
            self.playerNodes[self.standbyDeckIndex].volume = newFactor
            self.deckFadeFactor[self.standbyDeckIndex] = newFactor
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
        let oldDeck = activeDeck
        let newDeck = standbyDeckIndex
        ensureEngineRunning()

        let newNode = playerNodes[newDeck]
        newNode.volume = 1
        deckFadeFactor[newDeck] = 1
        if engine.isRunning && !newNode.isPlaying {
            newNode.play()
        }
        stopNode(oldDeck)
        activeDeck = newDeck
        activeFile = standbyFile
        standbyFile = nil
        if let file = activeFile {
            let sr = file.processingFormat.sampleRate > 0 ? file.processingFormat.sampleRate : 44100
            activeFileSampleRate = sr
            activeFileFrameCount = file.length
            duration = Double(file.length) / sr
        } else {
            duration = track.duration > 0 ? track.duration : duration
        }
        activeStartFrame = 0
        activeStartTime = 0
        activeNodeScheduled = activeFile != nil

        standbyTrackId = nil
        standbyLoading = false
        crossfadeStarted = false
        queueIndex = activeQueue.firstIndex(of: trackId) ?? queueIndex
        loadedTrackId = trackId
        currentTrackId = trackId
        setCurrentTime(0)
        isPlaying = true
        updateNowPlaying()
        onTrackPlayed?(trackId)
    }
}
