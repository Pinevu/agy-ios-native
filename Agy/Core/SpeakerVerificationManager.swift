import Foundation
import AVFoundation
import Accelerate
import CoreML
import Combine
import UIKit

// MARK: - 声纹门禁配置与注册模板模型（安全存入 Keychain）

struct SpeakerVerificationConfig: Codable, Equatable {
    var enabled: Bool = false
    /// 余弦相似度通过阈值（推荐 0.55~0.70，默认 0.60）
    var threshold: Double = 0.60
    /// 机主刚验证通过后的短词续话宽限期（秒），避免“对/好的/继续”等极短回复被误拒
    var graceWindowSeconds: Double = 6.0
}

struct VoiceprintTemplate: Codable, Identifiable, Equatable {
    let id: String
    let phraseIndex: Int
    let phraseText: String
    let durationSeconds: Double
    let embedding: [Float]
    let createdAt: Date
}

struct VoiceprintProfile: Codable, Equatable {
    var version: Int = 1
    var modelId: String = "3dspeaker_campplus_zh_en_16k_fp16"
    var embeddingDim: Int = 192
    var templates: [VoiceprintTemplate]
    var centroid: [Float]
    var totalSpeechSeconds: Double
    var updatedAt: Date

    var isValid: Bool {
        !templates.isEmpty && centroid.count == embeddingDim && embeddingDim > 0
    }
}

/// 声纹注册引导短语（5 句日常中英短语，每句 3~4 秒，累计 15~20 秒有效语音）
struct VoiceprintEnrollmentPhrase: Identifiable, Equatable {
    let id: Int
    let text: String
    let hint: String

    static let defaults: [VoiceprintEnrollmentPhrase] = [
        VoiceprintEnrollmentPhrase(
            id: 0,
            text: "你好 Antigravity，帮我检查一下今天的日程和待办事项。",
            hint: "自然语速朗读，约 3~4 秒"
        ),
        VoiceprintEnrollmentPhrase(
            id: 1,
            text: "今天天气不错，请帮我查询一下服务器当前的运行状态。",
            hint: "保持正常通话距离，约 3~4 秒"
        ),
        VoiceprintEnrollmentPhrase(
            id: 2,
            text: "接下来我们继续讨论这个项目的架构设计和性能优化方案。",
            hint: "语调放松自然，约 3~4 秒"
        ),
        VoiceprintEnrollmentPhrase(
            id: 3,
            text: "如果有新的消息或者异常告警，请第一时间语音提醒我。",
            hint: "清晰发音即可，约 3~4 秒"
        ),
        VoiceprintEnrollmentPhrase(
            id: 4,
            text: "Antigravity, please check my recent tasks and summarize the results.",
            hint: "补充英文声纹特征，提升中英混说召回率"
        )
    ]
}

// MARK: - Kaldi / 3D-Speaker 80 维 Log-Mel Fbank 提取器（纯 Accelerate / vDSP）

final class KaldiFbankExtractor: @unchecked Sendable {
    static let targetSampleRate: Double = 16000.0
    static let frameLength: Int = 400      // 25ms @ 16kHz
    static let frameShift: Int = 160       // 10ms @ 16kHz
    static let fftSize: Int = 512
    static let fftLog2N: vDSP_Length = 9   // 2^9 = 512
    static let halfFFT: Int = 256
    static let numFreqBins: Int = 257
    static let numMelBins: Int = 80
    static let minFrames: Int = 20

    private let preemphasis: Float = 0.97
    private let logFloor: Float = 1.1920929e-7 // FLT_EPSILON
    private let poveyWindow: [Float]
    /// 形状 [257 × 80] 行主序（供 vDSP_mmul 高速矩阵乘）
    private let melFilterbank: [Float]
    private let fftSetup: FFTSetup?
    private let lock = NSLock()

    init() {
        // 1. Kaldi 默认 Povey 窗：pow(0.5 - 0.5 * cos(2πn / (N-1)), 0.85)
        var win = [Float](repeating: 0, count: Self.frameLength)
        let denom = Float(Self.frameLength - 1)
        for n in 0..<Self.frameLength {
            let hann = 0.5 - 0.5 * cosf(2.0 * Float.pi * Float(n) / denom)
            win[n] = powf(max(0.0, hann), 0.85)
        }
        self.poveyWindow = win

        // 2. Kaldi 80 维三角 Mel 滤波器组（20 Hz ~ 8000 Hz, mel = 1127 * ln(1 + f / 700)）
        @inline(__always)
        func hzToMel(_ f: Float) -> Float {
            1127.0 * logf(1.0 + f / 700.0)
        }
        let melLow = hzToMel(20.0)
        let melHigh = hzToMel(Float(Self.targetSampleRate * 0.5))
        let melDelta = (melHigh - melLow) / Float(Self.numMelBins + 1)

        var fb = [Float](repeating: 0, count: Self.numFreqBins * Self.numMelBins)
        let binHz = Float(Self.targetSampleRate) / Float(Self.fftSize)
        for k in 0..<(Self.numFreqBins - 1) {
            let melF = hzToMel(Float(k) * binHz)
            let rowOffset = k * Self.numMelBins
            for m in 0..<Self.numMelBins {
                let left = melLow + Float(m) * melDelta
                let center = melLow + Float(m + 1) * melDelta
                let right = melLow + Float(m + 2) * melDelta
                let up = (melF - left) / (center - left)
                let down = (right - melF) / (right - center)
                let w = max(0.0, min(up, down))
                fb[rowOffset + m] = w
            }
        }
        self.melFilterbank = fb
        self.fftSetup = vDSP_create_fftsetup(Self.fftLog2N, FFTRadix(kFFTRadix2))
    }

    deinit {
        if let setup = fftSetup {
            vDSP_destroy_fftsetup(setup)
        }
    }

    /// 将小端 Int16 PCM 切片降采样至 16 kHz Float32（[-1, 1]）
    static func resamplePCM16To16k(_ pcm16Data: Data, sourceSampleRate: Double) -> [Float] {
        let count = pcm16Data.count / 2
        guard count > 0, sourceSampleRate > 0 else { return [] }
        var src = [Float](repeating: 0, count: count)
        pcm16Data.withUnsafeBytes { rawBuf in
            for i in 0..<count {
                let s = rawBuf.loadUnaligned(fromByteOffset: i * 2, as: Int16.self)
                src[i] = Float(Int16(littleEndian: s)) / 32768.0
            }
        }
        return resampleFloatTo16k(src, sourceSampleRate: sourceSampleRate)
    }

