import Foundation
import AVFoundation
import AudioToolbox

/// Thread-safe vocal reduction control shared with the real-time render block.
/// `vocalReduction` is 0.0 for the original stereo mix and 1.0 for full center cancellation.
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

    static func lowPass(cutoff: Double, sampleRate: Double, q: Double = 0.7071) -> BiquadCoefficients {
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

    static func highPass(cutoff: Double, sampleRate: Double, q: Double = 0.7071) -> BiquadCoefficients {
        let fs = max(1, sampleRate)
        let fc = max(10, min(cutoff, fs * 0.45))
        let w0 = 2.0 * Double.pi * fc / fs
        let cw = cos(w0)
        let alpha = sin(w0) / (2.0 * q)
        let a0 = 1.0 + alpha
        let b0 = (1.0 + cw) / 2.0
        let b1 = -(1.0 + cw)
        let b2 = (1.0 + cw) / 2.0
        let a1 = -2.0 * cw
        let a2 = 1.0 - alpha
        return BiquadCoefficients(b0: b0 / a0, b1: b1 / a0, b2: b2 / a0, a1: a1 / a0, a2: a2 / a0)
    }
}

/// Direct-form biquad section state.
private struct BiquadState {
    var z1: Double = 0
    var z2: Double = 0

    mutating func process(_ input: Double, _ c: BiquadCoefficients) -> Double {
        let output = c.b0 * input + z1
        z1 = c.b1 * input - c.a1 * output + z2
        z2 = c.b2 * input - c.a2 * output
        return output
    }
}

/// Two cascaded biquad sections form a Linkwitz-Riley 4th-order filter.
private struct CascadeState {
    var first = BiquadState()
    var second = BiquadState()

    mutating func process(_ input: Double, _ c: BiquadCoefficients) -> Double {
        let stage1 = first.process(input, c)
        return second.process(stage1, c)
    }

    mutating func reset() {
        first = BiquadState()
        second = BiquadState()
    }
}

/// Real-time stereo 3-band vocal band-stop.
/// Low band: Linkwitz-Riley 4th-order low-pass at 180 Hz, passed in full stereo.
/// High band: Linkwitz-Riley 4th-order high-pass at 4,500 Hz, passed in full stereo.
/// Mid band: input minus low minus high, so low + mid + high equals the input exactly at 0.0.
/// Mid/Side cancellation applies only to the mid band, scaled by the reduction amount.
final class VocalRemoverDSP {
    private let state: VocalRemoverState
    private var lowPass = BiquadCoefficients()
    private var highPass = BiquadCoefficients()
    private var lowLeftFilters = CascadeState()
    private var lowRightFilters = CascadeState()
    private var highLeftFilters = CascadeState()
    private var highRightFilters = CascadeState()
    private var currentReduction: Double = 0
    private var lastGeneration: UInt64 = 0

    static let lowCrossoverHz: Double = 180
    static let highCrossoverHz: Double = 4500

    init(state: VocalRemoverState) {
        self.state = state
    }

    func configure(sampleRate: Double) {
        let fs = sampleRate > 0 ? sampleRate : 44100
        lowPass = BiquadCoefficients.lowPass(cutoff: Self.lowCrossoverHz, sampleRate: fs)
        highPass = BiquadCoefficients.highPass(cutoff: Self.highCrossoverHz, sampleRate: fs)
        resetFilters()
        let snap = state.snapshot()
        currentReduction = snap.reduction
        lastGeneration = snap.generation
    }

    private func resetFilters() {
        lowLeftFilters.reset()
        lowRightFilters.reset()
        highLeftFilters.reset()
        highRightFilters.reset()
    }

    /// Reads the thread-safe control state and returns the target reduction for this buffer.
    private func prepareForBuffer() -> (target: Double, shouldProcess: Bool) {
        let snap = state.snapshot()
        if snap.generation != lastGeneration {
            lastGeneration = snap.generation
            resetFilters()
            currentReduction = snap.reduction
        }
        if snap.bypass {
            currentReduction = snap.reduction
            return (snap.reduction, false)
        }
        let target = snap.reduction
        // At 0.0 the buffer stays untouched and equals the original stereo mix.
        if target <= 0.000001 && currentReduction <= 0.000001 {
            currentReduction = 0
            return (0, false)
        }
        return (target, true)
    }

