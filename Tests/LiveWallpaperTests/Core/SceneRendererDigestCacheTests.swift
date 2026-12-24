@testable import LiveWallpaper
import XCTest

final class SceneRendererDigestCacheTests: XCTestCase {
    func testDigestTableStaysBoundedAndStillHashesCorrectly() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("digest-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let first = directory.appendingPathComponent("first.bin")
        try Data("hello".utf8).write(to: first)
        let expected = "2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824"
        XCTAssertEqual(try SceneRenderer.contentDigest(of: first), expected)

        for index in 0 ..< (SceneRenderer.digestCapacity + 10) {
            let url = directory.appendingPathComponent("f\(index).bin")
            try Data("x\(index)".utf8).write(to: url)
            _ = try SceneRenderer.contentDigest(of: url)
            XCTAssertLessThanOrEqual(SceneRenderer.cachedDigestCount, SceneRenderer.digestCapacity)
        }
        XCTAssertEqual(try SceneRenderer.contentDigest(of: first), expected)
    }
}
