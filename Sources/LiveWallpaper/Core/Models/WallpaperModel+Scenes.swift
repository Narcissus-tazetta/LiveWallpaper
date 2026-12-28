import AppKit
import Foundation

enum SceneAIWork: Equatable {
    case separating
    case downloadingModel(Double)
    case estimatingDepth
}

enum SceneBakeError: LocalizedError {
    case insufficientDiskSpace(requiredBytes: Int64, availableBytes: Int64)

    var errorDescription: String? {
        switch self {
        case let .insufficientDiskSpace(required, available):
            let formatter = ByteCountFormatter()
            formatter.countStyle = .file
            let reqText = formatter.string(fromByteCount: required)
            let availText = formatter.string(fromByteCount: available)
            let template = NSLocalizedString(
                "空き容量が不足しているため、動画の書き出しを中止しました(必要: %@、空き: %@)",
                comment: ""
            )
            return String(format: template, reqText, availText)
        }
    }
}

extension Notification.Name {
    /// object: the video path whose baked video was rewritten.
    static let sceneDidBake = Notification.Name("SceneDidBake")
    /// object: the video path whose bake failed, userInfo: ["error": errorDescription].
    static let sceneBakeDidFail = Notification.Name("SceneBakeDidFail")
}

private final class SceneSaveCoordinator: @unchecked Sendable {
    static let shared = SceneSaveCoordinator()
    private let lock = NSLock()
    private var cancelledGenerations: Set<UUID> = []
    private var generationResults: [UUID: Result<[URL], Error>] = [:]

    func cancel(_ generation: UUID) {
        lock.withLock {
            _ = cancelledGenerations.insert(generation)
        }
    }

    func isCancelled(_ generation: UUID) -> Bool {
        lock.withLock {
            cancelledGenerations.contains(generation)
        }
    }

    func cleanup(_ generation: UUID) {
        lock.withLock {
            cancelledGenerations.remove(generation)
            generationResults.removeValue(forKey: generation)
        }
    }

    func recordResult(_ generation: UUID, result: Result<[URL], Error>) {
        lock.withLock {
            generationResults[generation] = result
        }
    }

    func takeResult(_ generation: UUID) -> Result<[URL], Error>? {
        lock.withLock {
            generationResults.removeValue(forKey: generation)
        }
    }
}

/// Still-image wallpapers built from layers. A scene is baked into an ordinary video
/// at its library path, so every feature that plays videos (lock screen, screen
/// saver, thumbnails, playlists, schedules) uses it unchanged, while the desktop
/// draws the scene live on top of that video to react to the cursor.
@MainActor
extension WallpaperModel {
    /// Seconds after the last edit before the baked video is rewritten. A bake of a
    /// 4K loop takes tens of seconds and an edit cancels it, so it waits for a real
    /// pause; leaving the scene in the editor starts it at once (bakeSceneNowIfPending).
    private static let sceneBakeDelay: TimeInterval = 5
    /// Time for a reloaded video to show its first frame.
    private static let sceneHandOverDelay: TimeInterval = 1.0

    func isScene(path: String) -> Bool {
        sceneDocumentsByPath.contains(path)
    }

    func setBakeQuality(_ quality: BakeQuality) {
        guard bakeQuality != quality else { return }
        bakeQuality = quality
        UserDefaults.standard.set(quality.rawValue, forKey: PrefsKey.bakeQuality)
    }

    /// Scenes only ever live in the app's own folder, so this reads local files only
    /// (restoreState must not stat external volumes).
    func restoreScenes() {
        guard let cacheDirectory = cacheDirectoryURL()?.path else {
            return
        }
        let externalDirectory = ExternalWallpaperProviderMonitor.bakedScenesDirectoryURL.path
        var restored = SceneLibrary()
        var fromNewerVersion: Set<String> = []
        var unbaked: [String] = []
        var candidatePaths = Set(libraryVideoPaths)
        if let current = currentVideoPath {
            candidatePaths.insert(current)
        }
        for path in videoOverrideByScreenID.values {
            candidatePaths.insert(path)
        }
        var toRead: Set<String> = []
        for path in candidatePaths
            where path.hasPrefix(cacheDirectory) || path.hasPrefix(externalDirectory)
        {
            // One newer than its video is about to be baked, or asks about its scripts.
            if let note = SceneRestoreNote.current(videoPath: path),
               !SceneStore.isNewerThanVideo(videoPath: path)
            {
                restored.addUnread(path, note: note)
            } else {
                toRead.insert(path)
            }
        }
        let loadedScenes = SceneStore.loadForRestore(videoPaths: toRead)
        for (path, loaded) in loadedScenes {
            do {
                let document = try SceneScriptPermissions.restored(loaded.get(), path: path)
                restored[path] = document
                noteForNextLaunch(document, path: path)
                if SceneStore.isNewerThanVideo(videoPath: path) {
                    if document.hasUnapprovedScripts {
                        sceneVideosAwaitingScriptApproval.insert(path)
                    } else {
                        unbaked.append(path)
                    }
                }
            } catch let error as StoredFormat.NewerVersionError {
                fromNewerVersion.insert(path)
                AppLog.windowRefresh.error(
                    "scene from a newer format path=\(path, privacy: .public) version=\(error.found, privacy: .public)"
                )
            } catch {
                AppLog.windowRefresh.error(
                    "scene unreadable path=\(path, privacy: .public) error=\(error.localizedDescription, privacy: .public)"
                )
            }
        }
        sceneDocumentsByPath = restored
        scenesFromNewerVersion = fromNewerVersion
        Self.removeAbandonedBakeFiles(in: URL(fileURLWithPath: cacheDirectory))
        // The app quit before an edit was baked.
        for path in unbaked {
            scheduleSceneBake(path: path)
        }
        startSceneTimeOfDayUpdates()
    }

    private func noteForNextLaunch(_ document: SceneDocument, path: String) {
        do {
            try SceneRestoreNote(document, videoPath: path)?.write(videoPath: path)
        } catch {
            // The next launch reads the scene itself.
            AppLog.windowRefresh.error(
                "scene restore note not written path=\(path, privacy: .public) error=\(error.localizedDescription, privacy: .public)"
            )
        }
    }

    /// Makes a one-layer scene from a still image and bakes it. Returns the video path
    /// to register, or nil after reporting the failure.
    func importStillImageAsScene(from sourceURL: URL, targetDirectory: URL) async -> URL? {
        let videoURL = targetDirectory.appendingPathComponent("wallpaper-\(UUID().uuidString).mp4")
        mediaImportErrorMessage = nil
        mediaImportProgress = 0
        isImportingMedia = true
        defer {
            isImportingMedia = false
            activeMediaImportTask = nil
        }
        // Held in activeMediaImportTask so the import's cancel button stops the bake.
        let task = Task { () -> Result<URL, Error> in
            do {
                // Off the main thread: downscaling a large photo takes seconds.
                let (layer, size) = try await Task.detached(priority: .userInitiated) {
                    try SceneStore.importImage(at: sourceURL, videoPath: videoURL.path)
                }.value
                try Task.checkCancellation()
                let document = SceneDocument(
                    canvasWidth: Int(size.width), canvasHeight: Int(size.height), layers: [layer]
                )
                try SceneStore.save(document, videoPath: videoURL.path)
                try await bakeScene(document, videoPath: videoURL.path)
                sceneDocumentsByPath[videoURL.path] = document
                return .success(videoURL)
            } catch {
                return .failure(error)
            }
        }
        activeMediaImportTask = task
        switch await task.value {
        case let .success(url):
            mediaImportProgress = 1
            return url
        case let .failure(error):
            removeLeftovers(of: [SceneStore.folderURL(forVideoPath: videoURL.path), videoURL])
            if error is CancellationError {
                mediaImportErrorMessage = localizedString("変換をキャンセルしました")
                return nil
            }
            AppLog.windowRefresh
                .error("still import failed: \(error.localizedDescription, privacy: .public)")
            mediaImportErrorMessage = localizedString("画像を壁紙にできませんでした。")
                + " " + error.localizedDescription
            return nil
        }
    }

