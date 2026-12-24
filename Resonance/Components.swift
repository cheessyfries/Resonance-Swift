import SwiftUI
import UIKit
import AVKit
import UniformTypeIdentifiers

// MARK: - Glass helpers

struct GlassBackground: View {
    var cornerRadius: CGFloat = 24

    var body: some View {
        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
            .fill(.ultraThinMaterial)
            .overlay(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .strokeBorder(
                        LinearGradient(
                            colors: [Color.white.opacity(0.35), Color.white.opacity(0.06)],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        ),
                        lineWidth: 1
                    )
            )
    }
}

struct AppBackground: View {
    var body: some View {
        ZStack {
            Color.black
            RadialGradient(
                colors: [Color(red: 0.16, green: 0.17, blue: 0.24), Color.black],
                center: .top,
                startRadius: 10,
                endRadius: 560
            )
            .opacity(0.9)
        }
        .ignoresSafeArea()
    }
}

// MARK: - Scroll status bar fade

/// Converts a vertical scroll offset into the top bar opacity. The bar is
/// clear at offsets up to 4 and reaches full opacity at 24. Values are rounded
/// so state changes stay small while scrolling.
func statusBarFadeOpacity(for offset: CGFloat) -> Double {
    let raw = min(1.0, max(0.0, (Double(offset) - 4.0) / 20.0))
    return (raw * 20.0).rounded() / 20.0
}

/// Material bar that covers the status bar area and fades in when content
/// scrolls under it. It is an overlay, so it never shifts layout or adds height.
struct StatusBarFadeBar: View {
    let opacity: Double
    let topInset: CGFloat

    var body: some View {
        if topInset > 0 {
            ZStack(alignment: .top) {
                Rectangle()
                    .fill(.ultraThinMaterial)
                LinearGradient(
                    colors: [
                        Color.black.opacity(0.38),
                        Color.black.opacity(0.0)
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )
            }
            .frame(maxWidth: .infinity)
            .frame(height: topInset + 28)
            .mask(
                LinearGradient(
                    stops: [
                        .init(color: .black, location: 0.0),
                        .init(color: .black, location: 0.55),
                        .init(color: .clear, location: 1.0)
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )
            )
            .ignoresSafeArea(edges: .top)
            .opacity(opacity)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
    }
}

private struct TopScrollFadeBarModifier: ViewModifier {
    @State private var barOpacity: Double = 0
    @State private var topInset: CGFloat = 0

    func body(content: Content) -> some View {
        content
            .onScrollGeometryChange(for: CGFloat.self) { geometry in
                geometry.contentOffset.y + geometry.contentInsets.top
            } action: { _, offset in
                let next = statusBarFadeOpacity(for: offset)
                if abs(next - barOpacity) > 0.001 {
                    barOpacity = next
                }
            }
            .onGeometryChange(for: CGFloat.self) { proxy in
                proxy.safeAreaInsets.top
            } action: { _, newInset in
                if abs(newInset - topInset) > 0.5 {
                    topInset = newInset
                }
            }
            .overlay(alignment: .top) {
                StatusBarFadeBar(opacity: barOpacity, topInset: topInset)
            }
    }
}

extension View {
    /// Adds the fading status bar material overlay and tracks scroll offset
    /// without updating state on ticks where the clamped opacity is unchanged.
    func topScrollFadeBar() -> some View {
        modifier(TopScrollFadeBarModifier())
    }
}

// MARK: - Artwork

struct ArtworkView: View {
    let artworkName: String?
    var cornerRadius: CGFloat = 16
    var symbolSize: CGFloat = 28
    var maxPixelSize: CGFloat = 160

    private var image: UIImage? {
        LibraryStore.shared.artworkThumbnail(named: artworkName, maxPixelSize: maxPixelSize)
    }

    var body: some View {
        GeometryReader { geo in
            Group {
                if let image {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFill()
                } else {
                    LinearGradient(
                        colors: [
                            Color(red: 0.23, green: 0.25, blue: 0.34),
                            Color(red: 0.10, green: 0.11, blue: 0.16)
                        ],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                    .overlay(
                        Image(systemName: "music.note")
                            .font(.system(size: max(14, min(geo.size.width, geo.size.height) * symbolSize / 100), weight: .semibold))
                            .foregroundStyle(Color.white.opacity(0.5))
                    )
                }
            }
            .frame(width: geo.size.width, height: geo.size.height)
            .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        }
    }
}

// MARK: - Track row

struct TrackRow: View {
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var player: PlayerEngine
    let track: Track
    var queueIds: [String]?
    var originAlbum: AlbumGroup?
    var showArtwork: Bool = true
    var trailingAction: AnyView? = nil

    private var isCurrent: Bool { player.currentTrackId == track.id }

    var body: some View {
        HStack(spacing: 12) {
            Button {
                model.playFromList(track: track, queueIds: queueIds, originAlbum: originAlbum)
            } label: {
                HStack(spacing: 12) {
                    if showArtwork {
                        ArtworkView(artworkName: track.artworkName, cornerRadius: 10, symbolSize: 34)
                            .frame(width: 46, height: 46)
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        Text(track.title)
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(isCurrent ? Color.accentColor : Color.white)
                            .lineLimit(1)
                        Text(track.artist)
                            .font(.system(size: 13, weight: .regular))
                            .foregroundStyle(Color.white.opacity(0.6))
                            .lineLimit(1)
                    }
                    Spacer(minLength: 4)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if isCurrent && player.isPlaying {
                Image(systemName: "waveform")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(Color.accentColor)
                    .symbolEffect(.variableColor.iterative)
            }

            if let trailingAction {
                trailingAction
            } else {
                Button {
                    model.toggleFavorite(trackId: track.id)
                } label: {
                    Image(systemName: track.isFavorite ? "heart.fill" : "heart")
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(track.isFavorite ? Color.pink : Color.white.opacity(0.45))
                        .frame(width: 30, height: 30)
                }
                .buttonStyle(.plain)
            }

            Button {
                model.openOptions(track: track, queueIds: queueIds, originAlbum: originAlbum)
            } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(Color.white.opacity(0.55))
                    .frame(width: 28, height: 32)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(isCurrent ? Color.white.opacity(0.09) : Color.white.opacity(0.035))
                .overlay(
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .strokeBorder(isCurrent ? Color.accentColor.opacity(0.35) : Color.white.opacity(0.05), lineWidth: 1)
                )
        )
    }
}

// MARK: - Document pickers

struct DocumentPickerRepresentable: UIViewControllerRepresentable {
    var contentTypes: [UTType]
    var allowsMultipleSelection: Bool
    var onPicked: ([URL]) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onPicked: onPicked)
    }

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: contentTypes, asCopy: true)
        picker.allowsMultipleSelection = allowsMultipleSelection
        picker.delegate = context.coordinator
        picker.modalPresentationStyle = .fullScreen
        return picker
    }

    func updateUIViewController(_ uiViewController: UIDocumentPickerViewController, context: Context) {}

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        let onPicked: ([URL]) -> Void

        init(onPicked: @escaping ([URL]) -> Void) {
            self.onPicked = onPicked
        }

        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            onPicked(urls)
        }

        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
            onPicked([])
        }
    }
}

