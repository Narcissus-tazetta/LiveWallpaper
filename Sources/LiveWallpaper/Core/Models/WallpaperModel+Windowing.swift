import AppKit
import AVFoundation
import Foundation

/// 壁紙ウィンドウの構築・破棄と、画面(NSScreen)状態の管理。
/// スケジューリング(デバウンス・Space切替監視)は [[WallpaperModel+WindowRefreshScheduling]]、
/// 再生/一時停止の反映は [[WallpaperModel+PlayerSuspension]] を参照。
@MainActor
extension WallpaperModel {
    func setClickThrough(_ enabled: Bool) {
        guard clickThrough != enabled else {
            return
        }
        clickThrough = enabled
        for window in windows {
            window.ignoresMouseEvents = enabled
        }
        UserDefaults.standard.set(enabled, forKey: PrefsKey.clickThrough)
        updateWebInteractionMonitor()
    }

    func setDisplayMode(_ mode: DisplayMode) {
        guard displayMode != mode else {
            return
        }
        displayMode = mode
        UserDefaults.standard.set(mode.rawValue, forKey: PrefsKey.displayMode)
        scheduleWindowRebuild()
    }

    func setDesktopLevelOffset(_ offset: DesktopLevelOffset) {
        guard desktopLevelOffset != offset else {
            return
        }
        UserDefaults.standard.set(offset.rawValue, forKey: PrefsKey.desktopLevelOffset)
        DispatchQueue.main.async { [weak self] in
            guard let self else {
                return
            }
            guard desktopLevelOffset != offset else {
                return
            }
            desktopLevelOffset = offset
            scheduleWindowOptionsApply()
        }
    }

    func setFullScreenAuxiliary(_ enabled: Bool) {
        guard useFullScreenAuxiliary != enabled else {
            return
        }
        UserDefaults.standard.set(enabled, forKey: PrefsKey.useFullScreenAuxiliary)
        DispatchQueue.main.async { [weak self] in
            guard let self else {
                return
            }
            guard useFullScreenAuxiliary != enabled else {
                return
            }
            useFullScreenAuxiliary = enabled
            scheduleWindowOptionsApply()
        }
    }

    func availableDisplayScreens() -> [DisplayScreenInfo] {
        displayScreens
    }

    /// NSScreen.screens から画面一覧を作り直して displayScreens に発行する。
    /// 画面名はローカライズされるため、画面構成の変化だけでなく言語変更でも
    /// 呼ぶ必要がある。
    func refreshDisplayScreens() {
        let screens = NSScreen.screens
        let result = screens.enumerated().map { index, screen in
            let screenID = displayIDString(for: screen)
            let isMain = (NSScreen.main == screen)
            let screenLabel = localizedString("画面")
            let mainLabel = localizedString("メイン")
            let name = isMain
                ? "\(screenLabel)\(index + 1) (\(mainLabel))"
                : "\(screenLabel)\(index + 1)"
            return DisplayScreenInfo(id: screenID, name: name, frame: screen.frame)
        }
        guard result != displayScreens else {
            return
        }
        displayScreens = result
    }

    func displayIDForWindow(at index: Int) -> String {
        if index < windows.count {
            let window = windows[index]
            if let displayID = displayIDByWindow[ObjectIdentifier(window)] {
                return displayID
            }
        }
        if index < windows.count, let screen = windows[index].screen {
            return displayIDString(for: screen)
        }
        let screens = targetScreens()
        if index < screens.count {
            return displayIDString(for: screens[index])
        }
        return "main"
    }

    func targetScreens() -> [NSScreen] {
        switch displayMode {
        case .allScreens:
            return NSScreen.screens
        case .mainOnly:
            if let main = NSScreen.main {
                return [main]
            }
            if let first = NSScreen.screens.first {
                return [first]
            }
            return []
        }
    }

    func rebuildWindows() {
        if isWebWallpaperActive {
            rebuildWebWindows()
        } else {
            rebuildVideoWindows()
        }
        applyMenuBarMaskState()
        applyDesktopReadabilityDimState()
        refreshCursorEffects()
    }

