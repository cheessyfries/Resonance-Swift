import Foundation
import AVFoundation
import AudioToolbox

/// Thread-safe vocal reduction control shared with the real-time render block.
/// `vocalReduction` is 0.0 for the original stereo mix and 1.0 for full mid cancellation.
final class VocalRemoverState {
    private let lock = NSLock()
    private var reductionValue: Double = 0
    private var bypassValue: Bool = false
    private var resetGeneration: UInt64 = 0

    var vocalReduction: Double {
        get {
            lock.lock()
            defer { lock.unlock() }
            return reductionValue
        }
        set {
            let clamped = newValue.isFinite ? max(0, min(1, newValue)) : 0
            lock.lock()
            reductionValue = clamped
            lock.unlock()
        }
    }

    /// True for mono or non-stereo files so the processor leaves them untouched.
    var bypass: Bool {
        get {
            lock.lock()
            defer { lock.unlock() }
            return bypassValue
        }
        set {
            lock.lock()
            bypassValue = newValue
            lock.unlock()
        }
    }

    /// Bumps a generation token so the render block clears its filter state on the next buffer.
    func requestFilterReset() {
        lock.lock()
        resetGeneration &+= 1
        lock.unlock()
    }

    func snapshot() -> (reduction: Double, generation: UInt64, bypass: Bool) {
        lock.lock()
        defer { lock.unlock() }
        return (reductionValue, resetGeneration, bypassValue)
    }
}

/// Normalized biquad coefficients from the RBJ audio EQ cookbook.
private struct BiquadCoefficients {
    var b0: Double = 1
    var b1: Double = 0
    var b2: Double = 0
    var a1: Double = 0
    var a2: Double = 0

    static func lowPass(cutoff: Double, sampleRate: Double, q: Double = 0.7071067811865476) -> BiquadCoefficients {
        let fs = max(1, sampleRate)
        let fc = max(10, min(cutoff, fs * 0.45))
        let w0 = 2.0 * Double.pi * fc / fs
        let cw = cos(w0)
        let alpha = sin(w0) / (2.0 * q)
        let a0 = 1.0 + alpha
        let b0 = (1.0 - cw) / 2.0
        let b1 = 1.0 - cw
        let b2 = (1.0 - cw) / 2.0
        let a1 = -2.0 * cw
        let a2 = 1.0 - alpha
        return BiquadCoefficients(b0: b0 / a0, b1: b1 / a0, b2: b2 / a0, a1: a1 / a0, a2: a2 / a0)
    }
}

/// Real-time stereo Mid/Side vocal cancellation.
/// A Linkwitz-Riley 4th-order low-pass at 180 Hz (two cascaded biquad low-pass sections,
/// Q = 0.7071) splits the lows. The high band is `input - low`, so low + high equals the
/// original signal exactly and reduction 0.0 is the untouched stereo mix.
final class VocalRemoverDSP {
    private let state: VocalRemoverState
    private var lowPass = BiquadCoefficients()
    // Per-channel state for the two cascaded low-pass sections.
    private var l1z1: Double = 0
    private var l1z2: Double = 0
    private var l2z1: Double = 0
    private var l2z2: Double = 0
    private var r1z1: Double = 0
    private var r1z2: Double = 0
    private var r2z1: Double = 0
    private var r2z2: Double = 0
    private var currentReduction: Double = 0
    private var lastGeneration: UInt64 = 0

    static let crossoverHz: Double = 180

    init(state: VocalRemoverState) {
        self.state = state
    }

    func configure(sampleRate: Double) {
        let fs = sampleRate > 0 ? sampleRate : 44100
        lowPass = BiquadCoefficients.lowPass(cutoff: Self.crossoverHz, sampleRate: fs)
        resetFilters()
        let snap = state.snapshot()
        currentReduction = snap.reduction
        lastGeneration = snap.generation
    }

    private func resetFilters() {
        l1z1 = 0
        l1z2 = 0
        l2z1 = 0
        l2z2 = 0
        r1z1 = 0
        r1z2 = 0
        r2z1 = 0
        r2z2 = 0
    }

