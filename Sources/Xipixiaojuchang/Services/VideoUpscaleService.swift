@preconcurrency import AVFoundation
import CoreML
import CoreVideo
import Foundation

/// 原生 CoreML 视频 2× 超分服务（内置 `2xLiveActionV1_SPAN` 融合 FP16 模型）。
///
/// 全程使用 macOS 原生 `AVFoundation + CoreML（ANE/GPU）+ VideoToolbox`：
/// - 零 Python / 外部依赖，模型编译体仅 ~868 KB，推理完即释放，平时零内存占用；
/// - 完整保留原视频帧率、旋转方向、色彩空间/传输曲线（含 `IEC_sRGB`，防止 QuickTime 发灰）与原音轨无损直通；
/// - 输出默认采用极致高码率 H.264（约 0.21 bit/px，480P→960P@24fps 约 8 Mbps），适合再进剪映二次导出。
enum VideoUpscaleService {
    static let modelResourceName = "2xLiveActionV1_SPAN_flex_img"
    static let minInputDimension = 64
    static let maxInputDimension = 1920
    static let scaleFactor = 2

    struct Result: Sendable, Equatable {
        let outputURL: URL
        let inputWidth: Int
        let inputHeight: Int
        let outputWidth: Int
        let outputHeight: Int
        let frameCount: Int
        let elapsedSeconds: Double
    }

    enum Failure: LocalizedError, Equatable {
        case modelNotFound
        case sourceMissing
        case noVideoTrack
        case unsupportedResolution(width: Int, height: Int)
        case cancelled
        case processingFailed(String)

        var errorDescription: String? {
            switch self {
            case .modelNotFound:
                return "找不到内置超分模型，请重新安装应用"
            case .sourceMissing:
                return "找不到原视频文件"
            case .noVideoTrack:
                return "视频中不包含可读取的画面轨道"
            case .unsupportedResolution(let w, let h):
                return "当前视频分辨率（\(w)×\(h)）超出 2× 超分支持范围（\(minInputDimension)–\(maxInputDimension)）"
            case .cancelled:
                return "已取消超分"
            case .processingFailed(let reason):
                return reason
            }
        }
    }

    /// 查找内置编译模型 `.mlmodelc`：先找 `.app/Contents/Resources/Models/`，开发测试回退到仓库 `Resources/Models/`。
    static func locateModelURL() -> URL? {
        let fm = FileManager.default
        if let bundled = Bundle.main.url(forResource: modelResourceName, withExtension: "mlmodelc", subdirectory: "Models"),
           fm.fileExists(atPath: bundled.path) {
            return bundled
        }
        if let flat = Bundle.main.url(forResource: modelResourceName, withExtension: "mlmodelc"),
           fm.fileExists(atPath: flat.path) {
            return flat
        }
        // 开发 / `swift test` 回退：沿源码路径向上找仓库根目录的 `Resources/Models/`
        var dir = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        for _ in 0..<8 {
            let candidate = dir.appendingPathComponent("Resources/Models/\(modelResourceName).mlmodelc")
            if fm.fileExists(atPath: candidate.path) {
                return candidate
            }
            let parent = dir.deletingLastPathComponent()
            if parent.path == dir.path { break }
            dir = parent
        }
        return nil
    }

    /// 极致高码率计算（与实测版一致：约 0.21 bit/像素，下限 4 Mbps；960×1708@24fps ≈ 8.26 Mbps）。
    static func targetBitrate(outputWidth: Int, outputHeight: Int, frameRate: Double) -> Int {
        let fps = max(frameRate, 24.0)
        let pixelsPerSec = Double(outputWidth * outputHeight) * fps
        return max(4_000_000, Int(pixelsPerSec * 0.21))
    }

    /// 校验输入分辨率是否在动态模型支持范围内。
    static func validateInputDimensions(width: Int, height: Int) throws {
        guard width >= minInputDimension, height >= minInputDimension,
              width <= maxInputDimension, height <= maxInputDimension else {
            throw Failure.unsupportedResolution(width: width, height: height)
        }
    }

