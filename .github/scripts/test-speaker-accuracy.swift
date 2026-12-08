import Foundation
import CoreML
import Accelerate

guard CommandLine.arguments.count >= 3 else {
    fputs("Usage: swift test-speaker-accuracy.swift <SpeakerCAMPP.mlmodelc> <wav_dir>\n", stderr)
    exit(1)
}
let modelURL = URL(fileURLWithPath: CommandLine.arguments[1])
let wavDir = URL(fileURLWithPath: CommandLine.arguments[2])

// Load 16kHz 16-bit mono PCM WAV -> [Float] in [-1, 1]
func loadWav16k(_ url: URL) throws -> [Float] {
    let data = try Data(contentsOf: url)
    // Find "data" chunk
    var offset = 12
    while offset + 8 <= data.count {
        let id = String(data: data[offset..<(offset+4)], encoding: .ascii) ?? ""
        let size = Int(data.subdata(in: (offset+4)..<(offset+8)).withUnsafeBytes { $0.load(as: UInt32.self).littleEndian })
        offset += 8
        if id == "data" {
            let end = min(data.count, offset + size)
            let n = (end - offset) / 2
            var out = [Float](repeating: 0, count: n)
            data.withUnsafeBytes { raw in
                for i in 0..<n {
                    let s = raw.loadUnaligned(fromByteOffset: offset + i * 2, as: Int16.self)
                    out[i] = Float(Int16(littleEndian: s)) / 32768.0
                }
            }
            return out
        }
        offset += size + (size % 2)
    }
    fatalError("No data chunk in \(url.path)")
}

// Exact copy of our app's KaldiFbankExtractor
final class KaldiFbank {
    static let sr: Double = 16000.0
    static let frameLen = 400
    static let frameShift = 160
    static let fftSize = 512
    static let fftLog2N: vDSP_Length = 9
    static let halfFFT = 256
    static let numFreqBins = 257
    static let numMelBins = 80
    let preemphasis: Float = 0.97
    let logFloor: Float = 1.1920929e-7
    let poveyWindow: [Float]
    let melFilterbank: [Float]
    let fftSetup: FFTSetup

    init() {
        var win = [Float](repeating: 0, count: Self.frameLen)
        let denom = Float(Self.frameLen - 1)
        for n in 0..<Self.frameLen {
            let hann = 0.5 - 0.5 * cosf(2.0 * .pi * Float(n) / denom)
            win[n] = powf(max(0, hann), 0.85)
        }
        self.poveyWindow = win
        func hzToMel(_ f: Float) -> Float { 1127.0 * logf(1.0 + f / 700.0) }
        let melLow = hzToMel(20.0)
        let melHigh = hzToMel(Float(Self.sr * 0.5))
        let melDelta = (melHigh - melLow) / Float(Self.numMelBins + 1)
        var fb = [Float](repeating: 0, count: Self.numFreqBins * Self.numMelBins)
        let binHz = Float(Self.sr) / Float(Self.fftSize)
        for k in 0..<(Self.numFreqBins - 1) {
            let melF = hzToMel(Float(k) * binHz)
            let rowOffset = k * Self.numMelBins
            for m in 0..<Self.numMelBins {
                let left = melLow + Float(m) * melDelta
                let center = melLow + Float(m + 1) * melDelta
                let right = melLow + Float(m + 2) * melDelta
                let up = (melF - left) / (center - left)
                let down = (right - melF) / (right - center)
                fb[rowOffset + m] = max(0, min(up, down))
            }
        }
        self.melFilterbank = fb
        self.fftSetup = vDSP_create_fftsetup(Self.fftLog2N, FFTRadix(kFFTRadix2))!
    }

