import Foundation
import Security
import UIKit
import WidgetKit
import Darwin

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

/// One shared helper for widget state. Both the main app target and the
/// ResonanceWidgets target read and write through this type.
///
/// SideStore and AltStore rewrite App Group identifiers while signing, for
/// example to group.com.resonance.music.<TEAM_ID>. This store resolves the
/// real App Group at runtime, writes to its UserDefaults when a container
/// exists, and always mirrors the state into a shared Keychain item so the
/// widget still works when the App Group container is missing.
enum WidgetSyncStore {
    static let baseAppGroupID = "group.com.resonance.music"

    // App Group UserDefaults keys.
    private static let titleKey = "resonance.widget.title"
    private static let artistKey = "resonance.widget.artist"
    private static let albumKey = "resonance.widget.album"
    private static let isPlayingKey = "resonance.widget.isPlaying"
    private static let trackIdKey = "resonance.widget.trackId"
    private static let legacyArtworkKey = "resonance.widget.artwork"
    private static let updatedAtKey = "resonance.widget.updatedAt"
    private static let commandActionKey = "resonance.widget.command.action"
    private static let commandTimestampKey = "resonance.widget.command.timestamp"
    private static let commandTrackIdKey = "resonance.widget.command.trackId"
    private static let lastHandledCommandKey = "resonance.widget.command.lastHandled"

    // Shared Keychain item settings. No kSecAttrAccessGroup is set, so the item
    // uses the default access group from the signing profile.
    private static let keychainService = "com.resonance.music.widgetsync"
    private static let playbackAccount = "playbackState"
    private static let commandAccount = "widgetCommand"
    private static let commandStateAccount = "widgetCommandState"

    private static let artworkFileName = "widget-art.jpg"
    private static let keychainPayloadByteLimit = 20_000

    struct State: Equatable {
        var title: String
        var artist: String
        var album: String
        var isPlaying: Bool
        var trackId: String?
        var artworkData: Data?
        var updatedAt: Double

        /// True when there is real state to show. Only a state with no track id
        /// and no title shows "Not Playing".
        var hasTrack: Bool { trackId != nil || !title.isEmpty }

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

    private struct Payload: Codable {
        var title: String
        var artist: String
        var album: String
        var isPlaying: Bool
        var updatedAt: Double
        var trackId: String?
        var artworkBase64: String?
    }

    private struct CommandPayload: Codable {
        var action: String
        var timestamp: Double
        var trackId: String?
    }

    private struct CommandStatePayload: Codable {
        var lastHandled: Double
    }

    // MARK: - App Group resolution

    private struct GroupResolution {
        let suiteName: String
        let containerURL: URL
    }

    private static let resolvedGroup: GroupResolution? = resolveAppGroup()

    private static func resolveAppGroup() -> GroupResolution? {
        let fm = FileManager.default
        for id in candidateAppGroupIDs() {
            if let url = fm.containerURL(forSecurityApplicationGroupIdentifier: id) {
                return GroupResolution(suiteName: id, containerURL: url)
            }
        }
        return nil
    }

    /// Checks the base id first, then any App Group from the signed
    /// entitlements that is the base id or starts with it (for example the
    /// SideStore suffixed group.com.resonance.music.<TEAM_ID>).
    static func candidateAppGroupIDs() -> [String] {
        var ids: [String] = []
        func append(_ raw: String) {
            let id = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !id.isEmpty else { return }
            guard id == baseAppGroupID || id.hasPrefix(baseAppGroupID) else { return }
            if !ids.contains(id) { ids.append(id) }
        }
        append(baseAppGroupID)
        for id in entitlementApplicationGroups() { append(id) }
        return ids
    }

    // SecTask is exported by Security on iOS but declared only in macOS public
    // headers. Resolve it with dlsym so the build uses public SDK headers and
    // the lookup is skipped safely if the symbol is absent.
    private typealias SecTaskCreateFromSelfFn = @convention(c) (CFAllocator?) -> UnsafeMutableRawPointer?
    private typealias SecTaskCopyValueForEntitlementFn = @convention(c) (
        UnsafeMutableRawPointer,
        CFString,
        UnsafeMutableRawPointer?
    ) -> UnsafeMutableRawPointer?

