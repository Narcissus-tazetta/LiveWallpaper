import AppKit
import ServiceManagement
import SwiftUI

extension AppDelegate {
    /// 既定幅を 880→780 に変更した際に旧フレームを引き継がないよう名前を更新済み。
    private static let settingsWindowFrameAutosaveName = "SettingsWindow780"

    func setupSettingsWindow() {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 780, height: 540),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: true
        )
        window.title = localized("Live Wallpaper 設定")
        // Lets the icon tab bar read as part of the titlebar, like a toolbar.
        window.titlebarAppearsTransparent = true
        window.titlebarSeparatorStyle = .none
        window.minSize = NSSize(width: 780, height: 540)
        window.setContentSize(NSSize(width: 780, height: 540))
        if !window.setFrameUsingName(Self.settingsWindowFrameAutosaveName) {
            window.center()
        }
        window.setFrameAutosaveName(Self.settingsWindowFrameAutosaveName)
        window.isReleasedWhenClosed = false
        NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification,
            object: window,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else {
                    return
                }
                self.wallpaperModel.scheduleActiveSpaceWindowRefresh()
                // Closing the editor is the end of an editing session.
                self.wallpaperModel.flushAllSceneSaves()
                self.wallpaperModel.bakeAllScenesNowIfPending()
            }
        }
        settingsWindowController = SettingsWindowController(window: window) { [weak self] in
            guard let self else { return NSViewController() }
            return makeSettingsContent()
        }
        // A press or release marks the edges of one gesture; edits between them (a
        // slider drag, a held arrow key) become a single scene undo step. Menu
        // tracking swallows mouse-ups, so presses count too.
        sceneHistoryBreakMonitor = NSEvent.addLocalMonitorForEvents(
            matching: [.leftMouseDown, .leftMouseUp, .keyDown, .keyUp]
        ) { [weak self] event in
            if event.type != .keyDown || !event.isARepeat {
                self?.wallpaperModel.breakSceneHistoryCoalescing()
                self?.wallpaperModel.breakCursorEffectsHistoryCoalescing()
            }
            return event
        }
        settingsKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) {
            [weak self] event in
            // グローバルショートカットの録音中は Cmd+W/Cmd+Q もそのまま録音対象に
            // 渡す。ここで横取りすると、その組み合わせを録音する前にウィンドウが
            // 閉じて(あるいはアプリが終了して)しまう。
            guard HotKeyRecorderButton.activeRecorder == nil else {
                return event
            }
            guard let characters = event.charactersIgnoringModifiers?.lowercased() else {
                return event
            }
            if event.modifierFlags.contains(.command) {
                if let action = Self.textEditingAction(for: event, characters: characters),
                   NSApp.keyWindow?.firstResponder is NSTextView,
                   NSApp.sendAction(action, to: nil, from: nil)
                {
                    return nil
                }
                if characters == "w" {
                    if let win = self?.closableKeyWindow {
                        win.close()
                        return nil
                    }
                }
                if characters == "q" {
                    // 設定ウィンドウ操作中の Cmd+Q は誤ってアプリごと終了しないよう、
                    // 無反応にするのではなくウィンドウを閉じる操作として扱う。
                    if let win = self?.closableKeyWindow {
                        win.close()
                        return nil
                    } else {
                        NSApp.terminate(nil)
                        return nil
                    }
                }
            }
            return event
        }

        NotificationCenter.default.addObserver(
            self, selector: #selector(showOpenPanel), name: .chooseVideo, object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleCreatePlaylistAndChooseVideo),
            name: .createPlaylistAndChooseVideo,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self, selector: #selector(handleLaunchToggle(_:)), name: .toggleLaunchAtLogin,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self, selector: #selector(handleOpenCache), name: .openCacheFolder, object: nil
        )
        NotificationCenter.default.addObserver(
            self, selector: #selector(handleClearCache), name: .clearCache, object: nil
        )
        NotificationCenter.default.addObserver(
            self, selector: #selector(handleAutoUpdateToggle(_:)), name: .toggleAutoUpdate,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self, selector: #selector(checkForUpdates), name: .checkUpdatesNow, object: nil
        )
        NotificationCenter.default.addObserver(
            self, selector: #selector(refreshPlaybackState), name: .refreshPlayback, object: nil
        )
        NotificationCenter.default.addObserver(
            self, selector: #selector(openReleasePage), name: .openReleasePage, object: nil
        )
    }

    private func makeSettingsContent() -> NSViewController {
        let hosting = NSHostingController(rootView: settingsRootView())
        wallpaperModel.$appLanguage
            .receive(on: DispatchQueue.main)
            .sink { [weak hosting, weak self] _ in
                guard let hosting, let self else { return }
                hosting.rootView = settingsRootView()
            }
            .store(in: &cancellables)
        return hosting
    }

    private func settingsRootView() -> some View {
        SettingsRootView(model: wallpaperModel).environment(\.locale, wallpaperModel.appLocale)
    }

    /// The settings or scene editor window, when it is key: the windows that ⌘W and ⌘Q close.
    private var closableKeyWindow: NSWindow? {
        [settingsWindowController?.window, sceneEditorWindowController?.window]
            .compactMap { $0 }
            .first { $0.isKeyWindow }
    }

    /// An accessory app has no main menu, so the Edit menu's key equivalents that
    /// normally route Cmd+A/C/V/X/Z to the field editor never fire.
    private static func textEditingAction(for event: NSEvent, characters: String) -> Selector? {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        switch (flags, characters) {
        case ([.command], "a"): return #selector(NSText.selectAll(_:))
        case ([.command], "c"): return #selector(NSText.copy(_:))
        case ([.command], "v"): return #selector(NSText.paste(_:))
        case ([.command], "x"): return #selector(NSText.cut(_:))
        case ([.command], "z"): return Selector(("undo:"))
        case ([.command, .shift], "z"): return Selector(("redo:"))
        default: return nil
        }
    }

    @objc func showOpenPanel() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.canChooseFiles = true

        if #available(macOS 11.0, *) {
            panel.allowedContentTypes = [.movie, .image]
        }

        guard panel.runModal() == .OK else {
            return
        }
        let urls = panel.urls
        guard !urls.isEmpty else {
            return
        }
        Task {
            for url in urls {
                await wallpaperModel.setVideo(path: url.path)
            }
        }
    }

    @objc func handleCreatePlaylistAndChooseVideo() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.canChooseFiles = true

        if #available(macOS 11.0, *) {
            panel.allowedContentTypes = [.movie, .image]
        }

        if panel.runModal() == .OK, let url: URL = panel.url {
            Task {
                _ = await wallpaperModel.createPlaylistAndSetVideo(path: url.path)
            }
        }
    }

    @objc func handleLaunchToggle(_ note: Notification) {
        if let enabled: Bool = note.object as? Bool {
            setLaunchAtLogin(enabled)
        }
    }

    func syncLaunchAtLoginState() {
        let enabled = currentLaunchAtLoginEnabled()
        launchAtLoginEnabled = enabled
        wallpaperModel.launchAtLoginEnabled = enabled
        UserDefaults.standard.set(enabled, forKey: PrefsKey.launchAtLogin)
    }

    @objc func handleAutoUpdateToggle(_ note: Notification) {
        if let enabled: Bool = note.object as? Bool {
            setAutoUpdateEnabled(enabled)
        }
    }

    @objc func handleOpenCache() {
        wallpaperModel.openCacheFolder()
    }

    @objc func handleClearCache() {
        if wallpaperModel.clearCache() {
            return
        }
        let alert = NSAlert()
        alert.messageText = localized("キャッシュの削除に失敗しました")
        alert.informativeText = localized("保存先フォルダへのアクセスに失敗した可能性があります。")
        alert.alertStyle = .warning
        alert.runModal()
    }

    func currentLaunchAtLoginEnabled() -> Bool {
        if #available(macOS 13.0, *) {
            return SMAppService.mainApp.status == .enabled
        }
        return UserDefaults.standard.object(forKey: PrefsKey.launchAtLogin) as? Bool ?? false
    }

    func setLaunchAtLogin(_ enabled: Bool) {
        if #available(macOS 13.0, *) {
            do {
                if enabled {
                    if SMAppService.mainApp.status != .enabled {
                        try SMAppService.mainApp.register()
                    }
                } else {
                    if SMAppService.mainApp.status == .enabled {
                        try SMAppService.mainApp.unregister()
                    }
                }
                syncLaunchAtLoginState()
            } catch {
                let alert = NSAlert()
                alert.messageText = localized("ログイン時起動の設定に失敗しました")
                alert.informativeText = error.localizedDescription
                alert.alertStyle = .warning
                alert.runModal()
                syncLaunchAtLoginState()
            }
        } else {
            let alert = NSAlert()
            alert.messageText = localized("このmacOSではログイン時起動設定に対応していません")
            alert.alertStyle = .informational
            alert.runModal()
            syncLaunchAtLoginState()
        }
    }

    func setAutoUpdateEnabled(_ enabled: Bool) {
        autoUpdateEnabled = enabled
        wallpaperModel.autoUpdateEnabled = enabled
        UserDefaults.standard.set(enabled, forKey: PrefsKey.autoUpdateEnabled)
        #if canImport(Sparkle)
            if let updater = updaterController?.updater {
                let shouldEnable = enabled && currentUpdateEnvironmentIssues().isEmpty
                updater.automaticallyChecksForUpdates = shouldEnable
                updater.automaticallyDownloadsUpdates = shouldEnable
            }
        #endif
    }
}
