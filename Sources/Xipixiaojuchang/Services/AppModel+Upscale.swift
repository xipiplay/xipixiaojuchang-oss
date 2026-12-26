import Foundation

/// 单个分镜的本机 2× 超分进度状态（瞬态，不落盘）。
enum ShotUpscaleState: Equatable, Sendable {
    case queued(sourceTaskID: String)
    case running(sourceTaskID: String, progress: Double)
    case failed(sourceTaskID: String, message: String)

    var isBusy: Bool {
        switch self {
        case .queued, .running: return true
        case .failed: return false
        }
    }
}

/// 线程安全取消标记，用于立即中断正在逐帧运行的 CoreML 超分。
final class UpscaleCancelFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false

    func cancel() {
        lock.withLock { cancelled = true }
    }

    var isCancelled: Bool {
        lock.withLock { cancelled }
    }
}

extension AppModel {
    /// 当前选中的视频版本是否可触发本机 2× 超分。
    func canUpscaleCurrentVersion(shotID: UUID) -> Bool {
        guard shotUpscaleStates[shotID]?.isBusy != true,
              let shot = shots.first(where: { $0.id == shotID }),
              !shot.showsPendingVersion,
              let taskID = shot.taskID,
              let task = store.task(id: taskID),
              !task.isUpscaled2x,
              let path = task.localVideoPath,
              FileManager.default.fileExists(atPath: path) else {
            return false
        }
        return true
    }

    /// 把分镜当前预览的本地视频加入本机 2× 超分单路队列（完成后新增为「超分 2x」新版本并自动设为当前版本）。
    func upscaleCurrentVideo(shotID: UUID) {
        guard shotUpscaleStates[shotID]?.isBusy != true else { return }
        guard let shot = shots.first(where: { $0.id == shotID }),
              !shot.showsPendingVersion,
              let taskID = shot.taskID,
              let sourceTask = store.task(id: taskID),
              !sourceTask.isUpscaled2x,
              let path = sourceTask.localVideoPath,
              FileManager.default.fileExists(atPath: path) else {
            return
        }

        shotUpscaleStates[shotID] = .queued(sourceTaskID: taskID)
        upscaleQueue.append((shotID: shotID, sourceTaskID: taskID))
        AppLog.write("upscale", "加入超分队列 shot=\(shotID.uuidString.prefix(8)) src=\(taskID.prefix(14))")
        startUpscaleQueueIfNeeded()
    }

    /// 取消排队中或正在运行的超分。
    func cancelUpscale(shotID: UUID) {
        upscaleQueue.removeAll { $0.shotID == shotID }
        if activeUpscaleShotID == shotID {
            activeUpscaleCancelFlag?.cancel()
        }
        shotUpscaleStates[shotID] = nil
        AppLog.write("upscale", "取消超分 shot=\(shotID.uuidString.prefix(8))")
    }

    /// 清除超分失败提示。
    func dismissUpscaleFailure(shotID: UUID) {
        if case .failed = shotUpscaleStates[shotID] {
            shotUpscaleStates[shotID] = nil
        }
    }

    private func startUpscaleQueueIfNeeded() {
        guard upscaleWorkerTask == nil else { return }
        upscaleWorkerTask = Task { [weak self] in
            await self?.drainUpscaleQueue()
        }
    }

