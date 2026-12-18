import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// Content types, decoding and format detection shared by the lyrics import and editor flows.
enum LyricsImportContent {
    /// Lyric file types only: .xml, .txt, .ttml and .lrc. Never folders or generic items.
    static var types: [UTType] {
        var result: [UTType] = [.xml, .plainText, .text]
        func add(_ type: UTType?) {
            guard let type, !result.contains(type) else { return }
            result.append(type)
        }
        // Known lookup first, then a dynamic type that conforms to the base text type.
        // Adding both conformance variants lets Files resolve unknown .ttml/.lrc files.
        add(UTType(filenameExtension: "ttml") ?? UTType(filenameExtension: "ttml", conformingTo: .xml) ?? .xml)
        add(UTType(filenameExtension: "ttml", conformingTo: .xml))
        add(UTType(filenameExtension: "lrc") ?? UTType(filenameExtension: "lrc", conformingTo: .plainText) ?? .plainText)
        add(UTType(filenameExtension: "lrc", conformingTo: .plainText))
        return result
    }

    static func decodeText(_ data: Data) -> String? {
        let bytes = [UInt8](data.prefix(2))
        if bytes.count >= 2 && bytes[0] == 0xFF && bytes[1] == 0xFE {
            return String(data: data.dropFirst(2), encoding: .utf16LittleEndian)
        }
        if bytes.count >= 2 && bytes[0] == 0xFE && bytes[1] == 0xFF {
            return String(data: data.dropFirst(2), encoding: .utf16BigEndian)
        }
        return String(data: data, encoding: .utf8)
            ?? String(data: data, encoding: .utf16)
            ?? String(data: data, encoding: .isoLatin1)
    }

    static func source(for text: String, fileExtension: String?) -> LyricsSource {
        let ext = (fileExtension ?? "").lowercased()
        if ext == "ttml" || LyricsParser.isTtmlText(text) { return .ttml }
        if LyricsParser.parseLrc(text).count >= 2 { return .lrc }
        return .manual
    }
}

/// Inline lyrics panel shown inside Now Playing. It owns its parser and smooth clock
/// so only this subtree updates while lyrics are visible.
struct NowPlayingLyricsArea: View {
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var player: PlayerEngine
    let track: Track

    @State private var parsed = ParsedLyrics()
    @State private var clock = LyricClock()
    @State private var showEditor = false
    @State private var showLyricsImporter = false
    @State private var editorText = ""
    @State private var importError: String?

    private var rawLyrics: String? { track.lyricsRaw }
    private var hasLyrics: Bool {
        guard let raw = rawLyrics?.trimmingCharacters(in: .whitespacesAndNewlines) else { return false }
        return !raw.isEmpty
    }
    private var syncedLines: [LyricLine] { parsed.syncedLyrics ?? [] }
    private var parseKey: String {
        let raw = rawLyrics ?? ""
        return "\(track.id)|\(raw.count)|\(raw)"
    }

