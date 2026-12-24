import SwiftUI

extension SettingsView {
    func storeShareSheet(path: String) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(model.localizedString("Storeに共有"))
                        .font(.system(size: 18, weight: .semibold))
                    Text(
                        model.localizedString(
                            "この動画(トリム/ループ設定を含む)をコミュニティStoreに送信します(公開には審査が必要です)"
                        )
                    )
                    .font(.caption)
                    .foregroundColor(.secondary)
                }
                Spacer(minLength: 0)
                Button(model.localizedString("閉じる")) {
                    storeShare.target = nil
                }
                .buttonStyle(.bordered)
                .disabled(storeShare.status == .submitting)
            }

            Form {
                TextField(model.localizedString("タイトル"), text: $storeShare.title)
                TextField(model.localizedString("作者名"), text: $storeShare.author)
                TextField(
                    model.localizedString("ライセンス(任意、例: CC-BY-4.0)"),
                    text: $storeShare.license
                )
            }

            if model.sceneDocumentsByPath[path] != nil {
                Text(model.localizedString("シーンの動画は、必要に応じて投稿用に圧縮します。手元の画質は変わりません。"))
                    .font(.caption)
                    .foregroundColor(.secondary)
            }

            switch storeShare.status {
            case .idle:
                EmptyView()
            case .submitting:
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(model.localizedString("アップロード中…"))
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            case let .success(status):
                Label(
                    model.localizedString(
                        status == "published"
                            ? "公開しました"
                            : "申請しました。審査状況は「自分の投稿」から確認できます"
                    ),
                    systemImage: "checkmark.circle.fill"
                )
                .foregroundColor(.green)
            case let .failure(message):
                Label(message, systemImage: "exclamationmark.triangle.fill")
                    .foregroundColor(.red)
                    .font(.caption)
            }

            HStack {
                Spacer(minLength: 0)
                Button(model.localizedString("送信する")) {
                    submitCurrentVideoToStore(path: path)
                }
                .buttonStyle(.borderedProminent)
                .disabled(
                    storeShare.status == .submitting
                        || storeShare.title.trimmingCharacters(in: .whitespaces).isEmpty
                        || storeShare.author.trimmingCharacters(in: .whitespaces).isEmpty
                )
            }
        }
        .padding(20)
        .frame(minWidth: 420, minHeight: 320)
    }

    func submitCurrentVideoToStore(path: String) {
        let title = storeShare.title.trimmingCharacters(in: .whitespaces)
        let author = storeShare.author.trimmingCharacters(in: .whitespaces)
        let license = storeShare.license.trimmingCharacters(in: .whitespaces)
        storeShare.status = .submitting
        Task {
            do {
                let client = StoreClient(packageExporter: PackageExporter())
                let result = try await client.submit(
                    model: model,
                    videoPath: path,
                    title: title,
                    author: author,
                    license: license.isEmpty ? nil : license,
                    thumbnailCache: thumbnailCache
                )
                // Saved only on success so a failed submit doesn't keep a mistyped name.
                UserDefaults.standard.set(author, forKey: PrefsKey.storeShareAuthor)
                storeShare.status = .success(status: result.status)
                storeMySubmissions.record(
                    id: result.id,
                    title: title,
                    createdAt: result.createdAt,
                    withdrawToken: result.withdrawToken
                )
            } catch {
                storeShare.status = .failure(message: error.localizedDescription)
            }
        }
    }
}