    /// 使用 Accelerate / vDSP 线性插值将任意采样率 Float32 音频降采样至 16 kHz
    static func resampleFloatTo16k(_ samples: [Float], sourceSampleRate: Double) -> [Float] {
        guard !samples.isEmpty, sourceSampleRate > 0 else { return [] }
        if abs(sourceSampleRate - targetSampleRate) < 1.0 {
            return samples
        }
        let ratio = sourceSampleRate / targetSampleRate
        let outCount = max(1, Int(floor(Double(samples.count) / ratio)))
        guard outCount > 1, samples.count > 1 else { return [samples[0]] }

        var indices = [Float](repeating: 0, count: outCount)
        var start: Float = 0
        var step = Float(ratio)
        vDSP_vramp(&start, &step, &indices, 1, vDSP_Length(outCount))

        var maxIdx = Float(samples.count - 1) - 1e-4
        var minIdx: Float = 0
        var clamped = [Float](repeating: 0, count: outCount)
        vDSP_vclip(indices, 1, &minIdx, &maxIdx, &clamped, 1, vDSP_Length(outCount))

        var output = [Float](repeating: 0, count: outCount)
        vDSP_vlint(samples, clamped, 1, &output, 1, vDSP_Length(outCount), vDSP_Length(samples.count))
        return output
    }

    /// 轻量端侧能量 VAD：按 20ms 帧切除静音段（保留前后 120ms 过渡，供声纹注册清洗语音）
    static func stripSilence16k(_ samples: [Float], energyThreshold: Float = 0.014) -> [Float] {
        let frameSize = 320 // 20ms @ 16kHz
        let totalFrames = samples.count / frameSize
        guard totalFrames > 0 else { return [] }

        var frameRMS = [Float](repeating: 0, count: totalFrames)
        var maxRMS: Float = 0
        samples.withUnsafeBufferPointer { ptr in
            guard let base = ptr.baseAddress else { return }
            for f in 0..<totalFrames {
                var rms: Float = 0
                vDSP_rmsqv(base.advanced(by: f * frameSize), 1, &rms, vDSP_Length(frameSize))
                frameRMS[f] = rms
                if rms > maxRMS { maxRMS = rms }
            }
        }
        guard maxRMS > 0.005 else { return [] }

        // 自适应门槛：兼顾安静与微噪环境
        let adaptiveThresh = max(energyThreshold, maxRMS * 0.14)
        var voiced = [Bool](repeating: false, count: totalFrames)
        for f in 0..<totalFrames where frameRMS[f] >= adaptiveThresh {
            let lo = max(0, f - 4)
            let hi = min(totalFrames - 1, f + 6)
            for j in lo...hi { voiced[j] = true }
        }

        var out: [Float] = []
        out.reserveCapacity(samples.count)
        for f in 0..<totalFrames where voiced[f] {
            let start = f * frameSize
            out.append(contentsOf: samples[start..<(start + frameSize)])
        }
        return out
    }

    /// 提取 [numFrames, 80] 维 Log-Mel Fbank（含去直流、预加重、Povey 窗、FFT 功率谱、梅尔滤波、对数与句级 CMVN）
    func extractFbank(samples16k: [Float]) -> (frames: Int, features: [Float])? {
        guard samples16k.count >= Self.frameLength + (Self.minFrames - 1) * Self.frameShift,
              let setup = fftSetup else {
            return nil
        }

        let numFrames = 1 + (samples16k.count - Self.frameLength) / Self.frameShift
        guard numFrames >= Self.minFrames else { return nil }

        lock.lock()
        defer { lock.unlock() }

        var powerMatrix = [Float](repeating: 0, count: numFrames * Self.numFreqBins)
        var frameBuf = [Float](repeating: 0, count: Self.frameLength)
        var centeredBuf = [Float](repeating: 0, count: Self.frameLength)
        var preemphBuf = [Float](repeating: 0, count: Self.frameLength)
        var padded = [Float](repeating: 0, count: Self.fftSize)
        var realPart = [Float](repeating: 0, count: Self.halfFFT)
        var imagPart = [Float](repeating: 0, count: Self.halfFFT)
        var mags = [Float](repeating: 0, count: Self.halfFFT)
        var scaleQuarter: Float = 0.25

        for t in 0..<numFrames {
            let offset = t * Self.frameShift
            for i in 0..<Self.frameLength {
                frameBuf[i] = samples16k[offset + i]
            }

            // 1. 去直流分量（Kaldi remove_dc_offset=True）
            var meanVal: Float = 0
            vDSP_meanv(frameBuf, 1, &meanVal, vDSP_Length(Self.frameLength))
            var negMean = -meanVal
            vDSP_vsadd(frameBuf, 1, &negMean, &centeredBuf, 1, vDSP_Length(Self.frameLength))

            // 2. 预加重（coeff=0.97，严格对齐 Kaldi）
            preemphBuf[0] = centeredBuf[0] * (1.0 - preemphasis)
            for i in 1..<Self.frameLength {
                preemphBuf[i] = centeredBuf[i] - preemphasis * centeredBuf[i - 1]
            }

            // 3. Povey 窗 + 零填充至 512 点
            for i in Self.frameLength..<Self.fftSize { padded[i] = 0 }
            vDSP_vmul(preemphBuf, 1, poveyWindow, 1, &padded, 1, vDSP_Length(Self.frameLength))

            // 4. 实数 FFT -> 257 维功率谱（vDSP_fft_zrip 前向放大 2x，功率需乘 0.25）
            realPart.withUnsafeMutableBufferPointer { rPtr in
                imagPart.withUnsafeMutableBufferPointer { iPtr in
                    var split = DSPSplitComplex(realp: rPtr.baseAddress!, imagp: iPtr.baseAddress!)
                    padded.withUnsafeBufferPointer { pBuf in
                        pBuf.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: Self.halfFFT) { cPtr in
                            vDSP_ctoz(cPtr, 2, &split, 1, vDSP_Length(Self.halfFFT))
                        }
                    }
                    vDSP_fft_zrip(setup, &split, 1, Self.fftLog2N, FFTDirection(FFT_FORWARD))
                    vDSP_zvmags(&split, 1, &mags, 1, vDSP_Length(Self.halfFFT))
                }
            }

            let dcPower = (realPart[0] * realPart[0]) * 0.25
            let nyqPower = (imagPart[0] * imagPart[0]) * 0.25
            let rowStart = t * Self.numFreqBins
            powerMatrix[rowStart] = dcPower
            powerMatrix[rowStart + Self.halfFFT] = nyqPower
            if Self.halfFFT > 1 {
                mags.withUnsafeBufferPointer { mPtr in
                    powerMatrix.withUnsafeMutableBufferPointer { pmPtr in
                        vDSP_vsmul(
                            mPtr.baseAddress!.advanced(by: 1),
                            1,
                            &scaleQuarter,
                            pmPtr.baseAddress!.advanced(by: rowStart + 1),
                            1,
                            vDSP_Length(Self.halfFFT - 1)
                        )
                    }
                }
            }
        }

