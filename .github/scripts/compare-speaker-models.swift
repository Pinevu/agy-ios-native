import Foundation
import CoreML
import Accelerate

// Usage:
//   swift -O compare-speaker-models.swift <campp.mlmodelc> <compiled_dir> <manifest.json> <wav_dir>
guard CommandLine.arguments.count >= 5 else {
    fputs("Usage: swift compare-speaker-models.swift <campp.mlmodelc> <compiled_dir> <manifest.json> <wav_dir>\n", stderr)
    exit(1)
}

let camppURL = URL(fileURLWithPath: CommandLine.arguments[1])
let compiledDir = URL(fileURLWithPath: CommandLine.arguments[2])
let manifestURL = URL(fileURLWithPath: CommandLine.arguments[3])
let wavDir = URL(fileURLWithPath: CommandLine.arguments[4])

// MARK: - Audio & DSP Helpers

func loadWav16k(_ url: URL) throws -> [Float] {
    let data = try Data(contentsOf: url)
    var offset = 12
    while offset + 8 <= data.count {
        let id = String(data: data[offset..<(offset + 4)], encoding: .ascii) ?? ""
        let size = Int(data.subdata(in: (offset + 4)..<(offset + 8)).withUnsafeBytes {
            $0.load(as: UInt32.self).littleEndian
        })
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

func trimLeadingSilence(_ x: [Float], thresh: Float = 0.008) -> [Float] {
    var start = 0
    while start + 160 < x.count {
        var rms: Float = 0
        x.withUnsafeBufferPointer { buf in
            vDSP_rmsqv(buf.baseAddress!.advanced(by: start), 1, &rms, 160)
        }
        if rms >= thresh { break }
        start += 160
    }
    let trimmedStart = max(0, start - 320)
    return Array(x[trimmedStart...])
}

func highPass65Hz(_ x: [Float]) -> [Float] {
    let c = expf(-2.0 * .pi * 65.0 / 16000.0)
    var out = [Float](repeating: 0, count: x.count)
    var px: Float = 0, py: Float = 0
    for i in 0..<x.count {
        let y = x[i] - px + c * py
        px = x[i]; py = y; out[i] = y
    }
    return out
}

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

// Deterministic PRNG for reproducible cabin noise (LCG -> Box-Muller)
struct SeededRNG {
    var state: UInt64
    mutating func nextUniform() -> Float {
        state = state &* 6364136223846793005 &+ 1442695040888963407
        let u = Double((state >> 11)) / Double(1 << 53)
        return Float(max(1e-7, min(1.0 - 1e-7, u)))
    }
    mutating func nextGaussian() -> Float {
        let u1 = nextUniform()
        let u2 = nextUniform()
        return sqrtf(-2.0 * logf(u1)) * cosf(2.0 * .pi * u2)
    }
}

func addCarCabinNoise(_ x: [Float], snrDB: Float = 8.0, rumbleAmp: Float = 0.09, seed: UInt64 = 2026) -> [Float] {
    var sigRMS: Float = 0
    vDSP_rmsqv(x, 1, &sigRMS, vDSP_Length(x.count))
    let targetNoiseRMS = sigRMS / powf(10.0, snrDB / 20.0)
    var rng = SeededRNG(state: seed)
    // Simple 1-pole pink-ish road noise + 42Hz/58Hz engine rumble
    var lpNoise: Float = 0
    var road = [Float](repeating: 0, count: x.count)
    for i in 0..<x.count {
        let w = rng.nextGaussian()
        lpNoise = 0.82 * lpNoise + 0.18 * w
        road[i] = lpNoise
    }
    var roadRMS: Float = 0
    vDSP_rmsqv(road, 1, &roadRMS, vDSP_Length(road.count))
    let gain = roadRMS > 1e-6 ? (targetNoiseRMS / roadRMS) : 0
    var out = [Float](repeating: 0, count: x.count)
    for i in 0..<x.count {
        let t = Float(i) / 16000.0
        let rumble = rumbleAmp * (0.65 * sinf(2 * .pi * 42.0 * t) + 0.35 * sinf(2 * .pi * 58.0 * t + 0.7))
        out[i] = x[i] + rumble + road[i] * gain
    }
    return out
}

func l2(_ v: [Float]) -> [Float] {
    var s: Float = 0
    vDSP_dotpr(v, 1, v, 1, &s, vDSP_Length(v.count))
    guard s.isFinite && s > 1e-12 else { return v }
    var d = sqrtf(s)
    var out = [Float](repeating: 0, count: v.count)
    vDSP_vsdiv(v, 1, &d, &out, 1, vDSP_Length(v.count))
    return out
}

func cosSim(_ a: [Float], _ b: [Float]) -> Float {
    var d: Float = 0
    vDSP_dotpr(a, 1, b, 1, &d, vDSP_Length(a.count))
    return d
}

func scoreTop2(_ q: [Float], cent: [Float], tpls: [[Float]]) -> Float {
    let c = cosSim(q, cent)
    let sorted = tpls.map { cosSim(q, $0) }.sorted(by: >)
    if sorted.count >= 3 {
        let top2 = 0.5 * (sorted[0] + sorted[1])
        return 0.60 * c + 0.25 * top2 + 0.15 * sorted[0]
    }
    return 0.60 * c + 0.40 * max(c, sorted.first ?? c)
}

func padR(_ s: String, _ w: Int) -> String {
    if s.count >= w { return s }
    return s + String(repeating: " ", count: w - s.count)
}

func padL(_ s: String, _ w: Int) -> String {
    if s.count >= w { return s }
    return String(repeating: " ", count: w - s.count) + s
}

func directorySizeMB(_ url: URL) -> Double {
    let fm = FileManager.default
    var isDir: ObjCBool = false
    guard fm.fileExists(atPath: url.path, isDirectory: &isDir) else { return 0 }
    if !isDir.boolValue {
        let sz = (try? fm.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.doubleValue ?? 0
        return sz / (1024 * 1024)
    }
    var total: Double = 0
    if let en = fm.enumerator(at: url, includingPropertiesForKeys: [.fileSizeKey]) {
        for case let f as URL in en {
            if let sz = (try? f.resourceValues(forKeys: [.fileSizeKey]).fileSize) {
                total += Double(sz)
            }
        }
    }
    return total / (1024 * 1024)
}

// MARK: - Kaldi 80-dim Log-Mel Fbank (exact match to Agy app)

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

    func extract(_ samples: [Float]) -> (Int, [Float]) {
        guard samples.count >= Self.frameLen else { return (0, []) }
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
            for i in 0..<Self.frameLen { frameBuf[i] = samples[off + i] }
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
                    vDSP_vsmul(
                        mPtr.baseAddress!.advanced(by: 1), 1, &scaleQ,
                        pmPtr.baseAddress!.advanced(by: rowStart + 1), 1,
                        vDSP_Length(Self.halfFFT - 1)
                    )
                }
            }
        }
        let total = numFrames * Self.numMelBins
        var melE = [Float](repeating: 0, count: total)
        vDSP_mmul(powerMatrix, 1, melFilterbank, 1, &melE, 1,
                  vDSP_Length(numFrames), vDSP_Length(Self.numMelBins), vDSP_Length(Self.numFreqBins))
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
                    vDSP_vsadd(sB.advanced(by: m), vDSP_Stride(Self.numMelBins), &neg,
                               dB.advanced(by: m), vDSP_Stride(Self.numMelBins), vDSP_Length(numFrames))
                }
            }
        }
        return (numFrames, cmvn)
    }
}

