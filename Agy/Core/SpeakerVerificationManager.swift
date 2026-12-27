import Foundation
import AVFoundation
import Accelerate
import CoreML
import Combine
import UIKit

// MARK: - 声纹门禁配置与注册模板模型（安全存入 Keychain）

struct SpeakerVerificationConfig: Codable, Equatable {
    var schemaVersion: Int? = 6
    var enabled: Bool = false
    /// 余弦相似度通过阈值（3D-Speaker ERes2NetV2 实测校准：标准默认 0.38，宽松 0.32，严格 0.48）
    var threshold: Double = 0.38
    /// 机主刚验证通过后的短词续话宽限期（秒），AI 播报期间自动暂停扣减，避免“对/好的/继续”等短回复被误拒
    var graceWindowSeconds: Double = 12.0
    /// 声纹门禁开启时保护敏感功能入口（设置、账户信息、环境变量、远程终端、记忆与设定）
    var protectSensitiveAccess: Bool = true
    /// 切后台重新唤醒 App 时要求声纹验证（支持 Face ID / Touch ID / 设备密码备用验证）
    var requireVerificationOnWake: Bool = false
    /// 敏感功能通过一次声纹/备用验证后的免重复校验时长（秒，切后台立即失效）
    var sensitiveAccessTrustSeconds: Double = 300.0

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = try c.decodeIfPresent(Int.self, forKey: .schemaVersion) ?? 1
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? false
        threshold = try c.decodeIfPresent(Double.self, forKey: .threshold) ?? 0.38
        graceWindowSeconds = try c.decodeIfPresent(Double.self, forKey: .graceWindowSeconds) ?? 12.0
        protectSensitiveAccess = try c.decodeIfPresent(Bool.self, forKey: .protectSensitiveAccess) ?? true
        requireVerificationOnWake = try c.decodeIfPresent(Bool.self, forKey: .requireVerificationOnWake) ?? false
        sensitiveAccessTrustSeconds = try c.decodeIfPresent(Double.self, forKey: .sensitiveAccessTrustSeconds) ?? 300.0
    }
}

enum SensitiveAccessTarget: String, Identifiable {
    case settings
    case accounts
    case envVars
    case terminal
    case agentMemory
    case voiceSettings
    case appWake

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .settings: return "系统设置"
        case .accounts: return "账户信息"
        case .envVars: return "环境变量"
        case .terminal: return "VPS 远程终端"
        case .agentMemory: return "记忆与设定"
        case .voiceSettings: return "语音与声纹设置"
        case .appWake: return "唤醒解锁"
        }
    }

    var isBlockingWake: Bool {
        self == .appWake
    }

    var promptPhrase: String {
        switch self {
        case .settings: return "你好 Antigravity，我是机主，请打开系统设置。"
        case .accounts: return "你好 Antigravity，我是机主，确认查看账户信息。"
        case .envVars: return "你好 Antigravity，我是机主，请打开环境变量管理。"
        case .terminal: return "你好 Antigravity，我是机主，确认打开远程终端。"
        case .agentMemory: return "你好 Antigravity，我是机主，确认查看记忆与设定。"
        case .voiceSettings: return "你好 Antigravity，我是机主，请打开语音设置。"
        case .appWake: return "你好 Antigravity，我是机主，请解锁应用。"
        }
    }
}

struct SensitiveAccessGateRequest: Identifiable {
    let id = UUID()
    let target: SensitiveAccessTarget
    let onAuthorized: @MainActor () -> Void
}

struct VoiceprintCheckLog: Identifiable, Equatable {
    let id = UUID()
    let timestamp: Date
    let source: String
    let passed: Bool
    let fusedScore: Float
    let centroidScore: Float
    let maxTemplateScore: Float
    let threshold: Float
    let bucketFrames: Int
    let inferMs: Double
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
    static let currentVersion: Int = 4
    static let currentModelId: String = "3dspeaker_eres2netv2_zh_16k_mixed_fp16"

    /// v4: 3D-Speaker ERes2NetV2 (17.9M, 200k 中文说话人, mixed FP16/FP32 CoreML) + .videoChat 远场对齐信道；
    /// v1~v3 为旧版 CAM++ 向量空间，与 ERes2NetV2 向量不兼容，升级后自动安全降级提示重录
    var version: Int = VoiceprintProfile.currentVersion
    var modelId: String = VoiceprintProfile.currentModelId
    var embeddingDim: Int = 192
    var templates: [VoiceprintTemplate]
    var centroid: [Float]
    var totalSpeechSeconds: Double
    var updatedAt: Date

    var isValid: Bool {
        !templates.isEmpty && centroid.count == embeddingDim && embeddingDim > 0
    }

