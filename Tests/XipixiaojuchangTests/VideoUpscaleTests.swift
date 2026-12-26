import AVFoundation
import CoreVideo
import XCTest
@testable import Xipixiaojuchang

@MainActor
final class VideoUpscaleTests: XCTestCase {
    private nonisolated(unsafe) var tempDirs: [URL] = []

    override nonisolated func tearDown() {
        for dir in tempDirs {
            try? FileManager.default.removeItem(at: dir)
        }
        tempDirs.removeAll()
        super.tearDown()
    }

    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("xipi-upscale-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        tempDirs.append(dir)
        return dir
    }

    func testBundledCoreMLModelCanBeLocated() {
        let modelURL = VideoUpscaleService.locateModelURL()
        XCTAssertNotNil(modelURL, "仓库 Resources/Models 下应存在编译好的 2xLiveActionV1_SPAN_flex_img.mlmodelc")
        if let modelURL {
            XCTAssertTrue(FileManager.default.fileExists(atPath: modelURL.path))
        }
    }

    func testTargetBitrateMatchesHighQualityPreset() {
        // 960x1708 @ 24fps ≈ 8.26 Mbps
        let br960 = VideoUpscaleService.targetBitrate(outputWidth: 960, outputHeight: 1708, frameRate: 24)
        XCTAssertGreaterThan(br960, 7_500_000)
        XCTAssertLessThan(br960, 9_500_000)
        // 小尺寸保底 4 Mbps
        XCTAssertEqual(VideoUpscaleService.targetBitrate(outputWidth: 256, outputHeight: 256, frameRate: 24), 4_000_000)
    }

    func testInputDimensionValidation() {
        XCTAssertNoThrow(try VideoUpscaleService.validateInputDimensions(width: 480, height: 854))
        XCTAssertNoThrow(try VideoUpscaleService.validateInputDimensions(width: 1920, height: 1080))
        XCTAssertThrowsError(try VideoUpscaleService.validateInputDimensions(width: 32, height: 854)) { err in
            XCTAssertEqual(err as? VideoUpscaleService.Failure, .unsupportedResolution(width: 32, height: 854))
        }
        XCTAssertThrowsError(try VideoUpscaleService.validateInputDimensions(width: 2048, height: 1080)) { err in
            XCTAssertEqual(err as? VideoUpscaleService.Failure, .unsupportedResolution(width: 2048, height: 1080))
        }
    }

    func testUpscaledTaskIsNeverRecoveredByPollingManager() {
        let now = Date(timeIntervalSince1970: 2_000_000)
        let t = now.addingTimeInterval(-600)
        let task = LocalTask(
            id: "\(LocalTask.upscale2xIDPrefix)abc123",
            model: "seedance-2.0",
            prompt: "测试",
            duration: 45,
            aspectRatio: .ratio9x16,
            resolution: .p480,
            phase: .completed,
            createdAt: t,
            updatedAt: t,
            localVideoPath: nil
        )
        XCTAssertTrue(task.isUpscaled2x)
        XCTAssertTrue(task.modeSummary.contains("超分 2x"))
        XCTAssertEqual(PollingManager.downloadRecovery(for: task, now: now), .none)
    }

    func testRegisterUpscaledVideoVersionPreservesOriginalAndSelectsNewVersion() throws {
        let dir = try makeTempDir()
        let origFile = dir.appendingPathComponent("1-1-1.mp4")
        let upscaledTemp = dir.appendingPathComponent("temp_upscaled.mp4")
        let videosDir = dir.appendingPathComponent("videos", isDirectory: true)
        try Data(repeating: 0x11, count: 4096).write(to: origFile)
        try Data(repeating: 0x22, count: 8192).write(to: upscaledTemp)

        let app = AppModel()
        let projectKey = "proj-upscale-test"
        let origTaskID = "remote-task-1"
        let now = Date()
        let origTask = LocalTask(
            id: origTaskID,
            model: "seedance-2.0",
            providerID: "测试渠道",
            prompt: "雨夜小院第一人称",
            duration: 45,
            aspectRatio: .ratio9x16,
            resolution: .p480,
            generateAudio: true,
            phase: .completed,
            createdAt: now,
            updatedAt: now,
            localVideoPath: origFile.path,
            fileName: "1-1-1"
        )
        var shot = ShotDraft(
            projectKey: projectKey,
            model: "seedance-2.0",
            prompt: "雨夜小院第一人称",
            duration: 45,
            aspectRatio: .ratio9x16,
            resolution: .p480,
            numbering: ShotNumbering(a: 1, b: 1)
        )
        shot.taskID = origTaskID
        shot.taskIDs = [origTaskID]
        app.store.add(origTask)
        app.shots = [shot]

        XCTAssertTrue(app.canUpscaleCurrentVersion(shotID: shot.id))

        let created: LocalTask? = try app.registerUpscaledVideoVersion(
            shotID: shot.id,
            sourceTaskID: origTaskID,
            videoFileURL: upscaledTemp,
            directoryOverride: videosDir
        )
        let newTask = try XCTUnwrap(created)
        XCTAssertTrue(newTask.isUpscaled2x)
        XCTAssertEqual(newTask.fileName, "1-1-2")
        XCTAssertEqual(newTask.model, "seedance-2.0")
        XCTAssertEqual(newTask.providerID, "测试渠道")
        XCTAssertEqual(newTask.resolution, .p480)
        XCTAssertEqual(newTask.prompt, "雨夜小院第一人称")
        XCTAssertEqual(newTask.duration, 45)
        XCTAssertNotNil(newTask.localVideoPath)
        XCTAssertTrue(FileManager.default.fileExists(atPath: try XCTUnwrap(newTask.localVideoPath)))

        let updatedShot = try XCTUnwrap(app.shots.first { $0.id == shot.id })
        XCTAssertEqual(updatedShot.taskID, newTask.id, "超分后应自动设为当前版本")
        XCTAssertEqual(updatedShot.taskIDs, [origTaskID, newTask.id], "原版应保留在历史版本中")
        XCTAssertFalse(app.canUpscaleCurrentVersion(shotID: shot.id), "已是超分版本时不再重复超分")

        // 切回原版后仍可再次超分
        app.setCurrentVersion(shotID: shot.id, taskID: origTaskID)
        XCTAssertTrue(app.canUpscaleCurrentVersion(shotID: shot.id))
    }