    func process(left: UnsafeMutablePointer<Float>, right: UnsafeMutablePointer<Float>, frames: Int) {
        guard frames > 0 else { return }
        let prep = prepareForBuffer()
        guard prep.shouldProcess else { return }
        let target = prep.target
        let step = (target - currentReduction) / Double(frames)
        let lowC = lowPass
        let highC = highPass
        var lowLState = lowLeftFilters
        var lowRState = lowRightFilters
        var highLState = highLeftFilters
        var highRState = highRightFilters
        var gain = currentReduction

        for i in 0..<frames {
            let inL = Double(left[i])
            let inR = Double(right[i])

            // Full-stereo low band below 180 Hz (two cascaded Q = 0.7071 low-pass sections).
            let lowL = lowLState.process(inL, lowC)
            let lowR = lowRState.process(inR, lowC)

            // Full-stereo high band above 4,500 Hz (two cascaded Q = 0.7071 high-pass sections).
            let highL = highLState.process(inL, highC)
            let highR = highRState.process(inR, highC)

            // Vocal mid band. Subtract low and high so all three bands sum to the input.
            let midL = inL - lowL - highL
            let midR = inR - lowR - highR

            let mid = (midL + midR) * 0.5
            let sideL = midL - mid
            let sideR = midR - mid
            let midGain = 1.0 - gain
            let processedMidL = mid * midGain + sideL
            let processedMidR = mid * midGain + sideR

            let outL = lowL + processedMidL + highL
            let outR = lowR + processedMidR + highR
            left[i] = Float(max(-1.0, min(1.0, outL)))
            right[i] = Float(max(-1.0, min(1.0, outR)))
            gain += step
        }

        lowLeftFilters = lowLState
        lowRightFilters = lowRState
        highLeftFilters = highLState
        highRightFilters = highRState
        currentReduction = target
    }

    func processInterleaved(samples: UnsafeMutablePointer<Float>, channelStride: Int, frames: Int) {
        guard frames > 0, channelStride == 2 else { return }
        let prep = prepareForBuffer()
        guard prep.shouldProcess else { return }
        let target = prep.target
        let step = (target - currentReduction) / Double(frames)
        let lowC = lowPass
        let highC = highPass
        var lowLState = lowLeftFilters
        var lowRState = lowRightFilters
        var highLState = highLeftFilters
        var highRState = highRightFilters
        var gain = currentReduction

        for i in 0..<frames {
            let base = i * channelStride
            let inL = Double(samples[base])
            let inR = Double(samples[base + 1])

            let lowL = lowLState.process(inL, lowC)
            let lowR = lowRState.process(inR, lowC)
            let highL = highLState.process(inL, highC)
            let highR = highRState.process(inR, highC)

            let midL = inL - lowL - highL
            let midR = inR - lowR - highR
            let mid = (midL + midR) * 0.5
            let sideL = midL - mid
            let sideR = midR - mid
            let midGain = 1.0 - gain
            let processedMidL = mid * midGain + sideL
            let processedMidR = mid * midGain + sideR

            let outL = lowL + processedMidL + highL
            let outR = lowR + processedMidR + highR
            samples[base] = Float(max(-1.0, min(1.0, outL)))
            samples[base + 1] = Float(max(-1.0, min(1.0, outR)))
            gain += step
        }

        lowLeftFilters = lowLState
        lowRightFilters = lowRState
        highLeftFilters = highLState
        highRightFilters = highRState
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

/// In-process AUAudioUnit that runs the 3-band Mid/Side render block inside AVAudioEngine.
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
            if buffers.count == 2,
               buffers[0].mNumberChannels == 1,
               buffers[1].mNumberChannels == 1,
               let lRaw = buffers[0].mData,
               let rRaw = buffers[1].mData {
                let left = lRaw.assumingMemoryBound(to: Float.self)
                let right = rRaw.assumingMemoryBound(to: Float.self)
                dsp.process(left: left, right: right, frames: frames)
            } else if buffers.count == 1,
                      buffers[0].mNumberChannels == 2,
                      let raw = buffers[0].mData {
                let samples = raw.assumingMemoryBound(to: Float.self)
                dsp.processInterleaved(
                    samples: samples,
                    channelStride: 2,
                    frames: frames
                )
            }
            // Mono and other non-stereo layouts pass through untouched.
            return noErr
        }
    }
}