    func extract(_ samples: [Float], scaleInput: Float = 1.0) -> (Int, [Float]) {
        let numFrames = 1 + (samples.count - Self.frameLen) / Self.frameShift
        var powerMatrix = [Float](repeating: 0, count: numFrames * Self.numFreqBins)
        var frameBuf = [Float](repeating: 0, count: Self.frameLen)
        var centered = [Float](repeating: 0, count: Self.frameLen)
        var preemph = [Float](repeating: 0, count: Self.frameLen)
        var padded = [Float](repeating: 0, count: Self.fftSize)
        var realPart = [Float](repeating: 0, count: Self.halfFFT)
        var imagPart = [Float](repeating: 0, count: Self.halfFFT)
        var mags = [Float](repeating: 0, count: Self.halfFFT)
        var scaleQ: Float = 0.25

        for t in 0..<numFrames {
            let off = t * Self.frameShift
            for i in 0..<Self.frameLen { frameBuf[i] = samples[off + i] * scaleInput }
            var mean: Float = 0
            vDSP_meanv(frameBuf, 1, &mean, vDSP_Length(Self.frameLen))
            var neg = -mean
            vDSP_vsadd(frameBuf, 1, &neg, &centered, 1, vDSP_Length(Self.frameLen))
            preemph[0] = centered[0] * (1.0 - preemphasis)
            for i in 1..<Self.frameLen { preemph[i] = centered[i] - preemphasis * centered[i - 1] }
            for i in Self.frameLen..<Self.fftSize { padded[i] = 0 }
            vDSP_vmul(preemph, 1, poveyWindow, 1, &padded, 1, vDSP_Length(Self.frameLen))
            realPart.withUnsafeMutableBufferPointer { rPtr in
                imagPart.withUnsafeMutableBufferPointer { iPtr in
                    var split = DSPSplitComplex(realp: rPtr.baseAddress!, imagp: iPtr.baseAddress!)
                    padded.withUnsafeBufferPointer { pBuf in
                        pBuf.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: Self.halfFFT) { cPtr in
                            vDSP_ctoz(cPtr, 2, &split, 1, vDSP_Length(Self.halfFFT))
                        }
                    }
                    vDSP_fft_zrip(fftSetup, &split, 1, Self.fftLog2N, FFTDirection(FFT_FORWARD))
                    vDSP_zvmags(&split, 1, &mags, 1, vDSP_Length(Self.halfFFT))
                }
            }
            let rowStart = t * Self.numFreqBins
            powerMatrix[rowStart] = (realPart[0] * realPart[0]) * 0.25
            powerMatrix[rowStart + Self.halfFFT] = (imagPart[0] * imagPart[0]) * 0.25
            mags.withUnsafeBufferPointer { mPtr in
                powerMatrix.withUnsafeMutableBufferPointer { pmPtr in
                    vDSP_vsmul(mPtr.baseAddress!.advanced(by: 1), 1, &scaleQ, pmPtr.baseAddress!.advanced(by: rowStart + 1), 1, vDSP_Length(Self.halfFFT - 1))
                }
            }
        }
        let total = numFrames * Self.numMelBins
        var melE = [Float](repeating: 0, count: total)
        vDSP_mmul(powerMatrix, 1, melFilterbank, 1, &melE, 1, vDSP_Length(numFrames), vDSP_Length(Self.numMelBins), vDSP_Length(Self.numFreqBins))
        var clamped = [Float](repeating: 0, count: total)
        var lo = logFloor
        var hi = Float.greatestFiniteMagnitude
        vDSP_vclip(melE, 1, &lo, &hi, &clamped, 1, vDSP_Length(total))
        var logMel = [Float](repeating: 0, count: total)
        var n32 = Int32(total)
        vvlogf(&logMel, clamped, &n32)
        var cmvn = logMel
        logMel.withUnsafeBufferPointer { srcPtr in
            cmvn.withUnsafeMutableBufferPointer { dstPtr in
                let sB = srcPtr.baseAddress!, dB = dstPtr.baseAddress!
                for m in 0..<Self.numMelBins {
                    var cm: Float = 0
                    vDSP_meanv(sB.advanced(by: m), vDSP_Stride(Self.numMelBins), &cm, vDSP_Length(numFrames))
                    var neg = -cm
                    vDSP_vsadd(sB.advanced(by: m), vDSP_Stride(Self.numMelBins), &neg, dB.advanced(by: m), vDSP_Stride(Self.numMelBins), vDSP_Length(numFrames))
                }
            }
        }
        return (numFrames, cmvn)
    }
}

func l2(_ v: [Float]) -> [Float] {
    var s: Float = 0
    vDSP_dotpr(v, 1, v, 1, &s, vDSP_Length(v.count))
    var d = sqrtf(max(s, 1e-12))
    var out = [Float](repeating: 0, count: v.count)
    vDSP_vsdiv(v, 1, &d, &out, 1, vDSP_Length(v.count))
    return out
}

func cosSim(_ a: [Float], _ b: [Float]) -> Float {
    var d: Float = 0
    vDSP_dotpr(a, 1, b, 1, &d, vDSP_Length(a.count))
    return d
}

// Simple 1st-order high-pass (300Hz) + low-pass (3800Hz) simulating VPIO voiceChat bandpass
func simulateVPIOBandpass(_ x: [Float]) -> [Float] {
    var hp = [Float](repeating: 0, count: x.count)
    let alphaHP: Float = 0.89
    var prevX: Float = 0, prevY: Float = 0
    for i in 0..<x.count {
        let y = alphaHP * (prevY + x[i] - prevX)
        hp[i] = y; prevX = x[i]; prevY = y
    }
    var lp = [Float](repeating: 0, count: x.count)
    let alphaLP: Float = 0.58
    prevY = 0
    for i in 0..<x.count {
        let y = prevY + alphaLP * (hp[i] - prevY)
        lp[i] = y; prevY = y
    }
    return lp
}