    private func drainUpscaleQueue() async {
        defer {
            activeUpscaleShotID = nil
            activeUpscaleCancelFlag = nil
            upscaleWorkerTask = nil
        }

        while !upscaleQueue.isEmpty {
            let item = upscaleQueue.removeFirst()
            let shotID = item.shotID
            let sourceTaskID = item.sourceTaskID

            // 可能在排队期间已被取消或分镜/文件已被删
            guard case .queued = shotUpscaleStates[shotID] else { continue }
            guard shots.contains(where: { $0.id == shotID }),
                  let sourceTask = store.task(id: sourceTaskID),
                  let sourcePath = sourceTask.localVideoPath,
                  FileManager.default.fileExists(atPath: sourcePath) else {
                shotUpscaleStates[shotID] = nil
                continue
            }

            let cancelFlag = UpscaleCancelFlag()
            activeUpscaleShotID = shotID
            activeUpscaleCancelFlag = cancelFlag
            shotUpscaleStates[shotID] = .running(sourceTaskID: sourceTaskID, progress: 0)

            let tempOutput = FileManager.default.temporaryDirectory
                .appendingPathComponent("xipi-upscale-\(UUID().uuidString).mp4")
            defer { try? FileManager.default.removeItem(at: tempOutput) }

            do {
                let result = try await VideoUpscaleService.upscale(
                    inputURL: URL(fileURLWithPath: sourcePath),
                    outputURL: tempOutput,
                    isCancelled: { cancelFlag.isCancelled },
                    onProgress: { [weak self] progress in
                        Task { @MainActor in
                            guard let self,
                                  case .running(let activeSrc, _) = self.shotUpscaleStates[shotID],
                                  activeSrc == sourceTaskID else { return }
                            self.shotUpscaleStates[shotID] = .running(sourceTaskID: sourceTaskID, progress: progress)
                        }
                    }
                )

                if cancelFlag.isCancelled {
                    shotUpscaleStates[shotID] = nil
                    continue
                }

                if let created = try registerUpscaledVideoVersion(
                    shotID: shotID,
                    sourceTaskID: sourceTaskID,
                    videoFileURL: result.outputURL
                ) {
                    shotUpscaleStates[shotID] = nil
                    let title = shots.first(where: { $0.id == shotID }).map { numbering(of: $0).title } ?? ""
                    let msg = "\(title)（\(result.outputWidth)×\(result.outputHeight)，用时 \(Int(result.elapsedSeconds.rounded())) 秒）"
                    AppLog.write("upscale", "超分完成 \(msg) → version=\(created.fileName ?? created.id)")
                    AppAttention.notify(title: "视频超分完成", body: msg, failed: false)
                } else {
                    shotUpscaleStates[shotID] = nil
                }
            } catch let failure as VideoUpscaleService.Failure where failure == .cancelled {
                shotUpscaleStates[shotID] = nil
                AppLog.write("upscale", "超分已中断 shot=\(shotID.uuidString.prefix(8))")
            } catch {
                let message = error.localizedDescription
                shotUpscaleStates[shotID] = .failed(sourceTaskID: sourceTaskID, message: message)
                AppLog.write("upscale", "超分失败 shot=\(shotID.uuidString.prefix(8))：\(message)")
            }

            activeUpscaleShotID = nil
            activeUpscaleCancelFlag = nil
        }
    }

    /// 将已落盘的 2× 超分视频登记为该分镜的新版本，并自动设为当前版本（原版留在历史版本中）。
    @discardableResult
    func registerUpscaledVideoVersion(
        shotID: UUID,
        sourceTaskID: String,
        videoFileURL: URL,
        directoryOverride: URL? = nil
    ) throws -> LocalTask? {
        guard let idx = shots.firstIndex(where: { $0.id == shotID }),
              let sourceTask = store.task(id: sourceTaskID) else {
            return nil
        }

        let shot = shots[idx]
        let fileName = shotFileName(shotID: shotID)
        let savedURL = try DownloadService.saveLocalVideo(
            fromFile: videoFileURL,
            fileName: fileName,
            projectKey: shot.projectKey,
            directoryOverride: directoryOverride
        )

        let now = Date()
        let newTask = LocalTask(
            id: "\(LocalTask.upscale2xIDPrefix)\(UUID().uuidString.prefix(12).lowercased())",
            model: sourceTask.model,
            providerID: sourceTask.providerID,
            prompt: sourceTask.prompt,
            duration: sourceTask.duration,
            aspectRatio: sourceTask.aspectRatio,
            resolution: sourceTask.resolution,
            generateAudio: sourceTask.generateAudio,
            phase: .completed,
            createdAt: now,
            updatedAt: now,
            costFen: 0,
            localVideoPath: savedURL.path,
            resultURL: nil,
            errorMessage: nil,
            referenceImageURLs: sourceTask.referenceImageURLs,
            referenceVideoURLs: sourceTask.referenceVideoURLs,
            referenceAudioURLs: sourceTask.referenceAudioURLs,
            sourceLibraryItemIDs: sourceTask.sourceLibraryItemIDs,
            sourceImageResultIDs: sourceTask.sourceImageResultIDs,
            groupID: sourceTask.groupID,
            fileName: fileName
        )

        store.add(newTask)
        parkPendingVersion(idx)
        shots[idx].taskIDs.append(newTask.id)
        shots[idx].taskID = newTask.id
        persistShots()
        return newTask
    }
}
