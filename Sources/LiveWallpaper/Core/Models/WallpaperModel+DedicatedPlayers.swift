import AppKit
import AVFoundation

/// ディスプレイ固定(オーバーライド)画面のための専用プレイヤー管理。
/// スロットの生成/破棄、隣接ウォームキャッシュ、再生位置の記憶と復元、
/// 全面被覆時の再生/停止反映を担う。「どの画面をどの動画で固定するか」自体は
/// [[WallpaperModel+DisplayOverrides]] が持ち、このファイルはその実行部分。
@MainActor
extension WallpaperModel {
    enum DedicatedPlayerRole {
        case active
        case warmStandby
    }

    // MARK: - スロットの生成・破棄

    /// 指定パスの専用プレイヤーを用意する。既に同じパスのスロットがあれば再利用する。
    /// - Parameter isActive: true なら「現在」スロットとして即座にアタッチ対象になる
    ///   (通常のビットレート/バッファ)。false なら隣接ウォームキャッシュとしての温存生成
    ///   (バッファのみ縮小し、即座には再生・アタッチしない)。
    @discardableResult
    func ensureDedicatedSlot(
        forScreenID screenID: String,
        path: String,
        isActive: Bool
    ) -> AVQueuePlayer {
        if dedicatedSlotsByScreenID[screenID]?[path] != nil {
            if isActive, let proxy = activePlaybackProxyCache?.cachedProxyURL(for: path) {
                replaceDedicatedPlaybackURL(proxy, screenID: screenID, path: path)
            }
            guard isActive, activeDedicatedPathByScreenID[screenID] != path else {
                if isActive {
                    demotePreviousActiveSlotIfNeeded(forScreenID: screenID, newActivePath: path)
                    activeDedicatedPathByScreenID[screenID] = path
                }
                if let slot = dedicatedSlotsByScreenID[screenID]?[path] {
                    return slot.player
                }
                preconditionFailure("Dedicated slot vanished while reusing it: \(path)")
            }
            // 温存(warmStandby)状態から現在スロットへ昇格する場合。AVPlayerLooper は
            // templateItem を外部に公開せず、ループのたびに内部で保持したコピーを
            // 挿入するため、既存アイテムのプロパティを書き換えるだけではループ後に
            // 縮小したバッファ/ビットレートへ静かに戻ってしまう。evictDedicatedSlot で
            // 再生位置を記憶してから作り直し、通常の復元シーク経路でその位置へ戻す。
            evictDedicatedSlot(forScreenID: screenID, path: path)
            return createDedicatedSlot(forScreenID: screenID, path: path, isActive: true)
        }
        return createDedicatedSlot(forScreenID: screenID, path: path, isActive: isActive)
    }