let fbank = KaldiFbank()

// MARK: - Model Spec & Unified Inference Wrapper

struct ManifestRoot: Decodable {
    let models: [ManifestEntry]
}

struct ManifestEntry: Decodable {
    let name: String
    let inputType: String
    let inputName: String
    let outputName: String
    let timeStride: Int
    let validBuckets: [Int]
    let validSampleBuckets: [Int]?
    let paramsM: Double
    let pkgSizeMB: Double
    let precision: String
    let ptParity: Double
    let shapeMode: String
}

struct ModelSpec {
    let name: String
    let url: URL
    let inputType: String   // "fbank" or "waveform"
    let inputName: String
    let outputName: String
    let paramsM: Double
    let pkgSizeMB: Double
    let precision: String
    let ptParity: Double
    let s1Frames: Int       // e.g. 40 (~0.40s)
    let s2Frames: Int       // 80 (~0.80s)
    let fullFrames: Int     // 160 (~1.60s)
}

func samplesForReDimFrames(_ t: Int) -> Int {
    240 + (t - 1) * 160
}

func mirrorPadSamples(_ samples: [Float], targetCount: Int) -> [Float] {
    guard !samples.isEmpty else { return [Float](repeating: 0, count: targetCount) }
    if samples.count >= targetCount {
        return Array(samples.prefix(targetCount))
    }
    var out = [Float](repeating: 0, count: targetCount)
    let n = samples.count
    let period = max(1, (n - 1) * 2)
    for i in 0..<targetCount {
        let m = i % period
        let src = m < n ? m : (period - m)
        out[i] = samples[src]
    }
    return out
}