    /// A scene that arrived in a package, next to its already imported baked video.
    /// A new effect for the editor. An effect that reads a tiling pattern gets one
    /// written into the scene folder; nil (with the reason shown) when that fails.
    func makeSceneEffect(_ kind: SceneEffectKind, path: String) -> SceneEffect? {
        var effect = SceneEffect(kind: kind)
        guard let pattern = ScenePatternGenerator.pattern(for: kind) else {
            return effect
        }
        do {
            effect.patternFile = try SceneStore.writeImage(
                ScenePatternGenerator.image(pattern), prefix: "pattern", videoPath: path
            )
        } catch {
            AppLog.windowRefresh
                .error("scene pattern not written: \(error.localizedDescription, privacy: .public)")
            sceneErrorMessage = error.localizedDescription
            return nil
        }
        return effect
    }

    /// `asksAgain`: a package someone sent replaced the scene, so its scripts and its
    /// sound reaction wait for the user again. Otherwise scripts the user allowed
    /// (the same code at this path) keep running.
    func registerImportedScene(_ document: SceneDocument, path: String, asksAgain: Bool = false) {
        if asksAgain {
            SceneScriptPermissions.revoke(document, path: path)
            SceneSoundReaction.setEnabled(false, videoPath: path)
        }
        let document = SceneScriptPermissions.restored(document, path: path)
        sceneDocumentsByPath[path] = document
        if SceneStore.isNewerThanVideo(videoPath: path) {
            sceneStaleVideoPaths.insert(path)
        }
        refreshCursorEffects()
        if document.usesTimeOfDay {
            scheduleNextSceneTimeOfDayUpdate(after: Date())
        }
    }

    // MARK: - Editing

    /// `coalescing` lets a run of edits to the same fields (a slider drag) become one
    /// undo step; pass false for edits that must always be a step of their own.
    func updateScene(_ document: SceneDocument, path: String, coalescing: Bool = true) {
        guard let previous = sceneDocumentsByPath[path], previous != document else {
            return
        }
        let key: String?
        do {
            key = coalescing ? try document.changeKey(from: previous) : nil
        } catch {
            sceneErrorMessage = error.localizedDescription
            AppLog.windowRefresh
                .error("scene diff failed: \(error.localizedDescription, privacy: .public)")
            return
        }
        sceneHistories[path, default: EditHistory()].record(previous, coalescingKey: key)
        applyEditedScene(document, path: path)
    }

    func canUndoScene(path: String) -> Bool {
        sceneHistories[path]?.canUndo ?? false
    }

    func canRedoScene(path: String) -> Bool {
        sceneHistories[path]?.canRedo ?? false
    }

    func undoScene(path: String) {
        stepSceneHistory(path: path) { history, current in history.undo(current: current) }
    }

    func redoScene(path: String) {
        stepSceneHistory(path: path) { history, current in history.redo(current: current) }
    }

    /// Ends the current drag or key repeat, so the next edit is a new undo step.
    func breakSceneHistoryCoalescing() {
        for path in sceneHistories.keys {
            sceneHistories[path]?.breakCoalescing()
        }
    }

    private func stepSceneHistory(
        path: String,
        _ step: (inout EditHistory<SceneDocument>, SceneDocument) -> SceneDocument?
    ) {
        guard var history = sceneHistories[path], let current = sceneDocumentsByPath[path],
              let restored = step(&history, current)
        else {
            return
        }
        sceneHistories[path] = history
        applyEditedScene(restored, path: path)
    }

    /// The preview and the desktop follow the edit at once; writing scene.json and
    /// baking wait for the edits to pause.
    private func applyEditedScene(_ document: SceneDocument, path: String) {
        sceneErrorMessage = nil
        let previous = sceneDocumentsByPath[path]
        sceneDocumentsByPath[path] = document
        sceneScriptIssues[path] = []
        scheduleSceneSave(path: path)
        refreshScenePresetTrial(path: path)
        if previous?.usesTimeOfDay != document.usesTimeOfDay || previous?.timeBands != document
            .timeBands
        {
            scheduleNextSceneTimeOfDayUpdate(after: Date())
        }
        guard previous.map({ !document.rendersSame(as: $0) }) ?? true else {
            return
        }
        // Marks the video stale first, so the desktop draws the edit live until the
        // new video is baked.
        scheduleSceneBake(path: path)
        refreshCursorEffects()
    }

    // MARK: - Saving

    /// Seconds after the last edit before scene.json is written. A drag sends an edit
    /// per frame; writing each one cost more main thread time than drawing it.
    private static let sceneSaveDelay: TimeInterval = 0.4
    /// Serial, so writes land in the order the edits were made.
    private static let sceneSaveQueue = DispatchQueue(
        label: "com.sakana.livewallpaper.scene-save",
        qos: .utility
    )