    private func createDedicatedSlot(
        forScreenID screenID: String,
        path: String,
        isActive: Bool
    ) -> AVQueuePlayer {
        // 音声は共有プレイヤー(メインの壁紙)のみ。専用プレイヤーは常に消音。
        let player = createConfiguredPlayer(muted: true)

        let profile = resolvePlaybackProfile(role: isActive ? .active : .warmStandby)
        let playbackURL = resolvedPlaybackURL(for: path)
        let item = AVPlayerItem(asset: AVURLAsset(url: playbackURL))
        item.preferredPeakBitRate = profile.bitRate
        item.preferredForwardBufferDuration = profile.buffer
        item.canUseNetworkResourcesForLiveStreamingWhilePaused = false
        // 直前の再生位置を復元するスロットでは「途中からループする」のイントロを
        // 出さない(復元シークと撃ち合って再生位置が揺れるため。イントロは再生を
        // 新しく始めるときの演出であって、続きから戻すときのものではない)。
        let resumeKey = ScreenPathKey(screenID: screenID, path: path)
        let restoresPosition = dedicatedPlaybackContinuityEnabled
            && dedicatedResumeTimeByKey[resumeKey] != nil
        let looper = makeWallpaperLooper(
            player: player,
            templateItem: item,
            path: path,
            playsIntro: !restoresPosition,
            context: "dedicated display=\(screenID)"
        )
        // isActive: false (温存/ウォームスロット)でもここでは play() しない。常時再生
        // しておけばアクティブ昇格時のデコード開始待ちが無くなり体感ラグはほぼ消えるが、
        // 画面に出ていない動画をディスプレイ数×隣接数ぶん常時デコードし続けることになり
        // CPU/バッテリー消費が増える。Space別壁紙は隣接Space切替時の遅延源にもなるため
        // 一度検討したが、コスト対効果が悪いとして見送り、一時停止のまま温存する現状の
        // 挙動(切替時に多少のデコード開始ラグが乗る)を妥協点として受け入れている。

        var slots = dedicatedSlotsByScreenID[screenID] ?? [:]
        slots[path] = DedicatedPlayerSlot(
            playbackURL: playbackURL, player: player, looper: looper,
            audioController: PlayerAudioTrackController(player: player, isAudioEnabled: false)
        )
        dedicatedSlotsByScreenID[screenID] = slots
        if isActive {
            demotePreviousActiveSlotIfNeeded(forScreenID: screenID, newActivePath: path)
            activeDedicatedPathByScreenID[screenID] = path
        }

        if restoresPosition, let remembered = dedicatedResumeTimeByKey[resumeKey] {
            AppLog.continuity.info(
                "restore requested display=\(screenID, privacy: .public) seconds=\(remembered.seconds) path=\((path as NSString).lastPathComponent, privacy: .public)"
            )
            seekDedicatedSlot(player: player, screenID: screenID, path: path)
        } else {
            AppLog.continuity.info(
                "no saved position display=\(screenID, privacy: .public) path=\((path as NSString).lastPathComponent, privacy: .public)"
            )
        }
        if isActive { ensureLightweightProxyIfNeeded(for: path) }
        return player
    }

    func replaceDedicatedPlaybackURL(_ url: URL, screenID: String, path: String) {
        guard activeDedicatedPathByScreenID[screenID] == path,
              let slot = dedicatedSlotsByScreenID[screenID]?[path],
              slot.playbackURL != url else { return }
        let resumeTime = slot.player.currentTime()
        let rate = slot.player.rate
        // A destroyed looper restores its queue's old settings, even after a replacement
        // looper was installed. A new player keeps that teardown off the new queue.
        let player = createConfiguredPlayer(muted: true)
        let profile = resolvePlaybackProfile()
        let item = AVPlayerItem(url: url)
        item.preferredPeakBitRate = profile.bitRate
        item.preferredForwardBufferDuration = profile.buffer
        item.canUseNetworkResourcesForLiveStreamingWhilePaused = false
        let looper = makeWallpaperLooper(
            player: player,
            templateItem: item,
            path: path,
            playsIntro: false,
            context: "dedicated proxy display=\(screenID)"
        )
        dedicatedSlotsByScreenID[screenID]?[path] = DedicatedPlayerSlot(
            playbackURL: url, player: player, looper: looper,
            audioController: PlayerAudioTrackController(player: player, isAudioEnabled: false)
        )
        for (index, view) in playerViews.enumerated()
            where displayIDForWindow(at: index) == screenID && view.player === slot.player
        {
            view.player = player
        }
        slot.looper.disableLooping()
        slot.player.pause()
        slot.player.removeAllItems()
        Task { [weak self, weak player] in
            let deadline = ProcessInfo.processInfo.systemUptime + 15
            while let player, player.currentItem == nil || player.currentItem?.status == .unknown,
                  looper.status != .failed, ProcessInfo.processInfo.systemUptime < deadline
            {
                guard self?.dedicatedSlotsByScreenID[screenID]?[path]?.looper === looper
                else { return }
                await withCheckedContinuation { continuation in
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { continuation.resume() }
                }
            }
            guard let self, let player,
                  dedicatedSlotsByScreenID[screenID]?[path]?.looper === looper,
                  activeDedicatedPathByScreenID[screenID] == path else { return }
            if let item = player.currentItem, item.status == .readyToPlay,
               resumeTime.isNumeric,
               let seconds = clampedResumeSeconds(
                   resumeTime.seconds,
                   path: path,
                   itemDurationSeconds: item.duration.seconds
               )
            {
                await player.seek(
                    to: CMTime(seconds: seconds, preferredTimescale: 600),
                    toleranceBefore: .zero,
                    toleranceAfter: .zero
                )
            }
            guard dedicatedSlotsByScreenID[screenID]?[path]?.looper === looper,
                  activeDedicatedPathByScreenID[screenID] == path,
                  !suspendedDisplayIDs.contains(screenID) else { return }
            if rate > 0 { player.playImmediately(atRate: rate) }
        }
    }