func embedWith(_ model: MLModel, spec: ModelSpec, samples: [Float], targetFrames: Int) throws -> [Float] {
    let multi: MLMultiArray
    if spec.inputType == "fbank" {
        let (nf, feat) = fbank.extract(samples)
        let bins = 80
        var buf = [Float](repeating: 0, count: targetFrames * bins)
        if nf >= targetFrames {
            let off = 0
            for i in 0..<(targetFrames * bins) { buf[i] = feat[off + i] }
        } else if nf > 0 {
            let period = max(1, (nf - 1) * 2)
            for f in 0..<targetFrames {
                let m = f % period
                let srcF = m < nf ? m : (period - m)
                for b in 0..<bins { buf[f * bins + b] = feat[srcF * bins + b] }
            }
        }
        multi = try MLMultiArray(shape: [1, NSNumber(value: targetFrames), 80], dataType: .float32)
        let dst = multi.dataPointer.assumingMemoryBound(to: Float.self)
        buf.withUnsafeBufferPointer {
            _ = memcpy(dst, $0.baseAddress!, targetFrames * bins * MemoryLayout<Float>.size)
        }
    } else {
        let targetN = samplesForReDimFrames(targetFrames)
        let buf = mirrorPadSamples(samples, targetCount: targetN)
        multi = try MLMultiArray(shape: [1, NSNumber(value: targetN)], dataType: .float32)
        let dst = multi.dataPointer.assumingMemoryBound(to: Float.self)
        buf.withUnsafeBufferPointer {
            _ = memcpy(dst, $0.baseAddress!, targetN * MemoryLayout<Float>.size)
        }
    }

    let out = try model.prediction(from: MLDictionaryFeatureProvider(dictionary: [
        spec.inputName: MLFeatureValue(multiArray: multi)
    ]))
    let arr = out.featureValue(for: spec.outputName)!.multiArrayValue!
    let dim = arr.count
    var v = [Float](repeating: 0, count: dim)
    for i in 0..<dim { v[i] = arr[i].floatValue }
    return l2(v)
}

func loadMLModel(_ url: URL, units: MLComputeUnits) throws -> MLModel {
    let cfg = MLModelConfiguration()
    cfg.computeUnits = units
    return try MLModel(contentsOf: url, configuration: cfg)
}

// MARK: - Build Model List

var specs: [ModelSpec] = [
    ModelSpec(
        name: "Baseline_CAMPP",
        url: camppURL,
        inputType: "fbank",
        inputName: "fbank",
        outputName: "embedding",
        paramsM: 7.18,
        pkgSizeMB: 13.90,
        precision: "fp16_nn",
        ptParity: 1.0,
        s1Frames: 40,
        s2Frames: 80,
        fullFrames: 160
    )
]

if let data = try? Data(contentsOf: manifestURL),
   let root = try? JSONDecoder().decode(ManifestRoot.self, from: data) {
    for entry in root.models {
        let cURL = compiledDir.appendingPathComponent("\(entry.name).mlmodelc")
        guard FileManager.default.fileExists(atPath: cURL.path) else {
            print("[WARN] Missing compiled model at \(cURL.path)")
            continue
        }
        let s1 = entry.validBuckets.contains(40) ? 40 : (entry.validBuckets.first ?? 40)
        specs.append(ModelSpec(
            name: entry.name,
            url: cURL,
            inputType: entry.inputType,
            inputName: entry.inputName,
            outputName: entry.outputName,
            paramsM: entry.paramsM,
            pkgSizeMB: entry.pkgSizeMB,
            precision: entry.precision,
            ptParity: entry.ptParity,
            s1Frames: s1,
            s2Frames: 80,
            fullFrames: 160
        ))
    }
}

