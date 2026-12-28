import AppKit
import Combine

@MainActor
final class LocalWebIntegration: ObservableObject {
    static let shared = LocalWebIntegration()
    @Published private(set) var audioError: String?
    @Published private(set) var mediaError: String?
    @Published private(set) var audioRunning = false

    struct Subscription {
        /// The web wallpapers' spectrum; scenes take `sceneSpectrum`, analysed the way
        /// imported scenes expect.
        var spectrum = false
        var sceneSpectrum = false
        var media: Bool
        var receiveSpectrum: ([Float]) -> Void = { _ in }
        var receiveSceneSpectrum: ([Float]) -> Void = { _ in }
        var receiveMedia: (WebNowPlaying, Bool) -> Void

        var needsAudio: Bool {
            spectrum || sceneSpectrum
        }

        func receiveSilence() {
            if spectrum { receiveSpectrum([Float](repeating: 0, count: 128)) }
            if sceneSpectrum { receiveSceneSpectrum([Float](repeating: 0, count: 128)) }
        }
    }

    private var subscriptions: [UUID: Subscription] = [:]
    private var capture: WebSystemAudioCapture?
    private var audioTask: Task<Void, Never>?
    private var silenceTask: Task<Void, Never>?
    private var lastSpectrumAt = Date.distantPast
    private var sentSilence = true
    private var mediaTask: Task<Void, Never>?
    private var lastMedia = WebNowPlaying()
    /// lastMedia is what the running poll last read, not the empty value it starts from.
    private var hasMediaReading = false
    private let reader = WebNowPlayingReader()

    func update(id: UUID, subscription: Subscription?) {
        let isNew = subscriptions[id] == nil
        subscriptions[id] = subscription
        // Before the first reading, lastMedia is empty: a scene resuming would show its
        // media fields blank until the poll, which starts at once, reads them.
        if isNew, let subscription, hasMediaReading || mediaError != nil {
            subscription.receiveMedia(lastMedia, subscription.media && mediaError == nil)
        }
        reconcile()
    }

    func retry() {
        audioError = nil
        mediaError = nil
        reconcile()
    }

    private func reconcile() {
        reconcileAudio()
        reconcileMedia()
    }

    private func reconcileAudio() {
        let needsAudio = subscriptions.values.contains(where: \.needsAudio)
        if needsAudio, capture == nil, audioTask == nil, audioError == nil {
            let capture = WebSystemAudioCapture(onSpectrum: { [weak self] values in
                Task { @MainActor in self?.deliverSpectrum(values) }
            }, onSceneSpectrum: { [weak self] values in
                Task { @MainActor in self?.deliverSceneSpectrum(values) }
            }, onFailure: { [weak self] error in
                Task { @MainActor in self?.audioFailed(error) }
            })
            self.capture = capture
            audioTask = Task { [weak self] in
                guard let self else { return }
                do {
                    try await capture.start()
                    if Task.isCancelled {
                        try await capture.stop()
                    } else {
                        audioRunning = true
                        startSilenceTimer()
                    }
                } catch {
                    if !Task.isCancelled { audioFailed(error) }
                }
                audioTask = nil
                reconcile()
            }
        } else if !needsAudio, let capture {
            self.capture = nil
            audioRunning = false
            silenceTask?.cancel()
            silenceTask = nil
            if let starting = audioTask {
                starting.cancel()
            } else {
                audioTask = Task { [weak self] in
                    do {
                        try await capture.stop()
                    } catch {
                        AppLog.externalWallpapers
                            .error(
                                "system audio stop failed: \(error.localizedDescription, privacy: .public)"
                            )
                    }
                    self?.audioTask = nil
                    self?.reconcile()
                }
            }
        }
    }

    /// Runs every second, so it asks for the players alone: listing every running app costs
    /// over 20 times as much. A nonisolated async function runs off the main actor.
    private nonisolated static func runningPlayerIDs() async -> Set<String> {
        Set(WebNowPlayingReader.playerIDs.filter {
            !NSRunningApplication.runningApplications(withBundleIdentifier: $0).isEmpty
        })
    }

    private func reconcileMedia() {
        let needsMedia = subscriptions.values.contains { $0.media }
        if needsMedia, mediaTask == nil, mediaError == nil {
            mediaTask = Task { [weak self] in
                guard let self else { return }
                do {
                    while !Task.isCancelled {
                        let running = await Self.runningPlayerIDs()
                        let snapshot = try await reader.read(runningIDs: running)
                        try Task.checkCancellation()
                        lastMedia = snapshot
                        hasMediaReading = true
                        for item in subscriptions.values where item.media {
                            item.receiveMedia(
                                snapshot,
                                true
                            )
                        }
                        try await Task.sleep(nanoseconds: 1_000_000_000)
                    }
                } catch is CancellationError {
                    return
                } catch {
                    guard !Task.isCancelled else { return }
                    mediaTask = nil
                    mediaError = error.localizedDescription
                    AppLog.externalWallpapers
                        .error(
                            "media automation failed: \(error.localizedDescription, privacy: .public)"
                        )
                    for item in subscriptions.values where item.media {
                        item.receiveMedia(
                            WebNowPlaying(),
                            false
                        )
                    }
                }
            }
        } else if !needsMedia {
            mediaTask?.cancel()
            mediaTask = nil
            lastMedia = WebNowPlaying()
            hasMediaReading = false
        }
    }

    private func startSilenceTimer() {
        silenceTask = Task { [weak self] in
            do {
                while !Task.isCancelled {
                    try await Task.sleep(nanoseconds: 200_000_000)
                    guard let self else { return }
                    if !sentSilence,
                       Date().timeIntervalSince(lastSpectrumAt) > 0.2
                    {
                        sentSilence = true
                        for item in subscriptions.values {
                            item.receiveSilence()
                        }
                    }
                }
            } catch is CancellationError {
                return
            } catch {
                AppLog.externalWallpapers
                    .error(
                        "spectrum silence timer failed: \(error.localizedDescription, privacy: .public)"
                    )
            }
        }
    }

    private func audioFailed(_ error: Error) {
        audioError = error.localizedDescription
        audioRunning = false
        silenceTask?.cancel()
        silenceTask = nil
        AppLog.externalWallpapers
            .error("system audio capture failed: \(error.localizedDescription, privacy: .public)")
        for item in subscriptions.values {
            item.receiveSilence()
        }
        if let capture {
            self.capture = nil
            Task {
                do {
                    try await capture.stop()
                } catch {
                    AppLog.externalWallpapers
                        .error(
                            "system audio cleanup failed: \(error.localizedDescription, privacy: .public)"
                        )
                }
            }
        }
    }

    private func deliverSceneSpectrum(_ values: [Float]) {
        lastSpectrumAt = Date()
        sentSilence = false
        for item in subscriptions.values where item.sceneSpectrum {
            item.receiveSceneSpectrum(values)
        }
    }

    private func deliverSpectrum(_ values: [Float]) {
        lastSpectrumAt = Date()
        sentSilence = false
        for item in subscriptions.values where item.spectrum {
            item.receiveSpectrum(values)
        }
    }
}
