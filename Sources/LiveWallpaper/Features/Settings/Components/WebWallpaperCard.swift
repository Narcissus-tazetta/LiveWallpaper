import SwiftUI

extension SettingsView {
    func webWallpaperCard(
        source: WebWallpaperSource,
        cardWidth: CGFloat,
        playlistEditingID: UUID? = nil,
        assignmentTarget: WallpaperAssignmentTarget = .desktop,
        displayScreenID: String? = nil,
        selectionGroupID: String = "mainWallpaperGridSelection"
    ) -> some View {
        let thumbnailWidth = max(cardWidth - 8, 1)
        let thumbnailHeight = (thumbnailWidth * 9 / 16).rounded()
        let isActive = if let displayScreenID {
            model.webOverrideByScreenID[displayScreenID] == source.id
        } else {
            model.currentWebWallpaperID == source.id && model.isWebWallpaperActive
        }
        let isDisplayOverrideAssigned = model.hasLiveWebOverride(forSourceID: source.id)
        let isHovered = hoveredWebWallpaperID == source.id
        // Web壁紙はロック画面壁紙の概念を持たないため、ロック画面タブでは
        // 選択(適用)操作のみ無効化する。削除・プレイリスト編集はどちらのタブでも可能。
        let isSelectable = assignmentTarget == .desktop
        // Space scope selects a per-Space video; the globally active web wallpaper must not
        // draw a second ring in the same matched-geometry group.
        let isCardSelected = isSelectable && isActive && activeSpaceScopeUUID == nil
        let ringColor = Color.accentColor

        let thumbnailButton = Button {
            withMotion {
                if let displayScreenID {
                    model.setWebOverride(id: source.id, forScreenID: displayScreenID)
                } else {
                    model.stopExternalWallpaper()
                    model.selectWebWallpaper(id: source.id)
                }
            }
        } label: {
            ZStack {
                WebWallpaperThumbnailView(
                    source: source,
                    isActive: isActive,
                    thumbnailStore: webThumbnailStore,
                    width: thumbnailWidth,
                    height: thumbnailHeight
                )

                VStack {
                    HStack {
                        webWallpaperStatusBadge(isActive: isActive)
                        if isDisplayOverrideAssigned {
                            Image(systemName: "rectangle.on.rectangle")
                                .font(.system(size: 8, weight: .bold))
                                .foregroundStyle(.white)
                                .frame(width: 18, height: 18)
                                .background(Color.purple, in: Circle())
                                .help(model.localizedString("画面別に割り当て中"))
                                .transition(Motion.pop)
                        }
                        Spacer(minLength: 0)
                        if isActive, displayScreenID == nil, model.pinCurrentVideo {
                            Label(model.localizedString("固定中"), systemImage: "pin.fill")
                                .font(.system(size: 9, weight: .semibold))
                                .padding(.horizontal, 5)
                                .padding(.vertical, 3)
                                .background(.ultraThinMaterial, in: Capsule())
                                // Steps aside for the hover "⋯" button, which takes the same
                                // corner.
                                .padding(.trailing, isHovered ? 28 : 0)
                                .transition(Motion.pop)
                        }
                    }
                    .padding(.top, 4)
                    .padding(.horizontal, 4)
                    Spacer(minLength: 0)
                }
            }
            .frame(width: thumbnailWidth, height: thumbnailHeight)
        }
        .buttonStyle(PressableButtonStyle())
        .disabled(!isSelectable)
        .accessibilityLabel(source.displayName)
        .accessibilityAddTraits(isActive ? .isSelected : [])
        .help(isSelectable ? "" : model.localizedString("Web壁紙はロック画面に設定できません"))

        return VStack(alignment: .leading, spacing: 8) {
            thumbnailButton

            if let warnings = source.warnings, !warnings.isEmpty {
                Image(systemName: "exclamationmark.circle")
                    .foregroundColor(.secondary)
                    .help(warnings.joined(separator: "\n"))
                    .accessibilityLabel(warnings.joined(separator: "\n"))
            }
            if webWallpaperNameEdit?.id == source.id {
                inlineNameEditField(
                    placeholder: model.localizedString("名前"),
                    text: inlineNameEditInputBinding($webWallpaperNameEdit),
                    font: .system(size: 10),
                    id: source.id,
                    focus: $focusedWebWallpaperID,
                    onCommit: { commitWebWallpaperNameEdit(sourceID: source.id) },
                    onCancel: { cancelWebWallpaperNameEdit() }
                )
            } else {
                HStack(spacing: 2) {
                    Text(source.displayName)
                        .font(.system(size: 10))
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .frame(maxWidth: .infinity, minHeight: 24, alignment: .leading)
                        .contentShape(Rectangle())
                        .onTapGesture(count: 2) { startWebWallpaperNameEdit(sourceID: source.id) }

                    if let playlistEditingID {
                        webWallpaperPlaylistMembershipCheckbox(
                            sourceID: source.id,
                            playlistID: playlistEditingID
                        )
                    }

                    Button {
                        startWebWallpaperNameEdit(sourceID: source.id)
                    } label: {
                        Image(systemName: "pencil")
                            .font(.system(size: 12, weight: .semibold))
                            .frame(width: 26, height: 26)
                            .contentShape(Rectangle())
                            .foregroundColor(.secondary)
                    }
                    .buttonStyle(.plain)
                    .iconHelp(model.localizedString("名前を編集"))
                }
            }
        }
        .padding(4)
        .frame(width: cardWidth, alignment: .leading)
        .clipped()
        .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Color.secondary.opacity(isHovered ? 0.16 : 0.08))
        )
        .shadow(
            color: .black.opacity(isHovered ? 0.28 : 0),
            radius: isHovered ? 10 : 4,
            y: isHovered ? 5 : 0
        )
        .overlay(alignment: .topTrailing) {
            if isHovered {
                // Same construction as the video card's "⋯" button; see wallpaperCard for why the
                // glyph is drawn over a clear Menu label.
                Menu {
                    webWallpaperMenuItems(source: source, isSelectable: isSelectable)
                } label: {
                    Color.clear
                        .frame(width: 24, height: 24)
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .frame(width: 24, height: 24)
                .background(.black.opacity(0.4), in: Circle())
                .background(.ultraThinMaterial, in: Circle())
                .overlay(
                    Image(systemName: "ellipsis")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundColor(.white)
                        .allowsHitTesting(false)
                )
                .overlay(
                    Circle()
                        .strokeBorder(Color.white.opacity(0.3), lineWidth: 1)
                        .allowsHitTesting(false)
                )
                .padding(6)
                .iconHelp(model.localizedString("その他の操作"))
                .transition(Motion.pop)
            }
        }
        .scaleEffect(isHovered && !reduceMotion ? 1.03 : 1)
        .motionAnimation(Motion.hover, value: isHovered)
        .motionAnimation(Motion.quick, value: model.pinCurrentVideo)
        .motionAnimation(Motion.quick, value: [isActive, isDisplayOverrideAssigned])
        .overlay {
            if isCardSelected {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(ringColor.opacity(0.12))
                    .overlay(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .strokeBorder(ringColor, lineWidth: 2.5)
                    )
                    .shadow(color: ringColor.opacity(0.42), radius: 8, y: 0)
                    .scaleEffect(isHovered && !reduceMotion ? 1.03 : 1)
                    .motionAnimation(Motion.hover, value: isHovered)
                    .matchedGeometryEffect(id: selectionGroupID, in: tabSelectionNamespace)
                    .transition(.asymmetric(insertion: .identity, removal: .opacity))
                    .allowsHitTesting(false)
            }
        }
        .zIndex(isHovered ? 3 : (isCardSelected ? 2 : 0))
        .onHover { hovering in
            if hovering {
                hoveredWebWallpaperID = source.id
            } else if hoveredWebWallpaperID == source.id {
                hoveredWebWallpaperID = nil
            }
        }
        .contextMenu {
            webWallpaperMenuItems(source: source, isSelectable: isSelectable)
        }
    }

    @ViewBuilder
    private func webWallpaperMenuItems(
        source: WebWallpaperSource,
        isSelectable: Bool
    ) -> some View {
        Button(model.localizedString("適用")) {
            withMotion {
                model.stopExternalWallpaper()
                model.selectWebWallpaper(id: source.id)
            }
        }
        .disabled(!isSelectable)
        if model.availableDisplayScreens().count > 1 || model.webOverrideByScreenID.values
            .contains(source.id)
        {
            webDisplayOverrideMenu(sourceID: source.id)
        }
        Divider()
        playlistMembershipMenus(
            isContained: { model.playlistContainsWebWallpaper($0.id, sourceID: source.id) },
            add: { playlistID in _ = model.addWebWallpaper(sourceID: source.id, to: playlistID) },
            remove: { playlistID in
                _ = model.removeWebWallpaper(sourceID: source.id, fromPlaylist: playlistID)
            },
            addToNewPlaylist: { addWebWallpaperToNewPlaylist(sourceID: source.id) }
        )
        Divider()
        Button(model.localizedString("共有…")) {
            sharePackage(.webWallpaper(source))
        }
        if source.localFolderPath != nil {
            Button(model.localizedString("作品の設定")) {
                if let context = model.authorSettingsContext(for: source) {
                    authorSettingsContext = context
                }
            }
        }
        Button(model.localizedString("名前を編集")) {
            startWebWallpaperNameEdit(sourceID: source.id)
        }
        Button(role: .destructive) {
            webThumbnailStore.remove(sourceID: source.id)
            model.removeWebWallpaper(id: source.id)
            if webWallpaperNameEdit?.id == source.id {
                cancelWebWallpaperNameEdit()
            }
        } label: {
            Text(model.localizedString("削除"))
        }
    }

    private func addWebWallpaperToNewPlaylist(sourceID: UUID) {
        guard let playlistID = model.createPlaylist() else {
            return
        }
        _ = model.addWebWallpaper(sourceID: sourceID, to: playlistID)
        model.selectPlaylist(playlistID)
    }

    /// プレイリスト編集中に名前行へ出すチェックボックス。ON=そのプレイリストに含まれる。
    private func webWallpaperPlaylistMembershipCheckbox(
        sourceID: UUID,
        playlistID: UUID
    ) -> some View {
        membershipCheckbox(
            isOn: { model.playlistContainsWebWallpaper(playlistID, sourceID: sourceID) },
            setOn: { isOn in
                if isOn {
                    _ = model.addWebWallpaper(sourceID: sourceID, to: playlistID)
                } else {
                    _ = model.removeWebWallpaper(sourceID: sourceID, fromPlaylist: playlistID)
                }
            }
        )
    }

    @ViewBuilder
    private func webWallpaperStatusBadge(isActive: Bool) -> some View {
        if isActive, let (text, color) = webWallpaperStatusBadgeContent {
            Text(text)
                .font(.system(size: 8, weight: .semibold))
                .foregroundColor(.white)
                .padding(.horizontal, 5)
                .padding(.vertical, 2)
                .background(color.opacity(0.85), in: Capsule())
                .transition(Motion.pop)
        }
    }

    private var webWallpaperStatusBadgeContent: (String, Color)? {
        switch model.webWallpaperLoadState {
        case .loading:
            return (model.localizedString("読み込み中"), .secondary)
        case .loaded:
            return (model.localizedString("表示中"), .green)
        case .failed:
            return (model.localizedString("読み込み失敗"), .orange)
        case .idle:
            return nil
        }
    }

    /// この Web 壁紙を特定のディスプレイに固定表示するメニュー。
    /// 選択で割り当て、割り当て済みの画面を選ぶと解除(トグル)。
    func webDisplayOverrideMenu(sourceID: UUID) -> some View {
        Menu(model.localizedString("ディスプレイに割り当て…")) {
            ForEach(model.availableDisplayScreens()) { screen in
                Button {
                    if model.webOverrideByScreenID[screen.id] == sourceID {
                        model.setWebOverride(id: nil, forScreenID: screen.id)
                    } else {
                        model.setWebOverride(id: sourceID, forScreenID: screen.id)
                    }
                } label: {
                    if model.webOverrideByScreenID[screen.id] == sourceID {
                        Label(screen.name, systemImage: "checkmark")
                    } else {
                        Text(screen.name)
                    }
                }
            }
            if !model.webOverrideByScreenID.isEmpty {
                Divider()
                Button(model.localizedString("すべての割り当てを解除")) {
                    for screenID in Array(model.webOverrideByScreenID.keys) {
                        model.setWebOverride(id: nil, forScreenID: screenID)
                    }
                }
            }
        }
    }
}
