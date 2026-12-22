import SwiftUI

extension SettingsView {
    var storeTabContent: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Picker(model.localizedString("Store"), selection: $storeTabMode) {
                    Text(model.localizedString("みんなの投稿")).tag(StoreTabMode.browse)
                    Text(model.localizedString("自分の投稿")).tag(StoreTabMode.mine)
                    if !model.externalWallpapers.isEmpty {
                        Text(model.localizedString("外部アプリ")).tag(StoreTabMode.external)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()

                Spacer(minLength: 0)
                if let message = storeCatalog.reportResultMessage {
                    Text(message)
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .transition(Motion.pop)
                } else if let message = storeCatalog.downloadResultMessage {
                    Text(message)
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .transition(Motion.pop)
                }
                Button {
                    isStoreSharePickerPresented = true
                } label: {
                    Label(model.localizedString("動画を共有"), systemImage: "square.and.arrow.up")
                }
                .buttonStyle(.bordered)
                .disabled(model.allRegisteredVideoPaths.isEmpty)

                // External wallpapers follow their provider by themselves.
                if storeTabMode != .external {
                    Button {
                        Task {
                            switch storeTabMode {
                            case .browse:
                                await storeCatalog.reload()
                            case .mine:
                                await storeMySubmissions.refreshAll()
                            case .external:
                                break
                            }
                        }
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .buttonStyle(.bordered)
                    .iconHelp(model.localizedString("再読み込み"))
                    .disabled(
                        storeTabMode == .browse
                            ? storeCatalog.isLoading
                            : storeMySubmissions.isRefreshing
                    )
                }
            }

            ZStack {
                storeSubModeContent
                    .id(storeTabMode)
                    .transition(Motion.crossfade)
            }
            .motionAnimation(Motion.quick, value: storeTabMode)
        }
        .padding(12)
        .settingsCardBackground()
        .motionAnimation(Motion.quick, value: storeCatalog.reportResultMessage)
        .motionAnimation(Motion.quick, value: storeCatalog.downloadResultMessage)
        .task {
            await storeCatalog.loadIfNeeded()
        }
        .onChange(of: model.externalWallpapers.isEmpty) { isEmpty in
            if isEmpty, storeTabMode == .external {
                storeTabMode = .browse
            }
        }
        .onChange(of: storeTabMode) { mode in
            guard mode == .mine else {
                return
            }
            Task {
                await storeMySubmissions.refreshAll()
            }
        }
    }

    @ViewBuilder
    private var storeSubModeContent: some View {
        switch storeTabMode {
        case .browse:
            storeBrowseContent
        case .mine:
            storeMySubmissionsList
        case .external:
            externalStoreContent
        }
    }

    private var storeBrowseContent: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                SearchField(
                    placeholder: model.localizedString("タイトルで検索"),
                    text: Binding(
                        get: { storeCatalog.searchQuery },
                        set: { storeCatalog.setSearchQuery($0) }
                    ),
                    isFocused: $isStoreSearchFocused,
                    isSearching: storeCatalog.isSearching,
                    clearButtonLabel: model.localizedString("検索をクリア")
                )
                .frame(maxWidth: 260)
                .background(
                    Button("") { isStoreSearchFocused = true }
                        .keyboardShortcut("f", modifiers: .command)
                        .hidden()
                )

                Spacer(minLength: 0)

                Picker(
                    selection: Binding(
                        get: { storeCatalog.sortOption },
                        set: { storeCatalog.setSortOption($0) }
                    )
                ) {
                    Text(model.localizedString("新着順")).tag(StoreSortOption.newest)
                    Text(model.localizedString("人気順")).tag(StoreSortOption.popular)
                } label: {
                    Label(model.localizedString("並び替え"), systemImage: "arrow.up.arrow.down")
                        .labelStyle(.iconOnly)
                }
                .pickerStyle(.menu)
                .fixedSize()
                .help(model.localizedString("並び替え"))
            }

            if !storeCatalog.entries.isEmpty, let errorMessage = storeCatalog.errorMessage {
                Text(errorMessage)
                    .font(.caption)
                    .foregroundColor(.red)
            }

            if let linked = storeCatalog.linkedEntry {
                HStack(alignment: .top, spacing: 12) {
                    storeEntryCard(entry: linked, cardWidth: 200)
                    VStack(alignment: .leading, spacing: 8) {
                        Text(model.localizedString("リンクから開いた作品"))
                            .font(.headline)
                        Button(model.localizedString("閉じる")) {
                            storeCatalog.linkedEntry = nil
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                    Spacer(minLength: 0)
                }
                .padding(10)
                .background(
                    RoundedRectangle(cornerRadius: 10)
                        .fill(Color.accentColor.opacity(0.08))
                )
                .transition(.opacity)
            }

            if storeCatalog.entries.isEmpty {
                if storeCatalog.isLoading {
                    ProgressView()
                        .frame(maxWidth: .infinity, alignment: .center)
                        .padding(.vertical, 40)
                        .transition(.opacity)
                } else if let error = storeCatalog.errorMessage {
                    VStack(spacing: 10) {
                        Image(systemName: "exclamationmark.icloud")
                            .font(.largeTitle)
                            .foregroundStyle(.secondary)
                            .accessibilityHidden(true)
                        Text(model.localizedString("Storeの壁紙を読み込めませんでした"))
                            .font(.headline)
                        Text(error)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                            .frame(maxWidth: 380)
                            .fixedSize(horizontal: false, vertical: true)
                        Button(model.localizedString("再試行")) {
                            Task { await storeCatalog.reload() }
                        }
                        .buttonStyle(.borderedProminent)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 40)
                } else {
                    SearchEmptyState(
                        isSearchActive: !storeCatalog.searchQuery
                            .trimmingCharacters(in: .whitespaces).isEmpty,
                        noContentText: model.localizedString("まだ公開されている壁紙がありません"),
                        noMatchText: model.localizedString("検索条件に一致する壁紙がありません"),
                        clearButtonTitle: model.localizedString("検索をクリア"),
                        onClearSearch: {
                            storeCatalog.setSearchQuery(""); isStoreSearchFocused = true
                        }
                    )
                }
            } else {
                GeometryReader { proxy in
                    let layout = wallpaperGridLayout(for: proxy.size.width)
                    ScrollView {
                        LazyVGrid(
                            columns: layout.0,
                            alignment: .leading,
                            spacing: wallpaperGridRowSpacing
                        ) {
                            ForEach(storeCatalog.entries) { entry in
                                storeEntryCard(entry: entry, cardWidth: layout.1)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.vertical, 2)
                    }
                }
                .frame(minHeight: 320, maxHeight: 560)
                .transition(.opacity)
            }
        }
        .motionAnimation(Motion.quick, value: storeCatalog.entries.isEmpty)
        .motionAnimation(Motion.quick, value: storeCatalog.linkedEntry?.id)
    }
}