        // 5. 矩阵乘法：[numFrames × 257] × [257 × 80] -> [numFrames × 80]
        let totalElems = numFrames * Self.numMelBins
        var melEnergies = [Float](repeating: 0, count: totalElems)
        vDSP_mmul(
            powerMatrix, 1,
            melFilterbank, 1,
            &melEnergies, 1,
            vDSP_Length(numFrames),
            vDSP_Length(Self.numMelBins),
            vDSP_Length(Self.numFreqBins)
        )

        // 6. 对数压缩（下限钳位 FLT_EPSILON）
        var clamped = [Float](repeating: 0, count: totalElems)
        var lo = logFloor
        var hi = Float.greatestFiniteMagnitude
        vDSP_vclip(melEnergies, 1, &lo, &hi, &clamped, 1, vDSP_Length(totalElems))

        var logMel = [Float](repeating: 0, count: totalElems)
        var n32 = Int32(totalElems)
        vvlogf(&logMel, clamped, &n32)

        // 7. 句级 CMVN（按每维 Mel 频率减时域均值）
        var cmvn = logMel
        logMel.withUnsafeBufferPointer { srcPtr in
            cmvn.withUnsafeMutableBufferPointer { dstPtr in
                guard let srcBase = srcPtr.baseAddress, let dstBase = dstPtr.baseAddress else { return }
                let stride = vDSP_Stride(Self.numMelBins)
                let count = vDSP_Length(numFrames)
                for m in 0..<Self.numMelBins {
                    var colMean: Float = 0
                    vDSP_meanv(srcBase.advanced(by: m), stride, &colMean, count)
                    var neg = -colMean
                    vDSP_vsadd(srcBase.advanced(by: m), stride, &neg, dstBase.advanced(by: m), stride, count)
                }
            }
        }

        return (numFrames, cmvn)
    }
}

// MARK: - 3D-Speaker CAM++ Core ML 推理引擎（FP16，输出 192 维 L2 归一化嵌入向量）

final class SpeakerCAMPPModel: @unchecked Sendable {
    static let embeddingDim = 192
    static let maxWindowFrames = 200
    static let windowHopFrames = 100

    private let fbankExtractor = KaldiFbankExtractor()
    private let lock = NSLock()
    private var mlModel: MLModel?
    private var loadError: String?

    var isLoaded: Bool {
        lock.lock()
        defer { lock.unlock() }
        return mlModel != nil
    }

    var lastLoadError: String? {
        lock.lock()
        defer { lock.unlock() }
        return loadError
    }

    @discardableResult
    func preloadIfNeeded() -> Bool {
        lock.lock()
        if mlModel != nil {
            lock.unlock()
            return true
        }
        lock.unlock()

        do {
            let url = try resolveCompiledModelURL()
            let cfg = MLModelConfiguration()
            cfg.computeUnits = .all
            let loaded = try MLModel(contentsOf: url, configuration: cfg)
            lock.lock()
            self.mlModel = loaded
            self.loadError = nil
            lock.unlock()
            return true
        } catch {
            lock.lock()
            self.loadError = error.localizedDescription
            lock.unlock()
            return false
        }
    }

    private func resolveCompiledModelURL() throws -> URL {
        // 优先加载 Xcode 编译期生成的 .mlmodelc
        if let compiled = Bundle.main.url(forResource: "SpeakerCAMPP", withExtension: "mlmodelc") {
            return compiled
        }
        // 兜底：若打包为原始 .mlmodel 则本地编译并缓存至 Caches
        let fm = FileManager.default
        if let cacheDir = fm.urls(for: .cachesDirectory, in: .userDomainMask).first {
            let cached = cacheDir.appendingPathComponent("SpeakerCAMPP.mlmodelc", isDirectory: true)
            if fm.fileExists(atPath: cached.path) {
                return cached
            }
            if let raw = Bundle.main.url(forResource: "SpeakerCAMPP", withExtension: "mlmodel") {
                let tempCompiled = try MLModel.compileModel(at: raw)
                try? fm.removeItem(at: cached)
                try? fm.copyItem(at: tempCompiled, to: cached)
                return fm.fileExists(atPath: cached.path) ? cached : tempCompiled
            }
        }
        throw NSError(
            domain: "SpeakerCAMPPModel",
            code: -1,
            userInfo: [NSLocalizedDescriptionKey: "未找到内置声纹模型 SpeakerCAMPP"]
        )
    }

    /// 提取任意长度 16 kHz 语音的 192 维 L2 归一化说话人嵌入向量
    /// - 短语音（<= 200 帧 / 2.0s）单次前向推理；长语音（如注册短语 3~5s）自动 50% 重叠分窗均值再 L2 归一化
    func extractEmbedding(samples16k: [Float]) -> [Float]? {
        guard preloadIfNeeded() else { return nil }
        guard let fb = fbankExtractor.extractFbank(samples16k: samples16k) else { return nil }

        let totalFrames = fb.frames
        if totalFrames <= Self.maxWindowFrames {
            return runInferenceOnFbankSlice(fb.features, startFrame: 0, frameCount: totalFrames)
        }

        // 长语音分窗滑动提取并 L2 融合
        var accum = [Float](repeating: 0, count: Self.embeddingDim)
        var winCount = 0
        var start = 0
        while start < totalFrames {
            let remaining = totalFrames - start
            let count = min(Self.maxWindowFrames, remaining)
            if count < KaldiFbankExtractor.minFrames {
                // 尾部不足 20 帧时回退取最后 200 帧补足
                let tailStart = max(0, totalFrames - Self.maxWindowFrames)
                let tailCount = totalFrames - tailStart
                if tailStart != start,
                   let emb = runInferenceOnFbankSlice(fb.features, startFrame: tailStart, frameCount: tailCount) {
                    for i in 0..<Self.embeddingDim { accum[i] += emb[i] }
                    winCount += 1
                }
                break
            }
            if let emb = runInferenceOnFbankSlice(fb.features, startFrame: start, frameCount: count) {
                for i in 0..<Self.embeddingDim { accum[i] += emb[i] }
                winCount += 1
            }
            if start + Self.maxWindowFrames >= totalFrames { break }
            start += Self.windowHopFrames
        }
        guard winCount > 0 else { return nil }
        return Self.l2Normalize(accum)
    }

