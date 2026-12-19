import Foundation

enum EqualizerBand {
    static let frequencies: [Float] = [32, 64, 125, 250, 500, 1_000, 2_000, 4_000, 8_000, 16_000]
    static let labels: [String] = ["32", "64", "125", "250", "500", "1K", "2K", "4K", "8K", "16K"]
    static let accessibilityLabels: [String] = [
        "32 Hz", "64 Hz", "125 Hz", "250 Hz", "500 Hz",
        "1 kHz", "2 kHz", "4 kHz", "8 kHz", "16 kHz"
    ]
    static let flatGains: [Double] = Array(repeating: 0, count: 10)
    static let minimumGain: Double = -12
    static let maximumGain: Double = 12
    static let gainStep: Double = 0.5
    static let count = 10

    static func clamp(_ gain: Double) -> Double {
        guard gain.isFinite else { return 0 }
        let stepped = (gain / gainStep).rounded() * gainStep
        return max(minimumGain, min(maximumGain, stepped))
    }

    static func normalized(_ gains: [Double], fallback: [Double] = EqualizerBand.flatGains) -> [Double] {
        let source = gains.count == count ? gains : fallback
        guard source.count == count else { return flatGains }
        return source.map { clamp($0) }
    }

    /// Global preamp headroom: -min(12, max(0, largest positive band boost)).
    static func preampGain(for gains: [Double]) -> Double {
        let maxBoost = min(maximumGain, max(0, gains.max() ?? 0))
        return -maxBoost
    }
}

struct EqualizerPreset: Identifiable, Equatable, Hashable {
    let id: String
    let name: String
    let gains: [Double]
}

extension EqualizerPreset {
    static let customId = "custom"
    static let customName = "Custom"

    static let flat = EqualizerPreset(
        id: "flat",
        name: "Flat",
        gains: [0, 0, 0, 0, 0, 0, 0, 0, 0, 0]
    )

    static let builtIn: [EqualizerPreset] = [
        flat,
        EqualizerPreset(id: "hip-hop", name: "Hip-Hop", gains: [5, 4.5, 2, 1, -1, -1, 1.5, 2.5, 3.5, 4]),
        EqualizerPreset(id: "pop", name: "Pop", gains: [-1.5, 1.5, 3.5, 4, 2.5, 0, -1, 1.5, 3, 4]),
        EqualizerPreset(id: "bass-booster", name: "Bass Booster", gains: [6, 5, 3.5, 1.5, 0, 0, 0, 0, 0, 0]),
        EqualizerPreset(id: "r-and-b-soul", name: "R&B / Soul", gains: [4, 3.5, 2, -1, -1.5, 1, 2.5, 3, 3.5, 3]),
        EqualizerPreset(id: "rock", name: "Rock", gains: [4.5, 3.5, 2, -1, -2, -0.5, 2, 3.5, 4.5, 5]),
        EqualizerPreset(id: "electronic-dance", name: "Electronic / Dance", gains: [5, 4, 1.5, 0, -1.5, 1, 2.5, 3.5, 4.5, 5]),
        EqualizerPreset(id: "jazz", name: "Jazz", gains: [3, 2.5, 1.5, 1, -1, -1, 0, 1.5, 2.5, 3]),
        EqualizerPreset(id: "classical", name: "Classical", gains: [3.5, 2.5, 1.5, 0, -1, 0, 1, 2, 3, 4]),
        EqualizerPreset(id: "acoustic", name: "Acoustic", gains: [3, 2, 1, 0.5, 1.5, 1.5, 2, 2.5, 3, 2]),
        EqualizerPreset(id: "vocal-booster", name: "Vocal Booster", gains: [-2, -1.5, -1, 1, 3, 4, 3.5, 2, 0.5, -1]),
        EqualizerPreset(id: "treble-booster", name: "Treble Booster", gains: [0, 0, 0, 0, 0, 1, 2.5, 4, 5, 6]),
        EqualizerPreset(id: "late-night", name: "Late Night", gains: [3.5, 2.5, 1.5, 0.5, 0, 0, 0.5, 1.5, 2.5, 3.5])
    ]

    static func preset(withId id: String) -> EqualizerPreset? {
        builtIn.first { $0.id == id }
    }

    static func matching(gains: [Double]) -> EqualizerPreset? {
        let normalized = EqualizerBand.normalized(gains)
        return builtIn.first { preset in
            preset.gains.indices.allSatisfy { index in
                abs(preset.gains[index] - normalized[index]) < 0.001
            }
        }
    }
}

struct EqualizerState: Equatable {
    var enabled: Bool
    var presetId: String
    var gains: [Double]
}

final class EqualizerSettingsStore {
    static let shared = EqualizerSettingsStore()

    private enum Keys {
        static let enabled = "resonance.equalizer.enabled"
        static let preset = "resonance.equalizer.preset"
        static let gains = "resonance.equalizer.gains"
    }

    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        defaults.register(defaults: [
            Keys.enabled: true,
            Keys.preset: EqualizerPreset.flat.id,
            Keys.gains: EqualizerPreset.flat.gains
        ])
    }

    func load() -> EqualizerState {
        let enabled = defaults.bool(forKey: Keys.enabled)
        let storedPresetId = defaults.string(forKey: Keys.preset) ?? EqualizerPreset.flat.id
        let fallbackGains = EqualizerPreset.preset(withId: storedPresetId)?.gains ?? EqualizerPreset.flat.gains
        let rawGains = (defaults.array(forKey: Keys.gains) ?? []).compactMap { ($0 as? NSNumber)?.doubleValue }
        let gains: [Double]
        if rawGains.count == EqualizerBand.count {
            gains = EqualizerBand.normalized(rawGains)
        } else {
            gains = EqualizerBand.normalized(fallbackGains)
        }
        let resolvedPresetId = EqualizerPreset.matching(gains: gains)?.id ?? EqualizerPreset.customId
        return EqualizerState(enabled: enabled, presetId: resolvedPresetId, gains: gains)
    }

    func save(_ state: EqualizerState) {
        let gains = EqualizerBand.normalized(state.gains)
        let presetId = EqualizerPreset.matching(gains: gains)?.id ?? EqualizerPreset.customId
        defaults.set(state.enabled, forKey: Keys.enabled)
        defaults.set(presetId, forKey: Keys.preset)
        defaults.set(gains, forKey: Keys.gains)
    }
}

enum EqualizerFormat {
    static func gain(_ gain: Double) -> String {
        let value = EqualizerBand.clamp(gain)
        if abs(value) < 0.001 { return "0 dB" }
        if abs(value - value.rounded()) < 0.001 {
            return String(format: "%+d dB", Int(value.rounded()))
        }
        return String(format: "%+.1f dB", value)
    }
}
