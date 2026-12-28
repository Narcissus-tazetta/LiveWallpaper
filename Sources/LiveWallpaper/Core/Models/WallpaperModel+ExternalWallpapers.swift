import AppKit
import Foundation

/// Wallpapers that a running provider app lends to the desktop. They ride on the
/// dedicated-player override path (`resolvedOverridePath`) instead of the library, so
/// nothing about them reaches the saved state, the lock screen or the screen saver, and
/// the user's own choice comes back untouched when the provider goes away.
@MainActor
extension WallpaperModel {
    func startExternalWallpaperMonitoring() {
        importedExternalWallpaperPaths = UserDefaults.standard
            .dictionary(forKey: PrefsKey.importedExternalWallpapers) as? [String: String] ?? [:]
        let monitor = ExternalWallpaperProviderMonitor { [weak self] wallpapers in
            self?.updateExternalWallpapers(wallpapers)
        }
        externalWallpaperMonitor = monitor
        monitor.start()
        reconcileImportedExternalWallpapersThumbnails()
        removeUnusedExternalScenes()
    }

    private func removeUnusedExternalScenes() {
        var kept = Set(externalWallpapers.map(\.path))
        kept.formUnion(libraryVideoPaths)
        kept.formUnion(videoOverrideByScreenID.values)
        if let currentVideoPath { kept.insert(currentVideoPath) }
        Task.detached(priority: .utility) { [kept] in
            ExternalWallpaperProviderMonitor.removeUnusedBakedScenes(keeping: kept)
        }
    }

    var activeExternalWallpaper: ExternalWallpaper? {
        guard let id = activeExternalWallpaperID else {
            return nil
        }
        return externalWallpapers.first { $0.id == id }
    }

    var canShowExternalWallpaper: Bool {
        true
    }

    /// A scene can be shown or added once LiveWallpaper has baked it.
    func isExternalWallpaperReady(_ wallpaper: ExternalWallpaper) -> Bool {
        if !wallpaper.isScene { return true }
        guard readyExternalScenes[wallpaper.id] == wallpaper.sceneRevision else { return false }
        return FileManager.default.fileExists(atPath: wallpaper.path)
    }

    func isPreparingExternalScene(_ wallpaper: ExternalWallpaper) -> Bool {
        wallpaper.isScene && externalScenePreparations[wallpaper.id] != nil
    }

    func didFailToPrepareExternalScene(_ wallpaper: ExternalWallpaper) -> Bool {
        wallpaper.isScene && failedExternalScenes[wallpaper.id] == wallpaper.sceneRevision
    }

    /// The library copy of an external wallpaper, while the user keeps it.
    func libraryPath(forExternalWallpaperID id: String) -> String? {
        guard let path = importedExternalWallpaperPaths[id],
              libraryVideoPaths.contains(path) || webWallpaperSources
              .contains(where: { $0.localFolderPath != nil && $0.url.path == path })
        else {
            return nil
        }
        return path
    }

    /// External wallpapers are licensed only for local, personal use by the subscriber.
    func isExternalOrImportedWallpaper(path: String) -> Bool {
        if importedExternalWallpaperPaths.values.contains(path) {
            return true
        }
        if externalWallpapers.contains(where: {
            $0.path == path || $0.sceneFolderPath == path || $0.webSource?.localFolderPath == path
        }) {
            return true
        }
        if path.contains("/we-import/") || path.contains("/we-") {
            return true
        }
        return false
    }

    var shareableVideoPaths: [String] {
        libraryVideoPaths.filter { !isExternalOrImportedWallpaper(path: $0) }
    }