    func ensureDedicatedPlayer(forScreenID screenID: String, path: String) -> AVQueuePlayer {
        ensureDedicatedSlot(forScreenID: screenID, path: path, isActive: true)
    }

    /// 「現在」スロットが別のパスへ切り替わるとき、旧「現在」スロットが隣接
    /// ウォームキャッシュとして残る場合は一時停止する。これをしないと、旧スロットは
    /// 再生されたまま画面から外れるだけになり、表示されていない動画をデコードし
    /// 続けて CPU/バッテリーを浪費する。
    private func demotePreviousActiveSlotIfNeeded(
        forScreenID screenID: String,
        newActivePath: String
    ) {
        guard let previousPath = activeDedicatedPathByScreenID[screenID],
              previousPath != newActivePath,
              let previousSlot = dedicatedSlotsByScreenID[screenID]?[previousPath]
        else {
            return
        }
        previousSlot.player.pause()
    }

    /// 指定スロットを破棄する。破棄直前に再生位置を記憶する(ウォームキャッシュの
    /// 有無に関わらず、後で同じ画面・同じ動画に戻ってきたときゼロ秒からにしないため)。
    func evictDedicatedSlot(forScreenID screenID: String, path: String) {
        guard var slots = dedicatedSlotsByScreenID[screenID], let slot = slots[path] else {
            return
        }
        let evictTime = slot.player.currentTime()
        AppLog.continuity.info(
            "evict display=\(screenID, privacy: .public) seconds=\(evictTime.isNumeric ? evictTime.seconds : -1) path=\((path as NSString).lastPathComponent, privacy: .public)"
        )
        if dedicatedPlaybackContinuityEnabled {
            recordResumeTime(evictTime, forScreenID: screenID, path: path)
        }
        if !adoptEvictedPlayerForTransition(slot.player, looper: slot.looper) {
            slot.looper.disableLooping()
            slot.player.pause()
            slot.player.removeAllItems()
        }
        slots.removeValue(forKey: path)
        dedicatedSlotsByScreenID[screenID] = slots.isEmpty ? nil : slots
        if activeDedicatedPathByScreenID[screenID] == path {
            activeDedicatedPathByScreenID.removeValue(forKey: screenID)
            dedicatedFreezeFrameByScreenID.removeValue(forKey: screenID)
        }
        refreshLightweightProxyState()
    }

    /// トリム/ループ編集が保存されたときに呼ぶ。この動画を専用プレイヤーで
    /// 表示している画面があれば、そのスロットだけ破棄する。破棄後は既存の
    /// ウォームウィンドウ調整(scheduleDedicatedWarmWindowReconciliation)が
    /// 通常の再構築経路(createDedicatedSlot、編集後の内容を反映する)で
    /// 作り直す。
    func refreshDedicatedSlotsIfNeeded(for path: String) {
        var affected = false
        for screenID in Array(dedicatedSlotsByScreenID.keys) {
            guard dedicatedSlotsByScreenID[screenID]?[path] != nil else {
                continue
            }
            evictDedicatedSlot(forScreenID: screenID, path: path)
            affected = true
        }
        if affected {
            scheduleDedicatedWarmWindowReconciliation()
        }
    }

