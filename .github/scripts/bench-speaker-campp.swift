import Foundation
import CoreML
import Accelerate

guard CommandLine.arguments.count >= 2 else {
    fputs("Usage: swift bench-speaker-campp.swift <path-to-SpeakerCAMPP.mlmodelc>\n", stderr)
    exit(1)
}
let modelURL = URL(fileURLWithPath: CommandLine.arguments[1])

@inline(__always)
func nowMs() -> Double {
    CFAbsoluteTimeGetCurrent() * 1000.0
}

// 1. Benchmark Accelerate Fbank preprocessing (24kHz -> 16kHz resample + 80-dim Log-Mel Fbank + CMVN)
func benchPreprocessing() {
    let srIn: Double = 24000.0
    let srOut: Double = 16000.0
    let frameLen = 400
    let frameShift = 160
    let fftSize = 512
    let fftLog2N: vDSP_Length = 9
    let halfFFT = 256
    let numFreqBins = 257
    let numMelBins = 80

    var win = [Float](repeating: 0, count: frameLen)
    for n in 0..<frameLen {
        let h = 0.5 - 0.5 * cosf(2.0 * .pi * Float(n) / Float(frameLen - 1))
        win[n] = powf(max(0, h), 0.85)
    }
    var melFB = [Float](repeating: 0.01, count: numFreqBins * numMelBins)
    let setup = vDSP_create_fftsetup(fftLog2N, FFTRadix(kFFTRadix2))!

    func resample24to16(_ pcm: Data) -> [Float] {
        let count = pcm.count / 2
        var src = [Float](repeating: 0, count: count)
        pcm.withUnsafeBytes { raw in
            for i in 0..<count {
                let s = raw.loadUnaligned(fromByteOffset: i * 2, as: Int16.self)
                src[i] = Float(Int16(littleEndian: s)) / 32768.0
            }
        }
        let ratio = srIn / srOut
        let outCount = Int(floor(Double(count) / ratio))
        var indices = [Float](repeating: 0, count: outCount)
        var start: Float = 0
        var step = Float(ratio)
        vDSP_vramp(&start, &step, &indices, 1, vDSP_Length(outCount))
        var maxIdx = Float(count - 1) - 1e-4
        var minIdx: Float = 0
        var clamped = [Float](repeating: 0, count: outCount)
        vDSP_vclip(indices, 1, &minIdx, &maxIdx, &clamped, 1, vDSP_Length(outCount))
        var out = [Float](repeating: 0, count: outCount)
        vDSP_vlint(src, clamped, 1, &out, 1, vDSP_Length(outCount), vDSP_Length(count))
        return out
    }

    func extractFbank(_ samples: [Float]) -> [Float] {
        let numFrames = 1 + (samples.count - frameLen) / frameShift
        var powerMatrix = [Float](repeating: 0, count: numFrames * numFreqBins)
        var frameBuf = [Float](repeating: 0, count: frameLen)
        var centered = [Float](repeating: 0, count: frameLen)
        var preemph = [Float](repeating: 0, count: frameLen)
        var padded = [Float](repeating: 0, count: fftSize)
        var realPart = [Float](repeating: 0, count: halfFFT)
        var imagPart = [Float](repeating: 0, count: halfFFT)
        var mags = [Float](repeating: 0, count: halfFFT)
        var scaleQ: Float = 0.25

        for t in 0..<numFrames {
            let off = t * frameShift
            for i in 0..<frameLen { frameBuf[i] = samples[off + i] }
            var mean: Float = 0
            vDSP_meanv(frameBuf, 1, &mean, vDSP_Length(frameLen))
            var neg = -mean
            vDSP_vsadd(frameBuf, 1, &neg, &centered, 1, vDSP_Length(frameLen))
            preemph[0] = centered[0] * 0.03
            for i in 1..<frameLen { preemph[i] = centered[i] - 0.97 * centered[i - 1] }
            for i in frameLen..<fftSize { padded[i] = 0 }
            vDSP_vmul(preemph, 1, win, 1, &padded, 1, vDSP_Length(frameLen))
            realPart.withUnsafeMutableBufferPointer { rPtr in
                imagPart.withUnsafeMutableBufferPointer { iPtr in
                    var split = DSPSplitComplex(realp: rPtr.baseAddress!, imagp: iPtr.baseAddress!)
                    padded.withUnsafeBufferPointer { pBuf in
                        pBuf.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: halfFFT) { cPtr in
                            vDSP_ctoz(cPtr, 2, &split, 1, vDSP_Length(halfFFT))
                        }
                    }
                    vDSP_fft_zrip(setup, &split, 1, fftLog2N, FFTDirection(FFT_FORWARD))
                    vDSP_zvmags(&split, 1, &mags, 1, vDSP_Length(halfFFT))
                }
            }
            let rowStart = t * numFreqBins
            powerMatrix[rowStart] = (realPart[0] * realPart[0]) * 0.25
            powerMatrix[rowStart + halfFFT] = (imagPart[0] * imagPart[0]) * 0.25
            mags.withUnsafeBufferPointer { mPtr in
                powerMatrix.withUnsafeMutableBufferPointer { pmPtr in
                    vDSP_vsmul(mPtr.baseAddress!.advanced(by: 1), 1, &scaleQ, pmPtr.baseAddress!.advanced(by: rowStart + 1), 1, vDSP_Length(halfFFT - 1))
                }
            }
        }
        let total = numFrames * numMelBins
        var melE = [Float](repeating: 0, count: total)
        vDSP_mmul(powerMatrix, 1, melFB, 1, &melE, 1, vDSP_Length(numFrames), vDSP_Length(numMelBins), vDSP_Length(numFreqBins))
        var clamped = [Float](repeating: 0, count: total)
        var lo: Float = 1.1920929e-7
        var hi = Float.greatestFiniteMagnitude
        vDSP_vclip(melE, 1, &lo, &hi, &clamped, 1, vDSP_Length(total))
        var logMel = [Float](repeating: 0, count: total)
        var n32 = Int32(total)
        vvlogf(&logMel, clamped, &n32)
        return logMel
    }

    // 30ms @ 24kHz PCM16 = 1440 bytes
    let chunk30ms = Data(repeating: 0x12, count: 1440)
    var t0 = nowMs()
    for _ in 0..<200 { _ = resample24to16(chunk30ms) }
    let resampleAvg = (nowMs() - t0) / 200.0

    let samples480ms = (0..<7680).map { sinf(Float($0) * 0.08) * 0.2 }
    let samples1200ms = (0..<19200).map { sinf(Float($0) * 0.08) * 0.2 }
    _ = extractFbank(samples480ms)
    t0 = nowMs()
    for _ in 0..<50 { _ = extractFbank(samples480ms) }
    let fbank480Avg = (nowMs() - t0) / 50.0

    t0 = nowMs()
    for _ in 0..<50 { _ = extractFbank(samples1200ms) }
    let fbank1200Avg = (nowMs() - t0) / 50.0

    print(String(format: "PREPROCESS resample_30ms=%.3fms fbank_480ms(46f)=%.3fms fbank_1200ms(118f)=%.3fms", resampleAvg, fbank480Avg, fbank1200Avg))
    vDSP_destroy_fftsetup(setup)
}