let fbank = KaldiFbank()

func makeModel(_ units: MLComputeUnits) throws -> MLModel {
    let cfg = MLModelConfiguration()
    cfg.computeUnits = units
    return try MLModel(contentsOf: modelURL, configuration: cfg)
}

func embedWith(_ model: MLModel, _ samples: [Float], maxFrames: Int = 160, scaleInput: Float = 1.0) throws -> [Float] {
    let (nf, feat) = fbank.extract(samples, scaleInput: scaleInput)
    let useF = min(nf, maxFrames)
    let multi = try MLMultiArray(shape: [1, NSNumber(value: useF), 80], dataType: .float32)
    let dst = multi.dataPointer.assumingMemoryBound(to: Float.self)
    feat.withUnsafeBufferPointer { buf in
        memcpy(dst, buf.baseAddress!, useF * 80 * MemoryLayout<Float>.size)
    }
    let out = try model.prediction(from: MLDictionaryFeatureProvider(dictionary: ["fbank": MLFeatureValue(multiArray: multi)]))
    let arr = out.featureValue(for: "embedding")!.multiArrayValue!
    var v = [Float](repeating: 0, count: 192)
    for i in 0..<192 { v[i] = arr[i].floatValue }
    return l2(v)
}

let modelCPU = try makeModel(.cpuOnly)
let modelGPU = try makeModel(.cpuAndGPU)
let modelAll = try makeModel(.all)
let model = modelCPU

func embed(_ samples: [Float], maxFrames: Int = 160, scaleInput: Float = 1.0) throws -> [Float] {
    try embedWith(modelCPU, samples, maxFrames: maxFrames, scaleInput: scaleInput)
}

let names = ["a1", "a2", "a3", "a4", "b1", "b2", "c1"]
var wavs: [String: [Float]] = [:]
for n in names {
    let u = wavDir.appendingPathComponent("\(n).wav")
    if FileManager.default.fileExists(atPath: u.path) {
        let w = try loadWav16k(u)
        wavs[n] = w
        var rms: Float = 0
        vDSP_rmsqv(w, 1, &rms, vDSP_Length(w.count))
        print(String(format: "Loaded %@: %.2fs (%d samples), rms=%.4f", n, Double(w.count)/16000.0, w.count, rms))
    }
}

// 1. Check embedding sanity (norm, first 5 dims, different speakers)
let ea1 = try embed(wavs["a1"]!, maxFrames: 160)
let ea2 = try embed(wavs["a2"]!, maxFrames: 160)
let ea3 = try embed(wavs["a3"]!, maxFrames: 160)
let ea4 = try embed(wavs["a4"]!, maxFrames: 160)
let eb1 = try embed(wavs["b1"]!, maxFrames: 160)
let ec1 = try embed(wavs["c1"]!, maxFrames: 160)

print(String(format: "\n[FULL 1.6s, scale=1.0]"))
print(String(format: "  SAME A (a1-a2)=%.4f (a1-a3)=%.4f (a1-a4)=%.4f (a2-a4)=%.4f",
             cosSim(ea1, ea2), cosSim(ea1, ea3), cosSim(ea1, ea4), cosSim(ea2, ea4)))
print(String(format: "  DIFF   (a1-b1)=%.4f (a1-c1)=%.4f (b1-c1)=%.4f",
             cosSim(ea1, eb1), cosSim(ea1, ec1), cosSim(eb1, ec1)))
print("  ea1[:6]:", ea1.prefix(6).map { String(format: "%.4f", $0) })

// 2. Build centroid from a1, a2, a3 and test a4 at varying window durations (T=36, 48, 64, 80, 120, 160)
var cent = [Float](repeating: 0, count: 192)
for i in 0..<192 { cent[i] = ea1[i] + ea2[i] + ea3[i] }
cent = l2(cent)

print("\n[WINDOW LENGTH SWEEP: query = a4 vs centroid(a1..a3) and b1 vs centroid(a1..a3)]")
for T in [24, 36, 48, 64, 80, 120, 160] {
    let need = 400 + (T - 1) * 160
    let qa = Array(wavs["a4"]!.prefix(min(need, wavs["a4"]!.count)))
    let qb = Array(wavs["b1"]!.prefix(min(need, wavs["b1"]!.count)))
    let qc = Array(wavs["c1"]!.prefix(min(need, wavs["c1"]!.count)))
    let sa = cosSim(try embed(qa, maxFrames: T), cent)
    let sb = cosSim(try embed(qb, maxFrames: T), cent)
    let sc = cosSim(try embed(qc, maxFrames: T), cent)
    print(String(format: "  T=%3d (%.2fs): SAME(a4)=%.4f | DIFF(b1)=%.4f | DIFF(c1)=%.4f | gap=%.4f",
                 T, Double(need)/16000.0, sa, sb, sc, sa - max(sb, sc)))
}