    func process(left: UnsafeMutablePointer<Float>, right: UnsafeMutablePointer<Float>, frames: Int) {
        guard frames > 0 else { return }
        let snap = state.snapshot()
        if snap.bypass {
            currentReduction = snap.reduction
            lastGeneration = snap.generation
            return
        }
        let target = snap.reduction
        if snap.generation != lastGeneration {
            lastGeneration = snap.generation
            resetFilters()
            currentReduction = target
        }
        // At 0.0 the buffer is left untouched, so the output equals the original stereo mix.
        if target <= 0.000001 && currentReduction <= 0.000001 {
            currentReduction = 0
            return
        }
        let step = (target - currentReduction) / Double(frames)
        let c = lowPass
        var l1z1 = self.l1z1
        var l1z2 = self.l1z2
        var l2z1 = self.l2z1
        var l2z2 = self.l2z2
        var r1z1 = self.r1z1
        var r1z2 = self.r1z2
        var r2z1 = self.r2z1
        var r2z2 = self.r2z2
        var gain = currentReduction
        for i in 0..<frames {
            let inL = Double(left[i])
            let inR = Double(right[i])

            // LR4 low-pass: two cascaded 2nd-order low-pass sections per channel.
            let lStage1 = c.b0 * inL + l1z1
            l1z1 = c.b1 * inL - c.a1 * lStage1 + l1z2
            l1z2 = c.b2 * inL - c.a2 * lStage1
            let lowL = c.b0 * lStage1 + l2z1
            l2z1 = c.b1 * lStage1 - c.a1 * lowL + l2z2
            l2z2 = c.b2 * lStage1 - c.a2 * lowL

            let rStage1 = c.b0 * inR + r1z1
            r1z1 = c.b1 * inR - c.a1 * rStage1 + r1z2
            r1z2 = c.b2 * inR - c.a2 * rStage1
            let lowR = c.b0 * rStage1 + r2z1
            r2z1 = c.b1 * rStage1 - c.a1 * lowR + r2z2
            r2z2 = c.b2 * rStage1 - c.a2 * lowR

            // Complementary high band: high = input - low, so low + high == input.
            let highL = inL - lowL
            let highR = inR - lowR
            let side = (highL - highR) * 0.5
            let mid = (highL + highR) * 0.5
            let midGain = 1.0 - gain
            let outL = lowL + side + mid * midGain
            let outR = lowR - side + mid * midGain
            left[i] = Float(max(-1.0, min(1.0, outL)))
            right[i] = Float(max(-1.0, min(1.0, outR)))
            gain += step
        }
        self.l1z1 = l1z1
        self.l1z2 = l1z2
        self.l2z1 = l2z1
        self.l2z2 = l2z2
        self.r1z1 = r1z1
        self.r1z2 = r1z2
        self.r2z1 = r2z1
        self.r2z2 = r2z2
        currentReduction = target
    }

    func processInterleaved(samples: UnsafeMutablePointer<Float>, channelStride: Int, frames: Int) {
        guard frames > 0, channelStride >= 2 else { return }
        let snap = state.snapshot()
        if snap.bypass {
            currentReduction = snap.reduction
            lastGeneration = snap.generation
            return
        }
        let target = snap.reduction
        if snap.generation != lastGeneration {
            lastGeneration = snap.generation
            resetFilters()
            currentReduction = target
        }
        if target <= 0.000001 && currentReduction <= 0.000001 {
            currentReduction = 0
            return
        }
        let step = (target - currentReduction) / Double(frames)
        let c = lowPass
        var l1z1 = self.l1z1
        var l1z2 = self.l1z2
        var l2z1 = self.l2z1
        var l2z2 = self.l2z2
        var r1z1 = self.r1z1
        var r1z2 = self.r1z2
        var r2z1 = self.r2z1
        var r2z2 = self.r2z2
        var gain = currentReduction
        for i in 0..<frames {
            let base = i * channelStride
            let inL = Double(samples[base])
            let inR = Double(samples[base + 1])

            let lStage1 = c.b0 * inL + l1z1
            l1z1 = c.b1 * inL - c.a1 * lStage1 + l1z2
            l1z2 = c.b2 * inL - c.a2 * lStage1
            let lowL = c.b0 * lStage1 + l2z1
            l2z1 = c.b1 * lStage1 - c.a1 * lowL + l2z2
            l2z2 = c.b2 * lStage1 - c.a2 * lowL

            let rStage1 = c.b0 * inR + r1z1
            r1z1 = c.b1 * inR - c.a1 * rStage1 + r1z2
            r1z2 = c.b2 * inR - c.a2 * rStage1
            let lowR = c.b0 * rStage1 + r2z1
            r2z1 = c.b1 * rStage1 - c.a1 * lowR + r2z2
            r2z2 = c.b2 * rStage1 - c.a2 * lowR

            let highL = inL - lowL
            let highR = inR - lowR
            let side = (highL - highR) * 0.5
            let mid = (highL + highR) * 0.5
            let midGain = 1.0 - gain
            let outL = lowL + side + mid * midGain
            let outR = lowR - side + mid * midGain
            samples[base] = Float(max(-1.0, min(1.0, outL)))
            samples[base + 1] = Float(max(-1.0, min(1.0, outR)))
            gain += step
        }
        self.l1z1 = l1z1
        self.l1z2 = l1z2
        self.l2z1 = l2z1
        self.l2z2 = l2z2
        self.r1z1 = r1z1
        self.r1z2 = r1z2
        self.r2z1 = r2z1
        self.r2z2 = r2z2
        currentReduction = target
    }
}