    private func runInferenceOnFbankSlice(_ features: [Float], startFrame: Int, frameCount: Int) -> [Float]? {
        guard frameCount >= KaldiFbankExtractor.minFrames,
              frameCount <= Self.maxWindowFrames else { return nil }

        lock.lock()
        let model = self.mlModel
        lock.unlock()
        guard let model else { return nil }

        do {
            let multi = try MLMultiArray(
                shape: [1, NSNumber(value: frameCount), NSNumber(value: KaldiFbankExtractor.numMelBins)],
                dataType: .float32
            )
            let elemCount = frameCount * KaldiFbankExtractor.numMelBins
            let srcOffset = startFrame * KaldiFbankExtractor.numMelBins
            let s1 = multi.strides[1].intValue
            let s2 = multi.strides[2].intValue
            let dstPtr = multi.dataPointer.assumingMemoryBound(to: Float.self)
            features.withUnsafeBufferPointer { buf in
                guard let base = buf.baseAddress else { return }
                if s2 == 1 && s1 == KaldiFbankExtractor.numMelBins {
                    memcpy(dstPtr, base.advanced(by: srcOffset), elemCount * MemoryLayout<Float>.size)
                } else {
                    for f in 0..<frameCount {
                        let rowSrc = srcOffset + f * KaldiFbankExtractor.numMelBins
                        let rowDst = f * s1
                        for b in 0..<KaldiFbankExtractor.numMelBins {
                            dstPtr[rowDst + b * s2] = base[rowSrc + b]
                        }
                    }
                }
            }

            let provider = try MLDictionaryFeatureProvider(dictionary: [
                "fbank": MLFeatureValue(multiArray: multi)
            ])
            let output = try model.prediction(from: provider)
            guard let embArray = output.featureValue(for: "embedding")?.multiArrayValue,
                  embArray.count >= Self.embeddingDim else {
                return nil
            }
            var vec = [Float](repeating: 0, count: Self.embeddingDim)
            for i in 0..<Self.embeddingDim {
                let v = embArray[i].floatValue
                if !v.isFinite { return nil }
                vec[i] = v
            }
            return Self.l2Normalize(vec)
        } catch {
            return nil
        }
    }

    static func l2Normalize(_ vec: [Float]) -> [Float]? {
        guard !vec.isEmpty else { return nil }
        var sumSq: Float = 0
        vDSP_dotpr(vec, 1, vec, 1, &sumSq, vDSP_Length(vec.count))
        let norm = sqrtf(sumSq)
        guard norm.isFinite && norm > 1e-6 else { return nil }
        var denom = norm
        var out = [Float](repeating: 0, count: vec.count)
        vDSP_vsdiv(vec, 1, &denom, &out, 1, vDSP_Length(vec.count))
        return out
    }

    static func cosineSimilarity(_ a: [Float], _ b: [Float]) -> Float {
        guard a.count == b.count, !a.isEmpty else { return 0 }
        var dot: Float = 0
        vDSP_dotpr(a, 1, b, 1, &dot, vDSP_Length(a.count))
        return dot.isFinite ? max(-1.0, min(1.0, dot)) : 0
    }

    /// 融合质心与多模板最大值打分（兼顾泛化稳定性与不同语调/麦克风通道召回率）
    static func scoreEmbedding(_ query: [Float], against profile: VoiceprintProfile) -> Float {
        guard profile.isValid, query.count == profile.embeddingDim else { return 0 }
        let centroidSim = cosineSimilarity(query, profile.centroid)
        var maxTemplateSim = centroidSim
        for tpl in profile.templates {
            let s = cosineSimilarity(query, tpl.embedding)
            if s > maxTemplateSim { maxTemplateSim = s }
        }
        return 0.55 * centroidSim + 0.45 * maxTemplateSim
    }
}

// MARK: - 实时音频流声纹门禁（挂在 RealtimeAudioPipeline 30ms 切片链路，零 MainActor 阻塞）

final class SpeakerVerificationGate: @unchecked Sendable {
    private enum GateState {
        case gatedIdle
        case pendingVerify
        case verifiedPass
        case blockedOther
    }

    private let model: SpeakerCAMPPModel
    private let configLock = NSLock()
    private let stateLock = NSLock()

    private var enabled: Bool = false
    private var threshold: Float = 0.60
    private var graceWindowSeconds: CFTimeInterval = 6.0
    private var profile: VoiceprintProfile? = nil

    // 实时门控状态（由 stateLock 保护，音频串行队列与会话复位均线程安全）
    private var state: GateState = .gatedIdle
    private var speechWindow16k: [Float] = []
    private var pendingChunks: [Data] = []
    private var trailingSilenceChunks: Int = 0
    private var chunksSinceLastVerify: Int = 0
    private var lastVerifiedTime: CFTimeInterval = 0

    /// 30ms 切片本地人声能量门槛（normLevel 已缩放 4.5x）
    private let speechNormLevelThreshold: Float = 0.042
    /// 首次判定所需最小有效语音样本数（480ms @ 16kHz = 7680 样本 / 46 Fbank 帧，兼顾低延迟与稳定识别）
    private let minVerifySamples16k: Int = 7680
    /// 滚动滑动窗口上限（1.6s @ 16kHz = 25600 样本）
    private let maxWindowSamples16k: Int = 25600
    /// 预缓冲原始 PCM 切片上限（最多 32 片 ≈ 960ms，避免句首被截断）
    private let maxPendingChunks: Int = 32
    /// 机主说完后透传尾静音切片数（36 × 30ms ≈ 1.08s，确保远端 server_vad 顺利完成断句）
    private let trailingSilencePassLimit: Int = 36
    /// 拦截他人声音后的静音复位切片数（12 × 30ms ≈ 360ms）
    private let blockedSilenceResetLimit: Int = 12

    var onVerificationEvent: ((Bool, Float) -> Void)?

    init(model: SpeakerCAMPPModel) {
        self.model = model
    }

    func configure(enabled: Bool, threshold: Double, graceWindowSeconds: Double, profile: VoiceprintProfile?) {
        configLock.lock()
        self.enabled = enabled && (profile?.isValid == true)
        self.threshold = Float(max(0.30, min(0.90, threshold)))
        self.graceWindowSeconds = max(0, min(15, graceWindowSeconds))
        self.profile = profile
        configLock.unlock()
    }

    /// 复位单轮语音门控状态（保留宽限期时间戳）
    func reset() {
        stateLock.lock()
        resetTurnLocked()
        stateLock.unlock()
    }

    /// 新通话开始/结束时彻底复位（含清空宽限期时间戳）
    func resetSession() {
        stateLock.lock()
        resetTurnLocked()
        lastVerifiedTime = 0
        stateLock.unlock()
    }