    private static func entitlementApplicationGroups() -> [String] {
        guard let createTask = secTaskFunction("SecTaskCreateFromSelf", as: SecTaskCreateFromSelfFn.self),
              let copyValue = secTaskFunction("SecTaskCopyValueForEntitlement", as: SecTaskCopyValueForEntitlementFn.self),
              let task = createTask(kCFAllocatorDefault) else { return [] }
        defer {
            Unmanaged<CFTypeRef>.fromOpaque(task).release()
        }
        guard let rawValue = copyValue(task, "com.apple.security.application-groups" as CFString, nil) else {
            return []
        }
        let value = Unmanaged<CFTypeRef>.fromOpaque(rawValue).takeRetainedValue()
        if let array = value as? NSArray {
            return array.compactMap { $0 as? String }
        }
        if let group = value as? String { return [group] }
        return []
    }

    private static func secTaskFunction<T>(_ name: String, as type: T.Type) -> T? {
        let handles: [UnsafeMutableRawPointer?] = [
            dlopen("/System/Library/Frameworks/Security.framework/Security", RTLD_LAZY),
            dlopen(nil, RTLD_LAZY)
        ]
        for handle in handles {
            guard let handle, let symbol = dlsym(handle, name) else { continue }
            return unsafeBitCast(symbol, to: T.self)
        }
        return nil
    }

    private static func groupDefaults() -> UserDefaults? {
        guard let group = resolvedGroup else { return nil }
        return UserDefaults(suiteName: group.suiteName)
    }

    private static var artworkFileURL: URL? {
        resolvedGroup?.containerURL.appendingPathComponent(artworkFileName, isDirectory: false)
    }

    // MARK: - State reads

    static func load() -> State {
        let defaultsState = loadFromDefaults()
        let keychainPayload = loadKeychainPayload()
        let keychainState = keychainPayload.map { state(from: $0) }

        let base: State
        if let defaultsState, let keychainState {
            base = defaultsState.updatedAt >= keychainState.updatedAt ? defaultsState : keychainState
        } else if let defaultsState {
            base = defaultsState
        } else if let keychainState {
            base = keychainState
        } else {
            return .idle
        }

        // Artwork comes from the container file when it exists, otherwise from
        // the base64 copy inside the Keychain payload.
        var artwork: Data?
        if let fileURL = artworkFileURL,
           let data = try? Data(contentsOf: fileURL),
           !data.isEmpty {
            artwork = data
        }
        if artwork == nil,
           let base64 = keychainPayload?.artworkBase64,
           let data = Data(base64Encoded: base64),
           !data.isEmpty {
            artwork = data
        }
        if artwork == nil {
            artwork = base.artworkData
        }

        var result = base
        result.artworkData = artwork
        return result
    }

    private static func loadFromDefaults() -> State? {
        guard let d = groupDefaults() else { return nil }
        guard d.object(forKey: updatedAtKey) != nil
            || d.object(forKey: titleKey) != nil
            || d.object(forKey: trackIdKey) != nil else { return nil }
        let rawId = d.string(forKey: trackIdKey)
        let cleanId = (rawId?.isEmpty == true) ? nil : rawId
        return State(
            title: d.string(forKey: titleKey) ?? "",
            artist: d.string(forKey: artistKey) ?? "",
            album: d.string(forKey: albumKey) ?? "",
            isPlaying: d.bool(forKey: isPlayingKey),
            trackId: cleanId,
            artworkData: d.data(forKey: legacyArtworkKey),
            updatedAt: d.double(forKey: updatedAtKey)
        )
    }

    private static func state(from payload: Payload) -> State {
        let rawId = payload.trackId
        let cleanId = (rawId?.isEmpty == true) ? nil : rawId
        return State(
            title: payload.title,
            artist: payload.artist,
            album: payload.album,
            isPlaying: payload.isPlaying,
            trackId: cleanId,
            artworkData: nil,
            updatedAt: payload.updatedAt
        )
    }

    // MARK: - State writes