    /// Copies the wallpaper into the app's own folder and registers it like any other
    /// video, so it stays after the provider quits.
    @discardableResult
    func importExternalWallpaper(id: String) async -> Bool {
        guard importingExternalWallpaperID == nil,
              libraryPath(forExternalWallpaperID: id) == nil,
              let wallpaper = externalWallpapers.first(where: { $0.id == id })
        else {
            AppLog.externalWallpapers
                .warning(
                    "importExternalWallpaper skipped id=\(id, privacy: .public): busy or already imported"
                )
            return false
        }
        guard isExternalWallpaperReady(wallpaper) else {
            AppLog.externalWallpapers
                .warning(
                    "importExternalWallpaper skipped id=\(id, privacy: .public): wallpaper not ready"
                )
            return false
        }
        importingExternalWallpaperID = id
        failedExternalWallpaperImportID = nil
        defer { importingExternalWallpaperID = nil }
        if let source = wallpaper.webSource {
            return await importExternalWebWallpaper(source, externalID: id)
        }
        guard let localURL =
            await importVideoToAppSupport(from: URL(fileURLWithPath: wallpaper.path))
        else {
            AppLog.externalWallpapers
                .error("could not add \(id, privacy: .public) to the library: video copy failed")
            failedExternalWallpaperImportID = id
            return false
        }
        let sidecarURL = VideoThumbnailGenerator.expectedSidecarURL(for: localURL.path)
        if let previewSource = Self.resolvePreviewSource(externalID: id, wallpaper: wallpaper) {
            VideoThumbnailGenerator.saveNormalizedPreview(from: previewSource, to: sidecarURL)
        }
        // The scene goes in beside the copied video before the library sees it, so
        // the library never holds the video without its scene.
        var scene: SceneDocument?
        if wallpaper.isScene {
            let sourceFolder: URL = if SceneStore.hasScene(videoPath: wallpaper.path) {
                SceneStore.folderURL(forVideoPath: wallpaper.path)
            } else if let originalFolder = wallpaper.sceneFolderPath,
                      FileManager.default
                      .fileExists(atPath: URL(fileURLWithPath: originalFolder)
                          .appendingPathComponent("scene.json").path)
            {
                URL(fileURLWithPath: originalFolder, isDirectory: true)
            } else {
                SceneStore.folderURL(forVideoPath: wallpaper.path)
            }
            do {
                let videoIsOutOfDate = SceneStore.isNewerThanVideo(videoPath: wallpaper.path)
                scene = try await Task.detached(priority: .userInitiated) {
                    try SceneStore.importScene(
                        from: sourceFolder,
                        videoPath: localURL.path,
                        videoIsOutOfDate: videoIsOutOfDate
                    )
                }.value
            } catch {
                AppLog.externalWallpapers.error(
                    "could not copy the scene of \(id, privacy: .public): \(error.localizedDescription, privacy: .public)"
                )
                removeLeftovers(of: [
                    localURL,
                    sidecarURL,
                    SceneStore.folderURL(forVideoPath: localURL.path)
                ])
                failedExternalWallpaperImportID = id
                return false
            }
        }
        guard addVideoPathToLibrary(localURL.path, preferredDisplayName: wallpaper.name) else {
            AppLog.externalWallpapers
                .error("could not add \(id, privacy: .public) to the library: registration failed")
            removeLeftovers(of: [
                localURL,
                sidecarURL,
                SceneStore.folderURL(forVideoPath: localURL.path)
            ])
            failedExternalWallpaperImportID = id
            return false
        }
        if let scene {
            SceneScriptPermissions.carry(scene, from: wallpaper.path, to: localURL.path)
            registerImportedScene(scene, path: localURL.path)
            requestSceneScriptApproval(id: id, name: wallpaper.name, path: localURL.path)
            let extKey = "authorSettings.external." + id
            if let saved = try? LocalWebSettings.load(key: extKey), !saved.values.isEmpty {
                let sceneKey = "authorSettings.scene." + localURL.standardizedFileURL.path
                try? saved.save(key: sceneKey)
            }
        }
        importedExternalWallpaperPaths[id] = localURL.path
        UserDefaults.standard.set(
            importedExternalWallpaperPaths,
            forKey: PrefsKey.importedExternalWallpapers
        )
        stopExternalWallpaper()
        selectRegisteredVideo(path: localURL.path)
        return true
    }