    /// 画面の全スロット(現在+温存)を破棄する。
    func evictAllDedicatedSlots(forScreenID screenID: String) {
        for path in Array((dedicatedSlotsByScreenID[screenID] ?? [:]).keys) {
            evictDedicatedSlot(forScreenID: screenID, path: path)
        }
    }

    /// 「現在」以外の温存スロットだけを破棄する(安全弁が働いたときに使う)。
    func evictDedicatedSlotsOtherThanActive(forScreenID screenID: String) {
        let activePath = activeDedicatedPathByScreenID[screenID]
        for path in Array((dedicatedSlotsByScreenID[screenID] ?? [:]).keys)
            where path != activePath
        {
            evictDedicatedSlot(forScreenID: screenID, path: path)
        }
    }

    func stopDedicatedPlayer(forScreenID screenID: String) {
        evictAllDedicatedSlots(forScreenID: screenID)
    }

    func stopAllDedicatedPlayers() {
        for screenID in Array(dedicatedSlotsByScreenID.keys) {
            evictAllDedicatedSlots(forScreenID: screenID)
        }
    }

    /// 接続されていない画面の専用プレイヤーを止める(画面切断時のリソース解放)。
    /// オーバーライド設定自体は保持され、再接続時に再生成される。
    func pruneDedicatedPlayers(activeDisplayIDs: Set<String>) {
        for screenID in Array(dedicatedSlotsByScreenID.keys)
            where !activeDisplayIDs.contains(screenID)
        {
            evictAllDedicatedSlots(forScreenID: screenID)
        }
    }

    struct DedicatedSlotEntry {
        let screenID: String
        let path: String
        let slot: DedicatedPlayerSlot
        let isActive: Bool
    }

    func allDedicatedSlotEntries() -> [DedicatedSlotEntry] {
        dedicatedSlotsByScreenID.flatMap { screenID, slots in
            slots.map { path, slot in
                DedicatedSlotEntry(
                    screenID: screenID,
                    path: path,
                    slot: slot,
                    isActive: activeDedicatedPathByScreenID[screenID] == path
                )
            }
        }
    }

    private func activeDedicatedSlot(forScreenID screenID: String) -> DedicatedPlayerSlot? {
        guard let path = activeDedicatedPathByScreenID[screenID] else {
            return nil
        }
        return dedicatedSlotsByScreenID[screenID]?[path]
    }

    // MARK: - 再生継続性(隣接ウォームキャッシュ + 再生位置記憶)

    func setDedicatedPlaybackContinuityEnabled(_ enabled: Bool) {
        guard dedicatedPlaybackContinuityEnabled != enabled else {
            return
        }
        dedicatedPlaybackContinuityEnabled = enabled
        UserDefaults.standard.set(enabled, forKey: PrefsKey.dedicatedPlaybackContinuityEnabled)
        if !enabled {
            // 「現在」スロットには触れず、温存分と再生位置記憶だけを即座に破棄する。
            dedicatedWarmWindowWorkItem?.cancel()
            dedicatedWarmWindowWorkItem = nil
            for screenID in Array(dedicatedSlotsByScreenID.keys) {
                evictDedicatedSlotsOtherThanActive(forScreenID: screenID)
            }
            dedicatedResumeTimeByKey.removeAll()
            dedicatedResumeTimeInsertionOrder.removeAll()
        }
    }