    private func rebuildVideoWindows() {
        let screens: [NSScreen] = targetScreens()
        let player = ensureSharedPlayer()

        var reusableByDisplayID: [String: NSWindow] = [:]
        for index in windows.indices {
            let displayID = displayIDForWindow(at: index)
            if reusableByDisplayID[displayID] == nil {
                reusableByDisplayID[displayID] = windows[index]
            }
        }

        var nextWindows: [NSWindow] = []
        var nextPlayerViews: [PlayerView] = []
        var reusedWindowIDs: Set<ObjectIdentifier> = []

        for screen in screens {
            let displayID = displayIDString(for: screen)
            let reusedWindow = reusableByDisplayID[displayID]
            let window = reusedWindow ?? makeBorderlessWallpaperWindow(
                for: screen,
                opaqueBackground: false
            )
            if hasWebOverride(forScreenID: displayID) {
                // この画面は固定された Web 壁紙を表示する。playerViews は windows と添字を
                // 揃える前提のコードが多いため、ウィンドウに載せない空の PlayerView を置く。
                installWebView(in: window, screen: screen)
                if Self.shouldReassertOrderingOnRebuild(isReusedWindow: reusedWindow != nil) {
                    reassertWallpaperOrdering(window)
                }
                displayIDByWindow[ObjectIdentifier(window)] = displayID
                reusedWindowIDs.insert(ObjectIdentifier(window))
                nextWindows.append(window)
                nextPlayerViews.append(PlayerView(frame: CGRect(
                    origin: .zero,
                    size: screen.frame.size
                )))
                continue
            }
            let playerView = installPlayerView(
                in: window, screen: screen, displayID: displayID, sharedPlayer: player
            )
            if Self.shouldReassertOrderingOnRebuild(isReusedWindow: reusedWindow != nil) {
                reassertWallpaperOrdering(window)
            }

            displayIDByWindow[ObjectIdentifier(window)] = displayID
            reusedWindowIDs.insert(ObjectIdentifier(window))
            nextWindows.append(window)
            nextPlayerViews.append(playerView)
        }

        let obsoleteWindows = windows.filter { !reusedWindowIDs.contains(ObjectIdentifier($0)) }
        retireObsoleteWindows(obsoleteWindows)

        windows = nextWindows
        playerViews = nextPlayerViews

        pruneDedicatedPlayers(activeDisplayIDs: Set(screens.map { displayIDString(for: $0) }))
        syncSuspendedDisplays(for: screens)
        applySuspensionStateToPlayers()
        if !webPlayerViews.isEmpty {
            loadWebDisplays()
        }

        lastScreenSignatures = screenSignatures(for: screens)
    }

    private func rebuildWebWindows() {
        // 共有の Web 壁紙に従う画面の専用プレイヤーだけを解放する。動画に固定した画面は
        // 共有が Web でもその動画を出すため、専用プレイヤーを残す。
        for screenID in Array(dedicatedSlotsByScreenID.keys)
            where resolvedOverridePath(forScreenID: screenID) == nil
        {
            evictAllDedicatedSlots(forScreenID: screenID)
        }
        let screens: [NSScreen] = targetScreens()

        var reusableByDisplayID: [String: NSWindow] = [:]
        for index in windows.indices {
            let displayID = displayIDForWindow(at: index)
            if reusableByDisplayID[displayID] == nil {
                reusableByDisplayID[displayID] = windows[index]
            }
        }

        var nextWindows: [NSWindow] = []
        var nextPlayerViews: [PlayerView] = []
        var reusedWindowIDs: Set<ObjectIdentifier> = []

        for screen in screens {
            let displayID = displayIDString(for: screen)
            let reusedWindow = reusableByDisplayID[displayID]
            let isVideoPinned = resolvedOverridePath(forScreenID: displayID) != nil
            let window = reusedWindow
                ?? makeBorderlessWallpaperWindow(for: screen, opaqueBackground: !isVideoPinned)
            if isVideoPinned {
                nextPlayerViews.append(
                    installPlayerView(
                        in: window,
                        screen: screen,
                        displayID: displayID,
                        sharedPlayer: nil
                    )
                )
            } else {
                installWebView(in: window, screen: screen)
                // playerViews は windows と添字を揃える前提のコードが多いため、ウィンドウに
                // 載せない空の PlayerView を置く。
                nextPlayerViews.append(PlayerView(frame: CGRect(
                    origin: .zero,
                    size: screen.frame.size
                )))
            }
            if Self.shouldReassertOrderingOnRebuild(isReusedWindow: reusedWindow != nil) {
                reassertWallpaperOrdering(window)
            }

            displayIDByWindow[ObjectIdentifier(window)] = displayID
            reusedWindowIDs.insert(ObjectIdentifier(window))
            nextWindows.append(window)
        }

        let obsoleteWindows = windows.filter { !reusedWindowIDs.contains(ObjectIdentifier($0)) }
        retireObsoleteWindows(obsoleteWindows)

        windows = nextWindows
        playerViews = nextPlayerViews

        pruneDedicatedPlayers(activeDisplayIDs: Set(screens.map { displayIDString(for: $0) }))
        syncSuspendedDisplays(for: screens)
        applySuspensionStateToPlayers()

        lastScreenSignatures = screenSignatures(for: screens)

        loadWebDisplays()
    }