// MARK: - Load WAV Test Suite

let fm = FileManager.default
let allWavFiles = ((try? fm.contentsOfDirectory(at: wavDir, includingPropertiesForKeys: nil)) ?? [])
    .filter { $0.pathExtension == "wav" }
    .sorted { $0.lastPathComponent < $1.lastPathComponent }

var wavs: [String: [Float]] = [:]
print("=== Loaded Audio Corpus ===")
for u in allWavFiles {
    let key = u.deletingPathExtension().lastPathComponent
    let raw = try loadWav16k(u)
    let trimmed = trimLeadingSilence(raw)
    wavs[key] = trimmed
    var rms: Float = 0
    vDSP_rmsqv(trimmed, 1, &rms, vDSP_Length(trimmed.count))
    print("  \(padR(key, 20)) : \(String(format: "%.2fs (%d samples) rms=%.4f", Double(trimmed.count)/16000.0, trimmed.count, rms))")
}

let enrollKeys = ["a1", "a2", "a3"].filter { wavs[$0] != nil }
let querySameKey = "a4"
let queryFastKey = wavs["a4_fast"] != nil ? "a4_fast" : nil
let impostorKeys = wavs.keys.filter { $0.hasPrefix("imp_") }.sorted()
let hasHuman = wavs["human_s1_a"] != nil && wavs["human_s1_b"] != nil && wavs["human_s2_a"] != nil

print("Enroll Target A: \(enrollKeys), Query Same: \(querySameKey), Fast: \(queryFastKey ?? "none")")
print("Impostors (\(impostorKeys.count)): \(impostorKeys)")
print("Real Human Chinese Speakers present: \(hasHuman)")

// MARK: - Summary Struct

struct ScorecardRow {
    let name: String
    let paramsM: Double
    let compiledMB: Double
    let bestUnits: String
    let s1Ms: Double
    let s2Ms: Double
    let fullMs: Double
    let s1Gap: Float
    let s2Gap: Float
    let fullGap: Float
    let quietGap: Float
    let carGap: Float
    let vpioGap: Float
    let humanGap: Float?
    let hasAnyNaN: Bool
}

var scorecard: [ScorecardRow] = []

// MARK: - Evaluate Each Model