    static func savePlaybackState(
        title: String,
        artist: String,
        album: String,
        isPlaying: Bool,
        trackId: String?,
        artworkData: Data?
    ) {
        let cleanTrackId: String? = (trackId?.isEmpty == true) ? nil : trackId
        let cleanArtwork: Data? = (artworkData?.isEmpty == true) ? nil : artworkData
        let now = Date().timeIntervalSince1970

        if let defaults = groupDefaults() {
            defaults.set(title, forKey: titleKey)
            defaults.set(artist, forKey: artistKey)
            defaults.set(album, forKey: albumKey)
            defaults.set(isPlaying, forKey: isPlayingKey)
            if let cleanTrackId {
                defaults.set(cleanTrackId, forKey: trackIdKey)
            } else {
                defaults.removeObject(forKey: trackIdKey)
            }
            defaults.removeObject(forKey: legacyArtworkKey)
            defaults.set(now, forKey: updatedAtKey)
        }

        // Artwork is stored as a JPEG file in the App Group container when a
        // container exists. If it does not, the JPEG goes into the Keychain
        // payload as base64 under the size limit.
        var artworkInContainer = false
        if let fileURL = artworkFileURL {
            if let cleanArtwork {
                do {
                    try cleanArtwork.write(to: fileURL, options: .atomic)
                    artworkInContainer = true
                } catch {
                    artworkInContainer = false
                }
            } else {
                try? FileManager.default.removeItem(at: fileURL)
                artworkInContainer = true
            }
        }

        let basePayload = Payload(
            title: title,
            artist: artist,
            album: album,
            isPlaying: isPlaying,
            updatedAt: now,
            trackId: cleanTrackId,
            artworkBase64: nil
        )
        if let data = keychainPayloadData(
            base: basePayload,
            artworkData: artworkInContainer ? nil : cleanArtwork
        ) {
            saveKeychainData(data, account: playbackAccount)
        }

        reloadWidgets()
    }

    private static func keychainPayloadData(base: Payload, artworkData: Data?) -> Data? {
        var payload = base
        guard let artworkData, !artworkData.isEmpty else {
            payload.artworkBase64 = nil
            return encodePayload(payload)
        }
        for candidate in artworkCandidates(from: artworkData) {
            payload.artworkBase64 = candidate.base64EncodedString()
            if let data = encodePayload(payload), data.count <= keychainPayloadByteLimit {
                return data
            }
        }
        payload.artworkBase64 = nil
        return encodePayload(payload)
    }

    private static func encodePayload(_ payload: Payload) -> Data? {
        try? JSONEncoder().encode(payload)
    }

    private static func loadKeychainPayload() -> Payload? {
        guard let data = loadKeychainData(account: playbackAccount),
              !data.isEmpty,
              let payload = try? JSONDecoder().decode(Payload.self, from: data) else { return nil }
        return payload
    }

    // MARK: - Command channel

    /// Writes a widget button command. The app picks it up and clears it after
    /// the command runs. If the app is not running, the command stays pending
    /// for the next launch.
    static func requestCommand(_ action: WidgetCommandAction, expectedTrackId: String?) {
        let now = Date().timeIntervalSince1970
        let cleanTrackId: String? = (expectedTrackId?.isEmpty == true) ? nil : expectedTrackId
        if let defaults = groupDefaults() {
            defaults.set(action.rawValue, forKey: commandActionKey)
            defaults.set(now, forKey: commandTimestampKey)
            if let cleanTrackId {
                defaults.set(cleanTrackId, forKey: commandTrackIdKey)
            } else {
                defaults.removeObject(forKey: commandTrackIdKey)
            }
        }
        let payload = CommandPayload(action: action.rawValue, timestamp: now, trackId: cleanTrackId)
        if let data = try? JSONEncoder().encode(payload) {
            saveKeychainData(data, account: commandAccount)
        }
        reloadWidgets()
    }

    static func loadPendingCommand() -> WidgetCommandRequest? {
        var candidates: [WidgetCommandRequest] = []
        if let defaults = groupDefaults(),
           let rawAction = defaults.string(forKey: commandActionKey),
           let action = WidgetCommandAction(rawValue: rawAction) {
            let timestamp = defaults.double(forKey: commandTimestampKey)
            if timestamp > 0 {
                let rawId = defaults.string(forKey: commandTrackIdKey)
                let expected = (rawId?.isEmpty == true) ? nil : rawId
                candidates.append(WidgetCommandRequest(action: action, timestamp: timestamp, expectedTrackId: expected))
            }
        }
        if let data = loadKeychainData(account: commandAccount),
           let payload = try? JSONDecoder().decode(CommandPayload.self, from: data),
           let action = WidgetCommandAction(rawValue: payload.action),
           payload.timestamp > 0 {
            candidates.append(WidgetCommandRequest(
                action: action,
                timestamp: payload.timestamp,
                expectedTrackId: payload.trackId
            ))
        }
        guard let newest = candidates.max(by: { $0.timestamp < $1.timestamp }) else { return nil }
        let defaultsHandled = groupDefaults()?.double(forKey: lastHandledCommandKey) ?? 0
        let lastHandled = max(defaultsHandled, loadKeychainLastHandled())
        guard newest.timestamp > lastHandled else { return nil }
        return newest
    }

