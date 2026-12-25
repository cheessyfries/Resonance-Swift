import AppIntents

/// Widget button that asks the app to toggle play/pause for the current track.
struct TogglePlayPauseIntent: AppIntent {
    static var title: LocalizedStringResource = "Toggle Play/Pause"
    static var description = IntentDescription("Play or pause the current song in Resonance.")
    static var openAppWhenRun: Bool = false

    func perform() async throws -> some IntentResult {
        let state = SharedPlaybackStore.load()
        SharedPlaybackStore.requestCommand(.togglePlayPause, expectedTrackId: state.trackId)
        if state.hasTrack {
            SharedPlaybackStore.setOptimisticPlaying(!state.isPlaying, expectedTrackId: state.trackId)
        }
        return .result()
    }
}

/// Widget button that asks the app to skip to the next track.
struct NextTrackIntent: AppIntent {
    static var title: LocalizedStringResource = "Next Track"
    static var description = IntentDescription("Skip to the next song in Resonance.")
    static var openAppWhenRun: Bool = false

    func perform() async throws -> some IntentResult {
        let state = SharedPlaybackStore.load()
        SharedPlaybackStore.requestCommand(.next, expectedTrackId: state.trackId)
        return .result()
    }
}