    func testEndToEndCoreMLUpscaleSyntheticMP4() async throws {
        let dir = try makeTempDir()
        let inputURL = dir.appendingPathComponent("tiny_128x128.mp4")
        let outputURL = dir.appendingPathComponent("tiny_256x256.mp4")
        try Self.writeSyntheticMP4(to: inputURL, width: 128, height: 128, frameCount: 4)

        final class ProgressBox: @unchecked Sendable {
            private let lock = NSLock()
            private var values: [Double] = []
            func append(_ v: Double) { lock.withLock { values.append(v) } }
            var last: Double? { lock.withLock { values.last } }
        }
        let progressBox = ProgressBox()

        let result = try await VideoUpscaleService.upscale(
            inputURL: inputURL,
            outputURL: outputURL,
            onProgress: { progressBox.append($0) }
        )

        XCTAssertEqual(result.inputWidth, 128)
        XCTAssertEqual(result.inputHeight, 128)
        XCTAssertEqual(result.outputWidth, 256)
        XCTAssertEqual(result.outputHeight, 256)
        XCTAssertEqual(result.frameCount, 4)
        XCTAssertEqual(progressBox.last ?? 0, 1.0, accuracy: 0.001)
        XCTAssertTrue(FileManager.default.fileExists(atPath: outputURL.path))

        let outAsset = AVURLAsset(url: outputURL)
        let loadedTrack = try await outAsset.loadTracks(withMediaType: .video).first
        let outTrack = try XCTUnwrap(loadedTrack)
        let outSize = try await outTrack.load(.naturalSize)
        XCTAssertEqual(Int(outSize.width.rounded()), 256)
        XCTAssertEqual(Int(outSize.height.rounded()), 256)
    }

    private static func writeSyntheticMP4(to url: URL, width: Int, height: Int, frameCount: Int) throws {
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let settings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
        ]
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: input,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: width,
                kCVPixelBufferHeightKey as String: height,
            ]
        )
        writer.add(input)
        XCTAssertTrue(writer.startWriting())
        writer.startSession(atSourceTime: .zero)

        for i in 0..<frameCount {
            while !input.isReadyForMoreMediaData {
                Thread.sleep(forTimeInterval: 0.005)
            }
            var pb: CVPixelBuffer?
            let status = CVPixelBufferCreate(
                kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA, nil, &pb
            )
            XCTAssertEqual(status, kCVReturnSuccess)
            guard let pixelBuffer = pb else { XCTFail("无法创建 PixelBuffer"); return }
            CVPixelBufferLockBaseAddress(pixelBuffer, [])
            if let base = CVPixelBufferGetBaseAddress(pixelBuffer) {
                let bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)
                memset(base, Int32(40 + i * 40), bytesPerRow * height)
            }
            CVPixelBufferUnlockBaseAddress(pixelBuffer, [])
            let pts = CMTime(value: CMTimeValue(i), timescale: 24)
            XCTAssertTrue(adaptor.append(pixelBuffer, withPresentationTime: pts))
        }

        input.markAsFinished()
        let sem = DispatchSemaphore(value: 0)
        writer.finishWriting { sem.signal() }
        sem.wait()
        XCTAssertEqual(writer.status, .completed)
    }
}