    static func markCommandHandled(timestamp: Double) {
        if let defaults = groupDefaults() {
            if timestamp > defaults.double(forKey: lastHandledCommandKey) {
                defaults.set(timestamp, forKey: lastHandledCommandKey)
            }
            if defaults.double(forKey: commandTimestampKey) <= timestamp {
                defaults.removeObject(forKey: commandActionKey)
                defaults.removeObject(forKey: commandTimestampKey)
                defaults.removeObject(forKey: commandTrackIdKey)
            }
        }
        if timestamp > loadKeychainLastHandled(),
           let data = try? JSONEncoder().encode(CommandStatePayload(lastHandled: timestamp)) {
            saveKeychainData(data, account: commandStateAccount)
        }
        if let data = loadKeychainData(account: commandAccount),
           let payload = try? JSONDecoder().decode(CommandPayload.self, from: data),
           payload.timestamp <= timestamp {
            deleteKeychainData(account: commandAccount)
        }
    }

    private static func loadKeychainLastHandled() -> Double {
        guard let data = loadKeychainData(account: commandStateAccount),
              let payload = try? JSONDecoder().decode(CommandStatePayload.self, from: data) else { return 0 }
        return payload.lastHandled
    }

    /// Flips the stored play/pause flag right away so the widget reacts even
    /// before the app processes the command.
    static func setOptimisticPlaying(_ isPlaying: Bool, expectedTrackId: String?) {
        guard let expectedTrackId, !expectedTrackId.isEmpty else { return }
        let current = load()
        guard current.trackId == expectedTrackId else { return }
        savePlaybackState(
            title: current.title,
            artist: current.artist,
            album: current.album,
            isPlaying: isPlaying,
            trackId: current.trackId,
            artworkData: current.artworkData
        )
    }

    // MARK: - Keychain

    private static func keychainQuery(account: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: account
        ]
    }

    private static func saveKeychainData(_ data: Data, account: String) {
        let query = keychainQuery(account: account)
        let attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock
        ]
        let status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            var addQuery = query
            addQuery[kSecValueData as String] = data
            addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
            SecItemAdd(addQuery as CFDictionary, nil)
        }
    }

    private static func loadKeychainData(account: String) -> Data? {
        var query = keychainQuery(account: account)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess else { return nil }
        return result as? Data
    }

    private static func deleteKeychainData(account: String) {
        SecItemDelete(keychainQuery(account: account) as CFDictionary)
    }

    // MARK: - Widget reload

    static func reloadWidgets() {
        if Thread.isMainThread {
            WidgetCenter.shared.reloadAllTimelines()
        } else {
            DispatchQueue.main.async {
                WidgetCenter.shared.reloadAllTimelines()
            }
        }
    }

    // MARK: - Artwork

    /// Downscales artwork to max 200 px and compresses it as JPEG at 0.7 quality.
    static func compressedArtworkJPEG(
        from image: UIImage?,
        maxPixelSize: CGFloat = 200,
        quality: CGFloat = 0.7,
        maxBytes: Int = 100_000
    ) -> Data? {
        guard let image else { return nil }
        guard var data = resizedJPEG(from: image, maxPixelSize: maxPixelSize, quality: quality) else {
            return nil
        }
        if data.count <= maxBytes { return data }
        var currentQuality = quality
        while data.count > maxBytes, currentQuality > 0.2 {
            currentQuality -= 0.1
            guard let next = resizedJPEG(from: image, maxPixelSize: maxPixelSize, quality: currentQuality) else {
                break
            }
            data = next
        }
        return data.count <= maxBytes ? data : nil
    }

    private static func resizedJPEG(from image: UIImage, maxPixelSize: CGFloat, quality: CGFloat) -> Data? {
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
        return resized.jpegData(compressionQuality: quality)
    }

    /// Original JPEG first, then smaller and lower quality copies, so the
    /// Keychain payload with base64 artwork stays under the size limit.
    private static func artworkCandidates(from data: Data) -> [Data] {
        var results: [Data] = [data]
        guard let image = UIImage(data: data) else { return results }
        for size in [140, 100, 72] {
            for quality in [0.6, 0.4, 0.25] {
                if let candidate = resizedJPEG(
                    from: image,
                    maxPixelSize: CGFloat(size),
                    quality: CGFloat(quality)
                ), !results.contains(candidate) {
                    results.append(candidate)
                }
            }
        }
        return results
    }
}