    private func resetTurnLocked() {
        state = .gatedIdle
        speechWindow16k.removeAll(keepingCapacity: true)
        pendingChunks.removeAll(keepingCapacity: true)
        trailingSilenceChunks = 0
        chunksSinceLastVerify = 0
    }

    private static func mergeChunks(_ chunks: [Data]) -> [Data] {
        guard !chunks.isEmpty else { return [] }
        if chunks.count == 1 { return chunks }
        let total = chunks.reduce(0) { $0 + $1.count }
        var combined = Data(capacity: total)
        for c in chunks { combined.append(c) }
        return [combined]
    }

    /// 处理每个 30ms 麦克风 PCM16 切片：
    /// - 门禁关闭或未注册时直接原样透传；
    /// - 门禁开启时，仅授权机主声音通过（含句首完整预缓冲），相似度低于阈值的他人声音直接丢弃不发送给 server_vad
    func processChunk(_ pcm16Chunk: Data, sampleRate: Double, normLevel: Float) -> [Data] {
        configLock.lock()
        let isGateActive = self.enabled
        let curThreshold = self.threshold
        let curGrace = self.graceWindowSeconds
        let curProfile = self.profile
        configLock.unlock()

        guard isGateActive, let prof = curProfile, prof.isValid else {
            return [pcm16Chunk]
        }

        stateLock.lock()
        defer { stateLock.unlock() }

        let now = CACurrentMediaTime()
        let isSpeech = normLevel >= speechNormLevelThreshold
        let samples16k = isSpeech ? KaldiFbankExtractor.resamplePCM16To16k(pcm16Chunk, sourceSampleRate: sampleRate) : []

        let withinGrace = (lastVerifiedTime > 0) && ((now - lastVerifiedTime) <= curGrace)
        let effectiveThreshold = withinGrace ? max(0.45, curThreshold - 0.08) : curThreshold

        switch state {
        case .gatedIdle:
            guard isSpeech else {
                // 安静环境不发送，避免环境底噪触发远端 VAD
                return []
            }
            state = .pendingVerify
            speechWindow16k.removeAll(keepingCapacity: true)
            pendingChunks.removeAll(keepingCapacity: true)
            trailingSilenceChunks = 0
            chunksSinceLastVerify = 0
            appendToSpeechWindow(samples16k)
            pendingChunks.append(pcm16Chunk)
            return []

        case .pendingVerify:
            if isSpeech {
                trailingSilenceChunks = 0
                appendToSpeechWindow(samples16k)
                if pendingChunks.count < maxPendingChunks {
                    pendingChunks.append(pcm16Chunk)
                }
            } else {
                trailingSilenceChunks += 1
                if pendingChunks.count < maxPendingChunks {
                    pendingChunks.append(pcm16Chunk)
                }
                // 短词结束后（静音达到 180ms）：若有效人声已满足最小推理窗，执行一次声纹比对，避免“停一下/好的”被漏判
                if trailingSilenceChunks >= 6 {
                    let minShortSamples = withinGrace ? 3600 : 4800 // 225ms（宽限期内）/ 300ms（严格判定）
                    if speechWindow16k.count >= minShortSamples {
                        if let score = evaluateWindow(against: prof) {
                            if score >= effectiveThreshold {
                                lastVerifiedTime = now
                                state = .verifiedPass
                                let burst = Self.mergeChunks(pendingChunks)
                                pendingChunks.removeAll(keepingCapacity: true)
                                onVerificationEvent?(true, score)
                                return burst
                            } else {
                                onVerificationEvent?(false, score)
                            }
                        }
                    }
                    resetTurnLocked()
                    return []
                }
            }

            if speechWindow16k.count >= minVerifySamples16k {
                if let score = evaluateWindow(against: prof) {
                    if score >= effectiveThreshold {
                        lastVerifiedTime = now
                        state = .verifiedPass
                        trailingSilenceChunks = 0
                        chunksSinceLastVerify = 0
                        let burst = Self.mergeChunks(pendingChunks)
                        pendingChunks.removeAll(keepingCapacity: true)
                        onVerificationEvent?(true, score)
                        return burst
                    } else {
                        // 相似度低于阈值：丢弃他人音频，不送入 server_vad
                        state = .blockedOther
                        pendingChunks.removeAll(keepingCapacity: true)
                        trailingSilenceChunks = 0
                        chunksSinceLastVerify = 0
                        trimSpeechWindow(maxSamples: 6400)
                        onVerificationEvent?(false, score)
                        return []
                    }
                } else {
                    // 模型异常兜底放行，避免用户彻底无法对话
                    state = .verifiedPass
                    let burst = Self.mergeChunks(pendingChunks)
                    pendingChunks.removeAll(keepingCapacity: true)
                    return burst
                }
            }
            return []

        case .verifiedPass:
            if isSpeech {
                trailingSilenceChunks = 0
                appendToSpeechWindow(samples16k)
                chunksSinceLastVerify += 1
                // 持续说话期间每 ~450ms 复核最近 1.2s 窗口，防止他人半途抢话
                if chunksSinceLastVerify >= 15 && speechWindow16k.count >= minVerifySamples16k {
                    chunksSinceLastVerify = 0
                    let recentWindow = Array(speechWindow16k.suffix(19200))
                    if let emb = model.extractEmbedding(samples16k: recentWindow) {
                        let score = SpeakerCAMPPModel.scoreEmbedding(emb, against: prof)
                        if score >= max(0.42, curThreshold - 0.12) {
                            lastVerifiedTime = now
                            onVerificationEvent?(true, score)
                        } else {
                            state = .blockedOther
                            trimSpeechWindow(maxSamples: 6400)
                            onVerificationEvent?(false, score)
                            return []
                        }
                    }
                }
                return [pcm16Chunk]
            } else {
                trailingSilenceChunks += 1
                if trailingSilenceChunks >= trailingSilencePassLimit {
                    // 尾静音已充分送达远端 server_vad，回到门禁待命态
                    resetTurnLocked()
                    return []
                }
                return [pcm16Chunk]
            }

        case .blockedOther:
            if !isSpeech {
                trailingSilenceChunks += 1
                if trailingSilenceChunks >= blockedSilenceResetLimit {
                    resetTurnLocked()
                }
                return []
            }
            trailingSilenceChunks = 0
            appendToSpeechWindow(samples16k)
            chunksSinceLastVerify += 1
            // 他人说话后若机主紧接着开口，每 ~300ms 复核最新 0.9s 窗口实现快速切换放行
            if chunksSinceLastVerify >= 10 && speechWindow16k.count >= minVerifySamples16k {
                chunksSinceLastVerify = 0
                let recentWindow = Array(speechWindow16k.suffix(14400))
                if let emb = model.extractEmbedding(samples16k: recentWindow) {
                    let score = SpeakerCAMPPModel.scoreEmbedding(emb, against: prof)
                    if score >= effectiveThreshold {
                        lastVerifiedTime = now
                        state = .verifiedPass
                        trailingSilenceChunks = 0
                        onVerificationEvent?(true, score)
                        return [pcm16Chunk]
                    } else {
                        onVerificationEvent?(false, score)
                    }
                }
            }
            return []
        }
    }

