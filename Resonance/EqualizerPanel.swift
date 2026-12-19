import SwiftUI

struct EqualizerPanel: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss

    private var activePresetName: String { model.activeEQPresetName }

    var body: some View {
        ZStack {
            LinearGradient(
                colors: [Color.white.opacity(0.05), Color.black.opacity(0.18)],
                startPoint: .top,
                endPoint: .bottom
            )
            .ignoresSafeArea()

            ScrollView(.vertical, showsIndicators: false) {
                VStack(alignment: .leading, spacing: 16) {
                    header
                    masterCard
                    presetSection
                    faderSection
                    footer
                }
                .padding(.horizontal, 16)
                .padding(.top, 12)
                .padding(.bottom, 24)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
    }

    // MARK: Header

    private var header: some View {
        HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Graphic Equalizer")
                    .font(.system(size: 22, weight: .bold))
                    .foregroundStyle(.white)
                Text(statusLine)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.white.opacity(0.62))
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
            Spacer(minLength: 8)
            Button {
                dismiss()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 12, weight: .bold))
                    .foregroundStyle(.white.opacity(0.82))
                    .frame(width: 34, height: 34)
                    .background(Circle().fill(Color.white.opacity(0.10)))
                    .overlay(Circle().strokeBorder(Color.white.opacity(0.14), lineWidth: 1))
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Close equalizer")
        }
    }

    private var statusLine: String {
        if !model.eqEnabled {
            return "Bypassed • \(activePresetName)"
        }
        let hasGain = model.eqGains.contains(where: { abs($0) >= 0.001 })
        if !hasGain {
            return "Flat • Audio untouched"
        }
        let preamp = EqualizerFormat.gain(EqualizerBand.preampGain(for: model.eqGains))
        return "\(activePresetName) • Preamp \(preamp)"
    }

    // MARK: Master switch

    private var masterCard: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Master EQ")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(.white)
                Text(model.eqEnabled ? "Processing is on" : "Processing is off")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(.white.opacity(0.55))
            }
            Spacer(minLength: 8)
            Toggle("", isOn: Binding(
                get: { model.eqEnabled },
                set: { model.setEQEnabled($0) }
            ))
            .labelsHidden()
            .tint(Color.accentColor)
            .accessibilityLabel("Equalizer enabled")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .background(cardBackground(cornerRadius: 20))
    }

    // MARK: Presets

    private var presetSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("PRESETS")
                    .font(.system(size: 11, weight: .bold))
                    .tracking(1.0)
                    .foregroundStyle(.white.opacity(0.5))
                Spacer()
                Text(activePresetName)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.82))
                    .accessibilityLabel("Current preset \(activePresetName)")
            }

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(EqualizerPreset.builtIn) { preset in
                        presetButton(preset, selected: model.activeEQPreset?.id == preset.id)
                    }
                    if model.activeEQPreset == nil {
                        Text(EqualizerPreset.customName)
                            .font(.system(size: 13, weight: .semibold))
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                            .foregroundStyle(Color.black)
                            .padding(.horizontal, 13)
                            .padding(.vertical, 8)
                            .background(Capsule().fill(Color.white))
                            .accessibilityLabel("Custom preset, selected")
                            .accessibilityAddTraits(.isSelected)
                    }
                }
                .padding(.vertical, 1)
            }
        }
    }

    private func presetButton(_ preset: EqualizerPreset, selected: Bool) -> some View {
        Button {
            withAnimation(.easeOut(duration: 0.18)) {
                model.selectEQPreset(preset)
            }
        } label: {
            Text(preset.name)
                .font(.system(size: 13, weight: .semibold))
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .foregroundStyle(selected ? Color.black : Color.white.opacity(0.82))
                .padding(.horizontal, 13)
                .padding(.vertical, 8)
                .background(
                    Capsule()
                        .fill(selected ? Color.white : Color.white.opacity(0.09))
                        .overlay(
                            Capsule().strokeBorder(Color.white.opacity(selected ? 0 : 0.12), lineWidth: 1)
                        )
                )
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(preset.name) preset")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    // MARK: Band faders

    private var faderSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("10-BAND GRAPHIC EQ")
                    .font(.system(size: 11, weight: .bold))
                    .tracking(1.0)
                    .foregroundStyle(.white.opacity(0.5))
                Spacer()
                Text("−12 dB to +12 dB")
                    .font(.system(size: 10.5, weight: .semibold, design: .rounded))
                    .foregroundStyle(.white.opacity(0.45))
            }

            HStack(alignment: .top, spacing: 0) {
                ForEach(0..<EqualizerBand.count, id: \.self) { index in
                    EqualizerBandSlider(
                        index: index,
                        gain: gain(at: index),
                        onGainChange: { newGain in
                            model.updateEQGain(band: index, gain: newGain)
                        }
                    )
                }
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 14)
        .background(cardBackground())
    }

    private func gain(at index: Int) -> Double {
        model.eqGains.indices.contains(index) ? model.eqGains[index] : 0
    }

    // MARK: Footer

    private var footer: some View {
        HStack(spacing: 12) {
            Button {
                withAnimation(.easeOut(duration: 0.18)) {
                    model.resetEQ()
                }
            } label: {
                HStack(spacing: 7) {
                    Image(systemName: "arrow.counterclockwise")
                        .font(.system(size: 12, weight: .semibold))
                    Text("Reset")
                        .font(.system(size: 13, weight: .semibold))
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 15)
                .padding(.vertical, 10)
                .background(
                    Capsule()
                        .fill(Color.white.opacity(0.10))
                        .overlay(Capsule().strokeBorder(Color.white.opacity(0.16), lineWidth: 1))
                )
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Reset equalizer to Flat")
            Spacer()
            Text("32 Hz – 16 kHz")
                .font(.system(size: 11, weight: .medium, design: .rounded))
                .foregroundStyle(.white.opacity(0.42))
        }
    }

    // MARK: Styling

    private func cardBackground(cornerRadius: CGFloat = 22) -> some View {
        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
            .fill(Color.white.opacity(0.065))
            .overlay(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .strokeBorder(
                        LinearGradient(
                            colors: [Color.white.opacity(0.24), Color.white.opacity(0.06)],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        ),
                        lineWidth: 1
                    )
            )
    }
}

