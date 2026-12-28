@testable import LiveWallpaper
import XCTest

final class SceneLibraryTests: XCTestCase {
    private var directory: URL!
    private var video: String!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("SceneLibraryTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        video = directory.appendingPathComponent("wallpaper.mp4").path
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: directory)
    }

    private var sceneFile: URL {
        SceneStore.folderURL(forVideoPath: video).appendingPathComponent("scene.json")
    }

    private func saveNotedScene(properties: [LocalWebProperty]? = nil) throws -> SceneDocument {
        let document = SceneDocument(
            canvasWidth: 64, canvasHeight: 32, layers: [], properties: properties
        )
        try SceneStore.save(document, videoPath: video)
        try XCTUnwrap(SceneRestoreNote(document, videoPath: video)).write(videoPath: video)
        return document
    }

    func testANotedSceneIsReadOnlyWhenItsDocumentIsAskedFor() throws {
        let document = try saveNotedScene(properties: [])
        var library = SceneLibrary()
        try library.addUnread(video, note: XCTUnwrap(SceneRestoreNote.current(videoPath: video)))

        XCTAssertTrue(library.contains(video))
        XCTAssertEqual(library.paths, [video])
        XCTAssertEqual(library.hasProperties(video), false)
        XCTAssertTrue(library.loaded.isEmpty)

        XCTAssertEqual(library[video], document)
        XCTAssertEqual(library.loaded, [video: document])

        // Read once: what follows on disk no longer matters.
        try Data("{".utf8).write(to: sceneFile)
        XCTAssertEqual(library[video], document)
    }

    func testReadingInTheBackgroundHappensOnceAndNeverReplacesANewerScene() throws {
        let document = try saveNotedScene()
        let edited = SceneDocument(canvasWidth: 128, canvasHeight: 32, layers: [])
        var library = SceneLibrary()
        let note = try XCTUnwrap(SceneRestoreNote.current(videoPath: video))
        library.addUnread(video, note: note)

        XCTAssertTrue(library.isUnread(video))
        XCTAssertTrue(library.beginReading(video))
        XCTAssertFalse(library.beginReading(video))
        library.finishReading(video, document: SceneLibrary.read(video))
        XCTAssertFalse(library.isUnread(video))
        XCTAssertEqual(library[video], document)

        library.addUnread(video, note: note)
        XCTAssertTrue(library.beginReading(video))
        library[video] = edited
        library.finishReading(video, document: document)
        XCTAssertEqual(library[video], edited)

        library.remove(video)
        library.finishReading(video, document: document)
        XCTAssertFalse(library.contains(video))
    }

    func testANoteDoesNotOutliveTheSceneItWasMadeFrom() throws {
        _ = try saveNotedScene()
        XCTAssertNotNil(SceneRestoreNote.current(videoPath: video))

        let date = try FileManager.default.attributesOfItem(atPath: sceneFile.path)[
            .modificationDate
        ] as? Date
        try SceneStore.save(
            SceneDocument(canvasWidth: 640, canvasHeight: 320, layers: []), videoPath: video
        )
        try FileManager.default.setAttributes(
            [.modificationDate: XCTUnwrap(date)], ofItemAtPath: sceneFile.path
        )
        XCTAssertNil(SceneRestoreNote.current(videoPath: video), "same date, other size")

        _ = try saveNotedScene()
        try SceneStore.save(
            SceneDocument(canvasWidth: 65, canvasHeight: 32, layers: []), videoPath: video
        )
        try FileManager.default.setAttributes(
            [.modificationDate: Date().addingTimeInterval(5)], ofItemAtPath: sceneFile.path
        )
        XCTAssertNil(SceneRestoreNote.current(videoPath: video), "same size, other date")
    }

    func testASceneThatCannotBeReadStaysASceneWithoutADocument() throws {
        _ = try saveNotedScene()
        var library = SceneLibrary()
        try library.addUnread(video, note: XCTUnwrap(SceneRestoreNote.current(videoPath: video)))
        try Data("{".utf8).write(to: sceneFile)

        XCTAssertNil(library[video])
        XCTAssertTrue(library.contains(video))
        XCTAssertTrue(library.loaded.isEmpty)
    }

    func testASceneThatFollowsTheTimeOfDayGetsNoNote() throws {
        var values = SceneLinkValues()
        values.brightness = -0.5
        var link = SceneLink(input: .timeOfDay, layerIDs: [UUID()])
        link.timeValues = [.night: values]
        var linked = SceneDocument(canvasWidth: 64, canvasHeight: 32, layers: [])
        linked.links = [link]
        try SceneStore.save(linked, videoPath: video)
        XCTAssertNil(try SceneRestoreNote(linked, videoPath: video))

        // Allowing the script later does not touch scene.json.
        var scripted = SceneDocument(canvasWidth: 64, canvasHeight: 32, layers: [])
        var script = SceneScript(source: "", layerIDs: [])
        script.usesTimeOfDay = true
        scripted.scripts = [script]
        XCTAssertFalse(scripted.usesTimeOfDay)
        try SceneStore.save(scripted, videoPath: video)
        XCTAssertNil(try SceneRestoreNote(scripted, videoPath: video))
    }
}
