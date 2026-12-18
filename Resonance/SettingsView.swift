import SwiftUI

struct SettingsView: View {
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var player: PlayerEngine
    @State private var showClearConfirm = false

    private let crossfadeOptions: [(String, Double)] = [("Off", 0), ("3s", 3), ("6s", 6)]
    private let skipOptions: [Int] = [5, 10, 15, 30]

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Settings")
                        .font(.system(size: 34, weight: .bold))
                        .foregroundStyle(.white)
                    Text("Playback, lyrics and library preferences")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(.white.opacity(0.55))
                }

                settingsCard(title: "Playback", icon: "waveform") {
                    toggleRow(title: "Gapless Playback", subtitle: "Preload the next song for a seamless transition", isOn: Binding(
                        get: { model.prefs.gaplessPlayback },
                        set: { _ in model.toggleGapless() }
                    ))
                    divider
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Crossfade")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(.white)
                        HStack(spacing: 8) {
                            ForEach(crossfadeOptions, id: \.0) { option in
                                chip(title: option.0, selected: abs(model.prefs.crossfadeSeconds - option.1) < 0.01) {
                                    model.changeCrossfade(option.1)
                                }
                            }
                        }
                    }
                    divider
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Skip Interval")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(.white)
                        HStack(spacing: 8) {
                            ForEach(skipOptions, id: \.self) { sec in
                                chip(title: "\(sec)s", selected: model.prefs.skipIntervalSeconds == sec) {
                                    model.changeSkipInterval(sec)
                                }
                            }
                        }
                    }
                }

                settingsCard(title: "Lyrics", icon: "text.quote") {
                    toggleRow(title: "Word-by-Word Sync", subtitle: "Karaoke sweep for TTML lyrics", isOn: Binding(
                        get: { model.prefs.wordSyncEnabled },
                        set: { _ in model.toggleWordSync() }
                    ))
                    divider
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Lyrics Offset")
                                    .font(.system(size: 15, weight: .semibold))
                                    .foregroundStyle(.white)
                                Text("Shift synced lyrics earlier or later")
                                    .font(.system(size: 12))
                                    .foregroundStyle(.white.opacity(0.5))
                            }
                            Spacer()
                            Text(formatOffset(model.lyricsOffsetMs))
                                .font(.system(size: 14, weight: .bold, design: .monospaced))
                                .foregroundStyle(Color.accentColor)
                        }
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 8) {
                                chip(title: "−0.5s", selected: false) { model.changeLyricsOffset(model.lyricsOffsetMs - 500) }
                                chip(title: "−0.1s", selected: false) { model.changeLyricsOffset(model.lyricsOffsetMs - 100) }
                                chip(title: "Reset", selected: model.lyricsOffsetMs == 0) { model.changeLyricsOffset(0) }
                                chip(title: "+0.1s", selected: false) { model.changeLyricsOffset(model.lyricsOffsetMs + 100) }
                                chip(title: "+0.5s", selected: false) { model.changeLyricsOffset(model.lyricsOffsetMs + 500) }
                            }
                        }
                    }
                }

                settingsCard(title: "Equalizer", icon: "slider.vertical.3") {
                    toggleRow(title: "Enable Equalizer", subtitle: "10-band native audio processing", isOn: Binding(
                        get: { model.prefs.eqEnabled },
                        set: { _ in model.toggleEqEnabled() }
                    ))
                    divider
                    ScrollView(.horizontal) {
                        HStack(spacing: 8) {
                            ForEach(eqPresets) { preset in
                                chip(title: preset.name, selected: model.prefs.eqGains == preset.gains) {
                                    model.updateEqGains(preset.gains)
                                }
                            }
                        }
                    }
                    .scrollIndicators(.hidden)
                    Text("Fine-tune bands from the EQ button on the Now Playing screen.")
                        .font(.system(size: 12))
                        .foregroundStyle(.white.opacity(0.5))
                }

                settingsCard(title: "Library", icon: "internaldrive") {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Stored Songs")
                                .font(.system(size: 15, weight: .semibold))
                                .foregroundStyle(.white)
                            Text("\(model.tracks.count) \(model.tracks.count == 1 ? "track" : "tracks") offline on this device")
                                .font(.system(size: 12))
                                .foregroundStyle(.white.opacity(0.5))
                        }
                        Spacer()
                    }
                    divider
                    Button {
                        showClearConfirm = true
                    } label: {
                        HStack(spacing: 8) {
                            Image(systemName: "trash")
                            Text("Clear Library")
                        }
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(Color.red)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 11)
                        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Color.red.opacity(0.12)))
                    }
                    .buttonStyle(.plain)
                    .disabled(model.tracks.isEmpty)
                    .opacity(model.tracks.isEmpty ? 0.4 : 1)
                }

                Text("Resonance • Native SwiftUI rewrite for iOS 18+")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(.white.opacity(0.35))
                    .frame(maxWidth: .infinity)
                    .padding(.top, 4)
            }
            .padding(.horizontal, 20)
            .padding(.top, 14)
        }
        .scrollIndicators(.hidden)
        .contentMargins(.bottom, 160, for: .scrollContent)
        .onScrollGeometryChange(for: CGFloat.self) { geometry in
            geometry.contentOffset.y
        } action: { oldValue, newValue in
            model.handleBottomBarScroll(previousOffset: oldValue, currentOffset: newValue)
        }
        .safeAreaPadding(.top, 8)
        .confirmationDialog("Clear the entire library?", isPresented: $showClearConfirm, titleVisibility: .visible) {
            Button("Clear Library", role: .destructive) {
                model.clearAllMusic()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("All imported songs, artwork and playback state will be removed from this device.")
        }
    }

    private var divider: some View {
        Rectangle().fill(Color.white.opacity(0.08)).frame(height: 1)
    }

    private func settingsCard<Content: View>(title: String, icon: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 13) {
            HStack(spacing: 8) {
                Image(systemName: icon)
                    .font(.system(size: 13, weight: .bold))
                    .foregroundStyle(Color.accentColor)
                Text(title.uppercased())
                    .font(.system(size: 11, weight: .bold))
                    .tracking(1.0)
                    .foregroundStyle(.white.opacity(0.5))
            }
            content()
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 22, style: .continuous)
                .fill(Color.white.opacity(0.055))
                .overlay(RoundedRectangle(cornerRadius: 22, style: .continuous).strokeBorder(Color.white.opacity(0.08), lineWidth: 1))
        )
    }

    private func toggleRow(title: String, subtitle: String, isOn: Binding<Bool>) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(.white)
                Text(subtitle)
                    .font(.system(size: 12))
                    .foregroundStyle(.white.opacity(0.5))
            }
            Spacer(minLength: 8)
            Toggle("", isOn: isOn)
                .labelsHidden()
                .tint(Color.accentColor)
        }
    }

    private func chip(title: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 13, weight: .semibold))
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .foregroundStyle(selected ? Color.black : Color.white.opacity(0.8))
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .background(
                    Capsule().fill(selected ? Color.white : Color.white.opacity(0.09))
                        .overlay(Capsule().strokeBorder(Color.white.opacity(selected ? 0 : 0.12), lineWidth: 1))
                )
        }
        .buttonStyle(.plain)
    }
}