// MARK: - Vertical gain slider

private struct EqualizerBandSlider: View {
    let index: Int
    let gain: Double
    let onGainChange: (Double) -> Void

    @State private var isDragging = false

    private let verticalInset: CGFloat = 6
    private let thumbHeight: CGFloat = 8

    var body: some View {
        VStack(spacing: 6) {
            Text(EqualizerFormat.gain(gain))
                .font(.system(size: 9.5, weight: .semibold, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(gain == 0 ? Color.white.opacity(0.55) : Color.white)
                .lineLimit(1)
                .minimumScaleFactor(0.65)
                .frame(maxWidth: .infinity)
                .accessibilityHidden(true)

            GeometryReader { geo in
                sliderTrack(size: geo.size)
            }
            .frame(height: 192)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("\(EqualizerBand.accessibilityLabels[index]) band")
            .accessibilityValue(EqualizerFormat.gain(gain))
            .accessibilityAdjustableAction { direction in
                switch direction {
                case .increment:
                    onGainChange(EqualizerBand.clamp(gain + EqualizerBand.gainStep))
                case .decrement:
                    onGainChange(EqualizerBand.clamp(gain - EqualizerBand.gainStep))
                @unknown default:
                    break
                }
            }

            Text(EqualizerBand.labels[index])
                .font(.system(size: 10.5, weight: .semibold, design: .rounded))
                .foregroundStyle(.white.opacity(0.65))
                .lineLimit(1)
                .minimumScaleFactor(0.7)
                .accessibilityHidden(true)
        }
        .frame(maxWidth: .infinity)
    }

    private func sliderTrack(size: CGSize) -> some View {
        let height = max(1, size.height)
        let trackHeight = max(1, height - verticalInset * 2)
        let span = EqualizerBand.maximumGain - EqualizerBand.minimumGain
        let normalized = (EqualizerBand.clamp(gain) - EqualizerBand.minimumGain) / span
        let ratio = CGFloat(normalized)
        let centerX = size.width / 2
        let centerY = height / 2
        let thumbY = verticalInset + (1 - ratio) * trackHeight
        let fillHeight = abs(thumbY - centerY)
        let fillY = (thumbY + centerY) / 2

        return ZStack {
            Capsule()
                .fill(Color.white.opacity(0.14))
                .frame(width: 4, height: trackHeight)
                .position(x: centerX, y: centerY)

            Capsule()
                .fill(Color.white.opacity(0.9))
                .frame(width: 4, height: fillHeight)
                .position(x: centerX, y: fillY)

            Rectangle()
                .fill(Color.white.opacity(0.3))
                .frame(width: 10, height: 1)
                .position(x: centerX, y: centerY)

            Capsule()
                .fill(Color.white)
                .frame(width: 22, height: thumbHeight)
                .shadow(color: Color.black.opacity(0.35), radius: 3, y: 1)
                .scaleEffect(isDragging ? 1.12 : 1)
                .position(x: centerX, y: thumbY)
        }
        .frame(width: size.width, height: height)
        .contentShape(Rectangle())
        .gesture(
            DragGesture(minimumDistance: 0)
                .onChanged { value in
                    if !isDragging { isDragging = true }
                    let y = min(height - verticalInset, max(verticalInset, value.location.y))
                    let newRatio = 1 - ((y - verticalInset) / trackHeight)
                    let rawGain = EqualizerBand.minimumGain
                        + Double(newRatio) * (EqualizerBand.maximumGain - EqualizerBand.minimumGain)
                    onGainChange(EqualizerBand.clamp(rawGain))
                }
                .onEnded { _ in
                    isDragging = false
                }
        )
        .animation(.spring(response: 0.24, dampingFraction: 0.84), value: gain)
        .animation(.easeOut(duration: 0.12), value: isDragging)
    }
}
