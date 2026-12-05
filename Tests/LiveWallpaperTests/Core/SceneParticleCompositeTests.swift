@testable import LiveWallpaper
import Metal
import simd
import XCTest

@MainActor
final class SceneParticleCompositeTests: XCTestCase {
    private let size = 64

    /// The composite only visits the part of a particle layer its sprites cover; a sprite
    /// away from the middle has to come out whole wherever it lands.
    func testASpriteAwayFromTheMiddleComesOutWhole() throws {
        let video = FileManager.default.temporaryDirectory
            .appendingPathComponent("SceneParticleCompositeTests-\(UUID().uuidString).mp4").path
        for origin in [[18.0, 11.0], [-17.0, 13.0], [-15.0, -19.0], [20.0, -9.0]] {
            var system = SceneParticleSystem()
            system.emitters = [.init(shape: .box)]
            system.emitters[0].origin = origin + [0]
            system.emitters[0].burst = 1
            system.maxCount = 1
            system.initial.lifetime = .fixed(100)
            system.initial.size = .fixed(16)
            let document = SceneDocument(
                canvasWidth: size, canvasHeight: size,
                layers: [SceneLayer(name: "sprite", particleSystem: system)]
            )
            let renderer = try SceneRenderer(document: document, videoPath: video)
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: .bgra8Unorm, width: size, height: size, mipmapped: false
            )
            descriptor.usage = [.renderTarget, .shaderRead]
            descriptor.storageMode = .shared
            let texture = try XCTUnwrap(renderer.device.makeTexture(descriptor: descriptor))
            for time in [0.0, 0.1] {
                var input = SceneFrameInput()
                input.isRealTime = true
                input.time = time
                let command = try XCTUnwrap(renderer.commandQueue.makeCommandBuffer())
                try renderer.encode(into: texture, commandBuffer: command, input: input, frame: nil)
                command.commit()
                command.waitUntilCompleted()
            }
            var pixels = [UInt8](repeating: 0, count: size * size * 4)
            texture.getBytes(
                &pixels, bytesPerRow: size * 4,
                from: MTLRegionMake2D(0, 0, size, size), mipmapLevel: 0
            )
            var lit = 0, low = SIMD2(size, size), high = SIMD2(-1, -1)
            for y in 0 ..< size {
                for x in 0 ..< size where pixels[(y * size + x) * 4 + 1] > 128 {
                    lit += 1
                    low = simd_min(low, SIMD2(x, y))
                    high = simd_max(high, SIMD2(x, y))
                }
            }
            XCTAssertEqual(lit, 64, "sprite at \(origin)")
            XCTAssertEqual(high &- low &+ 1, SIMD2(8, 8), "sprite at \(origin)")
            XCTAssertNotEqual(low, SIMD2(28, 28), "sprite at \(origin) should be off the middle")
        }
    }
}