    private func appendToSpeechWindow(_ samples: [Float]) {
        guard !samples.isEmpty else { return }
        speechWindow16k.append(contentsOf: samples)
        trimSpeechWindow(maxSamples: maxWindowSamples16k)
    }

    private func trimSpeechWindow(maxSamples: Int) {
        if speechWindow16k.count > maxSamples {
            speechWindow16k.removeFirst(speechWindow16k.count - maxSamples)
        }
    }

    private func evaluateWindow(against profile: VoiceprintProfile) -> Float? {
        guard let emb = model.extractEmbedding(samples16k: speechWindow16k) else { return nil }
        return SpeakerCAMPPModel.scoreEmbedding(emb, against: profile)
    }
}

// MARK: - 声纹注册与门禁统一管理器（@MainActor）

@MainActor
final class SpeakerVerificationManager: ObservableObject {
    static let shared = SpeakerVerificationManager()

    private static let configDefaultsKey = "agy_speaker_verification_config_v1"
    private static let profileKeychainAccount = "agy_speaker_voiceprint_profile_v1"

    let inferenceEngine = SpeakerCAMPPModel()
    let realtimeGate: SpeakerVerificationGate

    @Published var config: SpeakerVerificationConfig {
        didSet {
            if let data = try? JSONEncoder().encode(config) {
                UserDefaults.standard.set(data, forKey: Self.configDefaultsKey)
            }
            syncGateConfiguration()
        }
    }

    @Published private(set) var profile: VoiceprintProfile? = nil
    @Published private(set) var isModelReady: Bool = false
    @Published private(set) var modelLoadError: String? = nil

    // 实时通话门禁运行态反馈
    @Published private(set) var lastRealtimeScore: Float? = nil
    @Published private(set) var lastRealtimePassed: Bool = true
    @Published private(set) var filteredNonOwnerCount: Int = 0
    @Published private(set) var lastFilteredAt: Date? = nil

    // 声纹注册 / 现场测试录音声态
    @Published private(set) var isRecordingEnrollment: Bool = false
    @Published private(set) var activePhraseIndex: Int? = nil
    @Published private(set) var isRecordingLiveTest: Bool = false
    @Published private(set) var isProcessingEmbedding: Bool = false
    @Published private(set) var recordingLevel: CGFloat = 0
    @Published private(set) var recordingElapsedSeconds: Double = 0
    @Published private(set) var draftTemplates: [Int: VoiceprintTemplate] = [:]
    @Published private(set) var enrollmentStatusMessage: String? = nil
    @Published private(set) var liveTestResult: (passed: Bool, score: Float, message: String)? = nil

    private final class SampleBufferBox: @unchecked Sendable {
        private let lock = NSLock()
        private var samples: [Float] = []

        func reset() {
            lock.lock()
            samples.removeAll(keepingCapacity: true)
            lock.unlock()
        }

        func append(_ chunk: [Float], maxSamples: Int) {
            guard !chunk.isEmpty else { return }
            lock.lock()
            if samples.count < maxSamples {
                let remain = maxSamples - samples.count
                if chunk.count <= remain {
                    samples.append(contentsOf: chunk)
                } else {
                    samples.append(contentsOf: chunk.prefix(remain))
                }
            }
            lock.unlock()
        }

        func drain() -> [Float] {
            lock.lock()
            let out = samples
            samples.removeAll(keepingCapacity: false)
            lock.unlock()
            return out
        }
    }

    private let captureBuffer = SampleBufferBox()
    private var captureEngine: AVAudioEngine?
    private var recordingTimer: Timer?
    private var recordingStartedAt: Date?

    var isEnrolled: Bool {
        profile?.isValid == true
    }

    var isEffectivelyActive: Bool {
        config.enabled && isEnrolled
    }

    var draftTotalSpeechSeconds: Double {
        draftTemplates.values.reduce(0) { $0 + $1.durationSeconds }
    }

    var canSaveDraftEnrollment: Bool {
        draftTemplates.count >= 3
    }

    private init() {
        self.realtimeGate = SpeakerVerificationGate(model: inferenceEngine)

        if let data = UserDefaults.standard.data(forKey: Self.configDefaultsKey),
           let decoded = try? JSONDecoder().decode(SpeakerVerificationConfig.self, from: data) {
            self.config = decoded
        } else {
            self.config = SpeakerVerificationConfig()
        }

        if let jsonStr = KeychainStore.load(account: Self.profileKeychainAccount),
           let data = jsonStr.data(using: .utf8),
           let saved = try? JSONDecoder().decode(VoiceprintProfile.self, from: data),
           saved.isValid {
            self.profile = saved
        }

        // 若无已注册声纹，自动关闭开关避免误锁
        if self.profile == nil && self.config.enabled {
            self.config.enabled = false
        }

        self.realtimeGate.onVerificationEvent = { [weak self] passed, score in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.lastRealtimeScore = score
                self.lastRealtimePassed = passed
                if !passed {
                    self.filteredNonOwnerCount += 1
                    self.lastFilteredAt = Date()
                }
            }
        }