    private func recordResumeTime(_ time: CMTime, forScreenID screenID: String, path: String) {
        guard time.isNumeric, time.seconds > 0 else {
            AppLog.continuity.info(
                "record skipped (not numeric/positive) display=\(screenID, privacy: .public) path=\((path as NSString).lastPathComponent, privacy: .public)"
            )
            return
        }
        let key = ScreenPathKey(screenID: screenID, path: path)
        // 既存キーの更新でも末尾へ移動し、最近使ったものほど刈り込まれにくくする
        // (挿入順ではなく真のLRUにする)。
        dedicatedResumeTimeInsertionOrder.removeAll { $0 == key }
        dedicatedResumeTimeInsertionOrder.append(key)
        dedicatedResumeTimeByKey[key] = time
        // ライブラリが大きいセッションで無制限に育たないよう軽量LRU的に刈り込む。
        let maxEntries = 50
        while dedicatedResumeTimeInsertionOrder.count > maxEntries {
            let oldest = dedicatedResumeTimeInsertionOrder.removeFirst()
            dedicatedResumeTimeByKey.removeValue(forKey: oldest)
        }
    }

    /// readyToPlay になるまで待ってからシークする。スロットが破棄されれば player への
    /// 強参照が切れて weak が nil になり、再試行チェーンは自然に止まる。シーク先は
    /// 呼び出し時点のスナップショットではなく、シーク実行時点の最新の記憶値を都度
    /// 読みに行く。
    ///
    /// 監視対象は `player.currentItem` であって、生成時に AVPlayerLooper へ渡した
    /// テンプレート item ではない点に注意。AVPlayerLooper はテンプレートを直接
    /// player に挿入せず、ループ用に内部でコピーしたアイテムを挿入するため、
    /// テンプレート側の `.status` は再生開始後も `.unknown` のまま更新されない
    /// (実際にこれが原因で復元シークが一度も発火しないバグになっていた)。
    ///
    /// ポーリング間隔は最初の1秒だけ50ms、以降は250msへ落として無駄な再試行の
    /// 負荷を抑える。壊れたファイルなど readyToPlay にも failed にもならない
    /// 場合に備え、15秒でチェーンを打ち切る安全弁を設ける(通常は数百ms以内に
    /// readyToPlay になるため、この上限に達するのは異常系のみ)。
    private func seekDedicatedSlot(
        player: AVQueuePlayer,
        screenID: String,
        path: String,
        elapsed: TimeInterval = 0
    ) {
        let giveUpAfter: TimeInterval = 15
        guard elapsed < giveUpAfter else {
            AppLog.continuity.info(
                "restore gave up after \(elapsed)s display=\(screenID, privacy: .public) path=\((path as NSString).lastPathComponent, privacy: .public)"
            )
            return
        }
        func retryAfterInterval() {
            let interval: TimeInterval = elapsed < 1 ? 0.05 : 0.25
            DispatchQueue.main.asyncAfter(deadline: .now() + interval) { [weak self, weak player] in
                guard let self, let player else {
                    return
                }
                seekDedicatedSlot(
                    player: player,
                    screenID: screenID,
                    path: path,
                    elapsed: elapsed + interval
                )
            }
        }
        guard let item = player.currentItem else {
            retryAfterInterval()
            return
        }
        guard item.status != .failed else {
            AppLog.continuity.error(
                "restore aborted: item failed to load display=\(screenID, privacy: .public) path=\((path as NSString).lastPathComponent, privacy: .public)"
            )
            return
        }
        guard item.status == .readyToPlay else {
            retryAfterInterval()
            return
        }
        guard let requestedTime = dedicatedResumeTimeByKey[ScreenPathKey(
            screenID: screenID,
            path: path
        )] else {
            return
        }
        // トリム編集で切り捨てた領域を指していた記憶位置へは戻さない(戻すと
        // ループ区間の外へ出てそのフレームで止まる)。clampedResumeSeconds 参照。
        guard let safeSeconds = clampedResumeSeconds(
            requestedTime.seconds,
            path: path,
            itemDurationSeconds: item.duration.seconds
        ) else {
            AppLog.continuity.info(
                "restore skipped (outside loop range) display=\(screenID, privacy: .public) seconds=\(requestedTime.seconds) path=\((path as NSString).lastPathComponent, privacy: .public)"
            )
            return
        }
        let safeTime = CMTime(
            seconds: safeSeconds,
            preferredTimescale: requestedTime.timescale > 0 ? requestedTime.timescale : 600
        )
        player.seek(to: safeTime, toleranceBefore: .zero, toleranceAfter: .zero) { finished in
            AppLog.continuity.info(
                "restore seek finished=\(finished) target=\(safeSeconds) actual=\(player.currentTime().seconds)"
            )
        }
    }