// MARK: - Custom Audio Unit effect node

private func fourCharCode(_ string: String) -> FourCharCode {
    var result: FourCharCode = 0
    for char in string.utf16.prefix(4) {
        result = (result << 8) + FourCharCode(char)
    }
    return result
}

private let vocalRemoverComponentDescription = AudioComponentDescription(
    componentType: kAudioUnitType_Effect,
    componentSubType: fourCharCode("vrmv"),
    componentManufacturer: fourCharCode("reso"),
    componentFlags: 0,
    componentFlagsMask: 0
)

/// In-process AUAudioUnit that runs the Mid/Side render block inside AVAudioEngine.
final class VocalRemoverAudioUnit: AUAudioUnit {
    let inputBus: AUAudioUnitBus
    let outputBus: AUAudioUnitBus
    var _internalRenderBlock: AUInternalRenderBlock
    var configureDSP: ((Double) -> Void)?

    public override init(componentDescription: AudioComponentDescription, options: AudioComponentInstantiationOptions = []) throws {
        let audioFormat = AVAudioFormat(standardFormatWithSampleRate: 44100, channels: 2)!
        inputBus = try AUAudioUnitBus(format: audioFormat)
        outputBus = try AUAudioUnitBus(format: audioFormat)
        _internalRenderBlock = { _, _, _, _, _, _, _ in return kAudioUnitErr_Uninitialized }
        try super.init(componentDescription: componentDescription, options: options)
    }

    public override var inputBusses: AUAudioUnitBusArray {
        AUAudioUnitBusArray(audioUnit: self, busType: .input, busses: [inputBus])
    }

    public override var outputBusses: AUAudioUnitBusArray {
        AUAudioUnitBusArray(audioUnit: self, busType: .output, busses: [outputBus])
    }

    public override var internalRenderBlock: AUInternalRenderBlock {
        _internalRenderBlock
    }

    public override func allocateRenderResources() throws {
        try super.allocateRenderResources()
        configureDSP?(outputBus.format.sampleRate)
    }
}

/// AVAudioUnitEffect wrapper that can be attached to AVAudioEngine.
final class VocalRemoverEffectNode: AVAudioUnitEffect {
    private static let registerOnce: Void = {
        AUAudioUnit.registerSubclass(
            VocalRemoverAudioUnit.self,
            as: vocalRemoverComponentDescription,
            name: "Resonance:VocalRemover",
            version: 1
        )
    }()

    convenience init(state: VocalRemoverState, format: AVAudioFormat) {
        _ = Self.registerOnce
        self.init(audioComponentDescription: vocalRemoverComponentDescription)
        let dsp = VocalRemoverDSP(state: state)
        dsp.configure(sampleRate: format.sampleRate)
        if let audioUnit = self.auAudioUnit as? VocalRemoverAudioUnit {
            try? audioUnit.inputBus.setFormat(format)
            try? audioUnit.outputBus.setFormat(format)
            audioUnit._internalRenderBlock = Self.makeRenderBlock(dsp: dsp)
            audioUnit.configureDSP = { rate in dsp.configure(sampleRate: rate) }
        }
    }

    private static func makeRenderBlock(dsp: VocalRemoverDSP) -> AUInternalRenderBlock {
        return { actionFlags, timestamp, frameCount, _, outputData, _, pullInputBlock in
            guard let pullInputBlock else { return kAudioUnitErr_NoConnection }
            let status = pullInputBlock(actionFlags, timestamp, frameCount, 0, outputData)
            if status != noErr { return status }
            let frames = Int(frameCount)
            let buffers = UnsafeMutableAudioBufferListPointer(outputData)
            if buffers.count >= 2,
               buffers[0].mNumberChannels == 1,
               buffers[1].mNumberChannels == 1,
               let lRaw = buffers[0].mData,
               let rRaw = buffers[1].mData {
                let left = lRaw.assumingMemoryBound(to: Float.self)
                let right = rRaw.assumingMemoryBound(to: Float.self)
                dsp.process(left: left, right: right, frames: frames)
            } else if buffers.count == 1,
                      buffers[0].mNumberChannels >= 2,
                      let raw = buffers[0].mData {
                let samples = raw.assumingMemoryBound(to: Float.self)
                dsp.processInterleaved(
                    samples: samples,
                    channelStride: Int(buffers[0].mNumberChannels),
                    frames: frames
                )
            }
            // Mono or other layouts pass through untouched.
            return noErr
        }
    }
}