    /// 对本地 MP4 执行 2× 超分并写入 `outputURL`（调用方可使用临时路径再原子转存）。
    static func upscale(
        inputURL: URL,
        outputURL: URL,
        modelURL: URL? = nil,
        isCancelled: @escaping @Sendable () -> Bool = { false },
        onProgress: @escaping @Sendable (Double) -> Void = { _ in }
    ) async throws -> Result {
        guard FileManager.default.fileExists(atPath: inputURL.path) else {
            throw Failure.sourceMissing
        }
        guard let resolvedModelURL = modelURL ?? locateModelURL() else {
            throw Failure.modelNotFound
        }
        if isCancelled() || Task.isCancelled { throw Failure.cancelled }

        let asset = AVURLAsset(url: inputURL)
        guard let videoTrack = try await asset.loadTracks(withMediaType: .video).first else {
            throw Failure.noVideoTrack
        }
        let audioTrack = try? await asset.loadTracks(withMediaType: .audio).first
        let naturalSize = try await videoTrack.load(.naturalSize)
        let preferredTransform = try await videoTrack.load(.preferredTransform)
        let nominalFrameRate = try await videoTrack.load(.nominalFrameRate)
        let duration = try await asset.load(.duration)
        let videoFormatDesc = try await videoTrack.load(.formatDescriptions).first
        let audioFormatDesc = try await audioTrack?.load(.formatDescriptions).first

        let inW = Int(naturalSize.width.rounded())
        let inH = Int(naturalSize.height.rounded())
        try validateInputDimensions(width: inW, height: inH)

        let outW = inW * scaleFactor
        let outH = inH * scaleFactor
        let durationSeconds = max(0.0, CMTimeGetSeconds(duration))
        let fps = Double(nominalFrameRate > 0 ? nominalFrameRate : 24)
        let estimatedFrames = max(1.0, durationSeconds * fps)

        let colorProps = Self.extractColorProperties(from: videoFormatDesc)

        // 把耗时的模型加载、逐帧推理与编解码丢到独立后台线程执行，绝不阻塞协作线程池或主线程
        return try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    let result = try Self.runSynchronously(
                        asset: asset,
                        videoTrack: videoTrack,
                        audioTrack: audioTrack,
                        audioFormatDesc: audioFormatDesc,
                        preferredTransform: preferredTransform,
                        colorProps: colorProps,
                        inW: inW,
                        inH: inH,
                        outW: outW,
                        outH: outH,
                        fps: fps,
                        estimatedFrames: estimatedFrames,
                        modelURL: resolvedModelURL,
                        outputURL: outputURL,
                        isCancelled: isCancelled,
                        onProgress: onProgress
                    )
                    continuation.resume(returning: result)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    private static func extractColorProperties(from formatDesc: CMFormatDescription?) -> [String: String] {
        var props: [String: String] = [
            AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
            AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
            AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2,
        ]
        guard let fd = formatDesc,
              let exts = CMFormatDescriptionGetExtensions(fd) as? [String: Any] else {
            return props
        }
        if let p = exts[kCVImageBufferColorPrimariesKey as String] as? String {
            props[AVVideoColorPrimariesKey] = p
        }
        if let t = exts[kCVImageBufferTransferFunctionKey as String] as? String {
            props[AVVideoTransferFunctionKey] = t
        }
        if let m = exts[kCVImageBufferYCbCrMatrixKey as String] as? String {
            props[AVVideoYCbCrMatrixKey] = m
        }
        return props
    }

    /// 串行队列内持有 AVFoundation / CoreML 非 Sendable 对象，确保 Swift 6 并发安全。
    private final class RunState: @unchecked Sendable {
        let model: MLModel
        let reader: AVAssetReader
        let videoReaderOutput: AVAssetReaderTrackOutput
        let audioReaderOutput: AVAssetReaderTrackOutput?
        let writer: AVAssetWriter
        let videoWriterInput: AVAssetWriterInput
        let adaptor: AVAssetWriterInputPixelBufferAdaptor
        let audioWriterInput: AVAssetWriterInput?
        let lock = NSLock()
        var frameCount = 0
        var lastReportedProgress = -1.0
        var failure: Error?
        var videoFinished = false
        var audioFinished = false

        init(
            model: MLModel,
            reader: AVAssetReader,
            videoReaderOutput: AVAssetReaderTrackOutput,
            audioReaderOutput: AVAssetReaderTrackOutput?,
            writer: AVAssetWriter,
            videoWriterInput: AVAssetWriterInput,
            adaptor: AVAssetWriterInputPixelBufferAdaptor,
            audioWriterInput: AVAssetWriterInput?
        ) {
            self.model = model
            self.reader = reader
            self.videoReaderOutput = videoReaderOutput
            self.audioReaderOutput = audioReaderOutput
            self.writer = writer
            self.videoWriterInput = videoWriterInput
            self.adaptor = adaptor
            self.audioWriterInput = audioWriterInput
        }

        func setFailure(_ error: Error) {
            lock.withLock {
                if failure == nil { failure = error }
            }
        }

        func currentFailure() -> Error? {
            lock.withLock { failure }
        }
    }

    private static func runSynchronously(
        asset: AVURLAsset,
        videoTrack: AVAssetTrack,
        audioTrack: AVAssetTrack?,
        audioFormatDesc: CMFormatDescription?,
        preferredTransform: CGAffineTransform,
        colorProps: [String: String],
        inW: Int,
        inH: Int,
        outW: Int,
        outH: Int,
        fps: Double,
        estimatedFrames: Double,
        modelURL: URL,
        outputURL: URL,
        isCancelled: @escaping @Sendable () -> Bool,
        onProgress: @escaping @Sendable (Double) -> Void
    ) throws -> Result {
        let tStart = CFAbsoluteTimeGetCurrent()
        if isCancelled() { throw Failure.cancelled }

        let config = MLModelConfiguration()
        config.computeUnits = .all
        let model = try MLModel(contentsOf: modelURL, configuration: config)
        if isCancelled() { throw Failure.cancelled }

        let reader = try AVAssetReader(asset: asset)
        let videoReaderOutput = AVAssetReaderTrackOutput(
            track: videoTrack,
            outputSettings: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferIOSurfacePropertiesKey as String: [:],
            ]
        )
        videoReaderOutput.alwaysCopiesSampleData = false
        reader.add(videoReaderOutput)

        var audioReaderOutput: AVAssetReaderTrackOutput?
        if let audioTrack {
            let ao = AVAssetReaderTrackOutput(track: audioTrack, outputSettings: nil)
            reader.add(ao)
            audioReaderOutput = ao
        }

        let fm = FileManager.default
        try? fm.removeItem(at: outputURL)
        try fm.createDirectory(at: outputURL.deletingLastPathComponent(), withIntermediateDirectories: true)

        let writer = try AVAssetWriter(outputURL: outputURL, fileType: .mp4)
        writer.shouldOptimizeForNetworkUse = true

        let bitrate = targetBitrate(outputWidth: outW, outputHeight: outH, frameRate: fps)
        let videoSettings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: outW,
            AVVideoHeightKey: outH,
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: bitrate,
                AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
                AVVideoAllowFrameReorderingKey: true,
            ],
            AVVideoColorPropertiesKey: colorProps,
        ]
        let videoWriterInput = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
        videoWriterInput.expectsMediaDataInRealTime = false
        videoWriterInput.transform = preferredTransform

        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: videoWriterInput,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: outW,
                kCVPixelBufferHeightKey as String: outH,
                kCVPixelBufferIOSurfacePropertiesKey as String: [:],
            ]
        )
        writer.add(videoWriterInput)

        var audioWriterInput: AVAssetWriterInput?
        if audioTrack != nil {
            let aw = AVAssetWriterInput(mediaType: .audio, outputSettings: nil, sourceFormatHint: audioFormatDesc)
            aw.expectsMediaDataInRealTime = false
            writer.add(aw)
            audioWriterInput = aw
        }

        guard reader.startReading() else {
            throw Failure.processingFailed("读取原视频失败：\(reader.error?.localizedDescription ?? "未知错误")")
        }
        guard writer.startWriting() else {
            reader.cancelReading()
            throw Failure.processingFailed("创建超分输出文件失败：\(writer.error?.localizedDescription ?? "未知错误")")
        }
        writer.startSession(atSourceTime: .zero)

        let state = RunState(
            model: model,
            reader: reader,
            videoReaderOutput: videoReaderOutput,
            audioReaderOutput: audioReaderOutput,
            writer: writer,
            videoWriterInput: videoWriterInput,
            adaptor: adaptor,
            audioWriterInput: audioWriterInput
        )

        let group = DispatchGroup()
        group.enter()
        let videoQueue = DispatchQueue(label: "local.xipixiaojuchang.upscale.video", qos: .userInitiated)
        state.videoWriterInput.requestMediaDataWhenReady(on: videoQueue) {
            while state.videoWriterInput.isReadyForMoreMediaData {
                if state.videoFinished { return }
                if isCancelled() {
                    state.setFailure(Failure.cancelled)
                    state.videoFinished = true
                    state.reader.cancelReading()
                    state.videoWriterInput.markAsFinished()
                    group.leave()
                    return
                }
                var finishedNow = false
                autoreleasepool {
                    guard let sample = state.videoReaderOutput.copyNextSampleBuffer() else {
                        state.videoFinished = true
                        state.videoWriterInput.markAsFinished()
                        finishedNow = true
                        return
                    }
                    guard let pixelBuffer = CMSampleBufferGetImageBuffer(sample) else { return }
                    let pts = CMSampleBufferGetPresentationTimeStamp(sample)
                    do {
                        let provider = try MLDictionaryFeatureProvider(dictionary: [
                            "input": MLFeatureValue(pixelBuffer: pixelBuffer),
                        ])
                        let prediction = try state.model.prediction(from: provider)
                        guard let outPB = prediction.featureValue(for: "output")?.imageBufferValue else {
                            throw Failure.processingFailed("超分模型未返回图像输出")
                        }
                        if !state.adaptor.append(outPB, withPresentationTime: pts) {
                            let reason = state.writer.error?.localizedDescription ?? "写入视频帧失败"
                            throw Failure.processingFailed(reason)
                        }
                        state.frameCount += 1
                        let progress = min(0.99, Double(state.frameCount) / estimatedFrames)
                        if state.frameCount == 1 || progress - state.lastReportedProgress >= 0.01 {
                            state.lastReportedProgress = progress
                            onProgress(progress)
                        }
                    } catch {
                        state.setFailure(error)
                        state.videoFinished = true
                        state.reader.cancelReading()
                        state.videoWriterInput.markAsFinished()
                        finishedNow = true
                    }
                }
                if finishedNow {
                    group.leave()
                    return
                }
            }
        }

        if let ao = state.audioReaderOutput, let aw = state.audioWriterInput {
            group.enter()
            let audioQueue = DispatchQueue(label: "local.xipixiaojuchang.upscale.audio", qos: .userInitiated)
            aw.requestMediaDataWhenReady(on: audioQueue) {
                while aw.isReadyForMoreMediaData {
                    if state.audioFinished { return }
                    if isCancelled() || state.currentFailure() != nil {
                        state.audioFinished = true
                        aw.markAsFinished()
                        group.leave()
                        return
                    }
                    guard let sample = ao.copyNextSampleBuffer() else {
                        state.audioFinished = true
                        aw.markAsFinished()
                        group.leave()
                        return
                    }
                    if !aw.append(sample) {
                        state.audioFinished = true
                        aw.markAsFinished()
                        group.leave()
                        return
                    }
                }
            }
        }

        group.wait()

        if let err = state.currentFailure() {
            state.reader.cancelReading()
            state.writer.cancelWriting()
            try? fm.removeItem(at: outputURL)
            throw err
        }
        if isCancelled() {
            state.reader.cancelReading()
            state.writer.cancelWriting()
            try? fm.removeItem(at: outputURL)
            throw Failure.cancelled
        }

        let finSem = DispatchSemaphore(value: 0)
        state.writer.finishWriting {
            finSem.signal()
        }
        finSem.wait()

        guard state.writer.status == .completed else {
            let reason = state.writer.error?.localizedDescription ?? "封装超分视频失败"
            try? fm.removeItem(at: outputURL)
            throw Failure.processingFailed(reason)
        }

        let size = (try? fm.attributesOfItem(atPath: outputURL.path)[.size] as? NSNumber)?.int64Value ?? 0
        guard state.frameCount > 0, size > 1024 else {
            try? fm.removeItem(at: outputURL)
            throw Failure.processingFailed("超分输出视频为空")
        }

        onProgress(1.0)
        let elapsed = CFAbsoluteTimeGetCurrent() - tStart
        return Result(
            outputURL: outputURL,
            inputWidth: inW,
            inputHeight: inH,
            outputWidth: outW,
            outputHeight: outH,
            frameCount: state.frameCount,
            elapsedSeconds: elapsed
        )
    }
}
