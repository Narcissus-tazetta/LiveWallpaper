import SwiftUI

extension SettingsView {
    /// 表示可能な設定先タブ。ロック画面は対応OSのときだけ現れる。
    var availableAssignmentTargets: [WallpaperAssignmentTarget] {
        if model.lockScreenSyncService.isSupported {
            return [.desktop, .lockScreen, .screenSaver]
        }
        return [.desktop, .screenSaver]
    }

    /// 「どこに設定するか」を切り替えるタブバー。各タブは現在割り当て中の
    /// 壁紙のサムネイルと名前を兼ねるので、旧ステータスカードの役割も持つ。
    /// 複数ディスプレイ接続時は「デスクトップ」タブの右にシェブロンが付き、
    /// 画面ごとの個別壁紙(プレイリスト込み)へ切り替えられる。
    var wallpaperTargetTabBar: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                Text(model.localizedString("設定先"))
                    .font(.headline)
                Text(String(
                    format: model.localizedString("壁紙をクリックすると「%@」に設定されます。"),
                    targetTitle(for: selectedAssignmentTarget)
                ))
                .lineLimit(1)
                .truncationMode(.middle)
                Spacer(minLength: 8)
                Text(String(
                    format: model.localizedString("%@: %@"),
                    model.localizedString("表示"),
                    currentDisplayModeSummaryText()
                ))
                .fixedSize()
            }
            .font(.caption)
            .foregroundColor(.secondary)

            HStack(spacing: 8) {
                ForEach(availableAssignmentTargets, id: \.self) { target in
                    targetTabButton(target)
                }
            }
        }
    }

    /// スコープがまだ選択可能か(画面が繋がっているか / Space が存在し機能がONか)。
    /// 選択肢の生成と選択の妥当性判定を同じ述語に通し、Picker に出ないスコープが
    /// 選ばれたままになる状態を作らない。
    func isScopeSelectable(_ scope: WallpaperScope) -> Bool {
        switch scope {
        case .shared:
            return true
        case let .display(id):
            return model.availableDisplayScreens().contains { $0.id == id }
        case let .space(uuid):
            return showsSpaceScopeOptions
                && model.knownDesktopSpaces.contains { $0.uuid == uuid }
        }
    }

    /// 選択中のスコープが消えていたら共有へ戻す。画面の抜き差し・Space機能の
    /// トグル・Space の増減で呼ぶ。割り当てデータ自体は消さない(再接続や再ONで
    /// 復活し、解除手段も壁紙カードのメニューに残る)。
    func pruneStaleScope() {
        guard !isScopeSelectable(selectedScope) else {
            return
        }
        selectedScope = .shared
    }

    /// 接続が切れた画面を選択したままにならないよう解決した現在の画面ID。
    var resolvedDisplayOverrideScreenID: String? {
        guard case let .display(id) = selectedScope, isScopeSelectable(selectedScope) else {
            return nil
        }
        return id
    }

    /// 削除された Space を選択したままにならないよう解決した現在の Space uuid。
    /// (割り当てデータ自体は保持される。UIスコープの選択だけを解除する)
    var resolvedSpaceScopeUUID: String? {
        guard case let .space(uuid) = selectedScope, isScopeSelectable(selectedScope) else {
            return nil
        }
        return uuid
    }

    /// 「デスクトップ」タブが特定ディスプレイの割り当てを表示しているか。
    var isDisplayOverrideModeActive: Bool {
        selectedAssignmentTarget == .desktop && resolvedDisplayOverrideScreenID != nil
    }

    /// コンテンツ側(壁紙一覧・再生コントロールなど)が実際に使ってよい画面ID。
    /// resolvedDisplayOverrideScreenID はデスクトップタブ自身が「前回選んだ画面」を
    /// 覚えておくためタブの選択状態に関わらず値を持ち続けるが、コンテンツ側は
    /// デスクトップタブが選ばれているときだけ画面スコープの表示に切り替えるべき
    /// なので、ここで selectedAssignmentTarget を通す。
    var activeDisplayOverrideScreenID: String? {
        guard selectedAssignmentTarget == .desktop else {
            return nil
        }
        return resolvedDisplayOverrideScreenID
    }

    /// コンテンツ側が実際に使ってよい Space uuid(activeDisplayOverrideScreenID の
    /// Space 版)。画面スコープが有効な間は nil。
    var activeSpaceScopeUUID: String? {
        guard selectedAssignmentTarget == .desktop,
              resolvedDisplayOverrideScreenID == nil
        else {
            return nil
        }
        return resolvedSpaceScopeUUID
    }

    /// スコープ Picker の選択値。選択中のスコープが既に無効なら共有として見せる
    /// (pruneStaleScope() が書き戻すまでの1フレームでも Picker が空にならないよう、
    /// get 側でも解決しておく)。
    private var scopeSelectionBinding: Binding<WallpaperScope> {
        Binding(
            get: {
                isScopeSelectable(selectedScope) ? selectedScope : .shared
            },
            set: { value in
                withMotion {
                    selectedScope = value
                    selectedAssignmentTarget = .desktop
                }
            }
        )
    }

    /// スコープ Picker に Space の選択肢を出すか。
    var showsSpaceScopeOptions: Bool {
        model.spaceWallpaperFeatureEnabled && model.isSpaceWallpaperAvailable
            && !model.knownDesktopSpaces.isEmpty
    }

    /// デスクトップタブに埋め込むスコープ切り替えメニュー(共有 / 画面ごと /
    /// Spaceごと)。インライン Picker なのでチェックマークはシステム標準の見た目。
    private func displayScopePicker(tint: Color) -> some View {
        Menu {
            Picker("", selection: scopeSelectionBinding) {
                Label(
                    model.localizedString("デスクトップ（共有）"),
                    systemImage: "infinity"
                )
                .tag(WallpaperScope.shared)

                let screens = model.availableDisplayScreens()
                if !screens.isEmpty {
                    Section(model.localizedString("画面")) {
                        ForEach(screens) { screen in
                            Label(screen.name, systemImage: "display")
                                .tag(WallpaperScope.display(screen.id))
                        }
                    }
                }
                if showsSpaceScopeOptions {
                    Section(model.localizedString("仮想デスクトップ")) {
                        ForEach(model.knownDesktopSpaces) { space in
                            Label(
                                desktopSpaceDisplayName(for: space),
                                systemImage: "macwindow"
                            )
                            .tag(WallpaperScope.space(space.uuid))
                        }
                    }
                }
            }
            .pickerStyle(.inline)
            .labelsHidden()
        } label: {
            Image(systemName: "chevron.down")
                .font(.system(size: 10, weight: .bold))
                .foregroundColor(tint)
                .frame(width: 20, height: 28)
                .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .iconHelp(model.localizedString("画面ごとに壁紙を切り替え"))
    }

    /// 「デスクトップ2 (現在)」のような Space の表示名。
    func desktopSpaceDisplayName(for space: SpaceInfo) -> String {
        let base = String(
            format: model.localizedString("デスクトップ%d"),
            space.ordinal ?? 0
        )
        if space.uuid == model.currentSpaceUUIDForMainDisplay {
            return "\(base) (\(model.localizedString("現在")))"
        }
        return base
    }

    private func targetTabButton(_ target: WallpaperAssignmentTarget) -> some View {
        let isSelected = selectedAssignmentTarget == target
        let tint = targetTint(for: target)
        let showsDisplayPicker =
            target == .desktop
                &&
                (model.availableDisplayScreens().count > 1 || showsSpaceScopeOptions || model
                    .hasPinOnConnectedScreen)

        // カード全体を1つの Button にするとシェブロンのメニューと当たり判定が
        // 競合するため、本体(選択)とシェブロン(画面切り替え)を別コントロール
        // としてカードの装飾を共有する。
        return HStack(spacing: 8) {
            Button {
                withMotion {
                    selectedAssignmentTarget = target
                }
            } label: {
                HStack(spacing: 10) {
                    targetPreview(for: target)
                        .frame(width: 72, height: 40)

                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Label(
                                targetTitle(for: target),
                                systemImage: targetIconName(for: target)
                            )
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundColor(isSelected ? tint : .primary)
                            // Wrapping splits single long words (e.g. "Schreibtisch") mid-word.
                            .lineLimit(1)
                            .minimumScaleFactor(0.7)
                            if target == .desktop, model.manualPauseActive {
                                Label(model.localizedString("一時停止中"), systemImage: "pause.fill")
                                    .font(.system(size: 9, weight: .semibold))
                                    .foregroundColor(.secondary)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(Color.secondary.opacity(0.15), in: Capsule())
                                    .transition(Motion.pop)
                            }
                        }
                        let summary = targetSummary(for: target)
                        Text(summary)
                            .font(.caption)
                            .foregroundColor(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .contentTransition(.opacity)
                            .motionAnimation(Motion.quick, value: summary)
                    }
                    .frame(minWidth: 90, maxWidth: 200, alignment: .leading)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(PressableButtonStyle())
            .focusable(false)

            if showsDisplayPicker {
                Divider()
                    .frame(height: 28)
                    .opacity(0.4)
                displayScopePicker(tint: isSelected ? tint : .secondary)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background {
            ZStack {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(Color.secondary.opacity(0.08))
                if isSelected {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(tint.opacity(0.14))
                        .overlay(
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .strokeBorder(tint, lineWidth: 1.5)
                        )
                        .matchedGeometryEffect(
                            id: "selectedAssignmentTarget",
                            in: tabSelectionNamespace
                        )
                }
            }
        }
        .motionAnimation(Motion.standard, value: isSelected)
        .motionAnimation(Motion.quick, value: model.manualPauseActive)
        .motionAnimation(Motion.quick, value: selectedScope)
        .accessibilityLabel(targetTitle(for: target))
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    func targetTitle(for target: WallpaperAssignmentTarget) -> String {
        switch target {
        case .desktop:
            if let screenID = resolvedDisplayOverrideScreenID {
                return screenDisplayName(for: screenID)
            }
            if let uuid = resolvedSpaceScopeUUID,
               let space = model.knownDesktopSpaces.first(where: { $0.uuid == uuid })
            {
                return desktopSpaceDisplayName(for: space)
            }
            return model.localizedString("デスクトップ")
        case .lockScreen:
            return model.localizedString("ロック画面")
        case .screenSaver:
            return model.localizedString("スクリーンセーバー")
        }
    }

    private func targetIconName(for target: WallpaperAssignmentTarget) -> String {
        switch target {
        case .desktop:
            if resolvedDisplayOverrideScreenID != nil {
                return "display.2"
            }
            if resolvedSpaceScopeUUID != nil {
                return "square.on.square"
            }
            return "display"
        case .lockScreen:
            return "lock.fill"
        case .screenSaver:
            return "moon.stars.fill"
        }
    }

    /// The current-wallpaper thumbnail loops only while the wallpaper itself is moving, so it
    /// never shows motion the desktop doesn't.
    private var isDesktopPreviewLive: Bool {
        !model.isWebWallpaperActive
            && !model.manualPauseActive
            && !model.batteryFreezeActive
            && !(model.respectReduceMotionEnabled && model.systemReduceMotionEnabled)
    }

    func targetTint(for target: WallpaperAssignmentTarget) -> Color {
        switch target {
        case .desktop:
            if resolvedDisplayOverrideScreenID != nil {
                return .purple
            }
            if resolvedSpaceScopeUUID != nil {
                return .teal
            }
            return .accentColor
        case .lockScreen:
            return .orange
        case .screenSaver:
            return .indigo
        }
    }

    private func targetSummary(for target: WallpaperAssignmentTarget) -> String {
        switch target {
        case .desktop:
            if let screenID = resolvedDisplayOverrideScreenID {
                if let source = model.webOverrideSource(forScreenID: screenID) {
                    return source.displayName
                }
                guard let path = model.videoOverride(forScreenID: screenID) else {
                    return model.localizedString("未設定")
                }
                return model.registeredVideoDisplayName(for: path)
            }
            if let uuid = resolvedSpaceScopeUUID {
                guard let path = model.spaceVideo(forSpaceUUID: uuid) else {
                    return model.localizedString("未設定")
                }
                return model.registeredVideoDisplayName(for: path)
            }
            return currentWallpaperSummaryText()
        case .lockScreen:
            return currentLockScreenWallpaperSummaryText()
        case .screenSaver:
            return currentScreenSaverSummaryText()
        }
    }

    @ViewBuilder
    private func targetPreview(for target: WallpaperAssignmentTarget) -> some View {
        switch target {
        case .desktop:
            if let screenID = resolvedDisplayOverrideScreenID {
                displayOverrideWallpaperPreview(forScreenID: screenID)
            } else if let uuid = resolvedSpaceScopeUUID {
                spaceScopeWallpaperPreview(forSpaceUUID: uuid)
            } else {
                desktopWallpaperPreview
                    .overlay {
                        if let path = model.currentVideoPath, isDesktopPreviewLive {
                            let aspect = thumbnailCache.image(for: path)
                                .map { Double($0.size.width / max($0.size.height, 1)) }
                            LoopingVideoView(path: path)
                                .showingVideoRegion(
                                    aspect.map { screenRegion(path: path, screenID: nil)($0) }
                                        ?? CGRect(x: 0, y: 0, width: 1, height: 1),
                                    videoAspectRatio: aspect ?? 16.0 / 9.0
                                )
                                .clipShape(RoundedRectangle(cornerRadius: 8))
                                .allowsHitTesting(false)
                        }
                    }
            }
        case .lockScreen:
            lockScreenWallpaperPreview
        case .screenSaver:
            screenSaverWallpaperPreview
        }
    }

    private func screenDisplayName(for screenID: String) -> String {
        model.availableDisplayScreens().first(where: { $0.id == screenID })?.name ?? screenID
    }

    @ViewBuilder
    private func displayOverrideWallpaperPreview(forScreenID screenID: String) -> some View {
        let path = model.videoOverride(forScreenID: screenID)
        if let source = model.webOverrideSource(forScreenID: screenID) {
            WebWallpaperThumbnailView(
                source: source,
                isActive: true,
                thumbnailStore: webThumbnailStore,
                width: 72,
                height: 40
            )
            .accessibilityLabel(model.localizedString("現在の壁紙プレビュー"))
        } else {
            wallpaperPreviewThumbnail(
                image: path.flatMap { thumbnailCache.image(for: $0) },
                region: path.map { screenRegion(path: $0, screenID: screenID) },
                accessibilityLabel: model.localizedString("現在の壁紙プレビュー")
            )
            .onAppear {
                if let path {
                    requestWallpaperThumbnail(path: path)
                }
            }
        }
    }

    @ViewBuilder
    private func spaceScopeWallpaperPreview(forSpaceUUID uuid: String) -> some View {
        let path = model.spaceVideo(forSpaceUUID: uuid)
        wallpaperPreviewThumbnail(
            image: path.flatMap { thumbnailCache.image(for: $0) },
            accessibilityLabel: model.localizedString("現在の壁紙プレビュー")
        )
        .onAppear {
            if let path {
                requestWallpaperThumbnail(path: path)
            }
        }
    }
}
