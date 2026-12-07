import AppKit
import AVFoundation

/// 共有プレイヤーの再生/一時停止・フリーズフレーム・deep suspend への反映。
/// ディスプレイ固定(専用プレイヤー)側は [[WallpaperModel+DedicatedPlayers]] が
/// 独立に処理し、このファイルは残りの共有プレイヤー管轄の画面だけを扱う。
@MainActor
extension WallpaperModel {
    func applySuspensionStateToPlayers() {
        syncSceneSound()
        updateSceneSilenceWatch()
        applyWebSuspensionState()
        // オーバーライド画面の専用プレイヤーは独立に処理し、以降の共有プレイヤー
        // ロジック(フリーズフレーム・deep suspend)は残りの画面だけを対象にする。
        // 共有が Web のときも、動画に固定した画面の専用プレイヤーは動かす。
        applyDedicatedSuspensionState()
        if isWebWallpaperActive {
            return
        }
        guard let player = sharedPlayer else {
            return
        }
        let displayCount = max(playerViews.count, windows.count)
        guard displayCount > 0 else {
            player.pause()
            return
        }
        let displayIDs = (0 ..< displayCount).map { displayIDForWindow(at: $0) }
        let sharedDisplayIDs = sharedPlayerDisplayIDs(among: displayIDs)
        // 共有プレイヤーを使う画面が1つもない(全画面オーバーライド中)場合も、
        // 共有プレイヤーはどこにも見えていない=完全に隠れているのと同義に扱う。
        // そうしないと、もう使われていない共有プレイヤーの重いリソース(deep
        // suspend による解放)が永久に発火しなくなる。
        let allSuspended = sharedDisplayIDs.isEmpty
            || sharedDisplayIDs.allSatisfy { suspendedDisplayIDs.contains($0) }

        // A deep-resume is in flight (rebuilding the freed item in the
        // background). Until it finishes, keep showing the freeze frame rather
        // than attaching the not-yet-ready player. If coverage flipped back to
        // fully-covered mid-resume, abort the swap-in and fall through to
        // re-freeze; finishDeepResume then bails on its next tick.
        if isDeepResuming {
            if allSuspended {
                AppLog.suspend.info("deep resume aborted: covered again")
                isDeepResuming = false
            } else {
                return
            }
        }

        // Resuming from deep suspend: the heavy video resources were freed while
        // fully covered, so we must rebuild the item before any layer is
        // re-attached. resumeFromDeepSuspend() keeps the freeze frame visible
        // until the fresh item is ready, then swaps it in seamlessly.
        if isDeepSuspended, !allSuspended {
            resumeFromDeepSuspend()
            return
        }

        if allSuspended {
            suspendSharedPlayerViews(displayIDs: displayIDs)
            // If we've already deep-suspended (item torn down to save memory),
            // there is nothing live to capture — the shared player is empty and
            // reading currentTime()/capturing would be meaningless. Just keep the
            // cached freeze image applied to the layers and stay paused.
            if isDeepSuspended {
                applyFreezeImageToAllViews(lastCapturedFreezeFrameImage)
                player.pause()
                return
            }
            // Pausing AVPlayerLayer isn't reliable on its own here: it can drop
            // to its backgroundColor (see applyPlayerPresentation) instead of
            // holding the last composited frame. Detach the live player and show
            // a captured still instead, exactly like the web wallpaper already
            // freezes on a snapshot before hiding (WebPlayerView.setSuspended).
            //
            // This function is also called from hot paths unrelated to a real
            // suspend/resume transition (every playVideo, window rebuilds), so
            // while already suspended it can re-run with nothing to actually
            // capture. captureCurrentVideoFrame(from:) is a pure function of
            // (currentVideoPath, player.currentTime()) — the same file at the
            // same timestamp always decodes to the same pixels — so a redundant
            // decode is skipped when both match the last capture; only the
            // decode itself is skipped, the detach/apply-contents step below
            // still always runs (playVideo reattaches the live player before
            // calling this, so skipping that would flash the layer's background
            // color).
            let capturedTime = player.currentTime()
            let freezeImage: CGImage?
            if lastCapturedFreezeFrameVideoPath == currentVideoPath,
               lastCapturedFreezeFrameTime == capturedTime,
               let cachedImage = lastCapturedFreezeFrameImage
            {
                freezeImage = cachedImage
            } else {
                freezeImage = captureCurrentVideoFrame(from: player)
                AppLog.suspend.info(
                    "freeze capture t=\(capturedTime.seconds, format: .fixed(precision: 2)) item=\(Self.itemStatusLabel(player.currentItem), privacy: .public) image=\(freezeImage.map { "\($0.width)x\($0.height)" } ?? "nil", privacy: .public)"
                )
                lastCapturedFreezeFrameVideoPath = currentVideoPath
                lastCapturedFreezeFrameTime = capturedTime
                lastCapturedFreezeFrameImage = freezeImage
            }
            applyFreezeImageToAllViews(freezeImage)
            player.pause()
            // Free the heavy video resources if the wallpaper stays fully covered
            // long enough. Delayed so brief app switches never trigger a rebuild.
            scheduleDeepSuspend()
            return
        }

        // No longer fully suspended and not deep — cancel any pending free.
        cancelDeepSuspend()
        var attachLog: [String] = []

        var viewsAwaitingFirstFrame: [PlayerView] = []
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for index in playerViews.indices {
            let displayID = index < displayIDs.count
                ? displayIDs[index]
                : displayIDForWindow(at: index)
            // オーバーライド画面は applyDedicatedSuspensionState が担当済み。
            guard isSharedPlayerDisplay(displayID) else {
                continue
            }
            let isSuspended = suspendedDisplayIDs.contains(displayID)
            let expectedPlayer = isSuspended ? nil : player
            let view = playerViews[index]
            view.setSuspended(isSuspended)
            let layer = view.playerLayer
            guard view.player !== expectedPlayer else {
                continue
            }
            attachLog.append(
                "\(displayID):\(expectedPlayer == nil ? "detach" : "attach") still=\(layer.contents != nil) ready=\(layer.isReadyForDisplay)"
            )
            if expectedPlayer != nil, layer.contents != nil, !layer.isReadyForDisplay {
                // Re-attaching a live player to a layer that is currently showing
                // a freeze still, but that layer can't render a frame yet — e.g. a
                // deep-resume rebuilt the player from scratch, so this AVPlayerLayer
                // has never composited. Clearing `contents` now would leave the
                // layer momentarily empty, and its clear background shows through
                // as black. Keep the still up and drop it once the layer is ready.
                view.player = expectedPlayer
                viewsAwaitingFirstFrame.append(playerViews[index])
            } else {
                if expectedPlayer != nil {
                    layer.contents = nil
                }
                view.player = expectedPlayer
            }
        }
        CATransaction.commit()
        rewindSharedItemIfPlayOnceFinished(player)
        player.play()
        clearFreezeStillWhenReady(viewsAwaitingFirstFrame, attemptsRemaining: 30)
        if !attachLog.isEmpty {
            AppLog.suspend.info(
                "resume views=[\(attachLog.joined(separator: ", "), privacy: .public)] item=\(Self.itemStatusLabel(player.currentItem), privacy: .public)"
            )
            probeLayersAfterResume()
        }
    }