    /// 画面のウィンドウに動画用の PlayerView を載せる(あれば再利用)。
    /// 固定した画面への専用プレイヤーの付け替えは、この後の applySuspensionStateToPlayers に任せる。
    private func installPlayerView(
        in window: NSWindow,
        screen: NSScreen,
        displayID: String,
        sharedPlayer: AVQueuePlayer?
    ) -> PlayerView {
        let playerView: PlayerView = {
            if let existing = window.contentView as? PlayerView {
                return existing
            }
            let view = PlayerView(frame: CGRect(origin: .zero, size: screen.frame.size))
            view.autoresizingMask = [.width, .height]
            return view
        }()

        applyWindowOptions(window)
        window.ignoresMouseEvents = clickThrough
        if window.frame != screen.frame {
            window.setFrame(screen.frame, display: true)
        }
        applyPlayerPresentation(to: playerView, screen: screen)
        playerView.setHighDynamicRange(effectiveHDRDisplay)
        if let sharedPlayer, isSharedPlayerDisplay(displayID), playerView.player !== sharedPlayer {
            playerView.player = sharedPlayer
        }
        if window.contentView !== playerView {
            (window.contentView as? WebPlayerView)?.tearDown()
            window.backgroundColor = .clear
            window.isOpaque = false
            window.contentView = playerView
        }
        return playerView
    }

    /// 画面のウィンドウに Web ビューを載せる(あれば再利用)。
    @discardableResult
    private func installWebView(in window: NSWindow, screen: NSScreen) -> WebPlayerView {
        let webView: WebPlayerView
        if let existing = window.contentView as? WebPlayerView {
            webView = existing
        } else {
            webView = WebPlayerView(frame: CGRect(origin: .zero, size: screen.frame.size))
            webView.autoresizingMask = [.width, .height]
        }
        applyWindowOptions(window)
        window.ignoresMouseEvents = clickThrough
        window.backgroundColor = .black
        window.isOpaque = true
        if window.frame != screen.frame {
            window.setFrame(screen.frame, display: true)
        }
        if window.contentView !== webView {
            (window.contentView as? PlayerView)?.hideScene()
            window.contentView = webView
        }
        return webView
    }

    private func retireObsoleteWindows(_ obsoleteWindows: [NSWindow]) {
        retireWindows(obsoleteWindows)
    }

    private func syncSuspendedDisplays(for screens: [NSScreen]) {
        let validDisplayIDs = Set(screens.map { displayIDString(for: $0) })
        suspendedDisplayIDs = suspendedDisplayIDs.intersection(validDisplayIDs)
        // While a forced freeze is active, screens added or changed by the rebuild
        // stay frozen too (re-add what the intersection above dropped).
        if forcedFreezeActive {
            suspendedDisplayIDs.formUnion(validDisplayIDs)
        }
    }

    private func makeBorderlessWallpaperWindow(
        for screen: NSScreen,
        opaqueBackground: Bool
    ) -> NSWindow {
        let frame = screen.frame
        let window = NSWindow(
            contentRect: frame,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        // The model owns the window; the default (true) makes close() release it a second
        // time, which crashes later when an unplugged display's window is retired.
        window.isReleasedWhenClosed = false
        window.backgroundColor = opaqueBackground ? .black : .clear
        window.isOpaque = opaqueBackground
        window.hasShadow = false
        window.animationBehavior = .none
        window.setFrame(frame, display: true)
        return window
    }

    private func prepareWindowForRetire(_ window: NSWindow) {
        displayIDByWindow.removeValue(forKey: ObjectIdentifier(window))
        if let playerView = window.contentView as? PlayerView {
            playerView.hideScene()
            presentationCacheByPlayerView.removeValue(forKey: ObjectIdentifier(playerView))
            playerView.player = nil
        } else if let webView = window.contentView as? WebPlayerView {
            webView.tearDown()
        }
        window.contentView = nil
    }

    private func retireWindows(_ windowsToRetire: [NSWindow]) {
        guard !windowsToRetire.isEmpty else {
            return
        }
        for window in windowsToRetire {
            prepareWindowForRetire(window)
            window.close()
        }
    }

    /// スケジューリング側(即時再構築後の枠適用・アクティブSpace再描画)からも呼ばれる。
    func applyWindowOptions(_ window: NSWindow) {
        let baseLevel = Int(CGWindowLevelForKey(.desktopWindow))
        let levelValue: Int = baseLevel + desktopLevelOffset.rawValue
        window.level = NSWindow.Level(rawValue: levelValue)

        var behavior: NSWindow.CollectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]
        if useFullScreenAuxiliary {
            behavior.insert(.fullScreenAuxiliary)
        }
        window.collectionBehavior = behavior
    }

    /// スケジューリング側(shouldRefreshWindowsForActiveSpace/syncWindowsToCurrentScreens)からも呼ばれる。
    func screenSignatures(for screens: [NSScreen]) -> [ScreenSignature] {
        screens.map { screen in
            let displayID: UInt32 =
                (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?
                    .uint32Value ?? 0
            return ScreenSignature(displayID: displayID, frame: screen.frame)
        }
    }

    func displayIDString(for screen: NSScreen?) -> String {
        guard let screen else {
            return "main"
        }
        let value =
            (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?
                .uint32Value ?? 0
        return String(value)
    }
}