    var body: some View {
        Group {
            if !syncedLines.isEmpty {
                NowPlayingSyncedLyricsView(
                    lines: syncedLines,
                    clock: clock,
                    offsetSeconds: Double(model.lyricsOffsetMs) / 1000.0,
                    wordSyncEnabled: model.prefs.wordSyncEnabled
                )
                .id(parseKey)
            } else if let plain = parsed.lyricsRaw, !plain.isEmpty {
                plainLyrics(plain)
                    .id(parseKey)
            } else if let raw = rawLyrics, !raw.isEmpty {
                plainLyrics(raw)
                    .id(parseKey)
            } else {
                noLyricsPlaceholder
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .overlay(alignment: .topTrailing) {
            if hasLyrics {
                lyricsMenu
                    .padding(.top, 4)
                    .padding(.trailing, 12)
            }
        }
        .overlay(alignment: .bottom) {
            if let importError, !importError.isEmpty {
                importErrorBanner(importError)
            }
        }
        .sheet(isPresented: $showEditor) {
            NowPlayingLyricsEditorSheet(
                title: hasLyrics ? "Edit Lyrics" : "Add Lyrics",
                text: $editorText,
                onSave: saveEditedLyrics,
                onCancel: { showEditor = false }
            )
        }
        .fileImporter(
            isPresented: $showLyricsImporter,
            allowedContentTypes: LyricsImportContent.types,
            allowsMultipleSelection: false
        ) { result in
            handleImportResult(result)
        }
        .onAppear {
            clock.reset(to: player.currentTime)
            reparse()
        }
        .task(id: parseKey) {
            reparse()
            clock.reset(to: player.currentTime)
        }
        .onReceive(player.timePublisher) { newValue in
            clock.sync(to: newValue, playing: player.isPlaying)
        }
        .onChange(of: player.isPlaying) { _, playing in
            clock.sync(to: player.currentTime, playing: playing)
        }
        .onChange(of: player.currentTrackId) { _, _ in
            clock.reset(to: player.currentTime)
        }
    }

    /// Top-right menu shown while lyrics are visible, so they can be replaced or edited anytime.
    private var lyricsMenu: some View {
        Menu {
            Button {
                presentImporter()
            } label: {
                Label("Import Lyrics File", systemImage: "doc.badge.plus")
            }
            Button {
                openEditor()
            } label: {
                Label("Edit Lyrics", systemImage: "pencil")
            }
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: 13, weight: .bold))
                .foregroundStyle(.white.opacity(0.85))
                .frame(width: 32, height: 32)
                .background(Circle().fill(Color.white.opacity(0.09)))
                .overlay(Circle().strokeBorder(Color.white.opacity(0.12), lineWidth: 1))
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Lyrics options")
    }

    private func plainLyrics(_ text: String) -> some View {
        ScrollView {
            VStack(spacing: 18) {
                Color.clear.frame(height: 24)
                ForEach(Array(splitPlainLines(text).enumerated()), id: \.offset) { _, line in
                    Text(line)
                        .font(.system(size: 23, weight: .bold))
                        .foregroundStyle(.white.opacity(0.86))
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: .infinity)
                }
                Color.clear.frame(height: 40)
            }
            .padding(.horizontal, 24)
            .frame(maxWidth: 760)
            .frame(maxWidth: .infinity)
        }
        .scrollIndicators(.hidden)
    }

    private var noLyricsPlaceholder: some View {
        VStack(spacing: 12) {
            Spacer()
            Image(systemName: "text.quote")
                .font(.system(size: 36, weight: .semibold))
                .foregroundStyle(.white.opacity(0.35))
            Text("No lyrics for this song")
                .font(.system(size: 18, weight: .bold))
                .foregroundStyle(.white)
            Text("Synced LRC and TTML lyrics appear here when available.")
                .font(.system(size: 13))
                .foregroundStyle(.white.opacity(0.55))
                .multilineTextAlignment(.center)
                .padding(.horizontal, 24)
            VStack(spacing: 10) {
                Button {
                    presentImporter()
                } label: {
                    PrimaryButtonLabel(title: "Import Lyrics File", systemImage: "doc.badge.plus")
                }
                .buttonStyle(.plain)
                Button {
                    openEditor()
                } label: {
                    SecondaryButtonLabel(title: "Add / Edit Lyrics", systemImage: "pencil")
                }
                .buttonStyle(.plain)
            }
            .padding(.top, 4)
            if model.isSearchingLyrics {
                HStack(spacing: 6) {
                    ProgressView().tint(.white)
                    Text("Searching online sources…")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.white.opacity(0.6))
                }
            }
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func importErrorBanner(_ message: String) -> some View {
        Text(message)
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(.white)
            .multilineTextAlignment(.center)
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(Color.red.opacity(0.28))
                    .overlay(
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .strokeBorder(Color.red.opacity(0.5), lineWidth: 1)
                    )
            )
            .padding(.horizontal, 24)
            .padding(.bottom, 12)
            .allowsHitTesting(false)
    }

    // MARK: - Import and edit actions

    private func openEditor() {
        importError = nil
        editorText = track.lyricsRaw ?? ""
        showEditor = true
    }