    /// A play-once wallpaper stops on its last frame with `actionAtItemEnd == .none`.
    /// Calling `play()` on that finished item only runs the timebase past the end
    /// with no frame decoded, which leaves the layer black, so start it over.
    private func rewindSharedItemIfPlayOnceFinished(_ player: AVQueuePlayer) {
        guard playbackEndBehavior() == .playOnce, let item = player.currentItem else {
            return
        }
        let trimStart = currentVideoPath.flatMap { wallpaperEditByPath[$0] }?.trimStart ?? 0
        guard let restart = Self.playOnceRestartSeconds(
            currentSeconds: player.currentTime().seconds,
            itemEndSeconds: Self.playbackEndSeconds(of: item),
            trimStart: trimStart
        ) else {
            return
        }
        AppLog.suspend.info(
            "play-once item finished at t=\(player.currentTime().seconds, format: .fixed(precision: 2)); restarting at \(restart, format: .fixed(precision: 2))"
        )
        player.seek(
            to: CMTime(seconds: restart, preferredTimescale: 600),
            toleranceBefore: .zero,
            toleranceAfter: .zero
        )
    }

    /// The time playback of `item` ends: its trim end when one is set, else its duration.
    static func playbackEndSeconds(of item: AVPlayerItem) -> Double {
        let forwardEnd = item.forwardPlaybackEndTime
        if forwardEnd.isNumeric {
            return forwardEnd.seconds
        }
        return item.duration.seconds
    }

