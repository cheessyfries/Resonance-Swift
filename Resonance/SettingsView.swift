import SwiftUI

struct SettingsView: View {
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var player: PlayerEngine
    @EnvironmentObject private var modules: ModuleManager
    @State private var showClearConfirm = false
    @State private var showModuleImporter = false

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

                settingsCard(title: "Modules & Extensions", icon: "puzzlepiece.extension") {
                    if let message = modules.statusMessage, !message.isEmpty {
                        HStack(alignment: .top, spacing: 8) {
                            Image(systemName: "info.circle")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(Color.accentColor)
                            Text(message)
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(.white.opacity(0.78))
                                .fixedSize(horizontal: false, vertical: true)
                            Spacer(minLength: 0)
                        }
                        .padding(10)
                        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color.white.opacity(0.06)))
                    }

                    if modules.modules.isEmpty {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("No modules installed")
                                .font(.system(size: 15, weight: .semibold))
                                .foregroundStyle(.white)
                            Text("Add 8spine-style JavaScript modules (.js with a @manifest header or a companion .json file). Share a file to Resonance, open it from Files, or import it here. Enabled lyrics modules are queried automatically when a song has no lyrics.")
                                .font(.system(size: 12))
                                .foregroundStyle(.white.opacity(0.5))
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    } else {
                        VStack(spacing: 0) {
                            ForEach(Array(modules.modules.enumerated()), id: \.element.id) { index, module in
                                SwipeToDeleteRow(onDelete: { modules.deleteModule(module.id) }) {
                                    moduleRow(module)
                                }
                                if index < modules.modules.count - 1 { divider }
                            }
                        }
                    }

                    divider

                    Button {
                        showModuleImporter = true
                    } label: {
                        HStack(spacing: 8) {
                            Image(systemName: "square.and.arrow.down")
                            Text("Import Module")
                        }
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 11)
                        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Color.white.opacity(0.08)))
                        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(Color.white.opacity(0.12), lineWidth: 1))
                    }
                    .buttonStyle(.plain)

                    Text("Swipe a module to the left to delete it. Enabled lyrics modules are stored in Application Support/ResonanceModules.")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.white.opacity(0.42))
                        .fixedSize(horizontal: false, vertical: true)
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
        .contentMargins(.bottom, 24, for: .scrollContent)
        .safeAreaPadding(.top, 8)
        .confirmationDialog("Clear the entire library?", isPresented: $showClearConfirm, titleVisibility: .visible) {
            Button("Clear Library", role: .destructive) {
                model.clearAllMusic()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("All imported songs, artwork and playback state will be removed from this device.")
        }
        .sheet(isPresented: $showModuleImporter) {
            DocumentPickerRepresentable(contentTypes: ModuleManager.importContentTypes, allowsMultipleSelection: true) { urls in
                showModuleImporter = false
                guard !urls.isEmpty else { return }
                modules.importModuleFiles(urls)
            }
            .ignoresSafeArea()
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

    private func moduleRow(_ module: ModuleInfo) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .center, spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(module.name)
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(.white)
                            .lineLimit(1)
                        Text("v\(module.version)")
                            .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                            .foregroundStyle(.white.opacity(0.5))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Capsule().fill(Color.white.opacity(0.07)))
                    }
                    Text(moduleSubtitle(module))
                        .font(.system(size: 12))
                        .foregroundStyle(.white.opacity(0.5))
                        .lineLimit(1)
                }
                Spacer(minLength: 8)
                Toggle("", isOn: Binding(
                    get: { module.enabled },
                    set: { newValue in modules.setEnabled(newValue, for: module.id) }
                ))
                .labelsHidden()
                .tint(Color.accentColor)
                .disabled(module.error != nil)
                .opacity(module.error == nil ? 1 : 0.4)
            }
            if let description = module.description, !description.isEmpty {
                Text(description)
                    .font(.system(size: 12))
                    .foregroundStyle(.white.opacity(0.55))
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let error = module.error, !error.isEmpty {
                HStack(alignment: .top, spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(Color.orange)
                    Text(error)
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(Color.orange.opacity(0.95))
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .padding(.vertical, 10)
        .padding(.trailing, 4)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
    }

    private func moduleSubtitle(_ module: ModuleInfo) -> String {
        var parts: [String] = [module.isLyricsModule ? "Lyrics" : module.type.capitalized]
        if let author = module.author, !author.isEmpty { parts.append("by \(author)") }
        parts.append(module.filename)
        return parts.joined(separator: " • ")
    }
}

/// Row wrapper that reveals a Delete button when swiped to the left.
private struct SwipeToDeleteRow<Content: View>: View {
    let onDelete: () -> Void
    let content: () -> Content

    @State private var offset: CGFloat = 0
    @State private var dragBase: CGFloat?

    private let revealWidth: CGFloat = 84

    var body: some View {
        ZStack(alignment: .trailing) {
            Button(role: .destructive) {
                withAnimation(.easeOut(duration: 0.2)) { offset = 0 }
                onDelete()
            } label: {
                VStack(spacing: 3) {
                    Image(systemName: "trash")
                        .font(.system(size: 14, weight: .semibold))
                    Text("Delete")
                        .font(.system(size: 11, weight: .semibold))
                }
                .foregroundStyle(.white)
                .frame(width: revealWidth)
                .frame(maxHeight: .infinity)
                .background(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(Color.red.opacity(0.85))
                )
            }
            .buttonStyle(.plain)
            .opacity(offset < -4 ? 1 : 0)
            .accessibilityLabel("Delete module")

            content()
                .frame(maxWidth: .infinity, alignment: .leading)
                .offset(x: offset)
        }
        .clipped()
        .simultaneousGesture(
            DragGesture(minimumDistance: 18, coordinateSpace: .local)
                .onChanged { value in
                    guard abs(value.translation.width) > abs(value.translation.height) else { return }
                    if dragBase == nil { dragBase = offset }
                    let base = dragBase ?? 0
                    offset = min(0, max(-revealWidth, base + value.translation.width))
                }
                .onEnded { value in
                    guard let base = dragBase else { return }
                    dragBase = nil
                    let final = base + value.translation.width
                    withAnimation(.spring(response: 0.28, dampingFraction: 0.85)) {
                        offset = final < -revealWidth / 2 ? -revealWidth : 0
                    }
                }
        )
    }
}
