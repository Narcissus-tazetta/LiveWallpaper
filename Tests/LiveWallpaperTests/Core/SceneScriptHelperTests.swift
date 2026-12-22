import Foundation
@testable import LiveWallpaper
import SceneScriptEngine
import XCTest
import XPC

/// The helper's protocol, served from this process through an anonymous listener.
final class SceneScriptHelperTests: XCTestCase {
    private var listener: xpc_connection_t!
    private let lock = NSLock()
    private var peers: [xpc_connection_t] = []

    override func setUp() {
        listener = xpc_connection_create(nil, nil)
        xpc_connection_set_event_handler(listener) { [weak self] peer in
            guard xpc_get_type(peer) == XPC_TYPE_CONNECTION else { return }
            self?.lock.withLock { self?.peers.append(peer) }
            SceneScriptService.serve(peer)
        }
        xpc_connection_resume(listener)
    }

    override func tearDown() {
        xpc_connection_cancel(listener)
    }

    private func host(grace: TimeInterval = 2) -> HelperSceneScriptHost {
        HelperSceneScriptHost(endpoint: xpc_endpoint_create(listener), grace: grace)
    }

    private func scene(_ source: String) -> SceneDocument {
        let layer = SceneLayer(name: "Image", imageFile: "image.png")
        var document = SceneDocument(canvasWidth: 100, canvasHeight: 80, layers: [layer])
        var script = SceneScript(source: source, layerIDs: [layer.id])
        script.isAuthorized = true
        document.scripts = [script]
        return document
    }

    private func offsetX(_ frame: SceneEvaluatedFrame, _ document: SceneDocument) throws -> Double {
        try XCTUnwrap(frame.layers[document.layers[0].id]?.transform.offsetX)
    }

    func testModuleBundleKeepsItsStateAndLogsAcrossFrames() throws {
        var document =
            scene(
                "import {step} from './m.js'; export function update(c){ console.log('t', c.time); return [{id:c.targets[0].id, values:{offsetX:step()}}]; }"
            )
        document.scripts[0]
            .modules = ["m.js": "let n = 0; export function step(){ n += 0.1; return n; }"]
        let evaluator = SceneFrameEvaluator(scriptHost: host())
        _ = try evaluator.evaluate(document, input: SceneFrameInput(time: 0), timeOfDay: .day)
        let frame = try evaluator.evaluate(
            document,
            input: SceneFrameInput(time: 0.5),
            timeOfDay: .day
        )
        XCTAssertEqual(try offsetX(frame, document), 0.2, accuracy: 1e-9)
        XCTAssertEqual(frame.logs[document.scripts[0].id], "t 0.5\n")
    }

    func testCompileErrorsAndScriptErrorsComeBackAsIssues() throws {
        let evaluator = SceneFrameEvaluator(scriptHost: host())
        XCTAssertThrowsError(try evaluator.evaluate(
            scene("function update(c){"),
            input: .rest,
            timeOfDay: .day
        )) {
            XCTAssertTrue(
                ($0 as? SceneScriptIssue)?.message.contains("SyntaxError") == true,
                "\($0)"
            )
        }
        XCTAssertThrowsError(try evaluator.evaluate(
            scene("function update(c){throw new Error('broken')}"), input: .rest, timeOfDay: .day
        )) {
            XCTAssertTrue(($0 as? SceneScriptIssue)?.message.contains("broken") == true, "\($0)")
        }
    }

    /// The helper asks the app for each storage call while the script waits, so a write is
    /// seen by the next read in the same frame and lands in the app's store.
    func testStorageCallsReachTheAppStoreWhileTheScriptRuns() throws {
        let document = scene("""
        function update(c){
          const before = __lwjs_storage(0, 0, 'n');
          __lwjs_storage(1, 0, 'n', String(Number(before ?? 0) + 1));
          const after = __lwjs_storage(0, 0, 'n');
          return [{id:c.targets[0].id, values:{offsetX:Number(before ?? 0) * 0.1 + Number(after) * 0.01}}];
        }
        """)
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let storage = SceneScriptStorage(directory: directory)
        let evaluator = SceneFrameEvaluator(
            storage: storage.session(path: "/scene", screen: "A"),
            scriptHost: host()
        )
        _ = try evaluator.evaluate(document, input: SceneFrameInput(time: 0), timeOfDay: .day)
        let frame = try evaluator.evaluate(
            document,
            input: SceneFrameInput(time: 0.1),
            timeOfDay: .day
        )
        XCTAssertEqual(try offsetX(frame, document), 0.12, accuracy: 1e-9)
        XCTAssertEqual(
            storage.session(path: "/scene", screen: "A").store.get(
                Data("n".utf8),
                in: .screen("A")
            ),
            Data("2".utf8)
        )
    }