    var isModelCompatible: Bool {
        isValid && version >= Self.currentVersion && modelId == Self.currentModelId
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
    // 预分配复用帧级/矩阵缓冲（在 lock 保护下零频繁堆分配）
    private var frameBuf = [Float](repeating: 0, count: KaldiFbankExtractor.frameLength)
    private var centeredBuf = [Float](repeating: 0, count: KaldiFbankExtractor.frameLength)
    private var preemphBuf = [Float](repeating: 0, count: KaldiFbankExtractor.frameLength)
    private var paddedBuf = [Float](repeating: 0, count: KaldiFbankExtractor.fftSize)
    private var realPartBuf = [Float](repeating: 0, count: KaldiFbankExtractor.halfFFT)
    private var imagPartBuf = [Float](repeating: 0, count: KaldiFbankExtractor.halfFFT)
    private var magsBuf = [Float](repeating: 0, count: KaldiFbankExtractor.halfFFT)
    private var powerMatrixBuf: [Float] = []
    private var melEnergiesBuf: [Float] = []
    private var clampedBuf: [Float] = []
    private var logMelBuf: [Float] = []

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

    /// 65Hz 一阶高通去直流滤波（16kHz 采样率，与 RealtimeVoiceManager 实时采集端严格对齐，滤除车载路噪、空调嗡声与手持低频）
    static func highPass65Hz16k(_ samples: [Float]) -> [Float] {
        guard !samples.isEmpty else { return [] }
        let hpCoeff: Float = expf(-2.0 * Float.pi * 65.0 / Float(targetSampleRate))
        var out = [Float](repeating: 0, count: samples.count)
        var prevX: Float = 0
        var prevY: Float = 0
        samples.withUnsafeBufferPointer { src in
            out.withUnsafeMutableBufferPointer { dst in
                guard let s = src.baseAddress, let d = dst.baseAddress else { return }
                for i in 0..<samples.count {
                    let x = s[i].isFinite ? s[i] : 0
                    let y = x - prevX + hpCoeff * prevY
                    prevX = x
                    prevY = y
                    d[i] = y
                }
            }
        }
        return out
    }

    /// 超轻量人声特征初筛（< 0.015ms）：基于过零率（ZCR）与低频占比拦截车载路噪轰鸣、关门脉冲与纯高频嘶声，显著降低误唤醒与音乐误压低
    static func isSpeechLike16k(_ samples: [Float]) -> Bool {
        let n = samples.count
        guard n >= 64 else { return true }
        var zeroCrossings = 0
        var sumSq: Float = 0
        var diffSq: Float = 0
        samples.withUnsafeBufferPointer { ptr in
            guard let base = ptr.baseAddress else { return }
            var prev = base[0]
            sumSq = prev * prev
            for i in 1..<n {
                let cur = base[i]
                sumSq += cur * cur
                let d = cur - prev
                diffSq += d * d
                if (cur >= 0 && prev < 0) || (cur < 0 && prev >= 0) {
                    zeroCrossings += 1
                }
                prev = cur
            }
        }
        guard sumSq > 1e-8 else { return false }
        let zcr = Float(zeroCrossings) / Float(n - 1)
        // 纯极低频路噪/引擎轰鸣（zcr < 0.012 且一阶差分能量比极低）或纯白噪/尖锐嘶声（zcr > 0.44）直接拒于门外
        let highFreqRatio = diffSq / sumSq
        if zcr < 0.012 && highFreqRatio < 0.04 { return false }
        if zcr > 0.44 { return false }
        return true
    }

    /// 轻量端侧能量 VAD：先做 65Hz 高通去低频噪声，再按 20ms 帧切除静音段（保留前后 100~120ms 过渡，兼顾远场轻声与车厢路噪）
    static func stripSilence16k(_ samples: [Float], energyThreshold: Float = 0.006, applyHighPass: Bool = true) -> [Float] {
        let filtered = applyHighPass ? highPass65Hz16k(samples) : samples
        let frameSize = 320 // 20ms @ 16kHz
        let totalFrames = filtered.count / frameSize
        guard totalFrames > 0 else { return [] }

        var frameRMS = [Float](repeating: 0, count: totalFrames)
        var maxRMS: Float = 0
        filtered.withUnsafeBufferPointer { ptr in
            guard let base = ptr.baseAddress else { return }
            for f in 0..<totalFrames {
                var rms: Float = 0
                vDSP_rmsqv(base.advanced(by: f * frameSize), 1, &rms, vDSP_Length(frameSize))
                frameRMS[f] = rms
                if rms > maxRMS { maxRMS = rms }
            }
        }
        guard maxRMS > 0.0018 else { return [] }

        // 自适应门槛：兼顾安静与车厢微噪环境
        let adaptiveThresh = max(energyThreshold, maxRMS * 0.14)
        var voiced = [Bool](repeating: false, count: totalFrames)
        for f in 0..<totalFrames where frameRMS[f] >= adaptiveThresh {
            let lo = max(0, f - 4)
            let hi = min(totalFrames - 1, f + 5)
            for j in lo...hi { voiced[j] = true }
        }

        var out: [Float] = []
        out.reserveCapacity(filtered.count)
        for f in 0..<totalFrames where voiced[f] {
            let start = f * frameSize
            out.append(contentsOf: filtered[start..<(start + frameSize)])
        }
        return out
    }

    /// 提取 [numFrames, 80] 维 Log-Mel Fbank（含去直流、预加重、Povey 窗、FFT 功率谱、梅尔滤波、对数与句级 CMVN；复用内部缓冲消除高频分配）
    func extractFbank(samples16k: [Float]) -> (frames: Int, features: [Float])? {
        guard samples16k.count >= Self.frameLength + (Self.minFrames - 1) * Self.frameShift,
              let setup = fftSetup else {
            return nil
        }

        let numFrames = 1 + (samples16k.count - Self.frameLength) / Self.frameShift
        guard numFrames >= Self.minFrames else { return nil }

        lock.lock()
        defer { lock.unlock() }

        let powerElems = numFrames * Self.numFreqBins
        if powerMatrixBuf.count < powerElems {
            powerMatrixBuf = [Float](repeating: 0, count: powerElems)
        }
        let totalElems = numFrames * Self.numMelBins
        if melEnergiesBuf.count < totalElems {
            melEnergiesBuf = [Float](repeating: 0, count: totalElems)
            clampedBuf = [Float](repeating: 0, count: totalElems)
            logMelBuf = [Float](repeating: 0, count: totalElems)
        }

        var scaleQuarter: Float = 0.25
        var negPreemph: Float = -preemphasis
        let frameLen = Self.frameLength
        let tailZeroCount = Self.fftSize - frameLen

        samples16k.withUnsafeBufferPointer { srcSamples in
            guard let srcBase = srcSamples.baseAddress else { return }
            for t in 0..<numFrames {
                let offset = t * Self.frameShift
                _ = frameBuf.withUnsafeMutableBufferPointer { fPtr in
                    memcpy(fPtr.baseAddress!, srcBase.advanced(by: offset), frameLen * MemoryLayout<Float>.size)
                }

                // 1. 去直流分量（Kaldi remove_dc_offset=True）
                var meanVal: Float = 0
                vDSP_meanv(frameBuf, 1, &meanVal, vDSP_Length(frameLen))
                var negMean = -meanVal
                vDSP_vsadd(frameBuf, 1, &negMean, &centeredBuf, 1, vDSP_Length(frameLen))

                // 2. 向量化预加重（coeff=0.97，严格对齐 Kaldi）
                preemphBuf[0] = centeredBuf[0] * (1.0 - preemphasis)
                centeredBuf.withUnsafeBufferPointer { cPtr in
                    preemphBuf.withUnsafeMutableBufferPointer { pPtr in
                        guard let cBase = cPtr.baseAddress, let pBase = pPtr.baseAddress else { return }
                        // p[1..] = (-0.97) * c[0..len-2] + c[1..len-1]
                        vDSP_vsma(cBase, 1, &negPreemph, cBase.advanced(by: 1), 1, pBase.advanced(by: 1), 1, vDSP_Length(frameLen - 1))
                    }
                }

                // 3. Povey 窗 + 零填充至 512 点
                vDSP_vmul(preemphBuf, 1, poveyWindow, 1, &paddedBuf, 1, vDSP_Length(frameLen))
                paddedBuf.withUnsafeMutableBufferPointer { padPtr in
                    vDSP_vclr(padPtr.baseAddress!.advanced(by: frameLen), 1, vDSP_Length(tailZeroCount))
                }

                // 4. 实数 FFT -> 257 维功率谱（vDSP_fft_zrip 前向放大 2x，功率需乘 0.25）
                realPartBuf.withUnsafeMutableBufferPointer { rPtr in
                    imagPartBuf.withUnsafeMutableBufferPointer { iPtr in
                        var split = DSPSplitComplex(realp: rPtr.baseAddress!, imagp: iPtr.baseAddress!)
                        paddedBuf.withUnsafeBufferPointer { pBuf in
                            pBuf.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: Self.halfFFT) { cPtr in
                                vDSP_ctoz(cPtr, 2, &split, 1, vDSP_Length(Self.halfFFT))
                            }
                        }
                        vDSP_fft_zrip(setup, &split, 1, Self.fftLog2N, FFTDirection(FFT_FORWARD))
                        vDSP_zvmags(&split, 1, &magsBuf, 1, vDSP_Length(Self.halfFFT))
                    }
                }

                let dcPower = (realPartBuf[0] * realPartBuf[0]) * 0.25
                let nyqPower = (imagPartBuf[0] * imagPartBuf[0]) * 0.25
                let rowStart = t * Self.numFreqBins
                powerMatrixBuf[rowStart] = dcPower
                powerMatrixBuf[rowStart + Self.halfFFT] = nyqPower
                if Self.halfFFT > 1 {
                    magsBuf.withUnsafeBufferPointer { mPtr in
                        powerMatrixBuf.withUnsafeMutableBufferPointer { pmPtr in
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
        }

        // 5. 矩阵乘法：[numFrames × 257] × [257 × 80] -> [numFrames × 80]
        vDSP_mmul(
            powerMatrixBuf, 1,
            melFilterbank, 1,
            &melEnergiesBuf, 1,
            vDSP_Length(numFrames),
            vDSP_Length(Self.numMelBins),
            vDSP_Length(Self.numFreqBins)
        )

        // 6. 对数压缩（下限钳位 FLT_EPSILON）
        var lo = logFloor
        var hi = Float.greatestFiniteMagnitude
        vDSP_vclip(melEnergiesBuf, 1, &lo, &hi, &clampedBuf, 1, vDSP_Length(totalElems))

        var n32 = Int32(totalElems)
        vvlogf(&logMelBuf, clampedBuf, &n32)

        // 7. 句级 CMVN（按每维 Mel 频率减时域均值）
        var cmvn = [Float](repeating: 0, count: totalElems)
        logMelBuf.withUnsafeBufferPointer { srcPtr in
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

// MARK: - 3D-Speaker ERes2NetV2 Core ML 推理引擎（17.9M，mixed FP16/FP32，固定 8 帧对齐分桶 + 自动 ANE/GPU 健康自检回退 CPU，输出 192 维 L2 归一化嵌入向量）

struct SpeakerInferenceMetrics: Equatable {
    var coldLoadMs: Double = 0
    var warmupMs: Double = 0
    var lastFbankMs: Double = 0
    var lastInferenceMs: Double = 0
    var lastBucketFrames: Int = 0
    var totalInferences: Int = 0
    var computeUnitLabel: String = "ANE/GPU 混合精度"
}

typealias SpeakerCAMPPModel = SpeakerEmbeddingModel

final class SpeakerEmbeddingModel: @unchecked Sendable {
    static let modelResourceName = "SpeakerERes2NetV2"
    static let embeddingDim = 192
    /// 固定形状分桶（均为 ERes2NetV2 8x 下采样整倍数）：消除动态形状重规划编译开销
    static let fastBucketFrames = 40      // ~415ms 实时门禁首包快速判定
    static let mediumBucketFrames = 80    // ~815ms 实时复核 / 现场测试
    static let fullBucketFrames = 160     // ~1.615s 注册长句高质量窗口
    static let maxWindowFrames = 160
    static let windowHopFrames = 80

    private let fbankExtractor = KaldiFbankExtractor()
    private let loadLock = NSLock()
    private let warmupLock = NSLock()
    private let inferenceLock = NSLock()
    private var mlModel: MLModel?
    private var isFastBucketWarmed: Bool = false
    private var isWarmedUp: Bool = false
    private var loadError: String?
    private var cachedInputs: [Int: MLMultiArray] = [:]
    private var metrics = SpeakerInferenceMetrics()

    var isLoaded: Bool {
        loadLock.lock()
        defer { loadLock.unlock() }
        return mlModel != nil && isWarmedUp
    }

    /// 实时快速桶（T=40）是否已完成预热；冷启动尚未就绪时门禁可安全降级直通，避免卡顿或丢句
    var isFastBucketReady: Bool {
        loadLock.lock()
        defer { loadLock.unlock() }
        return mlModel != nil && isFastBucketWarmed
    }

    var lastLoadError: String? {
        loadLock.lock()
        defer { loadLock.unlock() }
        return loadError
    }

    var latestMetrics: SpeakerInferenceMetrics {
        inferenceLock.lock()
        defer { inferenceLock.unlock() }
        return metrics
    }

    /// 数值自检探针：验证给定 MLModel 在合成非零 Fbank 上输出 192 维有限且非零向量，防止任何极端硬件/OS 版本在 ANE/GPU 上吐出 NaN
    private static func probeModelHealth(_ model: MLModel) -> Bool {
        do {
            let frames = Self.fastBucketFrames
            let bins = KaldiFbankExtractor.numMelBins
            let multi = try MLMultiArray(shape: [1, NSNumber(value: frames), NSNumber(value: bins)], dataType: .float32)
            let ptr = multi.dataPointer.assumingMemoryBound(to: Float.self)
            for i in 0..<(frames * bins) {
                ptr[i] = sinf(Float(i) * 0.031) * 1.5
            }
            let out = try model.prediction(from: MLDictionaryFeatureProvider(dictionary: [
                "fbank": MLFeatureValue(multiArray: multi)
            ]))
            guard let arr = out.featureValue(for: "embedding")?.multiArrayValue,
                  arr.count >= Self.embeddingDim else {
                return false
            }
            var sumSq: Float = 0
            for i in 0..<Self.embeddingDim {
                let v = arr[i].floatValue
                if !v.isFinite { return false }
                sumSq += v * v
            }
            return sumSq.isFinite && sumSq > 0.25
        } catch {
            return false
        }
    }

    /// 仅加载模型实例（线程安全单次加载）：
    /// ERes2NetV2 激活天然受 Hardtanh(0, 20) 有界保护，且转换时所有 Norm/TSTP/L2Norm 均锁定 FP32；
    /// 优先启用 .all（真机 ANE + GPU 硬件加速），启动时执行单次数值健康自检，若任何异常则自动无感回退 .cpuOnly。
    @discardableResult
    func preloadIfNeeded() -> Bool {
        loadLock.lock()
        if mlModel != nil {
            loadLock.unlock()
            return true
        }
        defer { loadLock.unlock() }
        if mlModel != nil { return true }

        do {
            let t0 = CACurrentMediaTime()
            let url = try resolveCompiledModelURL()

            var chosenModel: MLModel?
            var unitLabel = "ANE/GPU 混合精度"

            let allCfg = MLModelConfiguration()
            allCfg.computeUnits = .all
            if let accel = try? MLModel(contentsOf: url, configuration: allCfg),
               Self.probeModelHealth(accel) {
                chosenModel = accel
            } else {
                let cpuCfg = MLModelConfiguration()
                cpuCfg.computeUnits = .cpuOnly
                chosenModel = try MLModel(contentsOf: url, configuration: cpuCfg)
                unitLabel = "CPU FP32"
            }

            let loadMs = (CACurrentMediaTime() - t0) * 1000.0
            self.mlModel = chosenModel
            self.loadError = nil
            inferenceLock.lock()
            self.metrics.coldLoadMs = loadMs
            self.metrics.computeUnitLabel = unitLabel
            inferenceLock.unlock()
            return true
        } catch {
            self.loadError = error.localizedDescription
            return false
        }
    }

    /// 轻量快速预热：仅预热实时门禁使用的 T=40 与 T=80 固定桶（T=40 完成后立刻放行快桶标志），
    /// 不再阻塞预热耗时的 T=160 长句桶，显著降低冷启动锁争用与首句延迟
    @discardableResult
    func preloadAndWarmup() -> Bool {
        guard preloadIfNeeded() else { return false }
        warmupLock.lock()
        defer { warmupLock.unlock() }
        loadLock.lock()
        let alreadyWarmed = isWarmedUp
        loadLock.unlock()
        if alreadyWarmed { return true }

        let t0 = CACurrentMediaTime()
        let dummyFast = [Float](repeating: 0, count: Self.fastBucketFrames * KaldiFbankExtractor.numMelBins)
        _ = runInferenceOnBucket(dummyFast, bucketFrames: Self.fastBucketFrames, recordMetrics: false)
        loadLock.lock()
        self.isFastBucketWarmed = true
        loadLock.unlock()

        let dummyMed = [Float](repeating: 0, count: Self.mediumBucketFrames * KaldiFbankExtractor.numMelBins)
        _ = runInferenceOnBucket(dummyMed, bucketFrames: Self.mediumBucketFrames, recordMetrics: false)
        let warmMs = (CACurrentMediaTime() - t0) * 1000.0

        loadLock.lock()
        self.isWarmedUp = true
        loadLock.unlock()

        inferenceLock.lock()
        self.metrics.warmupMs = warmMs
        inferenceLock.unlock()
        return true
    }

    private func resolveCompiledModelURL() throws -> URL {
        // 优先加载 Xcode 编译期生成的 .mlmodelc
        if let compiled = Bundle.main.url(forResource: Self.modelResourceName, withExtension: "mlmodelc") {
            return compiled
        }
        // 兜底：若打包为原始 .mlpackage / .mlmodel 则本地编译并缓存至 Caches
        let fm = FileManager.default
        if let cacheDir = fm.urls(for: .cachesDirectory, in: .userDomainMask).first {
            let cached = cacheDir.appendingPathComponent("\(Self.modelResourceName).mlmodelc", isDirectory: true)
            if fm.fileExists(atPath: cached.path) {
                return cached
            }
            if let raw = Bundle.main.url(forResource: Self.modelResourceName, withExtension: "mlpackage")
                ?? Bundle.main.url(forResource: Self.modelResourceName, withExtension: "mlmodel") {
                let tempCompiled = try MLModel.compileModel(at: raw)
                try? fm.removeItem(at: cached)
                try? fm.copyItem(at: tempCompiled, to: cached)
                return fm.fileExists(atPath: cached.path) ? cached : tempCompiled
            }
        }
        throw NSError(
            domain: "SpeakerEmbeddingModel",
            code: -1,
            userInfo: [NSLocalizedDescriptionKey: "未找到内置声纹模型 \(Self.modelResourceName)"]
        )
    }

    /// 提取任意长度 16 kHz 语音的 192 维 L2 归一化说话人嵌入向量
    /// - preferFixedBucket = true（实时门禁）：强制对齐至预热固定桶 T=36 或 T=80，零动态形状重编译
    /// - minBucketFrames：Stage 2 终判可指定最低桶 T=80，彻底修复静音切除后帧数落在 46..57 帧被静默降级回 T=36 丢帧的隐患
    /// - preferFixedBucket = false（注册/现场测试）：长语音按固定 T=160 窗口 50% 重叠滑动均值再 L2 归一化
    func extractEmbedding(samples16k: [Float], preferFixedBucket: Bool = false, minBucketFrames: Int = 0) -> [Float]? {
        guard preloadIfNeeded() else { return nil }
        let tFbank0 = CACurrentMediaTime()
        guard let fb = fbankExtractor.extractFbank(samples16k: samples16k) else { return nil }
        let fbankMs = (CACurrentMediaTime() - tFbank0) * 1000.0

        inferenceLock.lock()
        self.metrics.lastFbankMs = fbankMs
        inferenceLock.unlock()

        let totalFrames = fb.frames
        if preferFixedBucket {
            // 实时链路严格只复用已预热的 {T=36, T=80} 单次推理桶：
            // 帧数 >= 46 或显式要求 T=80 桶（Stage 2）时走 T=80 + 平滑镜像延拓，绝不白白丢弃已采集的人声帧
            if totalFrames >= 46 || minBucketFrames >= Self.mediumBucketFrames {
                let slice = Self.fitFramesToBucket(fb.features, totalFrames: totalFrames, targetFrames: Self.mediumBucketFrames)
                return runInferenceOnBucket(slice, bucketFrames: Self.mediumBucketFrames, recordMetrics: true)
            } else {
                let slice = Self.fitFramesToBucket(fb.features, totalFrames: totalFrames, targetFrames: Self.fastBucketFrames)
                return runInferenceOnBucket(slice, bucketFrames: Self.fastBucketFrames, recordMetrics: true)
            }
        }

        // 注册 / 现场测试：统一复用 {36, 80, 160} 固定桶，避免任意动态帧数触发重新规划
        if totalFrames < Self.mediumBucketFrames {
            let slice = Self.fitFramesToBucket(fb.features, totalFrames: totalFrames, targetFrames: Self.fastBucketFrames)
            return runInferenceOnBucket(slice, bucketFrames: Self.fastBucketFrames, recordMetrics: true)
        }
        if totalFrames < Self.fullBucketFrames {
            // 80..159 帧：首尾各取一个 80 帧窗口融合，覆盖全句语音信息
            if totalFrames <= Self.mediumBucketFrames + 16 {
                let slice = Self.sliceFrames(fb.features, totalFrames: totalFrames, startFrame: 0, targetFrames: Self.mediumBucketFrames)
                return runInferenceOnBucket(slice, bucketFrames: Self.mediumBucketFrames, recordMetrics: true)
            }
            var accum = [Float](repeating: 0, count: Self.embeddingDim)
            var cnt = 0
            let s1 = Self.sliceFrames(fb.features, totalFrames: totalFrames, startFrame: 0, targetFrames: Self.mediumBucketFrames)
            if let e1 = runInferenceOnBucket(s1, bucketFrames: Self.mediumBucketFrames, recordMetrics: true) {
                for i in 0..<Self.embeddingDim { accum[i] += e1[i] }
                cnt += 1
            }
            let s2 = Self.sliceFrames(fb.features, totalFrames: totalFrames, startFrame: totalFrames - Self.mediumBucketFrames, targetFrames: Self.mediumBucketFrames)
            if let e2 = runInferenceOnBucket(s2, bucketFrames: Self.mediumBucketFrames, recordMetrics: true) {
                for i in 0..<Self.embeddingDim { accum[i] += e2[i] }
                cnt += 1
            }
            return cnt > 0 ? Self.l2Normalize(accum) : nil
        }

        // 长语音（>= 160 帧）：固定 T=160 窗口 50% 重叠滑动并 L2 融合
        var accum = [Float](repeating: 0, count: Self.embeddingDim)
        var winCount = 0
        var start = 0
        while start + Self.fullBucketFrames <= totalFrames {
            let slice = Self.sliceFrames(fb.features, totalFrames: totalFrames, startFrame: start, targetFrames: Self.fullBucketFrames)
            if let emb = runInferenceOnBucket(slice, bucketFrames: Self.fullBucketFrames, recordMetrics: true) {
                for i in 0..<Self.embeddingDim { accum[i] += emb[i] }
                winCount += 1
            }
            if start + Self.fullBucketFrames == totalFrames { break }
            start += Self.windowHopFrames
            if start + Self.fullBucketFrames > totalFrames {
                let tailStart = totalFrames - Self.fullBucketFrames
                if tailStart > start - Self.windowHopFrames {
                    let tailSlice = Self.sliceFrames(fb.features, totalFrames: totalFrames, startFrame: tailStart, targetFrames: Self.fullBucketFrames)
                    if let emb = runInferenceOnBucket(tailSlice, bucketFrames: Self.fullBucketFrames, recordMetrics: true) {
                        for i in 0..<Self.embeddingDim { accum[i] += emb[i] }
                        winCount += 1
                    }
                }
                break
            }
        }
        guard winCount > 0 else { return nil }
        return Self.l2Normalize(accum)
    }

    private static func sliceFrames(_ features: [Float], totalFrames: Int, startFrame: Int, targetFrames: Int) -> [Float] {
        let bins = KaldiFbankExtractor.numMelBins
        let safeStart = max(0, min(startFrame, max(0, totalFrames - targetFrames)))
        let off = safeStart * bins
        let count = targetFrames * bins
        return Array(features[off..<(off + count)])
    }

    /// 将短于目标桶长的 Fbank 帧做平滑镜像反射延拓（Reflect Padding：0..N-1, N-2..1...），
    /// 保持时序频谱连续性并消除循环取模在首尾拼接处制造的阶跃伪影，提升 CAM++ TDNN 与 StatsPool 稳定性
    private static func fitFramesToBucket(_ features: [Float], totalFrames: Int, targetFrames: Int) -> [Float] {
        let bins = KaldiFbankExtractor.numMelBins
        if totalFrames >= targetFrames {
            return sliceFrames(features, totalFrames: totalFrames, startFrame: totalFrames - targetFrames, targetFrames: targetFrames)
        }
        var out = [Float](repeating: 0, count: targetFrames * bins)
        let period = max(1, (totalFrames - 1) * 2)
        features.withUnsafeBufferPointer { src in
            out.withUnsafeMutableBufferPointer { dst in
                guard let sBase = src.baseAddress, let dBase = dst.baseAddress else { return }
                for f in 0..<targetFrames {
                    let srcF: Int
                    if totalFrames <= 1 {
                        srcF = 0
                    } else {
                        let m = f % period
                        srcF = m < totalFrames ? m : (period - m)
                    }
                    memcpy(dBase.advanced(by: f * bins), sBase.advanced(by: srcF * bins), bins * MemoryLayout<Float>.size)
                }
            }
        }
        return out
    }

    private func runInferenceOnBucket(_ features: [Float], bucketFrames: Int, recordMetrics: Bool) -> [Float]? {
        let bins = KaldiFbankExtractor.numMelBins
        guard bucketFrames >= KaldiFbankExtractor.minFrames,
              bucketFrames <= Self.maxWindowFrames,
              features.count >= bucketFrames * bins else { return nil }

        loadLock.lock()
        let model = self.mlModel
        loadLock.unlock()
        guard let model else { return nil }

        inferenceLock.lock()
        defer { inferenceLock.unlock() }

        do {
            let multi: MLMultiArray
            if let existing = cachedInputs[bucketFrames] {
                multi = existing
            } else {
                let created = try MLMultiArray(
                    shape: [1, NSNumber(value: bucketFrames), NSNumber(value: bins)],
                    dataType: .float32
                )
                cachedInputs[bucketFrames] = created
                multi = created
            }

            let elemCount = bucketFrames * bins
            let s1 = multi.strides[1].intValue
            let s2 = multi.strides[2].intValue
            let dstPtr = multi.dataPointer.assumingMemoryBound(to: Float.self)
            features.withUnsafeBufferPointer { buf in
                guard let base = buf.baseAddress else { return }
                if s2 == 1 && s1 == bins {
                    memcpy(dstPtr, base, elemCount * MemoryLayout<Float>.size)
                } else {
                    for f in 0..<bucketFrames {
                        let rowSrc = f * bins
                        let rowDst = f * s1
                        for b in 0..<bins {
                            dstPtr[rowDst + b * s2] = base[rowSrc + b]
                        }
                    }
                }
            }

            let t0 = CACurrentMediaTime()
            let provider = try MLDictionaryFeatureProvider(dictionary: [
                "fbank": MLFeatureValue(multiArray: multi)
            ])
            let output = try model.prediction(from: provider)
            let inferMs = (CACurrentMediaTime() - t0) * 1000.0

            if recordMetrics {
                metrics.lastInferenceMs = inferMs
                metrics.lastBucketFrames = bucketFrames
                metrics.totalInferences &+= 1
            }

            guard let embArray = output.featureValue(for: "embedding")?.multiArrayValue,
                  embArray.count >= Self.embeddingDim else {
                return nil
            }
            var vec = [Float](repeating: 0, count: Self.embeddingDim)
            if embArray.dataType == .float32 && embArray.strides.last?.intValue == 1 {
                let srcPtr = embArray.dataPointer.assumingMemoryBound(to: Float.self)
                for i in 0..<Self.embeddingDim {
                    let v = srcPtr[i]
                    if !v.isFinite { return nil }
                    vec[i] = v
                }
            } else {
                for i in 0..<Self.embeddingDim {
                    let v = embArray[i].floatValue
                    if !v.isFinite { return nil }
                    vec[i] = v
                }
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

    /// 融合质心 + Top-2 多模板均值打分（压低陌生人撞单条离群模板的假阳性，同时保持机主多场景召回）
    static func scoreEmbeddingDetail(_ query: [Float], against profile: VoiceprintProfile) -> (fused: Float, centroid: Float, maxTemplate: Float) {
        guard profile.isValid, query.count == profile.embeddingDim else { return (0, 0, 0) }
        let centroidSim = cosineSimilarity(query, profile.centroid)
        var top1: Float = -1.0
        var top2: Float = -1.0
        var validCount = 0
        for tpl in profile.templates {
            guard tpl.embedding.count == profile.embeddingDim else { continue }
            let s = cosineSimilarity(query, tpl.embedding)
            validCount += 1
            if s >= top1 {
                top2 = top1
                top1 = s
            } else if s > top2 {
                top2 = s
            }
        }
        let maxTemplateSim = validCount > 0 ? max(centroidSim, top1) : centroidSim
        let fused: Float
        if validCount >= 3 {
            let top2Mean = 0.5 * (top1 + top2)
            fused = 0.60 * centroidSim + 0.25 * top2Mean + 0.15 * top1
        } else {
            fused = 0.60 * centroidSim + 0.40 * maxTemplateSim
        }
        return (fused, centroidSim, maxTemplateSim)
    }

    static func scoreEmbedding(_ query: [Float], against profile: VoiceprintProfile) -> Float {
        scoreEmbeddingDetail(query, against: profile).fused
    }
}

// MARK: - 实时音频流异步声纹门禁（独立后台 verifyQueue，零音频/播放队列阻塞 + 严格 FIFO 顺序保证）

final class SpeakerVerificationGate: @unchecked Sendable {
    private enum GateState {
        case gatedIdle
        case pendingVerify
        case verifiedPass
        case blockedOther
    }

    private enum VerifyReason {
        case stage1Fast        // ~0.30s (T=36)：快速判定，高分秒放行、极低分秒拦截、灰区升 Stage 2
        case stage2Confirm     // ~0.65s (T=80)：终判确认（不再憋到 1.62s Stage 3 导致明显卡顿）
        case shortUtteranceEnd // 短句结束立即验真
        case periodicPassRecheck
        case blockedSwitchCheck
    }

    private let model: SpeakerCAMPPModel
    private let configLock = NSLock()
    private let stateLock = NSLock()
    /// 专用后台声纹推理队列，彻底与麦克风采集队列和 TTS 播放队列解耦
    private let verifyQueue = DispatchQueue(label: "cc.nooh.agy.voiceprint.verify", qos: .userInitiated)

    private var enabled: Bool = false
    private var threshold: Float = 0.36
    private var graceWindowSeconds: CFTimeInterval = 12.0
    private var profile: VoiceprintProfile? = nil
    private var isAssistantSpeaking: Bool = false
    private var currentPlaybackLevel: Float = 0
    /// 音乐与实时语音共存态标志：外放共存时启用音乐底噪追踪、开口瞬时深压回调与远场声纹余弦补偿
    private var bgMusicActive: Bool = false
    private var bgMusicOnSpeaker: Bool = false
    private var musicNoiseFloorLevel: Float = 0.004
    private var didSignalSpeechDuckInTurn: Bool = false

    // 实时门控状态（由 stateLock 保护）
    private var state: GateState = .gatedIdle
    private var pendingStage: Int = 0
    private var sessionGeneration: UInt64 = 0
    private var isInferenceInFlight: Bool = false
    private var inferenceDispatchedAt: CFTimeInterval = 0
    private var pendingUtteranceEnded: Bool = false
    private var assistantSpeakingStartedAt: CFTimeInterval = 0
    private var speechWindow16k: [Float] = []
    private var preRollChunks: [Data] = []
    private var pendingChunks: [Data] = []
    /// 异步验证通过后待首发的有序预缓冲（通过 drainReadyBurst + processChunk 联合保证严格 FIFO 零乱序）
    private var readyBurstChunks: [Data] = []
    private var readyBurstNormLevel: Float = 0.1
    private var trailingSilenceChunks: Int = 0
    private var onsetConsecutiveChunks: Int = 0
    private var chunksSinceLastVerify: Int = 0
    private var lastVerifiedTime: CFTimeInterval = 0
    private var idleNoiseFloorLevel: Float = 0.0022
    /// 最近 ~1.08s（36 × 30ms）原始能量滑动窗口，用于识别持续稳态环境底噪（空调/风扇）
    private var recentEnergyWindow: [Float] = []
    private let energyWindowCapacity: Int = 36
    private var noiseCalibrationChunks: Int = 0

    /// 30ms 切片本地能量双门槛（高灵敏度远场拾音，AI 播报期间随扬声器电平动态抬高过滤回声）
    private let onsetNormThresholdIdle: Float = 0.0050
    private let onsetNormThresholdDuringPlayback: Float = 0.036
    private let sustainNormThreshold: Float = 0.0030
    /// 精准对齐 ERes2NetV2 预热 8 帧整数倍固定桶的两阶段样本数
    private let stage1Samples16k: Int = 6400    // 0.40s -> ~39 真实帧贴合 T=40（高置信秒放行）
    private let stage2Samples16k: Int = 12800   // 0.80s -> ~78 真实帧贴合 T=80（灰区精准终判）
    /// 滚动滑动窗口上限（1.1s @ 16kHz = 17600 样本，始终保持最新鲜人声）
    private let maxWindowSamples16k: Int = 17600
    /// 句首静音前导环形缓存（6 × 30ms = 180ms，避免吞掉开头清辅音并给 server_vad 提供干净前导静音）
    private let maxPreRollChunks: Int = 6
    /// 预缓冲原始 PCM 切片上限（最多 52 片 ≈ 1.56s，完整覆盖前导静音 + 0.80s Stage 2 + 推理耗时）
    private let maxPendingChunks: Int = 52
    /// 单次推理最大等待时间（超过后在非播报态自动降级放行，绝不让通话卡死或丢句）
    private let inferenceTimeoutSeconds: CFTimeInterval = 0.65
    /// 机主说完后透传尾静音切片数（15 × 30ms = 450ms，稳定触发 300ms server_vad 且快速收敛）
    private let trailingSilencePassLimit: Int = 15
    /// 拦截他人声音后的静音复位切片数（6 × 30ms = 180ms）
    private let blockedSilenceResetLimit: Int = 6

    var onVerificationEvent: ((VoiceprintCheckLog, SpeakerInferenceMetrics) -> Void)?
    /// 当后台 verifyQueue 放行待发音频时通知音频采集队列立刻拉取发送（无需等下一个 30ms 切片）
    var onAsyncWakeup: (() -> Void)?
    /// 检测到人声候选起振/结束回调（供外放音乐共存时在 t=0ms 瞬时深压背景乐，保住 0.3~0.65s 声纹提取窗口高信噪比）
    var onSpeechCandidateDetected: ((Bool) -> Void)?

    init(model: SpeakerCAMPPModel) {
        self.model = model
    }

    var isEffectivelyEnabled: Bool {
        configLock.lock()
        let active = self.enabled && (self.profile?.isModelCompatible == true)
        configLock.unlock()
        return active
    }

    /// 供敏感功能门禁查询：机主是否刚刚在实时语音通话中通过了端侧声纹验证
    func hasRecentOwnerVerification(within seconds: CFTimeInterval) -> Bool {
        stateLock.lock()
        let last = self.lastVerifiedTime
        stateLock.unlock()
        guard last > 0 else { return false }
        return (CACurrentMediaTime() - last) <= seconds
    }

    func configure(enabled: Bool, threshold: Double, graceWindowSeconds: Double, profile: VoiceprintProfile?) {
        configLock.lock()
        self.enabled = enabled && (profile?.isModelCompatible == true)
        self.threshold = Float(max(0.20, min(0.80, threshold)))
        self.graceWindowSeconds = max(0, min(15, graceWindowSeconds))
        self.profile = profile
        configLock.unlock()
    }

    func setAssistantSpeaking(_ speaking: Bool) {
        configLock.lock()
        let wasSpeaking = self.isAssistantSpeaking
        self.isAssistantSpeaking = speaking
        if !speaking {
            self.currentPlaybackLevel = 0
        }
        configLock.unlock()

        if speaking && !wasSpeaking {
            // AI 开始发声：立刻关闭上轮敞开的 .verifiedPass，记录播报起点以便播报结束后顺延机主宽限期
            stateLock.lock()
            assistantSpeakingStartedAt = CACurrentMediaTime()
            recentEnergyWindow.removeAll(keepingCapacity: true)
            stateLock.unlock()
            closeTurnForAssistantReply()
        } else if !speaking && wasSpeaking {
            // AI 播报结束：将 AI 播报时长顺延至 lastVerifiedTime（不消耗机主宽限期），清空滑窗并复位 .blockedOther
            stateLock.lock()
            let now = CACurrentMediaTime()
            if assistantSpeakingStartedAt > 0 && lastVerifiedTime > 0 {
                let spokeDur = max(0, min(60.0, now - assistantSpeakingStartedAt))
                lastVerifiedTime += spokeDur
            }
            assistantSpeakingStartedAt = 0
            recentEnergyWindow.removeAll(keepingCapacity: true)
            if state == .blockedOther {
                sessionGeneration &+= 1
                resetTurnLocked()
            }
            stateLock.unlock()
        }
    }

    func setPlaybackLevel(_ level: Float) {
        configLock.lock()
        self.currentPlaybackLevel = max(0, min(1.0, level))
        configLock.unlock()
    }

    func setBackgroundMusicCoexistence(active: Bool, onBuiltInSpeaker: Bool) {
        configLock.lock()
        let prevOnSpeaker = self.bgMusicOnSpeaker
        self.bgMusicActive = active
        self.bgMusicOnSpeaker = active && onBuiltInSpeaker
        configLock.unlock()

        if prevOnSpeaker != (active && onBuiltInSpeaker) {
            stateLock.lock()
            if !active || !onBuiltInSpeaker {
                musicNoiseFloorLevel = 0.004
                if didSignalSpeechDuckInTurn {
                    didSignalSpeechDuckInTurn = false
                    let cb = onSpeechCandidateDetected
                    stateLock.unlock()
                    cb?(false)
                    return
                }
            } else if state == .blockedOther {
                sessionGeneration &+= 1
                resetTurnLocked()
            }
            stateLock.unlock()
        }
    }

    /// 服务端确认用户说完（speech_stopped）或 AI 开始生成/播报（response.created / audio delta）时立刻关闭放行窗
    func closeTurnForAssistantReply() {
        stateLock.lock()
        if state == .verifiedPass {
            sessionGeneration &+= 1
            resetTurnLocked()
        }
        stateLock.unlock()
    }

    /// 复位单轮语音门控状态（保留宽限期时间戳）
    func reset() {
        stateLock.lock()
        sessionGeneration &+= 1
        resetTurnLocked()
        stateLock.unlock()
    }

    /// 新通话开始/结束时彻底复位（含清空宽限期时间戳）
    func resetSession() {
        stateLock.lock()
        sessionGeneration &+= 1
        resetTurnLocked()
        preRollChunks.removeAll(keepingCapacity: true)
        recentEnergyWindow.removeAll(keepingCapacity: true)
        noiseCalibrationChunks = 0
        lastVerifiedTime = 0
        assistantSpeakingStartedAt = 0
        idleNoiseFloorLevel = 0.0022
        musicNoiseFloorLevel = 0.004
        let shouldReleaseDuck = didSignalSpeechDuckInTurn
        didSignalSpeechDuckInTurn = false
        let duckCb = onSpeechCandidateDetected
        stateLock.unlock()
        if shouldReleaseDuck {
            duckCb?(false)
        }
    }

    private func resetTurnLocked() {
        state = .gatedIdle
        pendingStage = 0
        isInferenceInFlight = false
        inferenceDispatchedAt = 0
        pendingUtteranceEnded = false
        speechWindow16k.removeAll(keepingCapacity: true)
        pendingChunks.removeAll(keepingCapacity: true)
        readyBurstChunks.removeAll(keepingCapacity: true)
        trailingSilenceChunks = 0
        onsetConsecutiveChunks = 0
        chunksSinceLastVerify = 0
        if didSignalSpeechDuckInTurn {
            didSignalSpeechDuckInTurn = false
            let cb = onSpeechCandidateDetected
            DispatchQueue.main.async { cb?(false) }
        }
    }

    private static func mergeChunks(_ chunks: [Data]) -> [Data] {
        guard !chunks.isEmpty else { return [] }
        if chunks.count == 1 { return chunks }
        let total = chunks.reduce(0) { $0 + $1.count }
        var combined = Data(capacity: total)
        for c in chunks { combined.append(c) }
        return [combined]
    }

    /// 供采集队列在收到 onAsyncWakeup 时拉取已通过声纹校验的预缓冲语音（与 processChunk 共享 stateLock，保证严格 FIFO）
    func drainReadyBurst() -> (chunks: [Data], normLevel: Float)? {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard !readyBurstChunks.isEmpty else { return nil }
        let burst = Self.mergeChunks(readyBurstChunks)
        let lvl = readyBurstNormLevel
        readyBurstChunks.removeAll(keepingCapacity: true)
        return (burst, lvl)
    }

    /// 非阻塞处理每个 30ms 麦克风 PCM16 切片（< 0.05ms，绝不在音频采集队列同步跑 Core ML 推理）：
    /// - 门禁关闭、未注册、或非播报态下 Core ML 冷启动尚未就绪时直接零延迟放行（Fail-Open）；
    /// - `rawRMS` 为未施加前置软件 AGC 增益的原始麦克风 RMS，使声纹门禁能量门控与软件 AGC 彻底解耦；
    /// - `cleanSamples16k` 为施加软件 AGC / 软限幅前经抗混叠转换的干净 16kHz Float32 语音，与注册信道高度一致；
    /// - 门禁开启时，0.30s 即触发 Stage 1（T=36），最晚 0.65s 完成 Stage 2（T=80）终判，且具备 450ms 超时降级保护。
    func processChunk(
        _ pcm16Chunk: Data,
        sampleRate: Double,
        normLevel: Float,
        rawRMS: Float? = nil,
        cleanSamples16k: [Float]? = nil
    ) -> [Data] {
        configLock.lock()
        let isGateActive = self.enabled
        let curThreshold = self.threshold
        let curGrace = self.graceWindowSeconds
        let curProfile = self.profile
        let aiSpeaking = self.isAssistantSpeaking
        let playLevel = self.currentPlaybackLevel
        let musicOnSpeaker = self.bgMusicOnSpeaker
        configLock.unlock()

        guard isGateActive, let prof = curProfile, prof.isModelCompatible else {
            return [pcm16Chunk]
        }

        // 冷启动模型尚未预热完成时：非播报态直接 Fail-Open 放行，彻底消除刚接通说话卡顿 2~4 秒或首句丢失
        if !aiSpeaking && !model.isFastBucketReady {
            stateLock.lock()
            var out: [Data] = []
            if !readyBurstChunks.isEmpty {
                out.append(contentsOf: Self.mergeChunks(readyBurstChunks))
                readyBurstChunks.removeAll(keepingCapacity: true)
            }
            if state != .gatedIdle {
                sessionGeneration &+= 1
                resetTurnLocked()
            }
            stateLock.unlock()
            out.append(pcm16Chunk)
            return out
        }

        stateLock.lock()
        defer { stateLock.unlock() }

        let now = CACurrentMediaTime()
        let samples16kNow: [Float]
        if let clean = cleanSamples16k, !clean.isEmpty {
            samples16kNow = clean
        } else {
            samples16kNow = KaldiFbankExtractor.resamplePCM16To16k(pcm16Chunk, sourceSampleRate: sampleRate)
        }

        // 能量门控与前置软件 AGC 完全解耦：优先使用未放大的原始麦克风 RMS
        let gateLevel: Float
        let isDigitalSilence: Bool
        if let raw = rawRMS, raw.isFinite, raw >= 0 {
            gateLevel = min(1.0, max(0.0, raw * 4.5))
            isDigitalSilence = raw < 1e-5
        } else {
            var chunkRMS: Float = 0
            if !samples16kNow.isEmpty {
                vDSP_rmsqv(samples16kNow, 1, &chunkRMS, vDSP_Length(samples16kNow.count))
            }
            gateLevel = max(normLevel, min(1.0, chunkRMS * 4.5))
            isDigitalSilence = chunkRMS < 1e-5 && normLevel < 1e-5
        }

        // 稳健自适应底噪追踪：
        // 1) 仅严格满足 1.08s 极平坦分布（p85 <= p15 * 1.28 + 0.0012）才认定为稳态环境底噪，杜绝把柔和人声误当底噪抬高门槛锁死麦克风；
        // 2) 空闲态向下快速收敛、向上仅微幅追踪，且底噪上限严格钳位至 0.08。
        var isStationaryNoise = false
        var stationaryP25: Float = 0
        if !aiSpeaking && !isDigitalSilence {
            noiseCalibrationChunks += 1
            recentEnergyWindow.append(gateLevel)
            if recentEnergyWindow.count > energyWindowCapacity {
                recentEnergyWindow.removeFirst(recentEnergyWindow.count - energyWindowCapacity)
            }

            if gateLevel < idleNoiseFloorLevel {
                let downAlpha: Float = noiseCalibrationChunks <= 12 ? 0.28 : 0.18
                idleNoiseFloorLevel = idleNoiseFloorLevel * (1.0 - downAlpha) + gateLevel * downAlpha
            }

            if recentEnergyWindow.count >= energyWindowCapacity {
                let sorted = recentEnergyWindow.sorted()
                let p15 = sorted[max(0, (sorted.count * 15) / 100)]
                let p25 = sorted[max(0, (sorted.count * 25) / 100)]
                let p65 = sorted[max(0, (sorted.count * 65) / 100)]
                let p85 = sorted[min(sorted.count - 1, (sorted.count * 85) / 100)]
                if p85 <= (p15 * 1.28 + 0.0012) && p25 < 0.08 {
                    isStationaryNoise = true
                    stationaryP25 = p25
                    if p25 > idleNoiseFloorLevel {
                        idleNoiseFloorLevel = idleNoiseFloorLevel * 0.88 + p25 * 0.12
                    }
                }
                // 外放背景音乐存在强弱节拍起伏，使用 65 分位追踪主旋律/鼓点漏音基底，避免音乐波峰频繁冲破门槛误触发识别
                if musicOnSpeaker && state != .verifiedPass {
                    let targetMusicFloor = max(0.005, min(0.11, p65))
                    let alpha: Float = targetMusicFloor < musicNoiseFloorLevel ? 0.18 : 0.22
                    musicNoiseFloorLevel = musicNoiseFloorLevel * (1.0 - alpha) + targetMusicFloor * alpha
                }
            } else if musicOnSpeaker && state != .verifiedPass && gateLevel < musicNoiseFloorLevel * 1.6 {
                musicNoiseFloorLevel = max(0.005, min(0.11, musicNoiseFloorLevel * 0.82 + gateLevel * 0.18))
            }

            if state == .gatedIdle {
                let provisionalOnset = min(0.12, max(onsetNormThresholdIdle, idleNoiseFloorLevel * 1.45 + 0.002))
                if gateLevel >= idleNoiseFloorLevel && gateLevel < provisionalOnset {
                    let upAlpha: Float = noiseCalibrationChunks <= 16 ? 0.05 : 0.01
                    idleNoiseFloorLevel = idleNoiseFloorLevel * (1.0 - upAlpha) + gateLevel * upAlpha
                }
            }

            idleNoiseFloorLevel = max(0.0015, min(0.05, idleNoiseFloorLevel))
        }

        let musicOnsetFloor: Float = musicOnSpeaker ? min(0.16, musicNoiseFloorLevel * 1.65 + 0.008) : 0
        let musicSustainFloor: Float = musicOnSpeaker ? min(0.11, musicNoiseFloorLevel * 1.28 + 0.004) : 0
        let adaptiveIdleOnset = min(0.16, max(onsetNormThresholdIdle, idleNoiseFloorLevel * 1.45 + 0.002, musicOnsetFloor))
        let adaptiveIdleSustain = min(0.11, max(sustainNormThreshold, idleNoiseFloorLevel * 1.15 + 0.001, musicSustainFloor))

        // AI 播报期间按扬声器实时响度适度抬高起振门槛，拦截扬声器回声同时保留清晰机主打断
        let onsetThresh: Float = aiSpeaking
            ? max(onsetNormThresholdDuringPlayback, playLevel * 0.22)
            : adaptiveIdleOnset
        let sustainThresh: Float = aiSpeaking
            ? max(0.020, playLevel * 0.13)
            : adaptiveIdleSustain
        let isSpeechLike = KaldiFbankExtractor.isSpeechLike16k(samples16kNow)
        let isOnsetSpeech = gateLevel >= onsetThresh && isSpeechLike
        let isSustainedSpeech = gateLevel >= sustainThresh && (isSpeechLike || gateLevel >= onsetThresh * 1.4)
        let withinGrace = !aiSpeaking && (lastVerifiedTime > 0) && ((now - lastVerifiedTime) <= curGrace)

        switch state {
        case .gatedIdle:
            if isOnsetSpeech {
                onsetConsecutiveChunks += 1
            } else {
                onsetConsecutiveChunks = 0
            }
            // 防脉冲/关门/颠簸误唤醒：普通音量需连续 2 帧(60ms)人声起振，清晰近场强起振(>=2.2x门槛)立即第 1 帧进入
            let strongClearOnset = isOnsetSpeech && (gateLevel >= onsetThresh * 2.2)
            guard (onsetConsecutiveChunks >= 2) || strongClearOnset else {
                // 安静/瞬态噪声环境不发送给 server_vad，同时维护 180ms pre-roll 环形缓冲防吞句首音节
                preRollChunks.append(pcm16Chunk)
                if preRollChunks.count > maxPreRollChunks {
                    preRollChunks.removeFirst(preRollChunks.count - maxPreRollChunks)
                }
                return []
            }
            onsetConsecutiveChunks = 0
            state = .pendingVerify
            pendingStage = 0
            isInferenceInFlight = false
            inferenceDispatchedAt = 0
            pendingUtteranceEnded = false
            speechWindow16k.removeAll(keepingCapacity: true)
            pendingChunks.removeAll(keepingCapacity: true)
            readyBurstChunks.removeAll(keepingCapacity: true)
            trailingSilenceChunks = 0
            chunksSinceLastVerify = 0

            // 外放共存态：在人声候选起振第 1 帧(0ms)立即深压背景乐，确保后续 0.30~0.65s 声纹窗几乎无音乐串扰
            if musicOnSpeaker && !didSignalSpeechDuckInTurn {
                didSignalSpeechDuckInTurn = true
                let cb = onSpeechCandidateDetected
                DispatchQueue.main.async { cb?(true) }
            }

            // 预置前导静音与首字起点
            if !preRollChunks.isEmpty {
                pendingChunks.append(contentsOf: preRollChunks)
                preRollChunks.removeAll(keepingCapacity: true)
            }
            pendingChunks.append(pcm16Chunk)
            appendToSpeechWindow(samples16kNow)
            return []

        case .pendingVerify:
            if pendingChunks.count < maxPendingChunks {
                pendingChunks.append(pcm16Chunk)
            }
            // 仅将有效语音与极短 1 帧(30ms)清辅音间歇纳入声纹窗口，绝不把大段尾静音塞进声纹窗口
            if isSustainedSpeech || trailingSilenceChunks < 1 {
                appendToSpeechWindow(samples16kNow)
            }

            // 推理超时降级保护（> 650ms 未返回）：非播报且无公放音乐时 Fail-Open 放行；AI 播报或公放音乐时 Fail-Closed 拦截防音乐误放
            if isInferenceInFlight && inferenceDispatchedAt > 0 && (now - inferenceDispatchedAt) >= inferenceTimeoutSeconds {
                sessionGeneration &+= 1
                isInferenceInFlight = false
                inferenceDispatchedAt = 0
                if !aiSpeaking && !musicOnSpeaker {
                    state = .verifiedPass
                    chunksSinceLastVerify = 0
                    pendingUtteranceEnded = false
                    if !isSustainedSpeech {
                        // 保留当前已累计的尾静音计数，便于 server_vad 及时收敛
                        trailingSilenceChunks = min(trailingSilenceChunks, trailingSilencePassLimit - 4)
                    } else {
                        trailingSilenceChunks = 0
                    }
                    let burst = Self.mergeChunks(pendingChunks)
                    pendingChunks.removeAll(keepingCapacity: true)
                    return burst
                } else {
                    resetTurnLocked()
                    return []
                }
            }

            if isSustainedSpeech {
                trailingSilenceChunks = 0
                pendingUtteranceEnded = false
            } else {
                trailingSilenceChunks += 1
                // 短句说完（静音达 180ms）：立即安排终判或宽限期极短词快速放行；公放音乐态禁用免检短词放行，防止鼓点/哼鸣漏出“嗯”
                if trailingSilenceChunks >= 6 {
                    pendingUtteranceEnded = true
                    if !isInferenceInFlight {
                        if withinGrace && !aiSpeaking && !musicOnSpeaker && speechWindow16k.count >= 1800 && speechWindow16k.count < 2800 {
                            // 宽限期内极短确认词（约 110~175ms，如“对/好/嗯”），直接放行
                            lastVerifiedTime = now
                            state = .verifiedPass
                            chunksSinceLastVerify = 0
                            pendingUtteranceEnded = false
                            let burst = Self.mergeChunks(pendingChunks)
                            pendingChunks.removeAll(keepingCapacity: true)
                            return burst
                        } else if speechWindow16k.count >= 3200 {
                            dispatchAsyncVerifyLocked(
                                samples: speechWindow16k,
                                profile: prof,
                                baseThreshold: curThreshold,
                                withinGrace: withinGrace,
                                normLevel: normLevel,
                                reason: .shortUtteranceEnd,
                                duringPlayback: aiSpeaking,
                                musicCoexistence: musicOnSpeaker
                            )
                        } else {
                            resetTurnLocked()
                        }
                    } else if trailingSilenceChunks >= 28 {
                        // 兜底防异常悬挂（~840ms），正常会先被上方 450ms 超时保护接管
                        sessionGeneration &+= 1
                        resetTurnLocked()
                    }
                    return []
                }
            }

            // 标准两阶段级联验证：0.36s(T=36) 严格秒放行 / 灰区升 0.78s(T=80) 精准终判
            if !isInferenceInFlight {
                if pendingStage == 0 && speechWindow16k.count >= stage1Samples16k {
                    pendingStage = 1
                    dispatchAsyncVerifyLocked(
                        samples: Array(speechWindow16k.prefix(stage1Samples16k)),
                        profile: prof,
                        baseThreshold: curThreshold,
                        withinGrace: withinGrace,
                        normLevel: normLevel,
                        reason: .stage1Fast,
                        duringPlayback: aiSpeaking,
                        musicCoexistence: musicOnSpeaker
                    )
                } else if pendingStage == 1 && speechWindow16k.count >= stage2Samples16k {
                    pendingStage = 2
                    dispatchAsyncVerifyLocked(
                        samples: Array(speechWindow16k.suffix(stage2Samples16k)),
                        profile: prof,
                        baseThreshold: curThreshold,
                        withinGrace: withinGrace,
                        normLevel: normLevel,
                        reason: .stage2Confirm,
                        duringPlayback: aiSpeaking,
                        musicCoexistence: musicOnSpeaker
                    )
                }
            }
            return []

        case .verifiedPass:
            var out: [Data] = []
            if !readyBurstChunks.isEmpty {
                out.append(contentsOf: Self.mergeChunks(readyBurstChunks))
                readyBurstChunks.removeAll(keepingCapacity: true)
            }

            if isSustainedSpeech {
                trailingSilenceChunks = 0
                appendToSpeechWindow(samples16kNow)
                chunksSinceLastVerify += 1
                // 持续长句每 ~1.8s（60 切片）在后台 verifyQueue 轻量复核一次（T=80 预热桶）
                if chunksSinceLastVerify >= 60 && !isInferenceInFlight && speechWindow16k.count >= stage2Samples16k {
                    chunksSinceLastVerify = 0
                    dispatchAsyncVerifyLocked(
                        samples: Array(speechWindow16k.suffix(stage2Samples16k)),
                        profile: prof,
                        baseThreshold: curThreshold,
                        withinGrace: false,
                        normLevel: normLevel,
                        reason: .periodicPassRecheck
                    )
                }
                out.append(pcm16Chunk)
                return out
            } else {
                trailingSilenceChunks += 1
                if trailingSilenceChunks >= trailingSilencePassLimit {
                    // 尾静音已充分送达远端 server_vad，回到门禁待命态
                    resetTurnLocked()
                    return out
                }
                out.append(pcm16Chunk)
                return out
            }

        case .blockedOther:
            // 始终维护 180ms 句首环形缓冲，确保机主在他人/AI回声之后开口切回时首字不丢失
            preRollChunks.append(pcm16Chunk)
            if preRollChunks.count > maxPreRollChunks {
                preRollChunks.removeFirst(preRollChunks.count - maxPreRollChunks)
            }
            // 持续背景音乐下若能量已回落到起振门槛以下（仅剩背景乐而非人声），快速退出 .blockedOther 回到待命态，彻底打破死锁陷阱
            let blockedQuietNow = !isSustainedSpeech || (musicOnSpeaker && !aiSpeaking && !isOnsetSpeech)
            if blockedQuietNow {
                trailingSilenceChunks += 1
                if trailingSilenceChunks >= blockedSilenceResetLimit {
                    resetTurnLocked()
                }
                return []
            }
            // 若确认为持续 1.08s 极平坦稳态底噪，收敛底噪并静默退回待命态
            if !aiSpeaking && isStationaryNoise {
                if stationaryP25 > idleNoiseFloorLevel {
                    idleNoiseFloorLevel = min(0.08, idleNoiseFloorLevel * 0.70 + stationaryP25 * 0.30)
                }
                resetTurnLocked()
                return []
            }
            if musicOnSpeaker && !aiSpeaking && isOnsetSpeech && !didSignalSpeechDuckInTurn {
                // 拦截态下检测到机主新开口：立刻深压音乐并截断陈旧的纯音乐前导窗，确保下次复核只吃干净人声
                didSignalSpeechDuckInTurn = true
                if speechWindow16k.count > 2400 {
                    speechWindow16k.removeFirst(speechWindow16k.count - 2400)
                }
                let cb = onSpeechCandidateDetected
                DispatchQueue.main.async { cb?(true) }
            }
            trailingSilenceChunks = 0
            appendToSpeechWindow(samples16kNow)
            chunksSinceLastVerify += 1
            // 拦截态下每 ~180ms（6 切片）用最新 0.36s 干净尾部窗口快速复核，机主开口 ~380ms 即刻抢回（不再被前段他人 0.65s 尾窗拖慢）
            if chunksSinceLastVerify >= 6 && !isInferenceInFlight && speechWindow16k.count >= stage1Samples16k {
                chunksSinceLastVerify = 0
                dispatchAsyncVerifyLocked(
                    samples: Array(speechWindow16k.suffix(stage1Samples16k)),
                    profile: prof,
                    baseThreshold: curThreshold,
                    withinGrace: withinGrace,
                    normLevel: normLevel,
                    reason: .blockedSwitchCheck,
                    duringPlayback: aiSpeaking,
                    musicCoexistence: musicOnSpeaker
                )
            }
            return []
        }
    }

    private func dispatchAsyncVerifyLocked(
        samples: [Float],
        profile: VoiceprintProfile,
        baseThreshold: Float,
        withinGrace: Bool,
        normLevel: Float,
        reason: VerifyReason,
        duringPlayback: Bool = false,
        musicCoexistence: Bool = false
    ) {
        isInferenceInFlight = true
        inferenceDispatchedAt = CACurrentMediaTime()
        let gen = sessionGeneration
        let modelRef = self.model
        let wakeupRef = self.onAsyncWakeup

        verifyQueue.async { [weak self] in
            guard let self else { return }
            let cleanSamples: [Float]
            if reason == .shortUtteranceEnd || reason == .stage2Confirm {
                // 实时链路已做 65Hz 高通，仅切除低能量尾静音避免稀释句级 CMVN
                let stripped = KaldiFbankExtractor.stripSilence16k(samples, energyThreshold: 0.0025, applyHighPass: false)
                cleanSamples = stripped.count >= 3600 ? stripped : samples
            } else {
                cleanSamples = samples
            }
            let forcedMinBucket = (reason == .stage2Confirm || reason == .periodicPassRecheck)
                ? SpeakerCAMPPModel.mediumBucketFrames
                : 0
            let emb = modelRef.extractEmbedding(
                samples16k: cleanSamples,
                preferFixedBucket: true,
                minBucketFrames: forcedMinBucket
            )
            let metrics = modelRef.latestMetrics
            let detail = emb.map { SpeakerCAMPPModel.scoreEmbeddingDetail($0, against: profile) }

            let reasonLabel: String = {
                if duringPlayback && reason != .periodicPassRecheck {
                    return "播报回声/打断"
                }
                switch reason {
                case .stage1Fast: return "实时S1"
                case .stage2Confirm: return "实时S2"
                case .shortUtteranceEnd: return "短句"
                case .periodicPassRecheck: return "长句复核"
                case .blockedSwitchCheck: return "拦截恢复"
                }
            }()

            var shouldWakeup = false
            var notifyLog: VoiceprintCheckLog? = nil

            self.stateLock.lock()
            guard self.sessionGeneration == gen else {
                self.stateLock.unlock()
                return
            }
            self.isInferenceInFlight = false
            self.inferenceDispatchedAt = 0
            let now = CACurrentMediaTime()

            // ERes2NetV2 实测校准的非叠加级联阈值（默认基准 0.38）：
            // - Stage 1（0.40s T=40）：高置信才秒放（默认 0.43，宽限 0.39，音乐 0.41），灰区 [0.25, 0.43) 等 Stage 2；
            // - Stage 2 / 短句（0.80s T=80）：精准终判（默认 0.38，宽限/音乐最高单次补偿 0.04/0.03，绝不双倍叠加）；
            // - 拦截恢复（0.40s T=40）：严格略高于基准（默认 0.41）保证旁人混不进来，同时 180ms 频率让机主秒切回。
            let contextBonus: Float = {
                guard !duringPlayback && reason != .periodicPassRecheck else { return 0.0 }
                let graceB: Float = withinGrace ? 0.04 : 0.0
                let musicB: Float = musicCoexistence ? 0.03 : 0.0
                return max(graceB, musicB)
            }()
            let passThreshold: Float = {
                if duringPlayback {
                    return min(0.68, baseThreshold + 0.03)
                }
                switch reason {
                case .stage1Fast:
                    let s1Bonus: Float = withinGrace ? 0.04 : (musicCoexistence ? 0.02 : 0.0)
                    return min(0.66, max(0.32, baseThreshold + 0.05 - s1Bonus))
                case .stage2Confirm, .shortUtteranceEnd:
                    return max(0.28, baseThreshold - contextBonus)
                case .blockedSwitchCheck:
                    let recBonus: Float = musicCoexistence ? 0.02 : 0.0
                    return min(0.66, max(0.34, baseThreshold + 0.03 - recBonus))
                case .periodicPassRecheck:
                    return max(0.26, baseThreshold - 0.08)
                }
            }()

            switch reason {
            case .stage1Fast, .stage2Confirm, .shortUtteranceEnd:
                guard self.state == .pendingVerify else { break }
                if let d = detail {
                    let s = d.fused
                    if s >= passThreshold {
                        self.lastVerifiedTime = now
                        self.state = .verifiedPass
                        self.chunksSinceLastVerify = 0
                        let keepSilence = (reason == .shortUtteranceEnd || self.pendingUtteranceEnded)
                        self.pendingUtteranceEnded = false
                        if !keepSilence {
                            self.trailingSilenceChunks = 0
                        }
                        self.readyBurstChunks = self.pendingChunks
                        self.readyBurstNormLevel = normLevel
                        self.pendingChunks.removeAll(keepingCapacity: true)
                        shouldWakeup = !self.readyBurstChunks.isEmpty
                        notifyLog = VoiceprintCheckLog(
                            timestamp: Date(), source: reasonLabel, passed: true,
                            fusedScore: d.fused, centroidScore: d.centroid, maxTemplateScore: d.maxTemplate,
                            threshold: passThreshold, bucketFrames: metrics.lastBucketFrames, inferMs: metrics.lastInferenceMs
                        )
                    } else if reason == .stage1Fast && s >= max(0.18, passThreshold - 0.18) {
                        // Stage 1（0.36s）落在灰区：
                        // 若用户在推理期间已说完停顿（pendingUtteranceEnded），立刻用完整已累积窗口触发短句终判，绝不干等 Stage 2 挂死！
                        if self.pendingUtteranceEnded {
                            if self.speechWindow16k.count >= samples.count + 800 {
                                self.dispatchAsyncVerifyLocked(
                                    samples: self.speechWindow16k,
                                    profile: profile,
                                    baseThreshold: baseThreshold,
                                    withinGrace: withinGrace,
                                    normLevel: normLevel,
                                    reason: .shortUtteranceEnd,
                                    duringPlayback: duringPlayback,
                                    musicCoexistence: musicCoexistence
                                )
                            } else {
                                self.resetTurnLocked()
                                notifyLog = VoiceprintCheckLog(
                                    timestamp: Date(), source: reasonLabel, passed: false,
                                    fusedScore: d.fused, centroidScore: d.centroid, maxTemplateScore: d.maxTemplate,
                                    threshold: passThreshold, bucketFrames: metrics.lastBucketFrames, inferMs: metrics.lastInferenceMs
                                )
                            }
                        }
                        // 用户仍在继续说话：保留全部 pendingChunks 等 Stage 2（0.78s）终判
                        break
                    } else {
                        if reason == .shortUtteranceEnd || self.pendingUtteranceEnded {
                            self.resetTurnLocked()
                        } else {
                            self.state = .blockedOther
                            self.pendingChunks.removeAll(keepingCapacity: true)
                            self.trailingSilenceChunks = 0
                            self.chunksSinceLastVerify = 0
                        }
                        notifyLog = VoiceprintCheckLog(
                            timestamp: Date(), source: reasonLabel, passed: false,
                            fusedScore: d.fused, centroidScore: d.centroid, maxTemplateScore: d.maxTemplate,
                            threshold: passThreshold, bucketFrames: metrics.lastBucketFrames, inferMs: metrics.lastInferenceMs
                        )
                    }
                } else {
                    // 纯音乐/低频噪声或无效短帧无法提取声纹时，播报态或公放音乐态严禁 Fail-Open 放行
                    if duringPlayback || musicCoexistence {
                        self.resetTurnLocked()
                    } else {
                        self.state = .verifiedPass
                        self.pendingUtteranceEnded = false
                        self.readyBurstChunks = self.pendingChunks
                        self.readyBurstNormLevel = normLevel
                        self.pendingChunks.removeAll(keepingCapacity: true)
                        shouldWakeup = !self.readyBurstChunks.isEmpty
                    }
                }

            case .periodicPassRecheck:
                guard self.state == .verifiedPass, let d = detail else { break }
                let ok = d.fused >= passThreshold
                if ok {
                    self.lastVerifiedTime = now
                } else {
                    self.state = .blockedOther
                    self.readyBurstChunks.removeAll(keepingCapacity: true)
                    self.trimSpeechWindow(maxSamples: 6400)
                }
                notifyLog = VoiceprintCheckLog(
                    timestamp: Date(), source: reasonLabel, passed: ok,
                    fusedScore: d.fused, centroidScore: d.centroid, maxTemplateScore: d.maxTemplate,
                    threshold: passThreshold, bucketFrames: metrics.lastBucketFrames, inferMs: metrics.lastInferenceMs
                )

            case .blockedSwitchCheck:
                guard self.state == .blockedOther, let d = detail else { break }
                let ok = d.fused >= passThreshold
                if ok {
                    self.lastVerifiedTime = now
                    self.state = .verifiedPass
                    self.trailingSilenceChunks = 0
                    self.chunksSinceLastVerify = 0
                    if !self.preRollChunks.isEmpty {
                        self.readyBurstChunks = self.preRollChunks
                        self.readyBurstNormLevel = normLevel
                        self.preRollChunks.removeAll(keepingCapacity: true)
                        shouldWakeup = true
                    }
                }
                notifyLog = VoiceprintCheckLog(
                    timestamp: Date(), source: reasonLabel, passed: ok,
                    fusedScore: d.fused, centroidScore: d.centroid, maxTemplateScore: d.maxTemplate,
                    threshold: passThreshold, bucketFrames: metrics.lastBucketFrames, inferMs: metrics.lastInferenceMs
                )
            }
            self.stateLock.unlock()

            if shouldWakeup {
                wakeupRef?()
            }
            if let log = notifyLog {
                self.onVerificationEvent?(log, metrics)
            }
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
    @Published private(set) var inferenceMetrics = SpeakerInferenceMetrics()

    // 实时通话门禁运行态反馈
    @Published private(set) var lastRealtimeScore: Float? = nil
    @Published private(set) var lastRealtimePassed: Bool = true
    @Published private(set) var filteredNonOwnerCount: Int = 0
    @Published private(set) var lastFilteredAt: Date? = nil
    /// 拦截瞬态提醒（3.5s 后自动收起，避免顶部栏长期挂着告警条）
    @Published private(set) var showTransientFilteredAlert: Bool = false
    /// 最近 6 次实时/现场验证诊断日志（便于真机一眼看清质心/模板分与阈值）
    @Published private(set) var recentCheckLogs: [VoiceprintCheckLog] = []
    private var filteredAlertClearTask: Task<Void, Never>?

    // 声纹注册 / 现场测试 / 敏感功能门禁录音声态
    @Published private(set) var isRecordingEnrollment: Bool = false
    @Published private(set) var activePhraseIndex: Int? = nil
    @Published private(set) var isRecordingLiveTest: Bool = false
    @Published private(set) var isRecordingGateVerify: Bool = false
    @Published private(set) var isProcessingEmbedding: Bool = false
    @Published private(set) var recordingLevel: CGFloat = 0
    @Published private(set) var recordingElapsedSeconds: Double = 0
    @Published private(set) var draftTemplates: [Int: VoiceprintTemplate] = [:]
    @Published private(set) var enrollmentStatusMessage: String? = nil
    @Published private(set) var liveTestResult: (passed: Bool, score: Float, message: String)? = nil

    // 敏感功能与唤醒声纹门禁状态
    @Published private(set) var sensitiveGateRequest: SensitiveAccessGateRequest? = nil
    @Published private(set) var lastSensitiveVerifiedAt: Date? = nil
    @Published private(set) var gateVerifyResult: (passed: Bool, score: Float, message: String)? = nil
    @Published private(set) var gateFailureCount: Int = 0
    private var wakeVerificationArmed: Bool = false
    private var activeRecordingAutoStopSeconds: Double = 8.0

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

    /// 旧版模型（CAM++ v1~v3）模板与新版 ERes2NetV2（v4）向量空间不兼容，升级后自动安全暂关门禁并提示重录
    var isLegacyProfileVersion: Bool {
        guard let p = profile, p.isValid else { return false }
        return !p.isModelCompatible
    }

    var isPreFarFieldProfileVersion: Bool {
        false
    }

    var isEnrolled: Bool {
        profile?.isModelCompatible == true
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
           var decoded = try? JSONDecoder().decode(SpeakerVerificationConfig.self, from: data) {
            // 自动迁移旧版配置：v1/v2 偏高阈值 -> 0.36，v3 偏短宽限期(6s) -> 12s
            var migrated = false
            if (decoded.schemaVersion ?? 1) < 3 {
                if decoded.threshold > 0.38 {
                    decoded.threshold = 0.36
                }
                decoded.schemaVersion = 3
                migrated = true
            }
            if (decoded.schemaVersion ?? 3) < 4 {
                if decoded.graceWindowSeconds < 10.0 {
                    decoded.graceWindowSeconds = 12.0
                }
                decoded.schemaVersion = 4
                migrated = true
            }
            if (decoded.schemaVersion ?? 4) < 5 {
                decoded.schemaVersion = 5
                migrated = true
            }
            if (decoded.schemaVersion ?? 5) < 6 {
                // 升级至 ERes2NetV2：若仍为旧版 CAM++ 默认阈值 0.36，同步校准至 ERes2NetV2 默认 0.38
                if abs(decoded.threshold - 0.36) < 0.005 {
                    decoded.threshold = 0.38
                }
                decoded.schemaVersion = 6
                migrated = true
            }
            self.config = decoded
            if migrated, let encoded = try? JSONEncoder().encode(decoded) {
                UserDefaults.standard.set(encoded, forKey: Self.configDefaultsKey)
            }
        } else {
            self.config = SpeakerVerificationConfig()
        }

        if let jsonStr = KeychainStore.load(account: Self.profileKeychainAccount),
           let data = jsonStr.data(using: .utf8),
           let saved = try? JSONDecoder().decode(VoiceprintProfile.self, from: data),
           saved.isValid {
            self.profile = saved
        }

        // 若无已注册声纹，或本地仅有旧版 CAM++（不兼容 ERes2NetV2）模板，自动关闭开关避免误锁机主
        if (self.profile == nil || self.profile?.isModelCompatible != true) && self.config.enabled {
            self.config.enabled = false
            if let encoded = try? JSONEncoder().encode(self.config) {
                UserDefaults.standard.set(encoded, forKey: Self.configDefaultsKey)
            }
        }

        self.realtimeGate.onVerificationEvent = { [weak self] log, metrics in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.lastRealtimeScore = log.fusedScore
                self.lastRealtimePassed = log.passed
                self.inferenceMetrics = metrics
                self.isModelReady = true
                self.appendCheckLog(log)
                if !log.passed {
                    self.filteredNonOwnerCount += 1
                    self.lastFilteredAt = Date()
                    // 若是 AI 播报期间被门禁静默拦下的扬声器回声，写入诊断日志即可，避免顶部频繁闪橙色误导用户
                    if !log.source.contains("播报回声") {
                        self.showTransientFilteredAlert = true
                        self.filteredAlertClearTask?.cancel()
                        self.filteredAlertClearTask = Task { @MainActor [weak self] in
                            try? await Task.sleep(nanoseconds: 3_500_000_000)
                            guard !Task.isCancelled else { return }
                            self?.showTransientFilteredAlert = false
                        }
                    }
                } else {
                    self.filteredAlertClearTask?.cancel()
                    self.showTransientFilteredAlert = false
                }
            }
        }

        syncGateConfiguration()
    }

    private func appendCheckLog(_ log: VoiceprintCheckLog) {
        recentCheckLogs.insert(log, at: 0)
        if recentCheckLogs.count > 6 {
            recentCheckLogs.removeLast(recentCheckLogs.count - 6)
        }
    }

    func preloadModelInBackground(priority: TaskPriority = .userInitiated) {
        let engine = self.inferenceEngine
        Task.detached(priority: priority) { [weak self] in
            let ok = engine.preloadAndWarmup()
            let err = engine.lastLoadError
            let m = engine.latestMetrics
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.isModelReady = ok
                self.modelLoadError = err
                self.inferenceMetrics = m
            }
        }
    }

    func resetRealtimeStats() {
        filteredAlertClearTask?.cancel()
        filteredAlertClearTask = nil
        showTransientFilteredAlert = false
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
        config.threshold = min(0.75, max(0.20, value))
    }

    func setProtectSensitiveAccess(_ on: Bool) {
        config.protectSensitiveAccess = on
    }

    func setRequireVerificationOnWake(_ on: Bool) {
        config.requireVerificationOnWake = on
    }

    /// 敏感功能当前是否处于已授权信任窗口内（主动验证通过 5 分钟内，或刚在实时通话中通过声纹认证）
    var isSensitiveAccessTrusted: Bool {
        if let verifiedAt = lastSensitiveVerifiedAt,
           Date().timeIntervalSince(verifiedAt) <= max(30, config.sensitiveAccessTrustSeconds) {
            return true
        }
        if RealtimeVoiceManager.shared.isCallOngoing && realtimeGate.hasRecentOwnerVerification(within: 30.0) {
            return true
        }
        return false
    }

    /// 切入后台时立即清空敏感访问信任窗；若开启了唤醒声纹验证，则布防待下次回到前台触发
    func handleAppEnteredBackground() {
        lastSensitiveVerifiedAt = nil
        if isRecordingGateVerify {
            cancelRecording()
        }
        if isEffectivelyActive && config.requireVerificationOnWake {
            wakeVerificationArmed = true
        }
    }

    /// App 回到前台唤醒时：若已布防唤醒声纹验证且未被生物识别应用锁覆盖，则弹出全屏声纹门禁
    func triggerWakeVerificationIfNeeded(isAppLockActive: Bool) {
        guard wakeVerificationArmed else { return }
        wakeVerificationArmed = false
        guard isEffectivelyActive, config.requireVerificationOnWake, !isAppLockActive else { return }
        guard sensitiveGateRequest == nil else { return }
        gateVerifyResult = nil
        gateFailureCount = 0
        preloadModelInBackground(priority: .userInitiated)
        sensitiveGateRequest = SensitiveAccessGateRequest(target: .appWake) {}
    }

    /// 敏感功能统一声纹门禁入口：
    /// - 未启用声纹门禁或未开启敏感功能保护时直接放行；
    /// - 处于信任窗口内（或实时通话刚验明机主）直接放行；
    /// - 否则弹出机主声纹验证层（验证失败可重试或使用 Face ID / Touch ID / 设备密码备用验证）。
    func requestSensitiveAccess(
        target: SensitiveAccessTarget,
        onAuthorized: @escaping @MainActor () -> Void
    ) {
        guard isEffectivelyActive, config.protectSensitiveAccess else {
            onAuthorized()
            return
        }
        if isSensitiveAccessTrusted {
            onAuthorized()
            return
        }
        gateVerifyResult = nil
        gateFailureCount = 0
        preloadModelInBackground(priority: .userInitiated)
        sensitiveGateRequest = SensitiveAccessGateRequest(target: target, onAuthorized: onAuthorized)
    }

    func startGateVerifyRecording() async {
        guard isEnrolled else {
            gateVerifyResult = (false, 0, "未找到已保存的机主声纹，请使用备用验证")
            return
        }
        cancelRecording()
        gateVerifyResult = nil

        let granted = await requestMicPermission()
        guard granted else {
            gateVerifyResult = (false, 0, "未授予麦克风权限，请使用下方备用验证")
            return
        }
        if RealtimeVoiceManager.shared.isCallOngoing {
            gateVerifyResult = (false, 0, "实时语音通话进行中，请直接点击下方备用验证（不中断通话）")
            return
        }
        SpeechManager.shared.stopSpeaking()
        SpeechManager.shared.cancelRecording()

        isRecordingGateVerify = true
        isRecordingLiveTest = false
        isRecordingEnrollment = false
        activePhraseIndex = nil
        startCaptureEngine(autoStopSeconds: 3.5)
    }

    func stopGateVerifyAndEvaluate() {
        guard isRecordingGateVerify else { return }
        let expectedRequestId = sensitiveGateRequest?.id
        let raw16k = stopCaptureEngine()
        isRecordingGateVerify = false
        guard let expectedRequestId, sensitiveGateRequest?.id == expectedRequestId else { return }
        guard let prof = profile, prof.isModelCompatible else {
            gateVerifyResult = (false, 0, "未找到兼容新版 ERes2NetV2 的机主声纹，请使用备用验证并重录声纹")
            return
        }
        let thresh = Float(config.threshold)
        isProcessingEmbedding = true
        let engine = self.inferenceEngine

        Task.detached(priority: .userInitiated) { [weak self] in
            let hp = KaldiFbankExtractor.highPass65Hz16k(raw16k)
            let voiced = KaldiFbankExtractor.stripSilence16k(hp, energyThreshold: 0.0025, applyHighPass: false)
            let targetSamples = voiced.count >= 4800 ? voiced : hp
            guard targetSamples.count >= 4000,
                  let emb = engine.extractEmbedding(samples16k: targetSamples) else {
                await MainActor.run { [weak self] in
                    guard let self else { return }
                    self.isProcessingEmbedding = false
                    guard self.sensitiveGateRequest?.id == expectedRequestId else { return }
                    self.gateFailureCount += 1
                    self.gateVerifyResult = (false, 0, "未捕获到足够清晰人声，请靠近麦克风重试或使用备用验证")
                    UINotificationFeedbackGenerator().notificationOccurred(.warning)
                }
                return
            }
            let detail = SpeakerCAMPPModel.scoreEmbeddingDetail(emb, against: prof)
            let score = detail.fused
            let passed = score >= thresh
            let metrics = engine.latestMetrics
            let checkLog = VoiceprintCheckLog(
                timestamp: Date(), source: "敏感门禁", passed: passed,
                fusedScore: detail.fused, centroidScore: detail.centroid, maxTemplateScore: detail.maxTemplate,
                threshold: thresh, bucketFrames: metrics.lastBucketFrames, inferMs: metrics.lastInferenceMs
            )
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.isProcessingEmbedding = false
                self.inferenceMetrics = metrics
                self.appendCheckLog(checkLog)
                guard self.sensitiveGateRequest?.id == expectedRequestId else { return }
                if passed {
                    self.lastSensitiveVerifiedAt = Date()
                    self.gateVerifyResult = (
                        true,
                        score,
                        String(format: "声纹验证通过（相似度 %.2f ≥ %.2f）", score, thresh)
                    )
                    UINotificationFeedbackGenerator().notificationOccurred(.success)
                    Task { @MainActor [weak self] in
                        try? await Task.sleep(nanoseconds: 260_000_000)
                        guard let self, self.sensitiveGateRequest?.id == expectedRequestId else { return }
                        self.completeSensitiveGateAuthorization(expectedRequestId: expectedRequestId)
                    }
                } else {
                    self.gateFailureCount += 1
                    self.gateVerifyResult = (
                        false,
                        score,
                        String(format: "声纹不匹配（相似度 %.2f < %.2f），已拒绝访问，可重试或使用备用验证", score, thresh)
                    )
                    UINotificationFeedbackGenerator().notificationOccurred(.error)
                }
            }
        }
    }

    func verifySensitiveGateWithFallback() async -> Bool {
        guard let req = sensitiveGateRequest else { return false }
        let expectedRequestId = req.id
        if isRecordingGateVerify {
            cancelRecording()
        }
        let reason = req.target.isBlockingWake
            ? "验证机主身份以唤醒 Antigravity"
            : "验证机主身份以访问「\(req.target.displayName)」"
        let res = await AppLockManager.shared.authenticateFallback(reason: reason)
        guard sensitiveGateRequest?.id == expectedRequestId else { return false }
        if res.ok {
            lastSensitiveVerifiedAt = Date()
            gateVerifyResult = (true, 1.0, "备用验证已通过")
            UINotificationFeedbackGenerator().notificationOccurred(.success)
            completeSensitiveGateAuthorization(expectedRequestId: expectedRequestId)
            return true
        } else {
            gateFailureCount += 1
            gateVerifyResult = (false, 0, res.error ?? "备用验证未通过，已拒绝访问")
            UINotificationFeedbackGenerator().notificationOccurred(.error)
            return false
        }
    }

    private func completeSensitiveGateAuthorization(expectedRequestId: UUID? = nil) {
        guard let req = sensitiveGateRequest else { return }
        if let expectedRequestId, req.id != expectedRequestId { return }
        sensitiveGateRequest = nil
        gateVerifyResult = nil
        gateFailureCount = 0
        // 先同步关闭顶层门禁窗口归还主窗口焦点，再执行目标页跳转，避免底层 .sheet 与顶层窗口抢焦点
        GlobalOverlayWindowManager.shared.updateVoiceprintGate(
            speakerVerify: self,
            appLock: AppLockManager.shared,
            visible: false
        )
        req.onAuthorized()
    }

    func cancelSensitiveGate() {
        guard let req = sensitiveGateRequest, !req.target.isBlockingWake else { return }
        if isRecordingGateVerify {
            cancelRecording()
        }
        sensitiveGateRequest = nil
        gateVerifyResult = nil
        gateFailureCount = 0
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

        // 若实时语音通话进行中（含悬浮最小化），绝不静默挂断破坏通话，改为清晰互斥提示
        guard !RealtimeVoiceManager.shared.isCallOngoing else {
            enrollmentStatusMessage = "实时语音通话进行中，请先挂断后再录制声纹"
            return
        }

        // 先停止普通听写/朗读音频占用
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

            let metrics = engine.latestMetrics
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.isProcessingEmbedding = false
                self.isModelReady = true
                self.inferenceMetrics = metrics
                // 一致性体检：若与已有模板差异过大，仍录入但提示可能不是同一人或噪声过高
                var consistencyNote = ""
                if !self.draftTemplates.isEmpty {
                    let sims = self.draftTemplates.values
                        .filter { $0.phraseIndex != phrase.id }
                        .map { SpeakerCAMPPModel.cosineSimilarity(emb, $0.embedding) }
                    if let minSim = sims.min(), minSim < 0.35 {
                        consistencyNote = "（与已录短语差异较大 \(String(format: "%.2f", minSim))，建议在安静环境下重录）"
                    }
                }
                self.draftTemplates[phrase.id] = tpl
                self.enrollmentStatusMessage = "第 \(phrase.id + 1) 句录入成功（有效人声 \(String(format: "%.1f", voicedSec)) 秒）\(consistencyNote)"
                UINotificationFeedbackGenerator().notificationOccurred(.success)
            }
        }
    }

    /// 合并多模板并按「有效时长 × 类内一致性」质量加权计算 L2 归一化质心向量，自动抑制单句噪声/离群录音污染，安全写入 Keychain
    @discardableResult
    func saveDraftEnrollment(enableAfterSave: Bool = true) -> Bool {
        let sortedTemplates = draftTemplates.values.sorted { $0.phraseIndex < $1.phraseIndex }
        guard sortedTemplates.count >= 3 else {
            enrollmentStatusMessage = "请至少完成 3 句声纹录入后再保存"
            return false
        }
        let dim = SpeakerCAMPPModel.embeddingDim
        var rawSum = [Float](repeating: 0, count: dim)
        for tpl in sortedTemplates {
            guard tpl.embedding.count == dim else { continue }
            for i in 0..<dim { rawSum[i] += tpl.embedding[i] }
        }
        guard let initialCentroid = SpeakerCAMPPModel.l2Normalize(rawSum) else {
            enrollmentStatusMessage = "声纹质心归一化失败，请重新录制"
            return false
        }
        // 二次质量加权质心：高一致性长句赋予更高权重，自动弱化单条低质量/背景噪声录音对质心的拉偏
        var weightedSum = [Float](repeating: 0, count: dim)
        for tpl in sortedTemplates {
            guard tpl.embedding.count == dim else { continue }
            let consistency = max(0.35, min(1.0, SpeakerCAMPPModel.cosineSimilarity(tpl.embedding, initialCentroid)))
            let durWeight = Float(min(1.30, max(0.75, sqrt(max(0.5, tpl.durationSeconds) / 2.5))))
            let w = consistency * consistency * durWeight
            for i in 0..<dim {
                weightedSum[i] += tpl.embedding[i] * w
            }
        }
        guard let centroid = SpeakerCAMPPModel.l2Normalize(weightedSum) else {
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
        // 刚完成机主本人多句注册并保存时同步授予当次信任窗，避免退出设置立刻被二次拦截
        self.lastSensitiveVerifiedAt = Date()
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
        guard !RealtimeVoiceManager.shared.isCallOngoing else {
            liveTestResult = (false, 0, "实时语音通话进行中，请先挂断后再测试声纹")
            return
        }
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
        guard let prof = profile, prof.isModelCompatible else {
            liveTestResult = (false, 0, "请先使用新版 ERes2NetV2 模型重新录制并保存声纹")
            return
        }
        let thresh = Float(config.threshold)
        isProcessingEmbedding = true
        let engine = self.inferenceEngine

        Task.detached(priority: .userInitiated) { [weak self] in
            let hp = KaldiFbankExtractor.highPass65Hz16k(raw16k)
            let voiced = KaldiFbankExtractor.stripSilence16k(hp, applyHighPass: false)
            let targetSamples = voiced.count >= 7680 ? voiced : hp
            guard targetSamples.count >= 6400,
                  let emb = engine.extractEmbedding(samples16k: targetSamples) else {
                await MainActor.run { [weak self] in
                    guard let self else { return }
                    self.isProcessingEmbedding = false
                    self.liveTestResult = (false, 0, "语音过短或模型未就绪，请说话 1~2 秒后再试")
                }
                return
            }
            let detail = SpeakerCAMPPModel.scoreEmbeddingDetail(emb, against: prof)
            let score = detail.fused
            let passed = score >= thresh
            let voicedSec = Double(targetSamples.count) / KaldiFbankExtractor.targetSampleRate
            let metrics = engine.latestMetrics
            let msg = passed
                ? String(format: "验证通过（机主）· 综合 %.2f ≥ %.2f（质心 %.2f / 模板 %.2f · %.1fs · %.0fms）",
                         score, thresh, detail.centroid, detail.maxTemplate, voicedSec, metrics.lastInferenceMs)
                : String(format: "已拦截（非机主）· 综合 %.2f < %.2f（质心 %.2f / 模板 %.2f · %.1fs · %.0fms）",
                         score, thresh, detail.centroid, detail.maxTemplate, voicedSec, metrics.lastInferenceMs)
            let checkLog = VoiceprintCheckLog(
                timestamp: Date(), source: "现场测试", passed: passed,
                fusedScore: detail.fused, centroidScore: detail.centroid, maxTemplateScore: detail.maxTemplate,
                threshold: thresh, bucketFrames: metrics.lastBucketFrames, inferMs: metrics.lastInferenceMs
            )
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.isProcessingEmbedding = false
                self.inferenceMetrics = metrics
                self.liveTestResult = (passed, score, msg)
                self.appendCheckLog(checkLog)
                UINotificationFeedbackGenerator().notificationOccurred(passed ? .success : .warning)
            }
        }
    }

    func cancelRecording() {
        _ = stopCaptureEngine()
        isRecordingEnrollment = false
        isRecordingLiveTest = false
        isRecordingGateVerify = false
        activePhraseIndex = nil
    }

    private final class TapResampler16k: @unchecked Sendable {
        private let lock = NSLock()
        private let targetFmt: AVAudioFormat
        private var converter: AVAudioConverter?

        init?() {
            guard let fmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16000, channels: 1, interleaved: false) else {
                return nil
            }
            self.targetFmt = fmt
        }

        func convertMono(_ mono: [Float], sourceSampleRate: Double) -> [Float] {
            guard !mono.isEmpty, sourceSampleRate > 0 else { return [] }
            if abs(sourceSampleRate - 16000.0) < 1.0 { return mono }
            lock.lock()
            defer { lock.unlock() }
            guard let srcFmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sourceSampleRate, channels: 1, interleaved: false),
                  let inBuf = AVAudioPCMBuffer(pcmFormat: srcFmt, frameCapacity: AVAudioFrameCount(mono.count)) else {
                return KaldiFbankExtractor.resampleFloatTo16k(mono, sourceSampleRate: sourceSampleRate)
            }
            inBuf.frameLength = AVAudioFrameCount(mono.count)
            if let dst = inBuf.floatChannelData?[0] {
                mono.withUnsafeBufferPointer { buf in
                    if let base = buf.baseAddress {
                        memcpy(dst, base, mono.count * MemoryLayout<Float>.size)
                    }
                }
            }
            if converter == nil || abs(converter!.inputFormat.sampleRate - sourceSampleRate) > 1.0 {
                converter = AVAudioConverter(from: srcFmt, to: targetFmt)
            }
            guard let conv = converter else {
                return KaldiFbankExtractor.resampleFloatTo16k(mono, sourceSampleRate: sourceSampleRate)
            }
            let outCap = AVAudioFrameCount(ceil(Double(mono.count) * (16000.0 / sourceSampleRate))) + 32
            guard let outBuf = AVAudioPCMBuffer(pcmFormat: targetFmt, frameCapacity: outCap) else {
                return KaldiFbankExtractor.resampleFloatTo16k(mono, sourceSampleRate: sourceSampleRate)
            }
            var consumed = false
            var err: NSError?
            let status = conv.convert(to: outBuf, error: &err) { _, outStatus in
                if consumed {
                    outStatus.pointee = .noDataNow
                    return nil
                }
                consumed = true
                outStatus.pointee = .haveData
                return inBuf
            }
            guard status != .error, err == nil, outBuf.frameLength > 0,
                  let outPtr = outBuf.floatChannelData?[0] else {
                return KaldiFbankExtractor.resampleFloatTo16k(mono, sourceSampleRate: sourceSampleRate)
            }
            return Array(UnsafeBufferPointer(start: outPtr, count: Int(outBuf.frameLength)))
        }
    }

    // MARK: - 底层注册采集引擎（.voiceChat + AVAudioConverter 多相抗混叠降采样，避免无输出节点 VPIO 异常）

    private func startCaptureEngine(autoStopSeconds: Double = 8.0) {
        captureBuffer.reset()
        recordingElapsedSeconds = 0
        recordingLevel = 0
        recordingStartedAt = Date()
        activeRecordingAutoStopSeconds = autoStopSeconds

        MusicPlayerManager.shared.beginVoiceActivity(.voiceprintGate)
        do {
            let session = AVAudioSession.sharedInstance()
            let hasA2DPOrCarOut = session.currentRoute.outputs.contains {
                $0.portType == .bluetoothA2DP || $0.portType == .carAudio || $0.portType == .airPlay
            }
            try? session.overrideOutputAudioPort(.none)
            if hasA2DPOrCarOut {
                // 车载蓝牙 / A2DP 活跃时采用 .default + .allowBluetoothA2DP，避免 .videoChat 把车载音频踢回手机扬声器
                try session.setCategory(.playAndRecord, mode: .default, options: [.allowBluetoothA2DP, .allowAirPlay, .mixWithOthers, .duckOthers])
            } else {
                // 使用 .videoChat 模式对齐实时语音外放免提远场麦克风频响，同时不开启无输出节点的 VPIO 避免 iOS 18 静默丢帧；附加 .mixWithOthers 防止杀断音乐流
                try session.setCategory(.playAndRecord, mode: .videoChat, options: [.allowBluetooth, .defaultToSpeaker, .mixWithOthers, .duckOthers])
            }
            try? session.setPreferredSampleRate(48000)
            try session.setActive(true, options: .notifyOthersOnDeactivation)
            MusicPlayerManager.shared.notifyVoiceAudioSessionActivated(.voiceprintGate)
            // 清理可能残留的内置麦强制绑定，确保注册/门禁验证顺畅适配蓝牙耳机与系统默认路由
            try? session.setPreferredInput(nil)
            if session.isInputGainSettable {
                try? session.setInputGain(1.0)
            }

            let engine = AVAudioEngine()
            let inputNode = engine.inputNode
            let hwFormat = inputNode.outputFormat(forBus: 0)
            guard hwFormat.sampleRate > 0, hwFormat.channelCount > 0 else {
                let wasGateVerify = isRecordingGateVerify
                enrollmentStatusMessage = "麦克风输入暂不可用，请重试"
                isRecordingEnrollment = false
                isRecordingLiveTest = false
                isRecordingGateVerify = false
                activePhraseIndex = nil
                if wasGateVerify {
                    gateFailureCount += 1
                    gateVerifyResult = (false, 0, "麦克风输入暂不可用，请重试或使用下方备用验证")
                    UINotificationFeedbackGenerator().notificationOccurred(.warning)
                }
                return
            }

            let bufferBox = self.captureBuffer
            let resampler = TapResampler16k()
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
                } else if let int32Data = buffer.int32ChannelData {
                    let src = int32Data[0]
                    let stride = (buffer.format.isInterleaved && chCount > 1) ? chCount : 1
                    let denom: Float = 2147483648.0
                    for i in 0..<frames { mono[i] = Float(src[i * stride]) / denom }
                } else {
                    return
                }

                var rms: Float = 0
                vDSP_rmsqv(mono, 1, &rms, vDSP_Length(frames))
                let normLvl = CGFloat(min(1.0, max(0.0, rms * 5.0)))
                let resampled = resampler?.convertMono(mono, sourceSampleRate: sr)
                    ?? KaldiFbankExtractor.resampleFloatTo16k(mono, sourceSampleRate: sr)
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
                    // 达到单次录音上限自动结束并立刻提取验证
                    if elapsed >= self.activeRecordingAutoStopSeconds {
                        if self.isRecordingEnrollment {
                            self.stopPhraseRecordingAndExtract()
                        } else if self.isRecordingLiveTest {
                            self.stopLiveTestAndVerify()
                        } else if self.isRecordingGateVerify {
                            self.stopGateVerifyAndEvaluate()
                        }
                    }
                }
            }
        } catch {
            let wasGateVerify = isRecordingGateVerify
            enrollmentStatusMessage = "启动录音失败：\(error.localizedDescription)"
            isRecordingEnrollment = false
            isRecordingLiveTest = false
            isRecordingGateVerify = false
            activePhraseIndex = nil
            if wasGateVerify {
                gateFailureCount += 1
                gateVerifyResult = (false, 0, "启动声纹录音失败（\(error.localizedDescription)），请重试或使用下方备用验证")
                UINotificationFeedbackGenerator().notificationOccurred(.warning)
            }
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
            let session = AVAudioSession.sharedInstance()
            try? session.overrideOutputAudioPort(.none)
            try? session.setPreferredInput(nil)
            if !RealtimeVoiceManager.shared.phase.isActiveSession
                && !MusicPlayerManager.shared.isAudioSessionNeeded {
                try? session.setActive(false, options: .notifyOthersOnDeactivation)
            }
        }
        MusicPlayerManager.shared.endVoiceActivity(.voiceprintGate)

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