// 3. Test LOW VOLUME (rms ~ 0.015 = -36dBFS, scale * 0.08) with scaleInput=1.0 vs scaleInput=32768.0
let quietA4 = wavs["a4"]!.map { $0 * 0.08 }
let quietB1 = wavs["b1"]!.map { $0 * 0.08 }
print("\n[QUIET SPEECH (-36 dBFS, 0.08x gain) — scale=1.0 vs scale=32768.0 (Kaldi PCM16 scale!)]")
for sc in [Float(1.0), Float(32768.0)] {
    let qa36 = try embed(Array(quietA4.prefix(6000)), maxFrames: 36, scaleInput: sc)
    let qa80 = try embed(Array(quietA4.prefix(13200)), maxFrames: 80, scaleInput: sc)
    let qa160 = try embed(quietA4, maxFrames: 160, scaleInput: sc)
    let qb80 = try embed(Array(quietB1.prefix(13200)), maxFrames: 80, scaleInput: sc)
    print(String(format: "  scale=%7.1f | quiet SAME: T=36:%.4f T=80:%.4f T=160:%.4f | quiet DIFF(T=80):%.4f",
                 sc, cosSim(qa36, cent), cosSim(qa80, cent), cosSim(qa160, cent), cosSim(qb80, cent)))
}

// 4. Test VPIO Bandpass Channel Mismatch (raw enroll vs VPIO query vs VPIO-both)
let vpioA1 = simulateVPIOBandpass(wavs["a1"]!)
let vpioA2 = simulateVPIOBandpass(wavs["a2"]!)
let vpioA3 = simulateVPIOBandpass(wavs["a3"]!)
let vpioA4 = simulateVPIOBandpass(wavs["a4"]!)
let vpioB1 = simulateVPIOBandpass(wavs["b1"]!)
var vpioCent = [Float](repeating: 0, count: 192)
let va1 = try embed(vpioA1, maxFrames: 160)
let va2 = try embed(vpioA2, maxFrames: 160)
let va3 = try embed(vpioA3, maxFrames: 160)
for i in 0..<192 { vpioCent[i] = va1[i] + va2[i] + va3[i] }
vpioCent = l2(vpioCent)

print("\n[COMPUTE UNIT PRECISION COMPARISON: CPU(FP32) vs Metal GPU(FP16) vs ALL]")
for (label, m) in [("cpuOnly", modelCPU), ("cpuAndGPU", modelGPU), ("all", modelAll)] {
    let e1 = try embedWith(m, wavs["a1"]!, maxFrames: 160)
    let e4_160 = try embedWith(m, wavs["a4"]!, maxFrames: 160)
    let e4_36 = try embedWith(m, Array(wavs["a4"]!.prefix(6000)), maxFrames: 36)
    let eb_160 = try embedWith(m, wavs["b1"]!, maxFrames: 160)
    let parity = cosSim(e1, ea1)
    let hasNaN = e1.contains { !$0.isFinite } || e4_36.contains { !$0.isFinite }
    print(String(format: "  %-10s | parity_vs_cpu=%.5f | hasNaN=%@ | SAME(160)=%.4f SAME(36)=%.4f | DIFF(160)=%.4f",
                 label, parity, hasNaN ? "YES" : "NO", cosSim(e1, e4_160), cosSim(e1, e4_36), cosSim(e1, eb_160)))
}

print("\n[CHANNEL MISMATCH TEST: Raw enroll vs VPIO query vs Matched VPIO enroll+query]")
for T in [36, 64, 80, 160] {
    let need = 400 + (T - 1) * 160
    let qvA = try embed(Array(vpioA4.prefix(min(need, vpioA4.count))), maxFrames: T)
    let qvB = try embed(Array(vpioB1.prefix(min(need, vpioB1.count))), maxFrames: T)
    print(String(format: "  T=%3d | MISMATCH(raw->vpio) SAME=%.4f DIFF=%.4f | MATCHED(vpio->vpio) SAME=%.4f DIFF=%.4f",
                 T, cosSim(qvA, cent), cosSim(qvB, cent), cosSim(qvA, vpioCent), cosSim(qvB, vpioCent)))
}