for spec in specs {
    print("\n========================================================================")
    print("MODEL: \(spec.name) | type=\(spec.inputType) | params=\(spec.paramsM)M | pkg=\(spec.pkgSizeMB)MB | prec=\(spec.precision) | ptParity=\(spec.ptParity)")
    let compiledMB = directorySizeMB(spec.url)
    print(String(format: "Compiled .mlmodelc size: %.2f MB", compiledMB))

    let tLoad0 = CFAbsoluteTimeGetCurrent()
    let modelCPU = try loadMLModel(spec.url, units: .cpuOnly)
    let loadCPU = (CFAbsoluteTimeGetCurrent() - tLoad0) * 1000.0
    let modelGPU = try loadMLModel(spec.url, units: .cpuAndGPU)
    let modelAll = try loadMLModel(spec.url, units: .all)
    print(String(format: "Load time (.cpuOnly): %.1f ms", loadCPU))

    // 1) Compute-unit stability & speed benchmark (end-to-end including Fbank!)
    let refSamples = wavs["a1"]!
    let quietRef = refSamples.map { $0 * 0.08 }
    let cpuEmb160 = try embedWith(modelCPU, spec: spec, samples: refSamples, targetFrames: spec.fullFrames)
    let cpuEmbQuiet = try embedWith(modelCPU, spec: spec, samples: quietRef, targetFrames: spec.s2Frames)

    var bestUnitsName = "cpuOnly"
    var bestModel = modelCPU
    var bestS1Ms = 9999.0
    var bestS2Ms = 9999.0
    var bestFullMs = 9999.0
    var anyNaNOnPreferred = false

    print("  [Compute Units Parity + End-to-End Latency (warmup=4, runs=15)]")
    for (uLabel, m) in [("cpuOnly", modelCPU), ("cpuAndGPU", modelGPU), ("all", modelAll)] {
        let eClean = try embedWith(m, spec: spec, samples: refSamples, targetFrames: spec.fullFrames)
        let eQuiet = try embedWith(m, spec: spec, samples: quietRef, targetFrames: spec.s2Frames)
        let hasNaN = eClean.contains { !$0.isFinite } || eQuiet.contains { !$0.isFinite }
        let pClean = hasNaN ? Float.nan : cosSim(eClean, cpuEmb160)
        let pQuiet = hasNaN ? Float.nan : cosSim(eQuiet, cpuEmbQuiet)

        func benchMs(_ frames: Int) throws -> (Double, Double) {
            let need = max(samplesForReDimFrames(frames), 400 + (frames - 1) * 160)
            let clip = Array(refSamples.prefix(min(need, refSamples.count)))
            for _ in 0..<4 { _ = try embedWith(m, spec: spec, samples: clip, targetFrames: frames) }
            var times: [Double] = []
            for _ in 0..<15 {
                let t0 = CFAbsoluteTimeGetCurrent()
                _ = try embedWith(m, spec: spec, samples: clip, targetFrames: frames)
                times.append((CFAbsoluteTimeGetCurrent() - t0) * 1000.0)
            }
            times.sort()
            let avg = times.reduce(0, +) / Double(times.count)
            let p95 = times[min(times.count - 1, Int(Double(times.count) * 0.95))]
            return (avg, p95)
        }

        let (s1Avg, s1P95) = try benchMs(spec.s1Frames)
        let (s2Avg, s2P95) = try benchMs(spec.s2Frames)
        let (fAvg, fP95) = try benchMs(spec.fullFrames)
        let nanStr = padR(hasNaN ? "YES" : "NO", 3)
        let uPad = padR(uLabel, 9)
        print("    \(uPad) | " + String(
            format: "parity(clean)=%.5f parity(quiet)=%.5f nan=%@ | S1(%.2fs): %5.1fms(p95:%5.1f) | S2(%.2fs): %5.1fms(p95:%5.1f) | Full(1.6s): %5.1fms(p95:%5.1f)",
            pClean, pQuiet, nanStr,
            Double(spec.s1Frames) * 0.01, s1Avg, s1P95,
            Double(spec.s2Frames) * 0.01, s2Avg, s2P95,
            fAvg, fP95
        ))

        // Select fastest compute unit that has NO NaN and parity >= 0.995
        if !hasNaN && pClean >= 0.995 && pQuiet >= 0.995 {
            if s2Avg < bestS2Ms {
                bestUnitsName = uLabel
                bestModel = m
                bestS1Ms = s1Avg
                bestS2Ms = s2Avg
                bestFullMs = fAvg
            }
        } else if uLabel == "cpuOnly" && hasNaN {
            anyNaNOnPreferred = true
        }
    }

    // Use CPU model (or best stable model) for accuracy evaluation; CPU is always ground truth
    let evalModel = bestModel

    // 2) Enroll Target A (a1, a2, a3 at Full 1.6s with 65Hz HPF, matching production)
    let tplsA = try enrollKeys.map { k in
        try embedWith(evalModel, spec: spec, samples: highPass65Hz(wavs[k]!), targetFrames: spec.fullFrames)
    }
    var eqCent = [Float](repeating: 0, count: tplsA[0].count)
    for t in tplsA { for i in 0..<eqCent.count { eqCent[i] += t[i] } }
    eqCent = l2(eqCent)
    var wCent = [Float](repeating: 0, count: tplsA[0].count)
    for t in tplsA {
        let w = powf(max(0.35, min(1.0, cosSim(t, eqCent))), 2)
        for i in 0..<wCent.count { wCent[i] += t[i] * w }
    }
    let centA = l2(wCent)

    func evalScenario(_ label: String, frames: Int, transform: ([Float]) -> [Float]) throws -> (Float, Float, Float, String) {
        let need = max(samplesForReDimFrames(frames), 400 + (frames - 1) * 160)
        let sameRaw = Array(wavs[querySameKey]!.prefix(min(need, wavs[querySameKey]!.count)))
        let eSame = try embedWith(evalModel, spec: spec, samples: transform(sameRaw), targetFrames: frames)
        let sSame = scoreTop2(eSame, cent: centA, tpls: tplsA)

        var worstDiff: Float = -1.0
        var worstName = "-"
        var sumDiff: Float = 0
        for ik in impostorKeys {
            let raw = Array(wavs[ik]!.prefix(min(need, wavs[ik]!.count)))
            let eImp = try embedWith(evalModel, spec: spec, samples: transform(raw), targetFrames: frames)
            let sc = scoreTop2(eImp, cent: centA, tpls: tplsA)
            sumDiff += sc
            if sc > worstDiff {
                worstDiff = sc
                worstName = ik
            }
        }
        let meanDiff = impostorKeys.isEmpty ? 0 : sumDiff / Float(impostorKeys.count)
        let gap = sSame - worstDiff
        print("    \(padR(label, 28)) | " + String(
            format: "SAME=%.4f | WORST_DIFF=%.4f (%@) | MEAN_DIFF=%.4f | GAP=%+.4f",
            sSame, worstDiff, padR(worstName, 14), meanDiff, gap
        ))
        return (sSame, worstDiff, gap, worstName)
    }

    print("  [Accuracy & Impostor Separation (Enrolled Tingting vs \(impostorKeys.count) Impostors)]")
    let (_, _, s1Gap, _) = try evalScenario("Clean S1 (0.40s)", frames: spec.s1Frames) { highPass65Hz($0) }
    let (_, _, s2Gap, _) = try evalScenario("Clean S2 (0.80s)", frames: spec.s2Frames) { highPass65Hz($0) }
    let (_, _, fullGap, _) = try evalScenario("Clean Full (1.60s)", frames: spec.fullFrames) { highPass65Hz($0) }

    if let fk = queryFastKey {
        let need = max(samplesForReDimFrames(spec.s2Frames), 400 + (spec.s2Frames - 1) * 160)
        let eFast = try embedWith(evalModel, spec: spec, samples: highPass65Hz(Array(wavs[fk]!.prefix(min(need, wavs[fk]!.count)))), targetFrames: spec.s2Frames)
        print("    \(padR("Fast Speech S2 (0.80s)", 28)) | " + String(format: "SAME_FAST=%.4f", scoreTop2(eFast, cent: centA, tpls: tplsA)))
    }

    let (_, _, quietGap, _) = try evalScenario("Quiet -36dBFS S2 (0.80s)", frames: spec.s2Frames) {
        highPass65Hz($0.map { $0 * 0.08 })
    }
    let (_, _, carGap, _) = try evalScenario("Car Noise 8dB+Rumble S2", frames: spec.s2Frames) {
        highPass65Hz(addCarCabinNoise($0, snrDB: 8.0, rumbleAmp: 0.10))
    }
    let (_, _, vpioGap, _) = try evalScenario("VPIO Bandpass Mismatch S2", frames: spec.s2Frames) {
        highPass65Hz(simulateVPIOBandpass($0))
    }

    // 3) Real Human Chinese Speakers (if downloaded)
    var humanGapS2: Float? = nil
    if hasHuman {
        print("  [Real Human Chinese Speakers (ModelScope 3D-Speaker examples)]")
        let s1a = highPass65Hz(wavs["human_s1_a"]!)
        let s1b = highPass65Hz(wavs["human_s1_b"]!)
        let s2a = highPass65Hz(wavs["human_s2_a"]!)
        let eEnroll = try embedWith(evalModel, spec: spec, samples: s1a, targetFrames: spec.fullFrames)
        for (lbl, fr) in [("Human S1 (0.40s)", spec.s1Frames), ("Human S2 (0.80s)", spec.s2Frames), ("Human Full (1.60s)", spec.fullFrames)] {
            let need = max(samplesForReDimFrames(fr), 400 + (fr - 1) * 160)
            let eqSame = try embedWith(evalModel, spec: spec, samples: Array(s1b.prefix(min(need, s1b.count))), targetFrames: fr)
            let eqDiff = try embedWith(evalModel, spec: spec, samples: Array(s2a.prefix(min(need, s2a.count))), targetFrames: fr)
            let cs = cosSim(eEnroll, eqSame)
            let cd = cosSim(eEnroll, eqDiff)
            let g = cs - cd
            if fr == spec.s2Frames { humanGapS2 = g }
            print("    \(padR(lbl, 28)) | " + String(format: "SAME=%.4f | DIFF=%.4f | GAP=%+.4f", cs, cd, g))
        }
        // Human under Car Noise (0.80s)
        let need80 = max(samplesForReDimFrames(spec.s2Frames), 400 + (spec.s2Frames - 1) * 160)
        let hCarSame = try embedWith(evalModel, spec: spec, samples: highPass65Hz(addCarCabinNoise(Array(s1b.prefix(min(need80, s1b.count))), snrDB: 8.0, rumbleAmp: 0.10)), targetFrames: spec.s2Frames)
        let hCarDiff = try embedWith(evalModel, spec: spec, samples: highPass65Hz(addCarCabinNoise(Array(s2a.prefix(min(need80, s2a.count))), snrDB: 8.0, rumbleAmp: 0.10)), targetFrames: spec.s2Frames)
        print("    \(padR("Human Car Noise S2 (0.80s)", 28)) | " + String(
            format: "SAME=%.4f | DIFF=%.4f | GAP=%+.4f",
            cosSim(eEnroll, hCarSame), cosSim(eEnroll, hCarDiff), cosSim(eEnroll, hCarSame) - cosSim(eEnroll, hCarDiff)
        ))
    }

    // 4) Second Speaker Cross-Check (Meijia or Sinji enrolled -> test same vs Tingting)
    if let m1 = wavs["imp_meijia"], let m2 = wavs["meijia_q2"] {
        let em1 = try embedWith(evalModel, spec: spec, samples: highPass65Hz(m1), targetFrames: spec.fullFrames)
        let need80 = max(samplesForReDimFrames(spec.s2Frames), 400 + (spec.s2Frames - 1) * 160)
        let em2 = try embedWith(evalModel, spec: spec, samples: highPass65Hz(Array(m2.prefix(min(need80, m2.count)))), targetFrames: spec.s2Frames)
        let et = try embedWith(evalModel, spec: spec, samples: highPass65Hz(Array(wavs["a4"]!.prefix(min(need80, wavs["a4"]!.count)))), targetFrames: spec.s2Frames)
        print(String(format: "  [Cross-Check Enrolled Meijia S2] SAME(meijia)=%.4f | DIFF(tingting)=%.4f | GAP=%+.4f",
                     cosSim(em1, em2), cosSim(em1, et), cosSim(em1, em2) - cosSim(em1, et)))
    }

    scorecard.append(ScorecardRow(
        name: spec.name,
        paramsM: spec.paramsM,
        compiledMB: compiledMB,
        bestUnits: bestUnitsName,
        s1Ms: bestS1Ms,
        s2Ms: bestS2Ms,
        fullMs: bestFullMs,
        s1Gap: s1Gap,
        s2Gap: s2Gap,
        fullGap: fullGap,
        quietGap: quietGap,
        carGap: carGap,
        vpioGap: vpioGap,
        humanGap: humanGapS2,
        hasAnyNaN: anyNaNOnPreferred
    ))
}

