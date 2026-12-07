@testable import LiveWallpaper
import XCTest

@MainActor
final class PlaybackPolicyTests: XCTestCase {
    private typealias Behavior = WallpaperModel.PlaybackEndBehavior

    func testSingleEntryAlwaysLoops() {
        XCTAssertEqual(
            WallpaperModel.playbackEndBehavior(
                entryCount: 1,
                pinCurrentVideo: false,
                playlistPlaybackEnabled: true,
                videoLoopEnabled: false
            ),
            Behavior.loopCurrent
        )
    }

    func testRealTimeSceneLoopsEvenWhenLoopIsOff() {
        XCTAssertEqual(
            WallpaperModel.playbackEndBehavior(
                entryCount: 5,
                pinCurrentVideo: false,
                playlistPlaybackEnabled: false,
                videoLoopEnabled: false,
                currentRunsInRealTime: true
            ),
            Behavior.loopCurrent
        )
    }

    func testRealTimeSceneStillAdvancesPlaylist() {
        XCTAssertEqual(
            WallpaperModel.playbackEndBehavior(
                entryCount: 5,
                pinCurrentVideo: false,
                playlistPlaybackEnabled: true,
                videoLoopEnabled: false,
                currentRunsInRealTime: true
            ),
            Behavior.advancePlaylist
        )
    }

    func testPinnedVideoLoopsRegardlessOfOtherSettings() {
        XCTAssertEqual(
            WallpaperModel.playbackEndBehavior(
                entryCount: 5,
                pinCurrentVideo: true,
                playlistPlaybackEnabled: true,
                videoLoopEnabled: false
            ),
            Behavior.loopCurrent
        )
    }

    func testPlaylistPlaybackAdvancesWhenNotPinned() {
        XCTAssertEqual(
            WallpaperModel.playbackEndBehavior(
                entryCount: 3,
                pinCurrentVideo: false,
                playlistPlaybackEnabled: true,
                videoLoopEnabled: false
            ),
            Behavior.advancePlaylist
        )
    }

    func testVideoLoopEnabledWinsOverAdvanceWhenNoPlaylist() {
        XCTAssertEqual(
            WallpaperModel.playbackEndBehavior(
                entryCount: 3,
                pinCurrentVideo: false,
                playlistPlaybackEnabled: false,
                videoLoopEnabled: true
            ),
            Behavior.loopCurrent
        )
    }

    func testPlaysOnceWhenNoLoopNoPlaylistNoPin() {
        XCTAssertEqual(
            WallpaperModel.playbackEndBehavior(
                entryCount: 3,
                pinCurrentVideo: false,
                playlistPlaybackEnabled: false,
                videoLoopEnabled: false
            ),
            Behavior.playOnce
        )
    }

    /// The case seen on a real wallpaper: the video track ends at 144.017s while the
    /// item lasts 144.021s, and playback parks at 144.018s.
    func testPlayOnceRestartsFromTrimStartWhenParkedAtEnd() {
        XCTAssertEqual(
            WallpaperModel.playOnceRestartSeconds(
                currentSeconds: 144.018,
                itemEndSeconds: 144.021,
                trimStart: 2
            ),
            2
        )
    }

    func testPlayOnceRestartsAfterRunningPastEnd() {
        XCTAssertEqual(
            WallpaperModel.playOnceRestartSeconds(
                currentSeconds: 171.45,
                itemEndSeconds: 144.021,
                trimStart: 0
            ),
            0
        )
    }

    func testPlayOnceResumesInPlaceMidVideo() {
        XCTAssertNil(
            WallpaperModel.playOnceRestartSeconds(
                currentSeconds: 80,
                itemEndSeconds: 144.021,
                trimStart: 0
            )
        )
    }

    func testPlayOnceResumesInPlaceWhenDurationUnknown() {
        XCTAssertNil(
            WallpaperModel.playOnceRestartSeconds(
                currentSeconds: 0,
                itemEndSeconds: .nan,
                trimStart: 0
            )
        )
    }
}
