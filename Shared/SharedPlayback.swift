import Foundation
import UIKit
import WidgetKit

/// Command sent by a widget button to the main app.
enum WidgetCommandAction: String {
    case togglePlayPause = "togglePlayPause"
    case next = "next"
}

struct WidgetCommandRequest {
    let action: WidgetCommandAction
    let timestamp: Double
    let expectedTrackId: String?
}

/// Small shared model stored in the App Group container so the app and the
/// widget extension see the same playback state and command queue.
enum SharedPlaybackStore {
    static let appGroupID = "group.com.resonance.music"

    private static let titleKey = "resonance.widget.title"
    private static let artistKey = "resonance.widget.artist"
    private static let albumKey = "resonance.widget.album"
    private static let isPlayingKey = "resonance.widget.isPlaying"
    private static let trackIdKey = "resonance.widget.trackId"
    private static let artworkKey = "resonance.widget.artwork"
    private static let updatedAtKey = "resonance.widget.updatedAt"
    private static let commandActionKey = "resonance.widget.command.action"
    private static let commandTimestampKey = "resonance.widget.command.timestamp"
    private static let commandTrackIdKey = "resonance.widget.command.trackId"
    private static let lastHandledCommandKey = "resonance.widget.command.lastHandled"

    private static var defaults: UserDefaults {
        UserDefaults(suiteName: appGroupID) ?? .standard
    }

    struct State: Equatable {
        var title: String
        var artist: String
        var album: String
        var isPlaying: Bool
        var trackId: String?
        var artworkData: Data?
        var updatedAt: Double

        var hasTrack: Bool { trackId != nil }

        static let idle = State(
            title: "",
            artist: "",
            album: "",
            isPlaying: false,
            trackId: nil,
            artworkData: nil,
            updatedAt: 0
        )
    }

    static func load() -> State {
        let d = defaults
        let rawId = d.string(forKey: trackIdKey)
        let cleanId = (rawId?.isEmpty == true) ? nil : rawId
        return State(
            title: d.string(forKey: titleKey) ?? "",
            artist: d.string(forKey: artistKey) ?? "",
            album: d.string(forKey: albumKey) ?? "",
            isPlaying: d.bool(forKey: isPlayingKey),
            trackId: cleanId,
            artworkData: d.data(forKey: artworkKey),
            updatedAt: d.double(forKey: updatedAtKey)
        )
    }

    static func savePlaybackState(
        title: String,
        artist: String,
        album: String,
        isPlaying: Bool,
        trackId: String?,
        artworkData: Data?
    ) {
        let d = defaults
        d.set(title, forKey: titleKey)
        d.set(artist, forKey: artistKey)
        d.set(album, forKey: albumKey)
        d.set(isPlaying, forKey: isPlayingKey)
        if let trackId, !trackId.isEmpty {
            d.set(trackId, forKey: trackIdKey)
        } else {
            d.removeObject(forKey: trackIdKey)
        }
        if let artworkData, !artworkData.isEmpty {
            d.set(artworkData, forKey: artworkKey)
        } else {
            d.removeObject(forKey: artworkKey)
        }
        d.set(Date().timeIntervalSince1970, forKey: updatedAtKey)
        WidgetCenter.shared.reloadAllTimelines()
    }

    static func reloadWidgets() {
        WidgetCenter.shared.reloadAllTimelines()
    }

    /// Writes a widget button command. The app picks it up and clears it after
    /// the command runs. If the app is not running, the command stays pending
    /// for the next launch.
    static func requestCommand(_ action: WidgetCommandAction, expectedTrackId: String?) {
        let d = defaults
        d.set(action.rawValue, forKey: commandActionKey)
        d.set(Date().timeIntervalSince1970, forKey: commandTimestampKey)
        if let expectedTrackId, !expectedTrackId.isEmpty {
            d.set(expectedTrackId, forKey: commandTrackIdKey)
        } else {
            d.removeObject(forKey: commandTrackIdKey)
        }
        WidgetCenter.shared.reloadAllTimelines()
    }

    static func loadPendingCommand() -> WidgetCommandRequest? {
        let d = defaults
        guard let rawAction = d.string(forKey: commandActionKey),
              let action = WidgetCommandAction(rawValue: rawAction) else { return nil }
        let timestamp = d.double(forKey: commandTimestampKey)
        guard timestamp > 0 else { return nil }
        guard timestamp > d.double(forKey: lastHandledCommandKey) else { return nil }
        let rawId = d.string(forKey: commandTrackIdKey)
        let expected = (rawId?.isEmpty == true) ? nil : rawId
        return WidgetCommandRequest(action: action, timestamp: timestamp, expectedTrackId: expected)
    }

    static func markCommandHandled(timestamp: Double) {
        let d = defaults
        d.set(timestamp, forKey: lastHandledCommandKey)
        if d.double(forKey: commandTimestampKey) <= timestamp {
            d.removeObject(forKey: commandActionKey)
            d.removeObject(forKey: commandTimestampKey)
            d.removeObject(forKey: commandTrackIdKey)
        }
    }

    /// Flips the stored play/pause flag right away so the widget reacts even
    /// before the app processes the command.
    static func setOptimisticPlaying(_ isPlaying: Bool, expectedTrackId: String?) {
        let d = defaults
        guard let expectedTrackId, d.string(forKey: trackIdKey) == expectedTrackId else { return }
        d.set(isPlaying, forKey: isPlayingKey)
        WidgetCenter.shared.reloadAllTimelines()
    }

    /// Downscales artwork to about 300 px and compresses it as JPEG under 100 KB.
    static func compressedArtworkJPEG(from image: UIImage?, maxPixelSize: CGFloat = 300, maxBytes: Int = 100_000) -> Data? {
        guard let image else { return nil }
        var pixelSize = maxPixelSize
        while pixelSize >= 120 {
            if let data = resizedJPEGData(from: image, maxPixelSize: pixelSize, maxBytes: maxBytes),
               data.count <= maxBytes {
                return data
            }
            pixelSize -= 60
        }
        return resizedJPEGData(from: image, maxPixelSize: 120, maxBytes: maxBytes)
    }

    private static func resizedJPEGData(from image: UIImage, maxPixelSize: CGFloat, maxBytes: Int) -> Data? {
        let size = image.size
        guard size.width > 0, size.height > 0 else { return nil }
        let scale = min(1, maxPixelSize / max(size.width, size.height))
        let target = CGSize(
            width: max(1, (size.width * scale).rounded()),
            height: max(1, (size.height * scale).rounded())
        )
        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 1
        format.opaque = true
        let renderer = UIGraphicsImageRenderer(size: target, format: format)
        let resized = renderer.image { _ in
            image.draw(in: CGRect(origin: .zero, size: target))
        }
        var quality: CGFloat = 0.82
        var data = resized.jpegData(compressionQuality: quality)
        while let current = data, current.count > maxBytes, quality > 0.2 {
            quality -= 0.1
            data = resized.jpegData(compressionQuality: quality)
        }
        if let data, data.count <= maxBytes { return data }
        return nil
    }
}