    /// 今この画面を支配しているのが Space かディスプレイ別固定かを判定し、現在の
    /// パスと隣接候補パス(最大2つ)を返す。どちらでもなければ nil(専用プレイヤー
    /// 自体が不要 = 共有プレイヤー管轄)。
    private func dedicatedWarmWindowContext(forScreenID screenID: String)
        -> (current: String, neighbors: [String])?
    {
        if let path = activeExternalWallpaper?.path, FileManager.default.fileExists(atPath: path) {
            return (path, [])
        }
        if spaceWallpaperFeatureEnabled, isSpaceWallpaperAvailable,
           let spaceUUID = currentSpaceUUIDByDisplayID[screenID],
           let currentPath = videoBySpaceUUID[spaceUUID],
           FileManager.default.fileExists(atPath: currentPath)
        {
            let order = orderedSpaceUUIDsByDisplayID[screenID] ?? []
            let (left, right) = DedicatedPlayerWarmWindow.neighbors(
                current: spaceUUID,
                order: order
            )
            let neighborPaths = [left, right].compactMap { $0.flatMap { videoBySpaceUUID[$0] } }
            return (currentPath, neighborPaths)
        }
        if let currentPath = videoOverrideByScreenID[screenID] {
            let order = screenVideoPaths(forScreenID: screenID)
            let (left, right) = DedicatedPlayerWarmWindow.neighbors(
                current: currentPath,
                order: order
            )
            return (currentPath, [left, right].compactMap(\.self))
        }
        return nil
    }

    /// 隣接プリフェッチ(温存)だけを許可するかどうかの安全弁。既存の負荷シグナルを
    /// 再利用し、新規の監視機構は作らない。再生位置記憶自体はここに関わらず常時有効。
    private var shouldAllowWarmWindowPrefetch: Bool {
        if effectiveLightweightMode {
            return false
        }
        if workProfile == .lowPower || workProfile == .ultraLight {
            return false
        }
        if ProcessInfo.processInfo.thermalState == .critical {
            return false
        }
        if batteryAwareQualityEnabled, ProcessInfo.processInfo.isLowPowerModeEnabled {
            return false
        }
        if allWallpaperDisplayIDs().count > 2 {
            return false
        }
        return true
    }

