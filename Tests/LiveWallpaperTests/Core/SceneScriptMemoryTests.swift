import Foundation
import SceneScriptEngine
import XCTest

/// The helper runs several programs at once in one process, so a program must be held to
/// what it uses itself.
final class SceneScriptMemoryTests: XCTestCase {
    private static let limit = 64 << 20

    private func evaluate(
        _ body: String,
        storage: SceneScriptProgram.StorageHandler? = nil
    ) throws -> SceneScriptProgram.Evaluation {
        let program = try SceneScriptProgram(source: "function update(c){\(body)}")
        let emptyObject: [UInt8] = [6, 0, 0, 0, 0]
        return emptyObject.withUnsafeBytes {
            program.evaluate(input: $0, budget: 10, memoryLimit: Self.limit, storage: storage)
        }
    }

    func testMemoryTakenElsewhereInTheProcessDoesNotStopAScript() throws {
        var taken: UnsafeMutableRawPointer?
        defer { free(taken) }
        // The storage call takes the memory while the script is between two of its lines.
        let evaluation = try evaluate(
            "__lwjs_storage(0, 0, 'k'); let n = 0; for (let i = 0; i < 1e6; i++) n += i % 7; return [n];"
        ) { _, _, _, _ in
            taken = malloc(Self.limit * 2)
            memset(taken, 1, Self.limit * 2)
            return .missing
        }
        XCTAssertNotNil(taken)
        XCTAssertNil(evaluation.error)
        XCTAssertNotNil(evaluation.output)
    }

    func testAScriptThatTakesTooMuchMemoryIsStopped() throws {
        let evaluation = try evaluate(
            "const all = []; for (;;) all.push(new Uint8Array(1 << 20).fill(1));"
        )
        XCTAssertEqual(evaluation.error, SceneScriptProgram.memoryLimitMessage)
    }
}