        syncGateConfiguration()
    }

    func preloadModelInBackground() {
        let engine = self.inferenceEngine
        Task.detached(priority: .utility) { [weak self] in
            let ok = engine.preloadIfNeeded()
            let err = engine.lastLoadError
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.isModelReady = ok
                self.modelLoadError = err
            }
        }
    }

    func resetRealtimeStats() {
        lastRealtimeScore = nil
        lastRealtimePassed = true
        filteredNonOwnerCount = 0
        lastFilteredAt = nil
        realtimeGate.resetSession()
        syncGateConfiguration()
    }

    func syncGateConfiguration() {
        realtimeGate.configure(
            enabled: config.enabled,
            threshold: config.threshold,
            graceWindowSeconds: config.graceWindowSeconds,
            profile: profile
        )
    }

    func setEnabled(_ on: Bool) {
        if on && !isEnrolled {
            config.enabled = false
            enrollmentStatusMessage = "请先录制至少 3 句机主声纹后再开启门禁"
            return
        }
        config.enabled = on
        if on {
            preloadModelInBackground()
        }
    }

    func setThreshold(_ value: Double) {
        config.threshold = min(0.85, max(0.40, value))
    }

    /// 进入注册向导时载入已有模板便于补充/重录
    func loadDraftFromSavedProfile() {
        var map: [Int: VoiceprintTemplate] = [:]
        if let prof = profile {
            for tpl in prof.templates {
                map[tpl.phraseIndex] = tpl
            }
        }
        draftTemplates = map
        enrollmentStatusMessage = nil
        liveTestResult = nil
        preloadModelInBackground()
    }

    /// 清除所有已保存的声纹数据并自动关闭声纹门禁
    func clearVoiceprint() {
        cancelRecording()
        KeychainStore.delete(account: Self.profileKeychainAccount)
        profile = nil
        draftTemplates = [:]
        config.enabled = false
        liveTestResult = nil
        enrollmentStatusMessage = "已清除机主声纹数据"
        syncGateConfiguration()
    }

    // MARK: - 声纹注册录音（逐句录制 + 本地 VAD 静音切除 + Embedding 提取）

    func startPhraseRecording(phraseIndex: Int) async {
        cancelRecording()
        enrollmentStatusMessage = nil
        liveTestResult = nil

        let granted = await requestMicPermission()
        guard granted else {
            enrollmentStatusMessage = "请在系统设置中允许 Antigravity 使用麦克风"
            return
        }

        // 先停止其他音频占用
        RealtimeVoiceManager.shared.stopSession(force: true)
        SpeechManager.shared.stopSpeaking()
        SpeechManager.shared.cancelRecording()

        activePhraseIndex = phraseIndex
        isRecordingEnrollment = true
        isRecordingLiveTest = false
        startCaptureEngine()
    }

    func stopPhraseRecordingAndExtract() {
        guard isRecordingEnrollment, let phraseIdx = activePhraseIndex else { return }
        let phrase = VoiceprintEnrollmentPhrase.defaults.first(where: { $0.id == phraseIdx })
            ?? VoiceprintEnrollmentPhrase(id: phraseIdx, text: "声纹短语 \(phraseIdx + 1)", hint: "")
        let raw16k = stopCaptureEngine()
        isRecordingEnrollment = false
        activePhraseIndex = nil

        guard raw16k.count >= 16000 else {
            enrollmentStatusMessage = "录音时间过短，请完整朗读该短语（约 3~4 秒）"
            return
        }

        isProcessingEmbedding = true
        enrollmentStatusMessage = "正在切除静音并提取 192 维声纹特征…"
        let engine = self.inferenceEngine

        Task.detached(priority: .userInitiated) { [weak self] in
            let voiced = KaldiFbankExtractor.stripSilence16k(raw16k)
            let voicedSec = Double(voiced.count) / KaldiFbankExtractor.targetSampleRate
            guard voiced.count >= 19200 else { // 至少 1.2s 有效人声
                await MainActor.run { [weak self] in
                    guard let self else { return }
                    self.isProcessingEmbedding = false
                    self.enrollmentStatusMessage = "有效人声不足（仅 \(String(format: "%.1f", voicedSec)) 秒），请靠近麦克风清晰重录"
                }
                return
            }

            guard let emb = engine.extractEmbedding(samples16k: voiced) else {
                let err = engine.lastLoadError ?? "模型推理失败"
                await MainActor.run { [weak self] in
                    guard let self else { return }
                    self.isProcessingEmbedding = false
                    self.enrollmentStatusMessage = "提取声纹失败：\(err)"
                }
                return
            }

            let tpl = VoiceprintTemplate(
                id: UUID().uuidString,
                phraseIndex: phrase.id,
                phraseText: phrase.text,
                durationSeconds: voicedSec,
                embedding: emb,
                createdAt: Date()
            )

            await MainActor.run { [weak self] in
                guard let self else { return }
                self.isProcessingEmbedding = false
                self.isModelReady = true
                // 一致性体检：若与已有模板差异过大，仍录入但提示可能不是同一人或噪声过高
                var consistencyNote = ""
                if !self.draftTemplates.isEmpty {
                    let sims = self.draftTemplates.values
                        .filter { $0.phraseIndex != phrase.id }
                        .map { SpeakerCAMPPModel.cosineSimilarity(emb, $0.embedding) }
                    if let minSim = sims.min(), minSim < 0.45 {
                        consistencyNote = "（与已录短语差异较大 \(String(format: "%.2f", minSim))，建议在安静环境下重录）"
                    }
                }
                self.draftTemplates[phrase.id] = tpl
                self.enrollmentStatusMessage = "第 \(phrase.id + 1) 句录入成功（有效人声 \(String(format: "%.1f", voicedSec)) 秒）\(consistencyNote)"
                UINotificationFeedbackGenerator().notificationOccurred(.success)
            }
        }
    }

    /// 合并多模板并计算 L2 归一化质心向量，安全写入 Keychain
    @discardableResult
    func saveDraftEnrollment(enableAfterSave: Bool = true) -> Bool {
        let sortedTemplates = draftTemplates.values.sorted { $0.phraseIndex < $1.phraseIndex }
        guard sortedTemplates.count >= 3 else {
            enrollmentStatusMessage = "请至少完成 3 句声纹录入后再保存"
            return false
        }
        var sum = [Float](repeating: 0, count: SpeakerCAMPPModel.embeddingDim)
        for tpl in sortedTemplates {
            guard tpl.embedding.count == SpeakerCAMPPModel.embeddingDim else { continue }
            for i in 0..<SpeakerCAMPPModel.embeddingDim {
                sum[i] += tpl.embedding[i]
            }
        }
        guard let centroid = SpeakerCAMPPModel.l2Normalize(sum) else {
            enrollmentStatusMessage = "声纹质心归一化失败，请重新录制"
            return false
        }
        let totalSec = sortedTemplates.reduce(0.0) { $0 + $1.durationSeconds }
        let newProfile = VoiceprintProfile(
            templates: sortedTemplates,
            centroid: centroid,
            totalSpeechSeconds: totalSec,
            updatedAt: Date()
        )
        guard let encoded = try? JSONEncoder().encode(newProfile),
              let jsonStr = String(data: encoded, encoding: .utf8) else {
            enrollmentStatusMessage = "声纹序列化失败"
            return false
        }
        KeychainStore.save(jsonStr, account: Self.profileKeychainAccount)
        self.profile = newProfile
        if enableAfterSave {
            self.config.enabled = true
        }
        syncGateConfiguration()
        enrollmentStatusMessage = "已安全保存 \(sortedTemplates.count) 条机主声纹模板（累计 \(String(format: "%.1f", totalSec)) 秒）至 Keychain"
        UINotificationFeedbackGenerator().notificationOccurred(.success)
        return true
    }

    // MARK: - 现场声纹验证测试（检验机主通过率与旁人拦截率）

    func startLiveTestRecording() async {
        guard isEnrolled else {
            liveTestResult = (false, 0, "请先完成声纹注册并保存")
            return
        }
        cancelRecording()
        liveTestResult = nil

        let granted = await requestMicPermission()
        guard granted else {
            liveTestResult = (false, 0, "未授予麦克风权限")
            return
        }
        RealtimeVoiceManager.shared.stopSession(force: true)
        SpeechManager.shared.stopSpeaking()
        SpeechManager.shared.cancelRecording()

        isRecordingLiveTest = true
        isRecordingEnrollment = false
        activePhraseIndex = nil
        startCaptureEngine()
    }

    func stopLiveTestAndVerify() {
        guard isRecordingLiveTest else { return }
        let raw16k = stopCaptureEngine()
        isRecordingLiveTest = false
        guard let prof = profile, prof.isValid else {
            liveTestResult = (false, 0, "未找到已保存的机主声纹")
            return
        }
        let thresh = Float(config.threshold)
        isProcessingEmbedding = true
        let engine = self.inferenceEngine

        Task.detached(priority: .userInitiated) { [weak self] in
            let voiced = KaldiFbankExtractor.stripSilence16k(raw16k)
            let targetSamples = voiced.count >= 7680 ? voiced : raw16k
            guard targetSamples.count >= 6400,
                  let emb = engine.extractEmbedding(samples16k: targetSamples) else {
                await MainActor.run { [weak self] in
                    guard let self else { return }
                    self.isProcessingEmbedding = false
                    self.liveTestResult = (false, 0, "语音过短或模型未就绪，请说话 1~2 秒后再试")
                }
                return
            }
            let score = SpeakerCAMPPModel.scoreEmbedding(emb, against: prof)
            let passed = score >= thresh
            let msg = passed
                ? "验证通过（机主）· 相似度 \(String(format: "%.2f", score)) ≥ 阈值 \(String(format: "%.2f", thresh))"
                : "已拦截（非机主）· 相似度 \(String(format: "%.2f", score)) < 阈值 \(String(format: "%.2f", thresh))"
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.isProcessingEmbedding = false
                self.liveTestResult = (passed, score, msg)
                UINotificationFeedbackGenerator().notificationOccurred(passed ? .success : .warning)
            }
        }
    }

    func cancelRecording() {
        _ = stopCaptureEngine()
        isRecordingEnrollment = false
        isRecordingLiveTest = false
        activePhraseIndex = nil
    }

    // MARK: - 底层注册采集引擎

    private func startCaptureEngine() {
        captureBuffer.reset()
        recordingElapsedSeconds = 0
        recordingLevel = 0
        recordingStartedAt = Date()

        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playAndRecord, mode: .measurement, options: [.allowBluetooth, .defaultToSpeaker])
            try session.setActive(true, options: .notifyOthersOnDeactivation)

            let engine = AVAudioEngine()
            let inputNode = engine.inputNode
            let hwFormat = inputNode.outputFormat(forBus: 0)
            guard hwFormat.sampleRate > 0, hwFormat.channelCount > 0 else {
                enrollmentStatusMessage = "麦克风输入暂不可用，请重试"
                isRecordingEnrollment = false
                isRecordingLiveTest = false
                return
            }

            let bufferBox = self.captureBuffer
            let tapFrames = max(512, AVAudioFrameCount(hwFormat.sampleRate * 0.03))
            inputNode.installTap(onBus: 0, bufferSize: tapFrames, format: nil) { [weak self] buffer, _ in
                let frames = Int(buffer.frameLength)
                let sr = buffer.format.sampleRate
                guard frames > 0, sr > 0 else { return }
                let chCount = max(1, Int(buffer.format.channelCount))
                var mono = [Float](repeating: 0, count: frames)
                if let floatData = buffer.floatChannelData {
                    if buffer.format.isInterleaved && chCount > 1 {
                        let src = floatData[0]
                        for i in 0..<frames { mono[i] = src[i * chCount] }
                    } else {
                        memcpy(&mono, floatData[0], frames * MemoryLayout<Float>.size)
                    }
                } else if let int16Data = buffer.int16ChannelData {
                    let src = int16Data[0]
                    let stride = (buffer.format.isInterleaved && chCount > 1) ? chCount : 1
                    for i in 0..<frames { mono[i] = Float(src[i * stride]) / 32768.0 }
                } else {
                    return
                }

                var rms: Float = 0
                vDSP_rmsqv(mono, 1, &rms, vDSP_Length(frames))
                let normLvl = CGFloat(min(1.0, max(0.0, rms * 5.0)))
                let resampled = KaldiFbankExtractor.resampleFloatTo16k(mono, sourceSampleRate: sr)
                // 单条录音保护上限 12 秒
                bufferBox.append(resampled, maxSamples: 16000 * 12)

                Task { @MainActor [weak self] in
                    self?.recordingLevel = normLvl
                }
            }

            engine.prepare()
            try engine.start()
            self.captureEngine = engine

            recordingTimer?.invalidate()
            recordingTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self, let start = self.recordingStartedAt else { return }
                    let elapsed = Date().timeIntervalSince(start)
                    self.recordingElapsedSeconds = elapsed
                    // 单句上限 8 秒自动结束，避免忘记点停止
                    if elapsed >= 8.0 {
                        if self.isRecordingEnrollment {
                            self.stopPhraseRecordingAndExtract()
                        } else if self.isRecordingLiveTest {
                            self.stopLiveTestAndVerify()
                        }
                    }
                }
            }
        } catch {
            enrollmentStatusMessage = "启动录音失败：\(error.localizedDescription)"
            isRecordingEnrollment = false
            isRecordingLiveTest = false
            activePhraseIndex = nil
        }
    }

    private func stopCaptureEngine() -> [Float] {
        recordingTimer?.invalidate()
        recordingTimer = nil
        recordingStartedAt = nil
        recordingLevel = 0
        recordingElapsedSeconds = 0

        if let engine = captureEngine {
            engine.inputNode.removeTap(onBus: 0)
            if engine.isRunning {
                engine.stop()
            }
            captureEngine = nil
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }

        return captureBuffer.drain()
    }

    private func requestMicPermission() async -> Bool {
        let session = AVAudioSession.sharedInstance()
        switch session.recordPermission {
        case .granted: return true
        case .denied: return false
        case .undetermined:
            return await withCheckedContinuation { cont in
                session.requestRecordPermission { ok in cont.resume(returning: ok) }
            }
        @unknown default:
            return false
        }
    }
}