struct FolderPickerRepresentable: UIViewControllerRepresentable {
    var onPicked: (URL?) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onPicked: onPicked)
    }

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [UTType.folder], asCopy: false)
        picker.allowsMultipleSelection = false
        picker.delegate = context.coordinator
        picker.modalPresentationStyle = .fullScreen
        return picker
    }

    func updateUIViewController(_ uiViewController: UIDocumentPickerViewController, context: Context) {}

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        let onPicked: (URL?) -> Void

        init(onPicked: @escaping (URL?) -> Void) {
            self.onPicked = onPicked
        }

        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            NSLog("[FolderPicker] didPickDocumentsAt %d urls", urls.count)
            onPicked(urls.first)
        }

        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
            onPicked(nil)
        }
    }
}

// MARK: - AirPlay route picker

struct AirPlayButton: UIViewRepresentable {
    func makeUIView(context: Context) -> AVRoutePickerView {
        let view = AVRoutePickerView()
        view.backgroundColor = .clear
        view.tintColor = .white
        view.activeTintColor = UIColor(red: 1.0, green: 0.45, blue: 0.6, alpha: 1.0)
        view.prioritizesVideoDevices = false
        return view
    }

    func updateUIView(_ uiView: AVRoutePickerView, context: Context) {}
}

// MARK: - Small helpers

struct PillBadge: View {
    let text: String
    var color: Color = .white

    var body: some View {
        Text(text.uppercased())
            .font(.system(size: 9, weight: .bold))
            .tracking(0.6)
            .foregroundStyle(color)
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(
                Capsule().fill(color.opacity(0.16))
                    .overlay(Capsule().strokeBorder(color.opacity(0.35), lineWidth: 0.5))
            )
    }
}