    func testLimitsStopScriptsInTheHelper() {
        let evaluator = SceneFrameEvaluator(temporaryStopSeconds: 0, scriptHost: host())
        for source in [
            "function update(c){while(true){}}",
            "function update(c){let a=[];for(;;)a.push(new Array(10000).fill(1))}",
            "function update(c){function f(){return 1+f()};return f()}"
        ] {
            let start = ProcessInfo.processInfo.systemUptime
            XCTAssertThrowsError(
                try evaluator.evaluate(scene(source), input: .rest, timeOfDay: .day),
                source
            )
            XCTAssertLessThan(ProcessInfo.processInfo.systemUptime - start, 0.5, source)
        }
        XCTAssertNoThrow(try evaluator.evaluate(
            scene("function update(c){return []}"),
            input: .rest,
            timeOfDay: .day
        ))
    }

    /// A helper that went away takes its programs with it: the frame reports it as a
    /// temporary stop and the next one compiles them again.
    func testScriptsComeBackAfterTheHelperGoesAway() throws {
        var document =
            scene(
                "import {step} from './m.js'; export function update(c){ return [{id:c.targets[0].id, values:{offsetX:step()}}]; }"
            )
        document.scripts[0]
            .modules = ["m.js": "let n = 0; export function step(){ n += 0.1; return n; }"]
        let evaluator = SceneFrameEvaluator(temporaryStopSeconds: 0, scriptHost: host())
        XCTAssertEqual(
            try offsetX(evaluator.evaluate(
                document,
                input: SceneFrameInput(time: 0),
                timeOfDay: .day
            ), document),
            0.1,
            accuracy: 1e-9
        )
        lock.withLock { peers.forEach(xpc_connection_cancel) }
        let lost = try evaluator.evaluate(
            document,
            input: SceneFrameInput(time: 0.1),
            timeOfDay: .day,
            failOnError: false
        )
        XCTAssertEqual(lost.issues.map(\.message), ["The script helper stopped"])
        XCTAssertEqual(lost.issues.map(\.isTemporary), [true])
        let back = try evaluator.evaluate(
            document,
            input: SceneFrameInput(time: 0.2),
            timeOfDay: .day
        )
        XCTAssertEqual(try offsetX(back, document), 0.1, accuracy: 1e-9)
    }

    /// A script stuck where the watchdog cannot reach it (a regular expression) is given
    /// up on after the grace period; the scripts start again on another connection.
    func testAStuckHelperIsAbandonedAndTheNextFrameRunsAgain() throws {
        let evaluator = SceneFrameEvaluator(temporaryStopSeconds: 0, scriptHost: host(grace: 0.05))
        let stuck = scene("function update(c){return [/^(a+)+$/.test('a'.repeat(100000)+'x')]}")
        let start = ProcessInfo.processInfo.systemUptime
        let lost = try evaluator.evaluate(stuck, input: .rest, timeOfDay: .day, failOnError: false)
        XCTAssertLessThan(ProcessInfo.processInfo.systemUptime - start, 0.5)
        XCTAssertEqual(lost.issues.map(\.message), ["The script helper stopped"])
        let fine = scene("function update(c){return [{id:c.targets[0].id, values:{offsetX:0.3}}]}")
        XCTAssertEqual(
            try offsetX(evaluator.evaluate(fine, input: .rest, timeOfDay: .day), fine),
            0.3,
            accuracy: 1e-9
        )
    }
}