    private func saveEditedLyrics() {
        let text = editorText
        let source = LyricsImportContent.source(for: text, fileExtension: nil)
        model.saveLyrics(trackId: track.id, lyricsRaw: text, source: source)
        importError = nil
        showEditor = false
        clock.reset(to: player.currentTime)
        reparse()
    }

    private func presentImporter() {
        importError = nil
        showLyricsImporter = true
    }

    private func handleImportResult(_ result: Result<[URL], Error>) {
        switch result {
        case .failure(let error):
            if (error as NSError).code != NSUserCancelledError {
                importError = "Could not open the file picker: \(error.localizedDescription)"
            }
        case .success(let urls):
            guard let url = urls.first else { return }
            importLyricsFile(at: url)
        }
    }

    private func importLyricsFile(at url: URL) {
        let didStart = url.startAccessingSecurityScopedResource()
        defer { if didStart { url.stopAccessingSecurityScopedResource() } }
        do {
            let data = try Data(contentsOf: url)
            guard let decoded = LyricsImportContent.decodeText(data) else {
                importError = "Could not read lyrics from \(url.lastPathComponent)."
                return
            }
            let clean = decoded.replacingOccurrences(of: "\u{FEFF}", with: "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !clean.isEmpty else {
                importError = "\(url.lastPathComponent) has no lyrics text."
                return
            }
            let source = LyricsImportContent.source(for: clean, fileExtension: url.pathExtension)
            model.saveLyrics(trackId: track.id, lyricsRaw: clean, source: source)
            importError = nil
            clock.reset(to: player.currentTime)
            reparse()
        } catch {
            importError = "Could not read \(url.lastPathComponent): \(error.localizedDescription)"
        }
    }

    private func splitPlainLines(_ text: String) -> [String] {
        text.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }

    private func reparse() {
        guard let raw = rawLyrics, !raw.isEmpty else {
            parsed = ParsedLyrics()
            return
        }
        let dur: Double? = (player.currentTrackId == track.id && player.duration > 0)
            ? player.duration
            : (track.duration > 0 ? track.duration : nil)
        parsed = LyricsParser.detectAndParseLyrics(raw, audioDurationSec: dur)
    }
}

// MARK: - Synced lyric timing helpers

private func nowPlayingEffectiveEndTime(for line: LyricLine, at index: Int, in lines: [LyricLine]) -> Double {
    if let e = line.endTime, e.isFinite, e > line.startTime { return e }
    if index + 1 < lines.count, lines[index + 1].startTime > line.startTime {
        return lines[index + 1].startTime
    }
    return line.startTime + 6.0
}

/// Every line whose time window contains the current time stays active, so overlapping lines light up together.
private func nowPlayingActiveLineSet(in lines: [LyricLine], at t: Double) -> Set<Int> {
    guard !lines.isEmpty else { return [] }
    var active = Set<Int>()
    for (i, line) in lines.enumerated() {
        let end = nowPlayingEffectiveEndTime(for: line, at: i, in: lines)
        if t >= line.startTime - 0.02 && t <= end + 0.02 {
            active.insert(i)
        }
    }
    return active
}

private func nowPlayingLineIndex(in lines: [LyricLine], at time: Double) -> Int {
    guard !lines.isEmpty else { return 0 }
    var low = 0
    var high = lines.count - 1
    var answer = 0
    while low <= high {
        let mid = (low + high) / 2
        if lines[mid].startTime <= time {
            answer = mid
            low = mid + 1
        } else {
            high = mid - 1
        }
    }
    return answer
}

// MARK: - Synced lyric list

/// Renders synced lines inline on the native display refresh rate. Each row is Equatable,
/// so inactive lines only re-render when their active or past state changes.
private struct NowPlayingSyncedLyricsView: View {
    let lines: [LyricLine]
    let clock: LyricClock
    let offsetSeconds: Double
    let wordSyncEnabled: Bool

    @EnvironmentObject private var player: PlayerEngine
    @State private var userScrolledRecently = false
    @State private var lastUserScrollAt = Date.distantPast