    private func scheduleSceneSave(path: String) {
        sceneSaveWorkItems.removeValue(forKey: path)?.cancel()
        if let inFlight = sceneSaveGenerations[path] {
            SceneSaveCoordinator.shared.cancel(inFlight)
        }
        let workItem = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                self?.writeScene(path: path)
            }
        }
        sceneSaveWorkItems[path] = workItem
        scenesSaving.insert(path)
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.sceneSaveDelay, execute: workItem)
    }

    private func writeScene(path: String) {
        sceneSaveWorkItems[path] = nil
        guard let document = sceneDocumentsByPath[path] else {
            scenesSaving.remove(path)
            return
        }
        if let previous = sceneSaveGenerations[path] {
            SceneSaveCoordinator.shared.cancel(previous)
        }
        let generation = UUID()
        sceneSaveGenerations[path] = generation

        let folder = SceneStore.folderURL(forVideoPath: path)

        Self.sceneSaveQueue.async { [weak self] in
            if SceneSaveCoordinator.shared.isCancelled(generation) {
                SceneSaveCoordinator.shared.cleanup(generation)
                return
            }

            let data: Data
            do {
                data = try SceneStore.encode(document, folder: folder)
            } catch {
                SceneSaveCoordinator.shared.recordResult(generation, result: .failure(error))
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        self?.finishSceneSave(path: path, generation: generation)
                    }
                }
                return
            }

            if SceneSaveCoordinator.shared.isCancelled(generation) {
                SceneSaveCoordinator.shared.cleanup(generation)
                return
            }

            let result: Result<[URL], Error>
            do {
                try SceneStore.write(data, videoPath: path)
                result = .success(Self.scenePruneCandidates(in: folder))
            } catch {
                result = .failure(error)
            }

            SceneSaveCoordinator.shared.recordResult(generation, result: result)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self?.finishSceneSave(path: path, generation: generation)
                }
            }
        }
    }

    private func finishSceneSave(path: String, generation: UUID) {
        let result = SceneSaveCoordinator.shared.takeResult(generation)
        SceneSaveCoordinator.shared.cleanup(generation)
        guard sceneSaveGenerations[path] == generation, let result else {
            return
        }
        sceneSaveGenerations[path] = nil
        switch result {
        case let .failure(error):
            sceneSaveFailures[path] = error.localizedDescription
            AppLog.windowRefresh
                .error("scene save failed: \(error.localizedDescription, privacy: .public)")
        case let .success(candidates):
            sceneSaveFailures[path] = nil
            if sceneSaveWorkItems[path] == nil, let document = sceneDocumentsByPath[path] {
                pruneSceneFiles(document, path: path, candidates: candidates)
            }
        }
        if sceneSaveWorkItems[path] == nil {
            scenesSaving.remove(path)
        }
    }

    /// Writes pending edits now and waits for them to reach the disk: before quitting,
    /// and before anything reads scene.json.
    func flushSceneSave(path: String) {
        if sceneSaveWorkItems.removeValue(forKey: path)?.cancel() != nil {
            writeScene(path: path)
        }
        Self.sceneSaveQueue.sync {}
        if let generation = sceneSaveGenerations[path] {
            finishSceneSave(path: path, generation: generation)
        }
    }

    func flushAllSceneSaves() {
        for path in Array(sceneSaveWorkItems.keys) {
            sceneSaveWorkItems.removeValue(forKey: path)?.cancel()
            writeScene(path: path)
        }
        Self.sceneSaveQueue.sync {}
        for path in Array(sceneSaveGenerations.keys) {
            if let generation = sceneSaveGenerations[path] {
                finishSceneSave(path: path, generation: generation)
            }
        }
    }

    func retrySceneSave(path: String) {
        guard sceneDocumentsByPath[path] != nil else {
            return
        }
        sceneSaveWorkItems.removeValue(forKey: path)?.cancel()
        scenesSaving.insert(path)
        writeScene(path: path)
    }

    /// Drops unsaved edits of a scene being removed, so a late write does not
    /// recreate its folder.
    func discardSceneSave(path: String) {
        sceneSaveWorkItems.removeValue(forKey: path)?.cancel()
        let generation = sceneSaveGenerations.removeValue(forKey: path)
        if let generation {
            SceneSaveCoordinator.shared.cancel(generation)
        }
        Self.sceneSaveQueue.sync {}
        if let generation {
            SceneSaveCoordinator.shared.cleanup(generation)
        }
        scenesSaving.remove(path)
        sceneSaveFailures[path] = nil
    }

    /// Adds the images above the existing layers in the order given, as one edit.
    /// Returns the id of the topmost new layer, or nil when none could be added.
    func addSceneLayers(from imageURLs: [URL], path: String) async -> UUID? {
        guard sceneDocumentsByPath[path] != nil, !imageURLs.isEmpty else {
            return nil
        }
        sceneLayerImportCounts[path, default: 0] += 1
        defer {
            sceneLayerImportCounts[path, default: 1] -= 1
            if sceneLayerImportCounts[path] == 0 {
                sceneLayerImportCounts[path] = nil
            }
        }
        // Downscaling a large photo takes seconds, so it runs off the main thread.
        let stagingVideoPath = Self.sceneStagingVideoPath()
        let stagingFolder = SceneStore.folderURL(forVideoPath: stagingVideoPath)
        defer {
            removeLeftovers(of: [stagingFolder])
        }
        // One at a time: decoding several huge photos at once multiplies peak memory.
        let results = await Task.detached(priority: .userInitiated) {
            imageURLs.map { imageURL in
                Result { try SceneStore.importImage(at: imageURL, videoPath: stagingVideoPath).0 }
            }
        }.value

        guard var document = sceneDocumentsByPath[path] else {
            return nil
        }
        var added: [SceneLayer] = []
        var failure: Error?
        for result in results {
            do {
                let layer = try result.get()
                try adoptStagedSceneFile(layer.imageFile, from: stagingFolder, path: path)
                added.append(layer)
            } catch {
                failure = error
                AppLog.windowRefresh
                    .error(
                        "adding scene layer failed: \(error.localizedDescription, privacy: .public)"
                    )
            }
        }
        if let failure {
            sceneErrorMessage = failure.localizedDescription
        }
        guard !added.isEmpty else {
            return nil
        }
        document.layers.append(contentsOf: added)
        updateScene(document, path: path, coalescing: false)
        return added.last?.id
    }

    /// Adds a video that loops in place of a picture, above the existing layers.
    func addSceneVideoLayer(from videoURL: URL, path: String) async -> UUID? {
        guard sceneDocumentsByPath[path] != nil else {
            return nil
        }
        let stagingVideoPath = Self.sceneStagingVideoPath()
        let stagingFolder = SceneStore.folderURL(forVideoPath: stagingVideoPath)
        defer {
            removeLeftovers(of: [stagingFolder])
        }
        do {
            try FileManager.default.createDirectory(
                at: stagingFolder,
                withIntermediateDirectories: true
            )
            let layer = try await SceneStore.importVideo(at: videoURL, videoPath: stagingVideoPath)
            guard var document = sceneDocumentsByPath[path] else {
                return nil
            }
            try adoptStagedSceneFile(layer.imageFile, from: stagingFolder, path: path)
            try adoptStagedSceneFile(layer.videoFile!, from: stagingFolder, path: path)
            document.layers.append(layer)
            updateScene(document, path: path, coalescing: false)
            return layer.id
        } catch {
            AppLog.windowRefresh
                .error(
                    "adding scene video layer failed: \(error.localizedDescription, privacy: .public)"
                )
            sceneErrorMessage = error.localizedDescription
            return nil
        }
    }

    func addSceneParticleLayer(_ preset: SceneParticlePreset, name: String, path: String) -> UUID? {
        guard var document = sceneDocumentsByPath[path] else {
            return nil
        }
        let layer = SceneLayer(name: name, particles: SceneParticles(preset: preset))
        document.layers.append(layer)
        updateScene(document, path: path, coalescing: false)
        return layer.id
    }

    /// Adds a simulated particle layer that starts as soft lights rising from the
    /// bottom, drawn with a generated round sprite.
    func addSceneParticleSystemLayer(name: String, path: String) -> UUID? {
        guard var document = sceneDocumentsByPath[path] else {
            return nil
        }
        let texture: String
        do {
            texture = try SceneStore.writeImage(
                Self.softDotImage(),
                prefix: "particle",
                videoPath: path
            )
        } catch {
            sceneErrorMessage = error.localizedDescription
            AppLog.windowRefresh
                .error(
                    "writing particle sprite failed: \(error.localizedDescription, privacy: .public)"
                )
            return nil
        }
        let system = SceneParticleSystem.risingLights(
            canvasWidth: Double(document.canvasWidth),
            canvasHeight: Double(document.canvasHeight),
            textureFile: texture
        )
        let layer = SceneLayer(name: name, particleSystem: system)
        document.layers.append(layer)
        updateScene(document, path: path, coalescing: false)
        return layer.id
    }

    /// Imports a glTF or GLB file as a model layer above the existing layers; the scene
    /// gets its stage from the first model, with the default light when it has no lights.
    func addSceneModelLayer(from modelURL: URL, path: String) async -> UUID? {
        guard let current = sceneDocumentsByPath[path] else {
            return nil
        }
        let stagingVideoPath = Self.sceneStagingVideoPath()
        let stagingFolder = SceneStore.folderURL(forVideoPath: stagingVideoPath)
        defer {
            removeLeftovers(of: [stagingFolder])
        }
        do {
            let (width, height) = (current.canvasWidth, current.canvasHeight)
            let result = try await Task.detached(priority: .userInitiated) {
                try FileManager.default.createDirectory(
                    at: stagingFolder,
                    withIntermediateDirectories: true
                )
                let result = try SceneModelImporter.importModel(
                    at: modelURL,
                    canvasWidth: width,
                    canvasHeight: height
                )
                for file in result.files {
                    try file.data.write(to: stagingFolder.appendingPathComponent(file.name))
                }
                return result
            }.value
            guard var document = sceneDocumentsByPath[path] else {
                return nil
            }
            for file in result.files {
                try adoptStagedSceneFile(file.name, from: stagingFolder, path: path)
            }
            if let rig = result.rig {
                document.rigs[rig.id] = rig.skeleton
            }
            if document.modelStage == nil {
                document.modelStage = result.stage ?? SceneModelStage()
            }
            document.layers.append(result.layer)
            updateScene(document, path: path, coalescing: false)
            return result.layer.id
        } catch {
            AppLog.windowRefresh
                .error(
                    "adding scene model layer failed: \(error.localizedDescription, privacy: .public)"
                )
            sceneErrorMessage = error.localizedDescription
            return nil
        }
    }

    func addSceneTextLayer(string: String, name: String, path: String) -> UUID? {
        guard var document = sceneDocumentsByPath[path] else {
            return nil
        }
        let layer = SceneLayer(name: name, text: SceneText(string: string))
        document.layers.append(layer)
        updateScene(document, path: path, coalescing: false)
        return layer.id
    }

    /// Copies an image into the scene folder for a particle system and hands its file
    /// name to `apply`, which must make the scene name it before anything else edits it.
    func importSceneParticleImage(from imageURL: URL, path: String, apply: (String) -> Void) async {
        let stagingVideoPath = Self.sceneStagingVideoPath()
        let stagingFolder = SceneStore.folderURL(forVideoPath: stagingVideoPath)
        defer {
            removeLeftovers(of: [stagingFolder])
        }
        do {
            let layer = try await Task.detached(priority: .userInitiated) {
                try SceneStore.importImage(at: imageURL, videoPath: stagingVideoPath).0
            }.value
            guard sceneDocumentsByPath[path] != nil else {
                return
            }
            try adoptStagedSceneFile(layer.imageFile, from: stagingFolder, path: path)
            apply(layer.imageFile)
        } catch {
            sceneErrorMessage = error.localizedDescription
            AppLog.windowRefresh
                .error(
                    "importing particle image failed: \(error.localizedDescription, privacy: .public)"
                )
        }
    }

    /// White, fading from opaque at the centre to clear at the edge.
    private static func softDotImage() throws -> CGImage {
        let size = 64
        guard let context = CGContext(
            data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ),
            let gradient = CGGradient(
                colorsSpace: CGColorSpace(name: CGColorSpace.sRGB)!,
                colors: [
                    CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1),
                    CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0)
                ] as CFArray,
                locations: [0, 1]
            )
        else {
            throw SceneStore.StoreError.unreadableImage("particle sprite")
        }
        let center = CGPoint(x: Double(size) / 2, y: Double(size) / 2)
        context.drawRadialGradient(
            gradient,
            startCenter: center,
            startRadius: 0,
            endCenter: center,
            endRadius: Double(size) / 2,
            options: []
        )
        guard let image = context.makeImage() else {
            throw SceneStore.StoreError.unreadableImage("particle sprite")
        }
        return image
    }

    // MARK: - AI

    /// Splits the layer into its subject (a new layer above) and the background with
    /// the subject's place filled in (this layer).
    func separateSceneForeground(layerID: UUID, path: String) {
        guard sceneAIWork[layerID] == nil,
              let layer = sceneDocumentsByPath[path]?.layers.first(where: { $0.id == layerID }),
              layer.kind == .image
        else {
            return
        }
        let imageURL = SceneStore.imageURL(layer, videoPath: path)
        let foregroundName = String(format: localizedString("%@(前景)"), layer.name)
        let backgroundName = String(format: localizedString("%@(背景)"), layer.name)
        let stagingVideoPath = Self.sceneStagingVideoPath()
        let stagingFolder = SceneStore.folderURL(forVideoPath: stagingVideoPath)
        sceneAIWork[layerID] = .separating
        retainSceneFile(imageURL)
        Task { [weak self] in
            defer {
                self?.releaseSceneFile(imageURL)
                self?.removeLeftovers(of: [stagingFolder])
            }
            do {
                let (foregroundFile, backgroundFile) = try await Task
                    .detached(priority: .userInitiated) {
                        let separation = try SceneAI.separateForeground(imageURL: imageURL)
                        return try (
                            SceneStore.writeImage(
                                separation.foreground,
                                prefix: "layer",
                                videoPath: stagingVideoPath
                            ),
                            SceneStore.writeImage(
                                separation.background,
                                prefix: "layer",
                                videoPath: stagingVideoPath
                            )
                        )
                    }.value
                guard let self else {
                    return
                }
                sceneAIWork[layerID] = nil
                guard var document = sceneDocumentsByPath[path],
                      let index = document.layers.firstIndex(where: { $0.id == layerID })
                else {
                    return
                }
                try adoptStagedSceneFile(foregroundFile, from: stagingFolder, path: path)
                try adoptStagedSceneFile(backgroundFile, from: stagingFolder, path: path)
                document.layers[index].imageFile = backgroundFile
                document.layers[index].name = backgroundName
                let foreground = document.layers[index].separatedForeground(
                    name: foregroundName,
                    imageFile: foregroundFile
                )
                document.layers.insert(foreground, at: index + 1)
                document.linkLayer(foreground.id, likeLayer: layerID)
                updateScene(document, path: path, coalescing: false)
            } catch {
                self?.sceneAIWork[layerID] = nil
                self?.sceneErrorMessage = error.localizedDescription
                AppLog.windowRefresh
                    .error(
                        "foreground separation failed: \(error.localizedDescription, privacy: .public)"
                    )
            }
        }
    }

    /// Estimates a depth map for the layer, downloading the model the first time.
    func estimateSceneDepth(layerID: UUID, path: String) {
        guard sceneAIWork[layerID] == nil,
              let layer = sceneDocumentsByPath[path]?.layers.first(where: { $0.id == layerID }),
              layer.kind == .image
        else {
            return
        }
        let imageURL = SceneStore.imageURL(layer, videoPath: path)
        let stagingVideoPath = Self.sceneStagingVideoPath()
        let stagingFolder = SceneStore.folderURL(forVideoPath: stagingVideoPath)
        retainSceneFile(imageURL)
        Task { [weak self] in
            defer {
                self?.releaseSceneFile(imageURL)
                self?.removeLeftovers(of: [stagingFolder])
            }
            do {
                if !SceneAI.isDepthModelInstalled {
                    self?.sceneAIWork[layerID] = .downloadingModel(0)
                    try await SceneAI.installDepthModel { value in
                        Task { @MainActor in
                            if case .downloadingModel = self?.sceneAIWork[layerID] {
                                self?.sceneAIWork[layerID] = .downloadingModel(value)
                            }
                        }
                    }
                }
                self?.sceneAIWork[layerID] = .estimatingDepth
                let file = try await Task.detached(priority: .userInitiated) {
                    try SceneStore.writeImage(
                        SceneAI.estimateDepth(imageURL: imageURL), prefix: "depth",
                        videoPath: stagingVideoPath
                    )
                }.value
                guard let self else {
                    return
                }
                sceneAIWork[layerID] = nil
                guard var document = sceneDocumentsByPath[path],
                      let index = document.layers.firstIndex(where: { $0.id == layerID })
                else {
                    return
                }
                try adoptStagedSceneFile(file, from: stagingFolder, path: path)
                document.layers[index].depthFile = file
                updateScene(document, path: path, coalescing: false)
            } catch {
                self?.sceneAIWork[layerID] = nil
                self?.sceneErrorMessage = error.localizedDescription
                AppLog.windowRefresh
                    .error(
                        "depth estimation failed: \(error.localizedDescription, privacy: .public)"
                    )
            }
        }
    }

    /// Moves the effect's painted area onto a layer of its own right above, taking the
    /// effect with it, and fills that place in this layer from its surroundings. Moving
    /// a separate layer moves the area's outline too, where an effect painted in place
    /// only bends what is inside. Returns the new layer's id.
    func moveScenePaintedAreaToOwnLayer(
        effectID: UUID,
        layerID: UUID,
        path: String
    ) async -> UUID? {
        guard sceneAIWork[layerID] == nil,
              let layer = sceneDocumentsByPath[path]?.layers.first(where: { $0.id == layerID }),
              layer.kind == .image,
              let maskFile = layer.effects.first(where: { $0.id == effectID })?.maskFile
        else {
            return nil
        }
        let folder = SceneStore.folderURL(forVideoPath: path)
        let imageURL = SceneStore.imageURL(layer, videoPath: path)
        let maskURL = folder.appendingPathComponent(maskFile)
        let areaName = String(format: localizedString("%@(切り出し)"), layer.name)
        let stagingVideoPath = Self.sceneStagingVideoPath()
        let stagingFolder = SceneStore.folderURL(forVideoPath: stagingVideoPath)
        sceneAIWork[layerID] = .separating
        retainSceneFile(imageURL)
        retainSceneFile(maskURL)
        defer {
            sceneAIWork[layerID] = nil
            releaseSceneFile(imageURL)
            releaseSceneFile(maskURL)
            removeLeftovers(of: [stagingFolder])
        }
        do {
            let (areaFile, restFile, bounds) = try await Task.detached(priority: .userInitiated) {
                let separation = try SceneAI.separateArea(imageURL: imageURL, maskURL: maskURL)
                let small = try SceneStore.readPaintImage(
                    maskFile,
                    width: 256,
                    height: 256,
                    target: .mask,
                    videoPath: path
                )
                return try (
                    SceneStore.writeImage(
                        separation.foreground,
                        prefix: "layer",
                        videoPath: stagingVideoPath
                    ),
                    SceneStore.writeImage(
                        separation.background,
                        prefix: "layer",
                        videoPath: stagingVideoPath
                    ),
                    SceneAreaBounds.of(small, width: 256, height: 256)
                )
            }.value
            guard var document = sceneDocumentsByPath[path],
                  let index = document.layers.firstIndex(where: { $0.id == layerID }),
                  let effectIndex = document.layers[index].effects
                  .firstIndex(where: { $0.id == effectID })
            else {
                return nil
            }
            // Repainted or undone meanwhile: the cut-out no longer matches the area.
            guard document.layers[index].effects[effectIndex].maskFile == maskFile,
                  document.layers[index].imageFile == layer.imageFile
            else {
                sceneErrorMessage = localizedString("切り出している間に範囲が変わったので、中止しました。もう一度お試しください。")
                return nil
            }
            try adoptStagedSceneFile(areaFile, from: stagingFolder, path: path)
            try adoptStagedSceneFile(restFile, from: stagingFolder, path: path)

            let rest = document.layers[index]
            // The other effects stay on both, so the area looks as it did before.
            var area = rest.duplicated(name: areaName)
            area.imageFile = areaFile
            var moved = rest.effects[effectIndex]
            moved.maskFile = nil
            moved.areaBounds = bounds
            area.effects[effectIndex] = moved
            document.layers[index].imageFile = restFile
            document.layers[index].effects.remove(at: effectIndex)
            document.layers.insert(area, at: index + 1)
            document.linkLayer(area.id, likeLayer: layerID)
            updateScene(document, path: path, coalescing: false)
            return area.id
        } catch {
            sceneErrorMessage = error.localizedDescription
            AppLog.windowRefresh
                .error(
                    "moving painted area failed: \(error.localizedDescription, privacy: .public)"
                )
            return nil
        }
    }

    /// Puts an independent copy right above the layer and returns its id.
    func duplicateSceneLayer(id: UUID, path: String) -> UUID? {
        guard var document = sceneDocumentsByPath[path],
              let index = document.layers.firstIndex(where: { $0.id == id })
        else {
            return nil
        }
        let layer = document.layers[index]
        let copy = layer.duplicated(name: String(format: localizedString("%@ のコピー"), layer.name))
        document.layers.insert(copy, at: index + 1)
        document.linkLayer(copy.id, likeLayer: id)
        updateScene(document, path: path, coalescing: false)
        return copy.id
    }

    /// Moves the layer to `destination` (an index into the layers, bottom to top).
    func moveSceneLayer(id: UUID, to destination: Int, path: String) {
        guard var document = sceneDocumentsByPath[path],
              let index = document.layers.firstIndex(where: { $0.id == id }),
              document.layers.indices.contains(destination), destination != index
        else {
            return
        }
        let layer = document.layers.remove(at: index)
        document.layers.insert(layer, at: destination)
        updateScene(document, path: path, coalescing: false)
    }

    /// Keeps the state the editor compares the scene against.
    func recordSceneComparison(path: String) {
        guard let document = sceneDocumentsByPath[path] else {
            return
        }
        let previous = sceneComparisonSnapshots[path] ?? []
        sceneComparisonSnapshots[path] = [document] + previous.filter { $0 != document }.prefix(2)
    }

    func removeSceneLayer(id: UUID, path: String) {
        guard var document = sceneDocumentsByPath[path],
              let index = document.layers.firstIndex(where: { $0.id == id }),
              document.layers.count > 1
        else {
            return
        }
        let removed = document.layers.remove(at: index)
        if removed.modelPlacement != nil {
            if let rig = removed.model?.skeleton,
               !document.layers.contains(where: { $0.model?.skeleton == rig })
            {
                document.rigs[rig] = nil
            }
            // Without imported models the scene's own camera lights its models again.
            if !document.layers.contains(where: { $0.modelPlacement != nil }) {
                document.modelStage = nil
            }
        }
        updateScene(document, path: path, coalescing: false)
    }

    /// Points the effect at a newly painted mask or flow file (nil: whole layer / still).
    /// `bounds` is the painted area of a mask.
    func setScenePaintFile(
        _ fileName: String?,
        kind: ScenePaintOverride.Target,
        effectID: UUID,
        layerID: UUID,
        path: String,
        bounds: SceneAreaBounds? = nil
    ) {
        guard var document = sceneDocumentsByPath[path],
              let layerIndex = document.layers.firstIndex(where: { $0.id == layerID })
        else {
            return
        }
        // A particle layer's own area uses the layer's id.
        if effectID == layerID, document.layers[layerIndex].particles != nil {
            document.layers[layerIndex].particles?.maskFile = fileName
            updateScene(document, path: path, coalescing: false)
            return
        }
        guard let effectIndex = document.layers[layerIndex].effects
            .firstIndex(where: { $0.id == effectID })
        else {
            return
        }
        switch kind {
        case .mask:
            document.layers[layerIndex].effects[effectIndex].maskFile = fileName
            document.layers[layerIndex].effects[effectIndex]
                .areaBounds = fileName == nil ? nil : bounds
        case .timeOffset:
            document.layers[layerIndex].effects[effectIndex].timeOffsetFile = fileName
        case .flow:
            document.layers[layerIndex].effects[effectIndex].flowFile = fileName
        }
        updateScene(document, path: path, coalescing: false)
    }

    /// Deletes images in the scene folder that neither the scene, its undo history,
    /// its comparison state nor a running task uses: removed layers, and masks replaced by a newer
    /// stroke.
    func pruneSceneFiles(_ document: SceneDocument, path: String) {
        // A pending or failed save leaves the disk document owning its old assets.
        guard sceneSaveGenerations[path] == nil, sceneSaveWorkItems[path] == nil,
              sceneSaveFailures[path] == nil else { return }
        let candidates = Self.scenePruneCandidates(in: SceneStore.folderURL(forVideoPath: path))
        pruneSceneFiles(document, path: path, candidates: candidates)
    }

    func pruneSceneTrialFiles(_ files: [URL], path: String) {
        // Trial copies do not belong to the disk document; applying a trial makes
        // the live document protect them before releasing their retain counts.
        guard let document = sceneDocumentsByPath[path] else { return }
        pruneSceneFiles(document, path: path, candidates: files)
    }

    private func pruneSceneFiles(_ document: SceneDocument, path: String, candidates: [URL]) {
        // Asset publication and retain/release also run on this actor; no suspension
        // may separate this protection check from deletion.
        var used = SceneStore.referencedFiles(of: document)
        used.insert("scene.json")
        used.insert("properties.json")
        let snapshots = (sceneHistories[path]?.snapshots ?? []) +
            (sceneComparisonSnapshots[path] ?? [])
        for snapshot in snapshots {
            used.formUnion(SceneStore.referencedFiles(of: snapshot))
        }
        removeLeftovers(of: candidates.filter {
            !used.contains($0.lastPathComponent) && sceneFilesInUse[$0.path] == nil
        })
    }

    private nonisolated static func scenePruneCandidates(in folder: URL) -> [URL] {
        let names: [String]
        do {
            names = try FileManager.default.contentsOfDirectory(atPath: folder.path)
        } catch {
            AppLog.windowRefresh
                .error("scene folder unreadable: \(error.localizedDescription, privacy: .public)")
            return []
        }
        // Dot files are writes in progress (SceneStore.write), possibly on another thread.
        return names.filter { !$0.hasPrefix(".") }
            .map { folder.appendingPathComponent($0) }
    }

    /// Files written off the main thread go here first, then into the scene folder
    /// once the scene names them: an edit meanwhile prunes files the scene does not name.
    private static func sceneStagingVideoPath() -> String {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("scene-staging-\(UUID().uuidString).mp4").path
    }

    private func adoptStagedSceneFile(
        _ name: String,
        from stagingFolder: URL,
        path: String
    ) throws {
        try FileManager.default.moveItem(
            at: stagingFolder.appendingPathComponent(name),
            to: SceneStore.folderURL(forVideoPath: path).appendingPathComponent(name)
        )
    }

    func retainSceneFile(_ url: URL) {
        sceneFilesInUse[url.path, default: 0] += 1
    }

    func releaseSceneFile(_ url: URL) {
        sceneFilesInUse[url.path, default: 1] -= 1
        if sceneFilesInUse[url.path] == 0 {
            sceneFilesInUse[url.path] = nil
        }
    }

    /// A scene's video is needed when it plays on the lock screen or screen saver, or
    /// when the desktop plays it without live interaction (cursor, audio, media).
    func sceneVideoIsWanted(path: String) -> Bool {
        lockScreenVideoPath == path || screenSaverVideoPath == path
            || currentVideoPath == path
            || videoOverrideByScreenID.values.contains(path)
            || shownVideoPaths.contains(path)
    }

    func hasPlayableBakedVideo(forPath path: String) -> Bool {
        guard FileManager.default.fileExists(atPath: path) else { return false }
        guard !SceneStore.isNewerThanVideo(videoPath: path) else { return false }
        // External import providers generate a tiny 0.5fps placeholder video before
        // the real bake completes; scenes must stay live until the full loop is ready.
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: path),
              let size = attrs[.size] as? Int64, size > 1_000_000
        else {
            return false
        }
        return true
    }

    /// Bakes a scene whose video lags behind its edits, once it is chosen for the
    /// lock screen or the screen saver.
    func bakeSceneVideoIfOutOfDate(path: String?) {
        guard let path, isScene(path: path), sceneBakeWorkItems[path] == nil,
              !scenesBakeRunning.contains(path),
              sceneStaleVideoPaths.contains(path) || SceneStore.isNewerThanVideo(videoPath: path)
        else { return }
        scheduleSceneBake(path: path)
    }

    func scheduleSceneBake(path: String) {
        cancelSceneBake(path: path)
        guard sceneDocumentsByPath[path]?.hasUnapprovedScripts != true else {
            sceneVideosAwaitingScriptApproval.insert(path)
            return
        }
        sceneVideosAwaitingScriptApproval.remove(path)
        sceneBakeFailures[path] = nil
        // The video is out of date either way: the desktop draws the scene live, and
        // scene.json, saved after the edit, stays newer than the video until a bake.
        sceneStaleVideoPaths.insert(path)
        guard sceneVideoIsWanted(path: path) else {
            AppLog.windowRefresh
                .info(
                    "scene bake deferred, not on the lock screen or screen saver path=\(path, privacy: .public)"
                )
            refreshCursorEffects()
            return
        }
        let workItem = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                self?.startSceneBake(path: path)
            }
        }
        sceneBakeWorkItems[path] = workItem
        scenesBaking.insert(path)
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.sceneBakeDelay, execute: workItem)
    }

    /// Starts a bake that is waiting for edits to pause, e.g. when the editor moves
    /// to another wallpaper or closes.
    func bakeSceneNowIfPending(path: String) {
        guard let workItem = sceneBakeWorkItems[path] else {
            return
        }
        workItem.cancel()
        startSceneBake(path: path)
    }

    func bakeAllScenesNowIfPending() {
        for path in Array(sceneBakeWorkItems.keys) {
            bakeSceneNowIfPending(path: path)
        }
    }

    func retrySceneBake(path: String) {
        guard sceneDocumentsByPath[path] != nil else {
            return
        }
        scheduleSceneBake(path: path)
        bakeSceneNowIfPending(path: path)
    }

    func cancelSceneBake(path: String) {
        // A bake stopped before it finished leaves this version free to bake again.
        if sceneBakeWorkItems[path] != nil || scenesBakeRunning.contains(path) {
            shownSceneBakeAttempts.remove(shownSceneBakeAttempt(path: path))
        }
        sceneBakingTimesOfDay[path] = nil
        sceneBakeWorkItems.removeValue(forKey: path)?.cancel()
        sceneBakeTasks.removeValue(forKey: path)?.cancel()
        sceneBakeProgress.removeValue(forKey: path)
        sceneBakeGenerations.removeValue(forKey: path)
        scenesBaking.remove(path)
        scenesBakeRunning.remove(path)
    }

    private func startSceneBake(path: String) {
        sceneBakeWorkItems[path] = nil
        guard let document = sceneDocumentsByPath[path], !document.hasUnapprovedScripts else {
            scenesBaking.remove(path)
            return
        }
        let generation = UUID()
        let timeOfDay = document.timeOfDay(at: Date())
        sceneBakeGenerations[path] = generation
        sceneBakingTimesOfDay[path] = timeOfDay
        scenesBakeRunning.insert(path)
        // The scene stays marked out of date until the hand-over after the bake; a refresh
        // in between must not take this version for one the desktop has not baked yet.
        shownSceneBakeAttempts.insert(shownSceneBakeAttempt(path: path))
        let previousBake = lastSceneBake
        let task = Task { [weak self] in
            await previousBake?.value
            guard let self, !Task.isCancelled else {
                return
            }
            // Other wallpapers may have been chosen during the wait.
            guard sceneVideoIsWanted(path: path) else {
                AppLog.windowRefresh.info(
                    "scene bake dropped, no longer shown path=\(path, privacy: .public)"
                )
                cancelSceneBake(path: path)
                return
            }
            AppLog.windowRefresh.info(
                "scene bake start path=\(path, privacy: .public), quality=\(bakeQuality.rawValue, privacy: .public)"
            )
            let succeeded: Bool
            do {
                try await bakeScene(
                    document,
                    videoPath: path,
                    timeOfDay: timeOfDay,
                    generation: generation
                )
                succeeded = true
            } catch is CancellationError {
                return
            } catch {
                sceneBakeFailures[path] = error.localizedDescription
                sceneErrorMessage = error.localizedDescription
                NotificationCenter.default.post(
                    name: .sceneBakeDidFail,
                    object: path,
                    userInfo: ["error": error.localizedDescription]
                )
                AppLog.windowRefresh
                    .error("scene bake failed: \(error.localizedDescription, privacy: .public)")
                succeeded = false
            }
            guard !Task.isCancelled else {
                return
            }
            sceneBakeTasks[path] = nil
            sceneBakeProgress[path] = nil
            sceneBakingTimesOfDay[path] = nil
            scenesBakeRunning.remove(path)
            if sceneBakeWorkItems[path] == nil {
                scenesBaking.remove(path)
            }
            guard succeeded else {
                // The desktop keeps drawing the scene live, so it still shows the edit.
                return
            }
            NotificationCenter.default.post(name: .sceneDidBake, object: path)
            // A part of the day may have started while this one was baking.
            if document.usesTimeOfDay, document.timeOfDay(at: Date()) != timeOfDay {
                updateSceneTimesOfDay()
            }
            if lockScreenSyncEnabled, effectiveLockScreenVideoPath == path {
                syncCurrentVideoToLockScreen()
            }
            reloadPlayback(forRewrittenPath: path)
            // Hand the screen back to the video once the new file is playing, so the
            // live layer does not drop out before the first new frame.
            DispatchQueue.main
                .asyncAfter(deadline: .now() + Self.sceneHandOverDelay) { [weak self] in
                    MainActor.assumeIsolated {
                        guard let self, self.sceneBakeGenerations[path] == generation,
                              !self.scenesBaking.contains(path)
                        else {
                            return
                        }
                        self.sceneStaleVideoPaths.remove(path)
                        self.refreshCursorEffects()
                    }
                }
        }
        sceneBakeTasks[path] = task
        lastSceneBake = task
    }

    /// Bakes a scene that is not in the library (one an external app offers), with
    /// its progress in sceneBakeProgress like any bake.
    func bakeSceneOutsideLibrary(
        _ document: SceneDocument,
        videoPath: String,
        stillOnly: Bool = false
    ) async throws {
        defer { sceneBakeProgress.removeValue(forKey: videoPath) }
        try await bakeScene(document, videoPath: videoPath, stillOnly: stillOnly)
    }

    /// Writes the scene's video at `videoPath`: one seamless loop when anything moves,
    /// otherwise a short still.
    private func bakeScene(
        _ document: SceneDocument,
        videoPath: String,
        timeOfDay: SceneTimeOfDay? = nil,
        generation: UUID? = nil,
        stillOnly: Bool = false
    ) async throws {
        let timeOfDay = timeOfDay ?? document.timeOfDay(at: Date())
        try Task.checkCancellation()
        let output = URL(fileURLWithPath: videoPath)
        let stagedOutput = output.deletingLastPathComponent()
            .appendingPathComponent(".scene-\(UUID().uuidString).mp4")
        defer { removeLeftovers(of: [stagedOutput]) }
        if document.isAnimated, !stillOnly {
            let capacity = StorageUsage.checkBakeCapacity(
                outputURL: output,
                document: document,
                quality: bakeQuality
            )
            guard capacity.isSufficient else {
                throw SceneBakeError.insufficientDiskSpace(
                    requiredBytes: capacity.requiredBytes,
                    availableBytes: capacity.availableBytes
                )
            }
            sceneBakeProgress[videoPath] = 0
        }
        let throttle = MediaImportProgressThrottle()
        let userProps = SceneMetalLayer.loadUserProperties(forVideoPath: videoPath)
        try await SceneVideoBaker.bake(
            document: document, videoPath: videoPath, timeOfDay: timeOfDay,
            userProperties: userProps, stillOnly: stillOnly,
            quality: bakeQuality.compressionQuality, to: stagedOutput
        ) { [weak self] value in
            guard throttle.shouldReport(value) else { return }
            Task { @MainActor [weak self] in
                if let self, sceneBakeGenerations[videoPath] == generation,
                   sceneBakeProgress[videoPath] != nil
                {
                    sceneBakeProgress[videoPath] = value
                }
            }
        }
        // Edits and cancellation run on this actor too: no obsolete bake can
        // replace the library file between the check and the atomic rename.
        try Task.checkCancellation()
        if FileManager.default.fileExists(atPath: output.path) {
            _ = try FileManager.default.replaceItemAt(output, withItemAt: stagedOutput)
        } else {
            try FileManager.default.moveItem(at: stagedOutput, to: output)
        }
        sceneBakedTimesOfDay[videoPath] = timeOfDay
    }

    nonisolated static func removeLeftovers(of urls: [URL]) {
        for url in urls where FileManager.default.fileExists(atPath: url.path) {
            do {
                try FileManager.default.removeItem(at: url)
            } catch {
                AppLog.windowRefresh.error(
                    "scene cleanup failed path=\(url.path, privacy: .public) error=\(error.localizedDescription, privacy: .public)"
                )
            }
        }
    }

    func removeLeftovers(of urls: [URL]) {
        Self.removeLeftovers(of: urls)
    }

    /// A bake's staged files are removed when it ends, but not when the app was killed
    /// mid-bake; each such 60-second 4K file is tens of MB. Another running copy of the
    /// app (a development build beside the installed one) shares the folder, and a bake
    /// in progress keeps touching its file, so only files idle for an hour go.
    nonisolated static func removeAbandonedBakeFiles(in directory: URL, now: Date = Date()) {
        let names: [String]
        do {
            names = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        } catch {
            AppLog.windowRefresh.error(
                "scene cleanup listing failed path=\(directory.path, privacy: .public) error=\(error.localizedDescription, privacy: .public)"
            )
            return
        }
        let abandoned = names.filter { $0.hasPrefix(".scene-") || $0.hasPrefix("..scene-") }
            .map { directory.appendingPathComponent($0) }
            .filter { url in
                guard let modified = try? url.resourceValues(forKeys: [.contentModificationDateKey])
                    .contentModificationDate
                else {
                    return false
                }
                return now.timeIntervalSince(modified) > 3600
            }
        removeLeftovers(of: abandoned)
    }

    func allReferencedVideoPaths() -> Set<String> {
        var paths = Set(libraryVideoPaths)
        if let currentVideoPath { paths.insert(currentVideoPath) }
        if let lockScreenVideoPath { paths.insert(lockScreenVideoPath) }
        if let screenSaverVideoPath { paths.insert(screenSaverVideoPath) }
        paths.formUnion(videoOverrideByScreenID.values)
        paths.formUnion(videoBySpaceUUID.values)
        paths.formUnion(importedExternalWallpaperPaths.values)
        paths.formUnion(wallpaperPresentationByPath.keys)
        paths.formUnion(wallpaperEditByPath.keys)
        paths.formUnion(registeredVideoPaths)
        paths.formUnion(sceneDocumentsByPath.paths)
        paths.formUnion(scenesBaking)
        paths.formUnion(scenesBakeRunning)
        paths.formUnion(sceneStaleVideoPaths)
        paths.formUnion(sceneComparisonSnapshots.keys)
        for playlist in playlists {
            paths.formUnion(playlist.videoPaths)
        }
        for rule in scheduleRules {
            if let path = rule.target.videoPath {
                paths.insert(path)
            }
        }
        for (_, target) in focusModeAssignments {
            if let path = target.videoPath {
                paths.insert(path)
            }
        }
        return paths
    }

    /// Every stored preference value as text, so a video named in any preference key counts as in
    /// use.
    func preferencesProtectedText() -> String {
        StorageUsage.preferencesProtectedText()
    }

    func autoCleanOrphansAndExpiredBackups(now: Date = Date()) {
        guard let videosDir = cacheDirectoryURL() else { return }
        let referenced = allReferencedVideoPaths()
        let orphans = StorageUsage.findOrphanVideos(
            in: videosDir,
            referencedVideoPaths: referenced,
            protectedText: preferencesProtectedText(),
            now: now,
            olderThanDays: 7
        )
        if !orphans.isEmpty {
            do {
                _ = try StorageUsage.deleteOrphans(orphans)
                AppLog.persistence.info("cleaned \(orphans.count) orphan videos")
            } catch {
                AppLog.persistence
                    .error(
                        "orphan video cleanup failed: \(error.localizedDescription, privacy: .public)"
                    )
            }
        }
        if let appSupport = FileManager.default.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        ).first {
            let backupsDir = appSupport.appendingPathComponent(
                "LiveWallpaper/AuthorSettingsBackups",
                isDirectory: true
            )
            let expired = StorageUsage.findExpiredAuthorSettingsBackups(
                in: backupsDir,
                keepLatestCount: 3,
                maxAgeDays: 30,
                now: now
            )
            if !expired.isEmpty {
                do {
                    _ = try StorageUsage.deleteBackups(expired)
                    AppLog.persistence
                        .info("cleaned \(expired.count) expired author settings backups")
                } catch {
                    AppLog.persistence
                        .error(
                            "author settings backup cleanup failed: \(error.localizedDescription, privacy: .public)"
                        )
                }
            }
        }
    }

    // MARK: - Desktop

    /// The paths the screens show (a Space's or an external wallpaper's included).
    var shownVideoPaths: [String] {
        playerViews.compactMap { view in
            guard let window = view.window,
                  let displayID = displayIDByWindow[ObjectIdentifier(window)]
            else { return nil }
            return resolvedOverridePath(forScreenID: displayID)
                ?? (isWebWallpaperActive ? nil : currentVideoPath)
        }
    }

    /// The scenes the screens show, whether drawn live or played as their videos.
    var shownSceneDocuments: [SceneDocument] {
        shownVideoPaths.compactMap { shownSceneDocument(path: $0) }
    }

    /// nil also while the scene is still being read, off the main thread: its video plays
    /// until then, as it does while the scene's pictures load.
    func shownSceneDocument(path: String) -> SceneDocument? {
        guard sceneDocumentsByPath.isUnread(path) else {
            return sceneDocumentsByPath[path]
        }
        if sceneDocumentsByPath.beginReading(path) {
            Task { [weak self] in
                let document = await Task.detached(priority: .userInitiated) {
                    SceneLibrary.read(path)
                }.value
                guard let self else { return }
                sceneDocumentsByPath.finishReading(path, document: document)
                syncSceneSound()
                refreshCursorEffects()
            }
        }
        return nil
    }

    static func drawsSceneLive(
        _ document: SceneDocument,
        listensToAudio: Bool,
        cursorReacts: Bool,
        isStale: Bool,
        scriptsDriveSound: Bool
    ) -> Bool {
        isStale || scriptsDriveSound
            || document.hasLiveInteraction(
                listensToAudio: listensToAudio,
                cursorReacts: cursorReacts
            )
    }

    /// A shown scene with no full baked loop is drawn live for as long as it is up. Baked
    /// once, it plays as a video whenever nothing on it reacts. Bakes wait for mains power:
    /// one takes about a minute of the GPU and the encoder.
    static func shouldBakeShownScene(
        isAnimated: Bool,
        isOnBattery: Bool,
        isBaking: Bool,
        hasFailed: Bool,
        alreadyTried: Bool
    ) -> Bool {
        isAnimated && !isOnBattery && !isBaking && !hasFailed && !alreadyTried
    }

    /// One bake per saved version of a scene: the scene file's modification date.
    private func shownSceneBakeAttempt(path: String) -> String {
        let sceneFile = SceneStore.folderURL(forVideoPath: path)
            .appendingPathComponent(SceneStore.documentFileName)
        let modified = (try? FileManager.default.attributesOfItem(atPath: sceneFile.path))?[
            .modificationDate
        ] as? Date
        return "\(path)|\(modified?.timeIntervalSinceReferenceDate ?? 0)"
    }

    private func bakeShownSceneIfNeeded(path: String, document: SceneDocument) {
        let attempt = shownSceneBakeAttempt(path: path)
        guard Self.shouldBakeShownScene(
            isAnimated: document.isAnimated,
            isOnBattery: isOnBatteryPower,
            isBaking: sceneBakeWorkItems[path] != nil || scenesBakeRunning.contains(path),
            hasFailed: sceneBakeFailures[path] != nil,
            alreadyTried: shownSceneBakeAttempts.contains(attempt)
        ) else { return }
        shownSceneBakeAttempts.insert(attempt)
        AppLog.windowRefresh.info("scene bake for the desktop path=\(path, privacy: .public)")
        scheduleSceneBake(path: path)
    }

    /// Shows or hides the live scene on each screen to match what it plays. Called
    /// from refreshCursorEffects, which runs on every change of what screens show.
    ///
    /// Display numbers can change when screens are reconnected; scripts' per-screen
    /// values follow the display's UUID instead.
    static func storageScreen(forDisplayID displayID: String) -> String {
        guard let number = UInt32(displayID),
              let uuid = CGDisplayCreateUUIDFromDisplayID(number)?.takeRetainedValue()
        else {
            return displayID
        }
        return CFUUIDCreateString(nil, uuid) as String
    }

    /// The baked video already shows everything that does not react to the cursor,
    /// at the cost of any other video, so the scene is drawn live only when it reacts
    /// to the cursor or its video is out of date.
    func refreshSceneHosts() {
        let lightweight = effectiveLightweightMode
        var maximumFramesPerSecond: Float? = switch frameRateLimit {
        case .off: nil
        case .fps30: 30
        case .fps60: 60
        }
        // Lightweight mode trades sharpness and the smoothness of cursor reactions for
        // GPU time: effects at half the displayed size (a quarter of the pixels), and no
        // more than the 30 fps a scene already runs at while the cursor rests.
        if lightweight {
            maximumFramesPerSecond = min(maximumFramesPerSecond ?? 30, 30)
        }
        // Saving power, the cursor no longer moves scenes, so one that reacts to nothing
        // else looks like its baked video, which costs a fraction of drawing it.
        // Read here rather than from isLowPowerModeOn/isThermallyConstrained, which are only
        // kept current while cursor effects are watched and are read after this runs.
        let processInfo = ProcessInfo.processInfo
        let cursorReacts = !(processInfo.isLowPowerModeEnabled
            || processInfo.thermalState.rawValue >= ProcessInfo.ThermalState.serious.rawValue
            || batteryReduceLoadActive)
        var listening: Set<String> = []
        defer {
            sceneSilence.listeningDisplayIDs = listening
            updateSceneSilenceWatch()
        }
        for view in playerViews {
            guard let window = view.window,
                  let displayID = displayIDByWindow[ObjectIdentifier(window)],
                  let path = resolvedOverridePath(forScreenID: displayID)
                  ?? (isWebWallpaperActive ? nil : currentVideoPath),
                  let document = shownSceneDocument(path: path)
            else {
                view.hideScene()
                continue
            }
            let hasBakedVideo = hasPlayableBakedVideo(forPath: path)
            let isStale = sceneStaleVideoPaths.contains(path) || !hasBakedVideo
            guard !document.hasUnapprovedScripts else {
                view.hideScene()
                continue
            }
            if isStale { bakeShownSceneIfNeeded(path: path, document: document) }
            // Scripts decide when some sounds start and how loud they are, and only a live scene
            // runs them.
            let scriptsDriveSound = audioEnabled && document.soundsNeedScripts
            let listens = SceneSoundReaction.isEnabled(videoPath: path) && document.usesAudio
            if listens { listening.insert(displayID) }
            guard Self.drawsSceneLive(
                document, listensToAudio: listens && isSceneSoundAudible,
                cursorReacts: cursorReacts,
                isStale: isStale, scriptsDriveSound: scriptsDriveSound
            ) else {
                if view.isShowingScene {
                    AppLog.windowRefresh.info(
                        "scene video display=\(displayID, privacy: .public) path=\(URL(fileURLWithPath: path).pathComponents.suffix(2).joined(separator: "/"), privacy: .public)"
                    )
                }
                view.hideScene()
                continue
            }
            do {
                if !view.isShowingScene {
                    AppLog.windowRefresh.info(
                        "scene live display=\(displayID, privacy: .public) stale=\(isStale, privacy: .public) realTime=\(document.requiresRealTimePlayback, privacy: .public) path=\(URL(fileURLWithPath: path).pathComponents.suffix(2).joined(separator: "/"), privacy: .public)"
                    )
                }
                let userProps = SceneMetalLayer.loadUserProperties(forVideoPath: path)
                try view.showScene(
                    document, videoPath: path,
                    freeClock: isStale || document.requiresRealTimePlayback,
                    timeOfDay: document.timeOfDay(at: Date()),
                    maximumFramesPerSecond: maximumFramesPerSecond,
                    effectResolutionScale: lightweight ? 0.5 : 1,
                    storageScreen: Self.storageScreen(forDisplayID: displayID),
                    userProperties: userProps
                )
                view.setSceneScriptIssueHandler { [weak self] issues in
                    guard let self, sceneScriptIssues[path] != issues else { return }
                    sceneScriptIssues[path] = issues
                }
                view.setSceneSoundHandler { [weak self] states in
                    guard let self, sceneSoundPlayer.key == path else { return }
                    sceneSoundPlayer.setScriptedSounds(states)
                }
                // Cursor tracking asks the shown scene whether it follows the cursor.
                view.sceneDidAppear = { [weak self] in self?.refreshCursorEffects() }
            } catch {
                AppLog.windowRefresh
                    .error("scene show failed: \(error.localizedDescription, privacy: .public)")
                view.hideScene()
            }
        }
    }
}
