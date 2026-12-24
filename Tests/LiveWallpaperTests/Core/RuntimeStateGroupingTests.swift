@testable import LiveWallpaper
import XCTest

final class RuntimeStateGroupingTests: XCTestCase {
    func testSettingsFormStatesStartEmpty() {
        let share = StoreShareFormState()
        XCTAssertNil(share.target)
        XCTAssertEqual(share.status, .idle)
        XCTAssertTrue(share.title.isEmpty && share.author.isEmpty && share.license.isEmpty)

        let trim = TrimCopyPickerState()
        XCTAssertFalse(trim.isPresented)
        XCTAssertTrue(trim.selection.isEmpty && trim.searchText.isEmpty)

        XCTAssertFalse(SuspendExclusionPickerState().isPresented)
        let web = WebWallpaperInputState()
        XCTAssertTrue(web.urlInput.isEmpty)
        XCTAssertFalse(web.isURLPopoverPresented || web.isEmptyStatePopoverPresented)
    }

    func testSceneSilenceTrackingStartsIdle() {
        let tracking = SceneSilenceTracking()
        XCTAssertEqual(tracking.lastSoundAt, .distantPast)
        XCTAssertFalse(tracking.isWatching)
        XCTAssertNil(tracking.pendingCheck)
        XCTAssertTrue(tracking.listeningDisplayIDs.isEmpty)
    }

    func testFreezeFrameCacheStartsEmpty() {
        let cache = FreezeFrameCache()
        XCTAssertNil(cache.videoPath)
        XCTAssertNil(cache.time)
        XCTAssertNil(cache.image)
    }
}