    var body: some View {
        TimelineView(.animation(minimumInterval: nil, paused: !player.isPlaying)) { timeline in
            let t = lyricTime(at: timeline.date)
            let active = nowPlayingActiveLineSet(in: lines, at: t)
            let currentIdx = nowPlayingLineIndex(in: lines, at: t)
            ScrollViewReader { proxy in
                ZStack(alignment: .bottom) {
                    ScrollView {
                        LazyVStack(spacing: 22) {
                            Color.clear.frame(height: 24)
                            ForEach(Array(lines.enumerated()), id: \.offset) { index, line in
                                let isActive = active.contains(index)
                                let end = nowPlayingEffectiveEndTime(for: line, at: index, in: lines)
                                NowPlayingLyricLineRow(
                                    line: line,
                                    isActive: isActive,
                                    isPast: !isActive && t > end,
                                    time: isActive && wordSyncEnabled && !(line.words ?? []).isEmpty ? t : 0,
                                    wordSyncEnabled: wordSyncEnabled,
                                    onTap: { handleTap(line: line, index: index, proxy: proxy) }
                                )
                                .equatable()
                                .id(index)
                            }
                            Color.clear.frame(height: 72)
                        }
                        .padding(.horizontal, 22)
                        .frame(maxWidth: 760)
                        .frame(maxWidth: .infinity)
                    }
                    .scrollIndicators(.hidden)
                    .simultaneousGesture(
                        DragGesture(minimumDistance: 6)
                            .onChanged { _ in
                                userScrolledRecently = true
                                lastUserScrollAt = Date()
                            }
                            .onEnded { _ in
                                let stamp = Date()
                                lastUserScrollAt = stamp
                                DispatchQueue.main.asyncAfter(deadline: .now() + 3.2) {
                                    if Date().timeIntervalSince(lastUserScrollAt) >= 3.0 && lastUserScrollAt == stamp {
                                        userScrolledRecently = false
                                    }
                                }
                            }
                    )
                    .onChange(of: currentIdx) { _, newIndex in
                        guard !userScrolledRecently else { return }
                        withAnimation(.easeInOut(duration: 0.5)) {
                            proxy.scrollTo(newIndex, anchor: .center)
                        }
                    }
                    .onAppear {
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                            proxy.scrollTo(currentIdx, anchor: .center)
                        }
                    }

                    if userScrolledRecently {
                        Button {
                            userScrolledRecently = false
                            withAnimation(.easeInOut(duration: 0.45)) {
                                proxy.scrollTo(currentIdx, anchor: .center)
                            }
                        } label: {
                            HStack(spacing: 6) {
                                Image(systemName: "arrow.down.to.line")
                                Text("Sync to playback")
                            }
                            .font(.system(size: 12.5, weight: .bold))
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                            .foregroundStyle(.black)
                            .padding(.horizontal, 16)
                            .padding(.vertical, 9)
                            .background(Capsule().fill(Color.white))
                            .shadow(color: Color.black.opacity(0.4), radius: 10, y: 4)
                        }
                        .buttonStyle(.plain)
                        .padding(.bottom, 8)
                        .transition(.opacity.combined(with: .move(edge: .bottom)))
                    }
                }
                .animation(.easeInOut(duration: 0.2), value: userScrolledRecently)
            }
        }
    }

    private func lyricTime(at date: Date) -> Double {
        max(0, clock.time(at: date) - offsetSeconds)
    }

    private func handleTap(line: LyricLine, index: Int, proxy: ScrollViewProxy) {
        let generator = UIImpactFeedbackGenerator(style: .light)
        generator.prepare()
        generator.impactOccurred()

        let desired = max(0, line.startTime + offsetSeconds)
        let upper = player.duration > 0 ? player.duration : desired
        let target = min(desired, upper)
        clock.reset(to: target)
        player.seek(to: target)
        if !player.isPlaying {
            player.resume()
        }

        lastUserScrollAt = .distantPast
        userScrolledRecently = false
        withAnimation(.easeInOut(duration: 0.35)) {
            proxy.scrollTo(index, anchor: .center)
        }
    }
}

/// One lyric line. Equatable so inactive lines never re-render while the active line animates.
private struct NowPlayingLyricLineRow: View, Equatable {
    let line: LyricLine
    let isActive: Bool
    let isPast: Bool
    let time: Double
    let wordSyncEnabled: Bool
    let onTap: () -> Void

