import SwiftUI

extension SettingsView {
    /// 一覧から編集対象を選ぶ。トリム編集に未保存の変更があるときは、
    /// `requestSelectVideo` が確認を挟むので、確定するまでフィット側の選択も
    /// 動かさない(片方だけ切り替わって表示が食い違うのを防ぐ)。
    func selectEditorVideo(path: String) {
        guard wallpaperEditor.requestSelectVideo(path: path) else {
            return
        }
        if let previous = fitEditor.resolvedVideoPath(), previous != path {
            model.bakeSceneNowIfPending(path: previous)
        }
        fitEditor.selectVideo(path: path)
        syncEditorSubMode()
    }

    func editorWallpaperPicker(path: String) -> some View {
        Button {
            isEditorWallpaperPickerPresented.toggle()
        } label: {
            HStack(spacing: 8) {
                editorThumbnail(path: path, width: 40)
                Text(model.registeredVideoDisplayName(for: path))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.caption)
                    .accessibilityHidden(true)
            }
            .padding(.vertical, 3)
        }
        .buttonStyle(.bordered)
        .accessibilityLabel(model.localizedString("壁紙を選択"))
        .accessibilityValue(model.registeredVideoDisplayName(for: path))
        .help(model.localizedString("壁紙を選択"))
        .popover(isPresented: $isEditorWallpaperPickerPresented, arrowEdge: .bottom) {
            let paths = model.allRegisteredVideoPaths
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(paths, id: \.self) { item in
                            Button {
                                isEditorWallpaperPickerPresented = false
                                if item != path {
                                    selectEditorVideo(path: item)
                                }
                            } label: {
                                HStack(spacing: 10) {
                                    editorThumbnail(path: item, width: 56)
                                    Text(model.registeredVideoDisplayName(for: item))
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                    Spacer(minLength: 4)
                                    if item == path {
                                        Image(systemName: "checkmark")
                                            .accessibilityHidden(true)
                                    }
                                }
                                .padding(.horizontal, 8)
                                .frame(height: 44)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .background(
                                item == path ? Color.accentColor.opacity(0.2) : Color.clear,
                                in: RoundedRectangle(cornerRadius: 6)
                            )
                            .accessibilityAddTraits(item == path ? .isSelected : [])
                        }
                    }
                }
                .frame(width: 300, height: CGFloat(min(paths.count, 7)) * 44)
                .onAppear { proxy.scrollTo(path, anchor: .center) }
            }
            .padding(6)
        }
        .frame(maxWidth: 320, alignment: .leading)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func editorThumbnail(path: String, width: CGFloat) -> some View {
        Group {
            if let image = thumbnailCache.image(for: path) {
                Image(nsImage: image)
                    .resizable()
                    .scaledToFill()
            } else {
                Image(systemName: "photo")
                    .foregroundStyle(.secondary)
            }
        }
        .frame(width: width, height: width * 9 / 16)
        .clipShape(RoundedRectangle(cornerRadius: 4))
        .accessibilityHidden(true)
        .onAppear { setThumbnailVisibility(path: path, isVisible: true) }
        .onDisappear { setThumbnailVisibility(path: path, isVisible: false) }
        .id(path)
    }

    var wallpaperFitLibraryPanel: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(model.localizedString("壁紙一覧"))
                    .font(.headline)
                Spacer(minLength: 0)
                Text(String(
                    format: model.localizedString("%d本"),
                    locale: model.appLocale,
                    model.allRegisteredVideoPaths.count
                ))
                .font(.caption)
                .foregroundColor(.secondary)
            }

            if model.allRegisteredVideoPaths.isEmpty {
                Text(model.localizedString("まず壁紙を追加すると、ここで配置を調整できます"))
                    .font(.caption)
                    .foregroundColor(.secondary)
            } else {
                // ハイライトは「いま前面にある編集タブ」の選択に合わせる。
                // トリム編集は未保存の確認を挟むため、確定するまで選択が
                // 動かないことがあり、フィット側の選択とは一致しない。
                let selectedPath = effectiveEditorSubMode == .trim
                    ? wallpaperEditor.resolvedVideoPath()
                    : fitEditor.resolvedVideoPath()
                GeometryReader { proxy in
                    let layout = wallpaperGridLayout(for: proxy.size.width)
                    ScrollView {
                        LazyVGrid(
                            columns: layout.0,
                            alignment: .leading,
                            spacing: wallpaperGridRowSpacing
                        ) {
                            ForEach(model.allRegisteredVideoPaths, id: \.self) { path in
                                wallpaperCard(
                                    path: path,
                                    cardWidth: layout.1,
                                    switchToWallpaperTabOnSelect: false,
                                    isSelected: selectedPath == path,
                                    selectionGroupID: "editorWallpaperGridSelection",
                                    onSelect: {
                                        selectEditorVideo(path: path)
                                    }
                                )
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.vertical, 2)
                        .motionAnimation(Motion.standard, value: selectedPath)
                    }
                }
                .frame(minHeight: wallpaperLibraryGridMinHeight, maxHeight: 360)
            }
        }
        .padding(12)
        .settingsCardBackground()
    }
}
