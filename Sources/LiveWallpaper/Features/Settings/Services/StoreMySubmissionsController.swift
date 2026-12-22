import Foundation

/// この端末からStoreに投稿したエントリのローカル記録と、審査状況(requested/
/// published/rejected)の追跡を担当する。サーバー側は投稿者アカウントの概念を
/// 持たないため、「自分の投稿」はこの端末のUserDefaultsに覚えたidのリストを
/// GET /entries/:id/status で都度引き直すだけの、ベストエフォートな仕組み。
/// アプリの再インストールや端末変更をまたいでは追跡できない。
@MainActor
final class StoreMySubmissionsController: ObservableObject {
    @Published private(set) var submissions: [StoreMySubmission] = []
    @Published private(set) var isRefreshing: Bool = false
    @Published var errorMessage: String?

    private let defaults: UserDefaults
    private let session: URLSession
    private var isRefreshingStatuses = false
    private var withdrawingIDs: Set<String> = []
    private static let storageKey = "store.mySubmissions"

    init(defaults: UserDefaults = .standard, session: URLSession = .shared) {
        self.defaults = defaults
        self.session = session
        submissions = Self.load(from: defaults)
    }

    /// Store投稿が成功した直後に呼ぶ。同じidの既存レコードがあれば先頭に上書き
    /// (再投稿はしない設計だが、将来的な再送信に備えて重複させない)。
    func record(id: String, title: String, createdAt: String, withdrawToken: String) {
        submissions.removeAll { $0.id == id }
        submissions.insert(
            StoreMySubmission(
                id: id,
                title: title,
                createdAt: createdAt,
                lastKnownStatus: "requested",
                withdrawToken: withdrawToken
            ),
            at: 0
        )
        persist()
    }

    /// ローカルの一覧から消すだけで、サーバー側の投稿には触れない。withdrawTokenを
    /// 持たない古い記録(この機能を追加する前に送信したもの)向けのフォールバック。
    func remove(id: String) {
        submissions.removeAll { $0.id == id }
        persist()
    }

    /// サーバー側に自己サービスの取り下げ(DELETE /entries/:id/withdraw)を要求し、
    /// 成功した場合のみローカルの一覧からも消す。withdrawTokenを持たない記録は
    /// サーバー側で取り下げようがないため、呼び出し側(UI)でボタンを出し分ける。
    func withdraw(id: String) async {
        guard let submission = submissions.first(where: { $0.id == id }),
              let token = submission.withdrawToken
        else {
            errorMessage = Self.localized("この投稿は取り下げに対応していません。リストから削除のみ行えます")
            return
        }
        guard withdrawingIDs.insert(id).inserted else { return }
        isRefreshing = true
        errorMessage = nil
        defer {
            withdrawingIDs.remove(id)
            isRefreshing = isRefreshingStatuses || !withdrawingIDs.isEmpty
        }
        do {
            do {
                try await performWithdraw(id: id, token: token)
            } catch StoreClientError.serverError(404, _) {
                // Also what a retry gets when an earlier withdrawal succeeded but its
                // response was lost. A mismatched token answers 404 too, so only a missing
                // entry counts as withdrawn.
                guard try await !entryExists(id: id) else {
                    throw StoreClientError.serverError(status: 404, message: nil)
                }
            }
            remove(id: id)
        } catch {
            errorMessage = Self.localized("取り下げに失敗しました。もう一度お試しください")
        }
    }

    /// 全投稿のステータスを順番に問い合わせる。件数は個人の投稿数程度で多くならない
    /// 想定のため、並列化はせず単純に直列で行う。1件が404(運営がpurgeした等)でも
    /// 他の問い合わせは継続する。
    func refreshAll() async {
        guard !submissions.isEmpty, !isRefreshingStatuses else {
            return
        }
        isRefreshingStatuses = true
        isRefreshing = true
        errorMessage = nil
        defer {
            isRefreshingStatuses = false
            isRefreshing = !withdrawingIDs.isEmpty
        }

        var anyFailed = false
        // Posting and withdrawing remain available while the network is suspended.
        // An array index captured before await can then refer to a different submission.
        for id in submissions.map(\.id) {
            guard submissions.contains(where: { $0.id == id }) else { continue }
            do {
                let status = try await fetchStatus(id: id)
                if let index = submissions.firstIndex(where: { $0.id == id }) {
                    submissions[index].lastKnownStatus = status
                }
            } catch {
                anyFailed = true
                AppLog.store
                    .error(
                        "status refresh failed error=\(error.localizedDescription, privacy: .public)"
                    )
            }
        }
        if anyFailed {
            errorMessage = Self.localized("ステータスの取得に失敗しました。しばらくしてから再度お試しください")
        }
        persist()
    }

    private func fetchStatus(id: String) async throws -> String {
        let url = StoreClient.baseURL.appendingPathComponent("entries/\(id)/status")
        let (data, response) = try await session.data(from: url)
        try Self.checkOK(response)
        return try JSONDecoder().decode(StoreEntryStatusResponse.self, from: data).status
    }

    private func entryExists(id: String) async throws -> Bool {
        do {
            _ = try await fetchStatus(id: id)
            return true
        } catch StoreClientError.serverError(404, _) {
            return false
        }
    }

    private static func checkOK(_ response: URLResponse) throws {
        guard let http = response as? HTTPURLResponse else {
            throw StoreClientError.invalidResponse
        }
        guard (200 ..< 300).contains(http.statusCode) else {
            throw StoreClientError.serverError(status: http.statusCode, message: nil)
        }
    }

    private func performWithdraw(id: String, token: String) async throws {
        struct WithdrawRequestBody: Encodable {
            let token: String
        }
        var request = URLRequest(url: StoreClient.baseURL
            .appendingPathComponent("entries/\(id)/withdraw"))
        request.httpMethod = "DELETE"
        request.setValue("application/json", forHTTPHeaderField: "content-type")
        request.httpBody = try JSONEncoder().encode(WithdrawRequestBody(token: token))
        let (_, response) = try await session.data(for: request)
        try Self.checkOK(response)
    }

    private func persist() {
        do {
            try defaults.set(JSONEncoder().encode(submissions), forKey: Self.storageKey)
        } catch {
            AppLog.store
                .error(
                    "saving submissions failed error=\(error.localizedDescription, privacy: .public)"
                )
        }
    }

    private static func load(from defaults: UserDefaults) -> [StoreMySubmission] {
        guard let decoded = defaults.decodedJSON([StoreMySubmission].self, forKey: storageKey)
        else {
            return []
        }
        return decoded
    }

    private static func localized(_ key: String) -> String {
        let raw = UserDefaults.standard.string(forKey: PrefsKey.appLanguage) ?? AppLanguage
            .automatic.rawValue
        let language = AppLanguage(rawValue: raw) ?? .automatic
        return AppLocalization.localizedString(key, languageCode: language.effectiveLanguageCode)
    }
}