func runPred(_ model: MLModel, frames: Int) throws -> Double {
    let t0 = nowMs()
    let multi = try MLMultiArray(shape: [1, NSNumber(value: frames), 80], dataType: .float32)
    let ptr = multi.dataPointer.assumingMemoryBound(to: Float.self)
    let count = frames * 80
    for i in 0..<count {
        ptr[i] = sinf(Float(i) * 0.013) * 0.5
    }
    let provider = try MLDictionaryFeatureProvider(dictionary: ["fbank": MLFeatureValue(multiArray: multi)])
    _ = try model.prediction(from: provider)
    return nowMs() - t0
}

benchPreprocessing()

let unitConfigs: [(String, MLComputeUnits)] = [
    ("all", .all),
    ("cpuAndNE", .cpuAndNeuralEngine),
    ("cpuAndGPU", .cpuAndGPU),
    ("cpuOnly", .cpuOnly),
]

for (label, units) in unitConfigs {
    print("\n=== computeUnits = .\(label) ===")
    let cfg = MLModelConfiguration()
    cfg.computeUnits = units
    let tLoad0 = nowMs()
    let model = try MLModel(contentsOf: modelURL, configuration: cfg)
    let loadMs = nowMs() - tLoad0

    // Cold first inference (T=48)
    let coldFirstMs = try runPred(model, frames: 48)

    // Varying dynamic T (simulating v6.10.7 unbucketed calls)
    let dynamicTs = [46, 47, 50, 52, 63, 78, 88, 104, 118, 95]
    var dynTimes: [Double] = []
    for t in dynamicTs {
        dynTimes.append(try runPred(model, frames: t))
    }

    // Fixed bucket T=48 (repeated after warmup)
    _ = try runPred(model, frames: 48)
    var fixed48: [Double] = []
    for _ in 0..<10 { fixed48.append(try runPred(model, frames: 48)) }

    // Fixed bucket T=80 (first + 10 hot)
    let first80 = try runPred(model, frames: 80)
    var fixed80: [Double] = []
    for _ in 0..<10 { fixed80.append(try runPred(model, frames: 80)) }

    // Fixed bucket T=160 (model default shape: first + 5 hot)
    let first160 = try runPred(model, frames: 160)
    var fixed160: [Double] = []
    for _ in 0..<5 { fixed160.append(try runPred(model, frames: 160)) }

    func avg(_ xs: [Double]) -> Double { xs.reduce(0, +) / Double(xs.count) }
    print(String(format: "  cold_load=%.1fms | cold_first_pred(T=48)=%.1fms", loadMs, coldFirstMs))
    print(String(format: "  dynamic_varying_T(10x): avg=%.1fms min=%.1fms max=%.1fms | per_call=%@",
                 avg(dynTimes), dynTimes.min()!, dynTimes.max()!,
                 dynTimes.map { String(format: "%.1f", $0) }.joined(separator: ",")))
    print(String(format: "  fixed_T=48(10x hot):  avg=%.1fms min=%.1fms max=%.1fms", avg(fixed48), fixed48.min()!, fixed48.max()!))
    print(String(format: "  fixed_T=80:  first=%.1fms | 10x_hot avg=%.1fms min=%.1fms max=%.1fms", first80, avg(fixed80), fixed80.min()!, fixed80.max()!))
    print(String(format: "  fixed_T=160: first=%.1fms | 5x_hot  avg=%.1fms min=%.1fms max=%.1fms", first160, avg(fixed160), fixed160.min()!, fixed160.max()!))
}