    /// 高速連続切替(スワイプ連打・次へ/前へ連打)時に、隣接の生成/破棄という
    /// 付随作業だけをまとめて実行する。「現在」スロットの切り替え自体は
    /// applySuspensionStateToPlayers が同期的に即座に反映済み。
    func scheduleDedicatedWarmWindowReconciliation(delay: TimeInterval = 0.2) {
        guard dedicatedPlaybackContinuityEnabled else {
            return
        }
        dedicatedWarmWindowWorkItem?.cancel()
        let workItem = DispatchWorkItem { [weak self] in
            self?.reconcileDedicatedWarmWindow()
        }
        dedicatedWarmWindowWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: workItem)
    }

    private func reconcileDedicatedWarmWindow() {
        guard dedicatedPlaybackContinuityEnabled, !isWebWallpaperActive else {
            return
        }
        guard shouldAllowWarmWindowPrefetch else {
            for screenID in Array(dedicatedSlotsByScreenID.keys) {
                evictDedicatedSlotsOtherThanActive(forScreenID: screenID)
            }
            return
        }
        for screenID in allWallpaperDisplayIDs() {
            guard let context = dedicatedWarmWindowContext(forScreenID: screenID) else {
                continue
            }
            let desired = Set(context.neighbors)
            let existing = Set((dedicatedSlotsByScreenID[screenID] ?? [:]).keys)
                .subtracting([context.current])
            let plan = DedicatedPlayerWarmWindow.diff(desired: desired, existing: existing)
            for path in plan.toEvict {
                evictDedicatedSlot(forScreenID: screenID, path: path)
            }
            for path in plan.toCreate {
                ensureDedicatedSlot(forScreenID: screenID, path: path, isActive: false)
            }
        }
    }

    // MARK: - 再生/停止の反映

    /// オーバーライド画面の専用プレイヤーの再生/停止をビューへ反映する。
    /// 共有プレイヤー側のフリーズフレーム・deep suspend 機構とは独立して動く。
    func applyDedicatedSuspensionState() {
        guard hasAnyDedicatedOverride else {
            return
        }
        var viewsAwaitingFirstFrame: [PlayerView] = []
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for index in playerViews.indices {
            let displayID = displayIDForWindow(at: index)
            guard let path = resolvedOverridePath(forScreenID: displayID) else {
                continue
            }
            let view = playerViews[index]
            let layer = view.playerLayer
            if suspendedDisplayIDs.contains(displayID) {
                view.setSuspended(true)
                let player = activeDedicatedSlot(forScreenID: displayID)?.player
                // プレイヤー未生成(停止中に起動・画面接続・割り当てされた場合)でも
                // 静止画は必ず貼る。何も貼らないとその画面だけ黒いままになる。
                // 停止中に別の動画へ割り当て直された場合(キャッシュされた静止画の
                // パスが新しい割り当てと食い違う)も、古い動画の静止画のままに
                // ならないよう再生成する。
                let freezeIsStale = dedicatedFreezeFrameByScreenID[displayID]?.path != path
                if view.player != nil || layer.contents == nil || freezeIsStale {
                    // 一時停止した AVPlayerLayer は背景色に落ちることがあるため、
                    // 共有側と同じくプレイヤーを外して静止画を貼る。
                    let freeze = dedicatedFreezeFrame(
                        forScreenID: displayID,
                        path: path,
                        time: player?.currentTime()
                    )
                    view.player = nil
                    layer.contents = freeze
                }
                player?.pause()
                AppLog.suspend.info(
                    "dedicated suspend display=\(displayID, privacy: .public) hasPlayer=\(player != nil)"
                )
            } else {
                view.setSuspended(false)
                let player = ensureDedicatedSlot(forScreenID: displayID, path: path, isActive: true)
                if view.player !== player {
                    if layer.contents != nil, !layer.isReadyForDisplay {
                        // フリーズ画像を貼ったまま初回描画を待つ(黒フラッシュ防止)。
                        view.player = player
                        viewsAwaitingFirstFrame.append(playerViews[index])
                    } else {
                        layer.contents = nil
                        view.player = player
                    }
                }
                player.play()
                AppLog.suspend.info(
                    "dedicated play display=\(displayID, privacy: .public) rate=\(player.rate)"
                )
            }
        }
        CATransaction.commit()
        clearFreezeStillWhenReady(viewsAwaitingFirstFrame, attemptsRemaining: 30)
    }

    /// 全面被覆で専用プレイヤーを止めるときのフリーズフレーム。
    /// (path, time) が前回と同じなら再デコードを省く。
    private func dedicatedFreezeFrame(
        forScreenID screenID: String,
        path: String,
        time: CMTime?
    ) -> CGImage? {
        if let cached = dedicatedFreezeFrameByScreenID[screenID],
           cached.path == path, cached.time == time
        {
            return cached.image
        }
        let image = captureFreezeStill(path: path, playerTime: time)
        dedicatedFreezeFrameByScreenID[screenID] = (path: path, time: time, image: image)
        return image
    }
}
