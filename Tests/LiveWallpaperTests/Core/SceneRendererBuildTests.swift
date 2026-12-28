@testable import LiveWallpaper
import XCTest

@MainActor
final class SceneRendererBuildTests: XCTestCase {
    private let document = SceneDocument(canvasWidth: 16, canvasHeight: 9, layers: [])

    func testOnlyABuildThatAsksForItStopsWithItsTask() async {
        let document = document
        let task = Task.detached { () -> (stopped: Bool, finished: Bool) in
            withUnsafeCurrentTask { $0?.cancel() }
            var stopped = false
            do {
                _ = try SceneRenderer(
                    document: document, videoPath: "/none/a.mp4", stopsWhenCancelled: true
                )
            } catch {
                stopped = error is CancellationError
            }
            let finished = (try? SceneRenderer(document: document, videoPath: "/none/a.mp4")) != nil
            return (stopped, finished)
        }
        let result = await task.value
        XCTAssertTrue(result.stopped)
        XCTAssertTrue(result.finished)
    }

    func testOnlyTheLastSceneAskedForIsDelivered() async throws {
        let layer = SceneMetalLayer()
        var delivered: [String] = []
        // The first is asked for again after another took its place.
        for path in ["/none/a.mp4", "/none/b.mp4", "/none/a.mp4"] {
            layer.buildRenderer(for: document, videoPath: path) { result in
                XCTAssertNotNil(try? result.get())
                delivered.append(path)
            }
        }
        let deadline = Date().addingTimeInterval(30)
        while layer.buildingVideoPath != nil, Date() < deadline {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(delivered, ["/none/a.mp4"])
    }
}
