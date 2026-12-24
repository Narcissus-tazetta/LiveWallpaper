import Foundation

/// A scene that moves only with the system's sound looks like its baked video while nothing
/// plays, and drawing it costs several watts more (F62C5B37: +2.8 W at 30 fps). It plays as
/// its video after `sceneSilenceDelay` without sound and is drawn live again once sound
/// comes back; the video keeps playing while the live scene is built.
@MainActor
extension WallpaperModel {
    /// Long enough that the gap between two songs does not switch.
    static let sceneSilenceDelay: TimeInterval = 10

    var isSceneSoundAudible: Bool {
        Date().timeIntervalSince(sceneSilence.lastSoundAt) < Self.sceneSilenceDelay
    }

    /// Sound is listened for while a screen that is not paused shows a scene that reacts to it,
    /// whether that scene is drawn live or played as its video.
    func updateSceneSilenceWatch() {
        let wanted = !sceneSilence.listeningDisplayIDs.subtracting(suspendedDisplayIDs).isEmpty
        guard wanted != sceneSilence.isWatching else { return }
        sceneSilence.isWatching = wanted
        LocalWebIntegration.shared.update(
            id: sceneSilenceSubscriptionID,
            subscription: wanted ? .init(
                sceneSpectrum: true, media: false,
                receiveSceneSpectrum: { [weak self] values in self?.hearSceneSpectrum(values) },
                receiveMedia: { _, _ in }
            ) : nil
        )
        if !wanted {
            sceneSilence.pendingCheck?.cancel()
            sceneSilence.pendingCheck = nil
        }
    }

    /// The scene spectrum is all zero exactly when the analyser finds the sound too quiet to
    /// move a scene, so any other value is sound a scene shows.
    private func hearSceneSpectrum(_ values: [Float]) {
        guard sceneSilence.isWatching, values.contains(where: { $0 > 0 }) else { return }
        let wasAudible = isSceneSoundAudible
        sceneSilence.lastSoundAt = Date()
        if sceneSilence
            .pendingCheck == nil { scheduleSceneSilenceCheck(after: Self.sceneSilenceDelay) }
        if !wasAudible {
            AppLog.windowRefresh.info("scene sound heard; drawing live")
            refreshCursorEffects()
        }
    }

    /// One pending check at a time: sound arrives 30 times a second.
    private func scheduleSceneSilenceCheck(after delay: TimeInterval) {
        let check = DispatchWorkItem { [weak self] in
            guard let self else { return }
            sceneSilence.pendingCheck = nil
            let quiet = Date().timeIntervalSince(sceneSilence.lastSoundAt)
            guard quiet >= Self.sceneSilenceDelay else {
                scheduleSceneSilenceCheck(after: Self.sceneSilenceDelay - quiet)
                return
            }
            AppLog.windowRefresh.info("scene sound silent; playing videos")
            refreshCursorEffects()
        }
        sceneSilence.pendingCheck = check
        DispatchQueue.main.asyncAfter(deadline: .now() + delay + 0.05, execute: check)
    }
}