// MARK: - Final Side-by-Side Scorecard

print("\n\n============================ FINAL HEAD-TO-HEAD SCORECARD ============================")
print("\(padR("Model", 26)) | \(padL("Param", 5)) | \(padL("SizeMB", 6)) | \(padR("BestUnit", 9)) | \(padL("S1_ms", 6)) | \(padL("S2_ms", 6)) | \(padL("F_ms", 6)) | \(padL("S1_Gap", 7)) | \(padL("S2_Gap", 7)) | \(padL("F_Gap", 7)) | \(padL("QuietG", 7)) | \(padL("CarGap", 7)) | \(padL("VPIOG", 7)) | \(padL("HumanG", 7))")
print(String(repeating: "-", count: 148))
for r in scorecard {
    let hg = r.humanGap.map { String(format: "%+.4f", $0) } ?? "   n/a "
    let nums = String(
        format: "%4.1fM | %5.1fM | %@ | %5.1f  | %5.1f  | %5.1f  | %+.4f | %+.4f | %+.4f | %+.4f | %+.4f | %+.4f | %@",
        r.paramsM, r.compiledMB, padR(r.bestUnits, 9),
        r.s1Ms, r.s2Ms, r.fullMs,
        r.s1Gap, r.s2Gap, r.fullGap, r.quietGap, r.carGap, r.vpioGap, padL(hg, 7)
    )
    print("\(padR(r.name, 26)) | \(nums)")
}
print("======================================================================================\n")