    func showExternalWallpaper(id: String) {
        guard canShowExternalWallpaper,
              let wallpaper = externalWallpapers.first(where: { $0.id == id })
        else {
            return
        }
        guard isExternalWallpaperReady(wallpaper) else {
            pendingShowExternalWallpaperID = id
            return
        }
        pendingShowExternalWallpaperID = nil
        // Asked when the scene is about to be shown, not when it is prepared: preparing runs
        // for every scene of the store after each reconversion, and asking for all of them
        // buries the user in questions about wallpapers they are not using.
        requestSceneScriptApproval(id: id, name: wallpaper.name, path: wallpaper.path)
        guard activeExternalWallpaperID != id else { return }
        let previousPath = activeExternalWallpaper?.path
        let changesWeb = isWebWallpaperActive || wallpaper.webSource != nil
        let change = {
            if changesWeb { self.stopWebWallpaper() }
            self.activeExternalWallpaperID = id
            if wallpaper.webSource != nil { self.sharedPlayer?.pause() }
            if let previousPath { self.evictExternalSlots(path: previousPath) }
            if changesWeb { self.scheduleWindowRebuild(delay: 0.05) }
            self.applySuspensionStateToPlayers()
            self.scheduleDedicatedWarmWindowReconciliation()
        }
        if let source = wallpaper.webSource {
            performSharedWallpaperTransition(to: .web(source.id), change)
        } else if changesWeb {
            performSharedWallpaperTransition(to: .video(wallpaper.path), change)
        } else {
            performDisplayAssignmentTransition(change)
        }
    }

    func stopExternalWallpaper() {
        guard activeExternalWallpaperID != nil else { return }
        let path = activeExternalWallpaper?.path
        let changesWeb = isWebWallpaperActive || wallpaperKind == .web
        if changesWeb { stopWebWallpaper() }
        performDisplayAssignmentTransition {
            activeExternalWallpaperID = nil
            if let path { evictExternalSlots(path: path) }
            // A video-to-web fade transfers the outgoing player to its overlay.
            // Once that overlay is gone, returning needs a new shared player.
            if changesWeb, !isWebWallpaperActive, sharedPlayer?.currentItem == nil,
               let savedPath = currentVideoPath, FileManager.default.fileExists(atPath: savedPath)
            {
                playRegisteredVideo(path: savedPath)
            }
            if changesWeb { scheduleWindowRebuild(delay: 0.05) }
            applySuspensionStateToPlayers()
            scheduleDedicatedWarmWindowReconciliation()
        }
    }

    func updateExternalWallpapers(_ wallpapers: [ExternalWallpaper]) {
        guard wallpapers != externalWallpapers else { return }
        if let active = activeExternalWallpaper, !wallpapers.contains(active) {
            stopExternalWallpaper()
        }
        let removedWebFolders = externalWallpapers.compactMap { old -> String? in
            guard !wallpapers
                .contains(where: { $0.webSource?.localFolderPath == old.webSource?.localFolderPath
                }) else { return nil }
            return old.webSource?.localFolderPath
        }
        for folder in removedWebFolders {
            localWebWallpaperServer.remove(folder: URL(fileURLWithPath: folder))
        }
        externalWallpapers = wallpapers
        reconcileExternalScenes()
        reconcileImportedExternalWallpapersThumbnails()
    }

    private func importExternalWebWallpaper(
        _ source: WebWallpaperSource,
        externalID: String
    ) async -> Bool {
        let folder = URL(fileURLWithPath: source.localFolderPath!, isDirectory: true)
        let destination = LocalWebWallpaperPackage.libraryDirectory.appendingPathComponent(
            UUID().uuidString,
            isDirectory: true
        )
        do {
            try await Task.detached(priority: .userInitiated) {
                try LocalWebWallpaperPackage.copy(from: folder, to: destination)
            }.value
            let package = try LocalWebWallpaperPackage.load(folder: destination)
            let saved = WebWallpaperSource(
                url: destination.appendingPathComponent(package.entryPoint),
                displayName: source.displayName,
                localFolderPath: destination.path,
                warnings: package.warnings,
                thumbnailPath: package.preview.map { destination.appendingPathComponent($0).path }
            )
            try LocalWebSettings.load(id: source.id).save(id: saved.id)
            webWallpaperSources.append(saved)
            importedExternalWallpaperPaths[externalID] = saved.url.path
            UserDefaults.standard.set(
                importedExternalWallpaperPaths,
                forKey: PrefsKey.importedExternalWallpapers
            )
            setWebWallpaperFeatureEnabled(true)
            syncActivePlaylistPaths()
            stopExternalWallpaper()
            selectWebWallpaper(id: saved.id)
            persistWebWallpaperState()
            return true
        } catch {
            removeLeftovers(of: [destination])
            failedExternalWallpaperImportID = externalID
            webWallpaperErrorMessage = error.localizedDescription
            AppLog.externalWallpapers
                .error(
                    "could not import web package: \(error.localizedDescription, privacy: .public)"
                )
            return false
        }
    }