    static func == (lhs: NowPlayingLyricLineRow, rhs: NowPlayingLyricLineRow) -> Bool {
        lhs.line == rhs.line &&
        lhs.isActive == rhs.isActive &&
        lhs.isPast == rhs.isPast &&
        lhs.time == rhs.time &&
        lhs.wordSyncEnabled == rhs.wordSyncEnabled
    }

    private var words: [LyricWord] { line.words ?? [] }

    var body: some View {
        Group {
            if !words.isEmpty {
                FlowLayout(spacing: 5) {
                    ForEach(Array(words.enumerated()), id: \.offset) { _, word in
                        wordView(word)
                    }
                }
                .font(Font.system(size: 25, weight: .bold))
            } else {
                Text(line.text.isEmpty ? " " : line.text)
                    .font(Font.system(size: 25, weight: .bold))
                    .foregroundStyle(isActive ? Color.white : (isPast ? Color.white.opacity(0.56) : Color.white.opacity(0.30)))
                    .multilineTextAlignment(.center)
            }
        }
        .frame(maxWidth: .infinity)
        .opacity(line.isBackground ? 0.72 : 1.0)
        .scaleEffect(isActive ? 1.04 : 0.96, anchor: .center)
        .animation(.easeOut(duration: 0.22), value: isActive)
        .contentShape(Rectangle())
        .onTapGesture { onTap() }
    }

    @ViewBuilder
    private func wordView(_ word: LyricWord) -> some View {
        if isActive && wordSyncEnabled {
            let start = word.startTime
            let floorEnd = start + 0.05
            let end = Swift.max(word.endTime ?? floorEnd, floorEnd)
            let progress = min(1, max(0, (time - start) / max(0.05, end - start)))
            Text(word.text)
                .foregroundStyle(wordGradient(progress: progress, started: time >= start))
        } else {
            Text(word.text)
                .foregroundStyle(isActive ? Color.white : (isPast ? Color.white.opacity(0.56) : Color.white.opacity(0.30)))
        }
    }

    private func wordGradient(progress: Double, started: Bool) -> LinearGradient {
        let lit = Color.white
        let dim = Color.white.opacity(0.32)
        if !started || progress >= 1 {
            let c = started ? lit : dim
            return LinearGradient(stops: [.init(color: c, location: 0), .init(color: c, location: 1)], startPoint: .leading, endPoint: .trailing)
        }
        return LinearGradient(
            stops: [
                .init(color: lit, location: 0),
                .init(color: lit, location: progress),
                .init(color: dim, location: min(1, progress + 0.03)),
                .init(color: dim, location: 1)
            ],
            startPoint: .leading,
            endPoint: .trailing
        )
    }
}

// MARK: - Lyrics editor sheet

private struct NowPlayingLyricsEditorSheet: View {
    let title: String
    @Binding var text: String
    let onSave: () -> Void
    let onCancel: () -> Void

    var body: some View {
        ZStack {
            AppBackground()
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text(title)
                        .font(.system(size: 20, weight: .bold))
                        .foregroundStyle(.white)
                    Spacer()
                    Button("Cancel", action: onCancel)
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.6))
                    Button("Save", action: onSave)
                        .font(.system(size: 14, weight: .bold))
                        .foregroundStyle(Color.accentColor)
                }
                Text("Paste LRC, TTML or plain lyrics. TTML spans with begin/end enable word-by-word sync.")
                    .font(.system(size: 12))
                    .foregroundStyle(.white.opacity(0.5))
                    .fixedSize(horizontal: false, vertical: true)
                TextEditor(text: $text)
                    .font(.system(size: 14, design: .monospaced))
                    .foregroundStyle(.white)
                    .scrollContentBackground(.hidden)
                    .padding(8)
                    .background(
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .fill(Color.white.opacity(0.07))
                            .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(Color.white.opacity(0.1), lineWidth: 1))
                    )
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
            }
            .padding(.horizontal, 18)
            .padding(.top, 24)
            .padding(.bottom, 12)
        }
        .presentationDetents([.large])
        .presentationDragIndicator(.visible)
    }
}