    /// Where a play-once wallpaper resumes from: `trimStart` once it has reached
    /// (or run past) its end, nil to resume in place. The end is approached within
    /// `resumeEndGuard` because the video track can end a few milliseconds before
    /// the item's duration, which also counts the audio track.
    static func playOnceRestartSeconds(
        currentSeconds: Double,
        itemEndSeconds: Double,
        trimStart: Double
    ) -> Double? {
        guard currentSeconds.isFinite, itemEndSeconds.isFinite, itemEndSeconds > 0 else {
            return nil
        }
        guard currentSeconds >= itemEndSeconds - WallpaperLoopBuilder.resumeEndGuard else {
            return nil
        }
        return trimStart
    }

    /// Diagnostic: shortly after a resume, records whether each shared layer
    /// actually has something to show (a still or a rendered video frame).
    private func probeLayersAfterResume() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            guard let self else {
                return
            }
            var states: [String] = []
            for index in playerViews.indices {
                let view = playerViews[index]
                let layer = view.playerLayer
                let displayID = displayIDForWindow(at: index)
                states.append(
                    "\(displayID):player=\(view.player != nil) still=\(layer.contents != nil) ready=\(layer.isReadyForDisplay) suspended=\(suspendedDisplayIDs.contains(displayID))"
                )
            }
            let player = sharedPlayer
            AppLog.suspend.info(
                "resume probe +1.5s views=[\(states.joined(separator: ", "), privacy: .public)] item=\(Self.itemStatusLabel(player?.currentItem), privacy: .public) rate=\(player?.rate ?? -1) tcs=\(player?.timeControlStatus.rawValue ?? -1) deep=\(isDeepSuspended) resuming=\(isDeepResuming)"
            )
        }
    }

    static func itemStatusLabel(_ item: AVPlayerItem?) -> String {
        guard let item else {
            return "none"
        }
        switch item.status {
        case .readyToPlay:
            return "ready"
        case .failed:
            return "failed(\((item.error as NSError?).map { "\($0.domain)#\($0.code)" } ?? "?"))"
        case .unknown:
            return "unknown"
        @unknown default:
            return "other"
        }
    }

    /// Drops the freeze still (`playerLayer.contents`) from each view once its
    /// layer can actually display a video frame, so a freshly-attached (e.g.
    /// deep-resumed) player never flashes its empty background before the first
    /// frame lands. Re-validated on every tick: a view that got re-suspended or
    /// re-detached meanwhile is dropped from the wait, and if readiness never
    /// reports we still reveal the live player rather than freezing forever.
    func clearFreezeStillWhenReady(
        _ views: [PlayerView],
        attemptsRemaining: Int
    ) {
        // Only keep waiting on views that are still live (a player attached) and
        // still showing a still. If a view was re-suspended in the meantime, the
        // freeze path owns its contents again — leave it untouched.
        let pending = views.filter { view in
            view.player != nil && view.playerLayer.contents != nil
        }
        guard !pending.isEmpty else {
            return
        }

        let giveUp = attemptsRemaining <= 0
        if giveUp {
            AppLog.suspend
                .info("freeze still: gave up waiting for first frame views=\(pending.count)")
        }
        let clearable = pending.filter { $0.playerLayer.isReadyForDisplay || giveUp }
        if !clearable.isEmpty {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            for view in clearable {
                view.playerLayer.contents = nil
            }
            CATransaction.commit()
        }

        let stillWaiting = pending.filter { !$0.playerLayer.isReadyForDisplay }
        guard !giveUp, !stillWaiting.isEmpty else {
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
            self?.clearFreezeStillWhenReady(
                stillWaiting,
                attemptsRemaining: attemptsRemaining - 1
            )
        }
    }

    /// Synchronously decodes the frame at the player's current time directly
    /// from the asset file, independent of the live AVPlayerLayer's rendering
    /// state (which is what we can't rely on while paused/detached).
    ///
    /// Intentionally reads from `currentVideoPath` (the original file) rather than
    /// going through `resolvedPlaybackURL(for:)` — even when lightweight mode is
    /// swapped to a proxy, a single still-frame decode here is cheap and this
    /// keeps the freeze-frame at full source quality.
    private func captureCurrentVideoFrame(from player: AVPlayer) -> CGImage? {
        guard let path = currentVideoPath else {
            return nil
        }
        return captureFreezeStill(path: path, playerTime: player.currentTime())
    }

    /// Decodes one still. When `playerTime` is nil (no player yet) or at the start,
    /// the user has not seen anything yet, so a video that fades in from black is
    /// not frozen on its black head: a slightly later frame is picked with the same
    /// test the thumbnails use. A mid-playback pause keeps its exact frame.
    func captureFreezeStill(path: String, playerTime: CMTime?) -> CGImage? {
        let time = freezeCaptureTime(playerTime ?? .invalid, path: path)
        let image = VideoFrameCapture.capture(path: path, time: time)
        let trimStart = wallpaperEditByPath[path]?.trimStart ?? 0
        let isAtStart = time.seconds <= trimStart + 0.05
        guard isAtStart, let image, ThumbnailImageScorer.isLowInformation(image) else {
            return image
        }
        let trimEnd = wallpaperEditByPath[path]?.trimEnd ?? .infinity
        for offset in [0.8, 1.5, 3.0, 6.0] where trimStart + offset < trimEnd {
            let candidateTime = CMTime(seconds: trimStart + offset, preferredTimescale: 600)
            if let candidate = VideoFrameCapture.capture(path: path, time: candidateTime),
               !ThumbnailImageScorer.isLowInformation(candidate)
            {
                return candidate
            }
        }
        return image
    }

    /// Right after a wallpaper is installed while frozen, AVPlayerLooper has not
    /// inserted its item yet and currentTime is invalid; decoding at that time fails
    /// and leaves the screen black. Invalid times, and times inside the trimmed-away
    /// head, are moved to the trim start.
    func freezeCaptureTime(_ time: CMTime, path: String) -> CMTime {
        Self.freezeCaptureTime(time, trimStart: wallpaperEditByPath[path]?.trimStart ?? 0)
    }

    static func freezeCaptureTime(_ time: CMTime, trimStart: Double) -> CMTime {
        guard time.isNumeric, time.seconds >= trimStart else {
            return CMTime(seconds: trimStart, preferredTimescale: 600)
        }
        return time
    }

    private func suspendSharedPlayerViews(displayIDs: [String]) {
        for index in playerViews.indices {
            let displayID = index < displayIDs
                .count ? displayIDs[index] : displayIDForWindow(at: index)
            if isSharedPlayerDisplay(displayID) {
                playerViews[index].setSuspended(true)
            }
        }
    }
}