    // MARK: - Scenes

    /// Bakes each offered scene that is not baked at its current revision, and drops
    /// the bakes of scenes no longer offered as they are.
    private func reconcileExternalScenes() {
        let offered = Dictionary(
            externalWallpapers.filter(\.isScene).map { ($0.id, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        let known = Set(readyExternalScenes.keys).union(externalScenePreparations.keys)
            .union(failedExternalScenes.keys)
        AppLog.externalWallpapers.info(
            "reconcile scenes offered=\(offered.mapValues { $0.sceneRevision?.timeIntervalSince1970 ?? 0 }.description, privacy: .public) ready=\(readyExternalScenes.mapValues(\.timeIntervalSince1970).description, privacy: .public) preparing=\(externalScenePreparations.count) failed=\(failedExternalScenes.count)"
        )
        for id in known {
            let revision = offered[id]?.sceneRevision
            let current = readyExternalScenes[id] ?? externalScenePreparations[id]?
                .revision ?? failedExternalScenes[id]
            let path = offered[id]?.path
            let missingBakedVideo = readyExternalScenes[id] != nil &&
                (path == nil || !FileManager.default.fileExists(atPath: path!))
            if revision == nil || (current != nil && current != revision) || missingBakedVideo {
                discardExternalScene(id: id)
            }
        }
        for wallpaper in offered.values
            where readyExternalScenes[wallpaper.id] == nil &&
            externalScenePreparations[wallpaper.id] == nil
            && failedExternalScenes[wallpaper.id] == nil
        {
            if canReuseBakedScene(wallpaper) {
                reuseBakedScene(wallpaper)
            } else {
                queueExternalScenePreparation(wallpaper)
            }
        }
        prepareNextExternalScene()
    }

    private func canReuseBakedScene(_ wallpaper: ExternalWallpaper) -> Bool {
        guard let revision = wallpaper.sceneRevision,
              FileManager.default.fileExists(atPath: wallpaper.path),
              SceneStore.hasScene(videoPath: wallpaper.path)
        else {
            return false
        }
        let metaURL = ExternalWallpaperProviderMonitor.bakedSceneMetaURL(forID: wallpaper.id)
        guard let data = try? Data(contentsOf: metaURL),
              let meta = try? JSONDecoder().decode(
                  ExternalWallpaperProviderMonitor.BakedSceneMeta.self,
                  from: data
              )
        else {
            return false
        }
        return meta.sceneRevision == revision && meta
            .appSignature == ExternalWallpaperProviderMonitor.currentAppSignature
    }

    private func reuseBakedScene(_ wallpaper: ExternalWallpaper) {
        guard let revision = wallpaper.sceneRevision,
              let document = try? SceneStore.load(videoPath: wallpaper.path)
        else {
            queueExternalScenePreparation(wallpaper)
            return
        }
        registerImportedScene(document, path: wallpaper.path)
        do {
            try FileManager.default.setAttributes(
                [.modificationDate: Date()],
                ofItemAtPath: URL(fileURLWithPath: wallpaper.path).deletingLastPathComponent().path
            )
        } catch {
            AppLog.externalWallpapers.error(
                "could not mark baked scene as used: \(error.localizedDescription, privacy: .public)"
            )
        }
        readyExternalScenes[wallpaper.id] = revision
        AppLog.externalWallpapers
            .info("reused cached baked scene \(wallpaper.id, privacy: .public)")
        objectWillChange.send()
        if pendingShowExternalWallpaperID == wallpaper.id {
            showExternalWallpaper(id: wallpaper.id)
        }
    }

    private func queueExternalScenePreparation(_ wallpaper: ExternalWallpaper) {
        guard wallpaper.sceneFolderPath != nil, let revision = wallpaper.sceneRevision else {
            return
        }
        externalScenePreparations[wallpaper.id] = (revision, nil)
        objectWillChange.send()
    }

    private func prepareNextExternalScene() {
        guard !isExternalScenePreparationRunning else { return }
        let waiting = externalWallpapers.filter {
            externalScenePreparations[$0.id].map { $0.task == nil } ?? false
        }
        // The one the user is waiting to see goes first.
        guard let next = waiting.first(where: { $0.id == pendingShowExternalWallpaperID })
            ?? waiting.first,
            let folder = next.sceneFolderPath, let revision = next.sceneRevision
        else {
            return
        }
        isExternalScenePreparationRunning = true
        let preparation = prepareExternalScene(next, folder: folder, revision: revision)
        externalScenePreparations[next.id] = (revision, preparation)
        Task { @MainActor [weak self] in
            // A cancelled one still holds its textures until it returns.
            await preparation.value
            self?.isExternalScenePreparationRunning = false
            self?.prepareNextExternalScene()
        }
    }

    private func prepareExternalScene(
        _ wallpaper: ExternalWallpaper,
        folder: String,
        revision: Date
    ) -> Task<Void, Never> {
        let id = wallpaper.id
        let videoPath = wallpaper.path
        let cleanup = externalSceneCleanups[id]
        return Task { @MainActor [weak self] in
            await cleanup?.value
            do {
                try Task.checkCancellation()
                // Copying tens of megabytes of images stays off the main thread.
                // The previous scene goes with the folder below; its allowed scripts are what a
                // rewritten copy of the same package must keep.
                let (imported, previous) = try await Task.detached(priority: .utility) {
                    let bakeFolder = URL(fileURLWithPath: videoPath).deletingLastPathComponent()
                    var previous: SceneDocument?
                    if FileManager.default.fileExists(atPath: bakeFolder.path) {
                        do {
                            previous = try SceneStore.load(videoPath: videoPath)
                                .map { SceneScriptPermissions.restored(
                                    $0,
                                    path: videoPath
                                ) }
                        } catch {
                            AppLog.externalWallpapers
                                .error(
                                    "previous scene of \(id, privacy: .public) not read: \(error.localizedDescription, privacy: .public)"
                                )
                        }
                        try FileManager.default.removeItem(at: bakeFolder)
                    }
                    try FileManager.default.createDirectory(
                        at: bakeFolder,
                        withIntermediateDirectories: true
                    )
                    let document = try SceneStore.importScene(
                        from: URL(fileURLWithPath: folder, isDirectory: true),
                        videoPath: videoPath
                    )
                    return (document, previous)
                }.value
                var document = imported
                try Task.checkCancellation()
                guard let self else { return }
                SceneScriptPermissions.carry(
                    document,
                    replacing: previous ?? sceneDocumentsByPath[videoPath],
                    path: videoPath
                )
                let settings = try LocalWebSettings.load(key: "authorSettings.external." + id)
                if !settings.values.isEmpty {
                    let sourceDirectory = document.authorSourceDirectory
                    let itemID = id
                        .hasPrefix("we-import.json/") ?
                        String(id.dropFirst("we-import.json/".count)) : nil
                    try await SceneAuthorSettingsConversion.apply(
                        sourceDirectory: sourceDirectory,
                        itemID: itemID,
                        values: settings.values
                    ) { source in
                        document = try await Task.detached(priority: .utility) {
                            try SceneStore.importScene(from: source, videoPath: videoPath)
                        }.value
                    }
                    try settings
                        .save(key: "authorSettings.scene." + URL(fileURLWithPath: videoPath)
                            .standardizedFileURL.path)
                }
                // A still stands in for the video: the desktop draws the scene live, and
                // a full loop is baked only once it goes on the lock screen or screen saver.
                try await bakeSceneOutsideLibrary(document, videoPath: videoPath, stillOnly: true)
                if document.isAnimated {
                    try SceneStore.markVideoOutOfDate(videoPath: videoPath)
                }
                try Task.checkCancellation()
                registerImportedScene(document, path: videoPath)
                let meta = ExternalWallpaperProviderMonitor.BakedSceneMeta(
                    sceneRevision: revision,
                    appSignature: ExternalWallpaperProviderMonitor.currentAppSignature
                )
                if let metaData = try? JSONEncoder().encode(meta) {
                    try? metaData.write(
                        to: ExternalWallpaperProviderMonitor.bakedSceneMetaURL(forID: id),
                        options: .atomic
                    )
                }
                readyExternalScenes[id] = revision
                AppLog.externalWallpapers.info("scene ready \(id, privacy: .public)")
                if pendingShowExternalWallpaperID == id {
                    showExternalWallpaper(id: id)
                }
            } catch {
                // discardExternalScene cancelled it and cleans up. Any error can follow from
                // that, since the folder went away under the work.
                if Task.isCancelled { return }
                AppLog.externalWallpapers.error(
                    "scene \(id, privacy: .public) could not be prepared: \(error.localizedDescription, privacy: .public)"
                )
                self?.failedExternalScenes[id] = revision
            }
            self?.externalScenePreparations.removeValue(forKey: id)
            self?.objectWillChange.send()
        }
    }

    private func discardExternalScene(id: String) {
        if pendingShowExternalWallpaperID == id {
            pendingShowExternalWallpaperID = nil
        }
        let preparation = externalScenePreparations.removeValue(forKey: id)?.task
        preparation?.cancel()
        readyExternalScenes.removeValue(forKey: id)
        failedExternalScenes.removeValue(forKey: id)
        let videoPath = ExternalWallpaperProviderMonitor.bakedScenePath(forID: id)
        sceneDocumentsByPath.remove(videoPath)
        sceneBakedTimesOfDay.removeValue(forKey: videoPath)
        sceneBakeProgress.removeValue(forKey: videoPath)
        let folder = URL(fileURLWithPath: videoPath).deletingLastPathComponent()
        Self.removeBakedExternalScenes(at: folder)
        if let preparation {
            // The copy under way does not stop, and puts the folder back.
            externalSceneCleanups[id] = Task { @MainActor in
                await preparation.value
                Self.removeBakedExternalScenes(at: folder)
            }
        }
        objectWillChange.send()
    }

    private static func removeBakedExternalScenes(at folder: URL) {
        guard FileManager.default.fileExists(atPath: folder.path) else {
            return
        }
        do {
            try FileManager.default.removeItem(at: folder)
        } catch {
            AppLog.externalWallpapers.error(
                "could not remove baked scenes at \(folder.path, privacy: .public): \(error.localizedDescription, privacy: .public)"
            )
        }
    }

    /// Drops the dedicated players opened for an external wallpaper, except on screens
    /// whose own saved assignment happens to be the same file.
    private func evictExternalSlots(path: String) {
        for screenID in Array(dedicatedSlotsByScreenID.keys)
            where resolvedSavedOverridePath(forScreenID: screenID) != path
        {
            if dedicatedSlotsByScreenID[screenID]?[path] != nil {
                evictDedicatedSlot(forScreenID: screenID, path: path)
            }
        }
    }

    func openExternalWallpaperProvider(
        applicationURL appURL: URL = ExternalWallpaperProviderMonitor.providerApplicationURL
    ) {
        var activated = false
        for wallpaper in externalWallpapers {
            if let pid = wallpaper.providerPID,
               let app = NSRunningApplication(processIdentifier: pid)
            {
                app.activate(options: .activateIgnoringOtherApps)
                activated = true
            }
        }
        DistributedNotificationCenter.default().postNotificationName(
            NSNotification.Name("com.livewallpaper.openWorkshop"),
            object: nil,
            userInfo: nil,
            deliverImmediately: true
        )
        if !activated {
            if FileManager.default.fileExists(atPath: appURL.path) {
                NSWorkspace.shared.openApplication(
                    at: appURL,
                    configuration: .init(),
                    completionHandler: nil
                )
            }
        }
    }

    func reconcileImportedExternalWallpapersThumbnails() {
        let imported = importedExternalWallpaperPaths
        guard !imported.isEmpty else { return }
        let currentExternalWallpapers = externalWallpapers
        Task.detached(priority: .utility) {
            Self.performReconcileImportedThumbnails(
                imported: imported,
                externalWallpapers: currentExternalWallpapers
            )
        }
    }

    nonisolated static func performReconcileImportedThumbnails(
        imported: [String: String],
        externalWallpapers: [ExternalWallpaper]
    ) {
        let fileManager = FileManager.default
        let externalMap = Dictionary(
            externalWallpapers.map { ($0.id, $0) },
            uniquingKeysWith: { first, _ in first }
        )

        for (externalID, importedVideoPath) in imported {
            guard fileManager.fileExists(atPath: importedVideoPath) else {
                continue
            }
            let sidecarURL = VideoThumbnailGenerator.expectedSidecarURL(for: importedVideoPath)
            if fileManager.fileExists(atPath: sidecarURL.path) {
                continue
            }

            guard let previewSource = resolvePreviewSource(
                externalID: externalID,
                wallpaper: externalMap[externalID]
            ) else {
                continue
            }

            if VideoThumbnailGenerator.saveNormalizedPreview(from: previewSource, to: sidecarURL) {
                if let dataURL = DiskThumbnailCache.dataDirectoryURL() {
                    let cacheFile = dataURL
                        .appendingPathComponent("\(CacheKeyHashing.hashed(importedVideoPath)).jpg")
                    try? fileManager.removeItem(at: cacheFile)
                }
            }
        }
    }

    nonisolated static func resolvePreviewSource(
        externalID: String,
        wallpaper: ExternalWallpaper?
    ) -> URL? {
        let fileManager = FileManager.default
        if let wallpaper {
            if let thumb = wallpaper.thumbnailPath, fileManager.fileExists(atPath: thumb) {
                return URL(fileURLWithPath: thumb)
            }
            var candidateDirs: [URL] = []
            if let sceneFolder = wallpaper.sceneFolderPath {
                candidateDirs.append(URL(fileURLWithPath: sceneFolder, isDirectory: true))
            }
            if !wallpaper.path.isEmpty {
                candidateDirs
                    .append(URL(fileURLWithPath: wallpaper.path).deletingLastPathComponent())
            }
            let previewNames = ["preview.jpg", "preview.gif", "preview.png", "preview.jpeg"]
            for dir in candidateDirs {
                for name in previewNames {
                    let candidate = dir.appendingPathComponent(name)
                    if fileManager.fileExists(atPath: candidate.path) {
                        return candidate
                    }
                }
            }
        }

        guard let appSupport = fileManager.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        ).first else {
            return nil
        }
        let weWallpapers = appSupport.appendingPathComponent(
            "we-import/Wallpapers",
            isDirectory: true
        )
        let itemID = externalID.components(separatedBy: "/").last ?? externalID
        var candidateDirs: [URL] = [
            weWallpapers.appendingPathComponent("we-\(itemID)", isDirectory: true),
            weWallpapers.appendingPathComponent(itemID, isDirectory: true)
        ]
        if itemID.hasPrefix("we-") {
            let stripped = String(itemID.dropFirst(3))
            candidateDirs.append(weWallpapers.appendingPathComponent(stripped, isDirectory: true))
        }
        let previewNames = ["preview.jpg", "preview.gif", "preview.png", "preview.jpeg"]
        for dir in candidateDirs {
            for name in previewNames {
                let candidate = dir.appendingPathComponent(name)
                if fileManager.fileExists(atPath: candidate.path) {
                    return candidate
                }
            }
        }
        return nil
    }
}
