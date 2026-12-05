@testable import LiveWallpaper
import Metal
import XCTest

/// Two imported effects in a row hand their straight picture on directly; the next one must
/// see exactly what the premultiply and unpremultiply passes between them would have given.
final class SceneStraightChainTests: XCTestCase {
    private let size = 256

    private func conversion(_ source: String, reading: String, into target: String)
        -> SceneRenderGraph.Pass
    {
        .init(operation: .draw, target: target, draw: .init(
            vertex: .init(source: source, entryPoint: "fullScreen"),
            fragment: .init(source: source, entryPoint: "convert"),
            vertices: SceneRenderGraph.fullScreenTriangle, vertexStride: 32, vertexCount: 3,
            attributes: [
                .init(location: 0, offset: 0, format: .float3),
                .init(location: 1, offset: 16, format: .float2)
            ],
            textures: [.init(index: 0, source: reading, repeats: false, linear: false)]
        ))
    }

    /// A full-screen pass whose fragment body sees `v` (with `v.position`) and `image`.
    private func effect(_ body: String, reading: String, into target: String)
        -> SceneRenderGraph.Pass
    {
        let source = SceneRenderGraph.unpremultiplySource.replacingOccurrences(
            of: "    return color.a > 0 ? float4(color.rgb / color.a, color.a) : float4(0);",
            with: body
        )
        var pass = conversion(source, reading: reading, into: target)
        pass.draw!.textures[0].linear = true
        return pass
    }

    /// Writes every 8-bit straight colour with every alpha, one per pixel.
    private var everyColour: SceneRenderGraph {
        SceneRenderGraph(
            targets: [
                .init(name: "straight", format: .rgba16Float),
                .init(name: "result1"),
                .init(name: "output")
            ],
            passes: [
                conversion(
                    SceneRenderGraph.unpremultiplySource,
                    reading: "input",
                    into: "straight"
                ),
                effect("""
                    float2 p = floor(v.position.xy);
                    return float4(p.x, 255 - p.x, fmod(p.x * 37, 256), p.y) / 255 + color * 0;
                """, reading: "straight", into: "result1"),
                conversion(SceneRenderGraph.premultiplySource, reading: "result1", into: "output")
            ],
            output: "output"
        )
    }

    /// Shows the straight picture it starts from, in 16-bit float.
    private var showsItsStraightInput: SceneRenderGraph {
        SceneRenderGraph(
            targets: [
                .init(name: "straight", format: .rgba16Float),
                .init(name: "output", format: .rgba16Float)
            ],
            passes: [
                conversion(
                    SceneRenderGraph.unpremultiplySource,
                    reading: "input",
                    into: "straight"
                ),
                effect("    return color;", reading: "straight", into: "output")
            ],
            output: "output"
        )
    }

    func testTheNextEffectSeesTheSameStraightPictureEitherWay() throws {
        guard let device = MTLCreateSystemDefaultDevice()
        else { throw XCTSkip("Metal unavailable") }
        let first = try SceneRenderGraphRenderer(graph: everyColour, device: device)
        let second = try SceneRenderGraphRenderer(graph: showsItsStraightInput, device: device)
        XCTAssertTrue(first.closesWithPremultiply)
        XCTAssertTrue(second.opensWithUnpremultiply)

        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba8Unorm, width: size, height: size, mipmapped: false
        )
        descriptor.usage = .shaderRead
        let input = try XCTUnwrap(device.makeTexture(descriptor: descriptor))
        let queue = try XCTUnwrap(device.makeCommandQueue())

        func render(chained: Bool) throws -> [UInt16] {
            let command = try XCTUnwrap(queue.makeCommandBuffer())
            let between = try first.encode(
                input: input, images: [:], time: 0, cursor: nil, leavesStraight: chained,
                commandBuffer: command
            )
            let result = try second.encode(
                input: between, images: [:], time: 0, cursor: nil, inputIsStraight: chained,
                commandBuffer: command
            )
            let length = size * size * 8
            let buffer = try XCTUnwrap(device.makeBuffer(
                length: length,
                options: .storageModeShared
            ))
            let blit = try XCTUnwrap(command.makeBlitCommandEncoder())
            blit.copy(
                from: result, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(),
                sourceSize: MTLSize(width: size, height: size, depth: 1), to: buffer,
                destinationOffset: 0, destinationBytesPerRow: size * 8,
                destinationBytesPerImage: length
            )
            blit.endEncoding()
            command.commit()
            command.waitUntilCompleted()
            if let error = command.error { throw error }
            return Array(UnsafeBufferPointer(
                start: buffer.contents().assumingMemoryBound(to: UInt16.self),
                count: size * size * 4
            ))
        }

        let separate = try render(chained: false)
        let chained = try render(chained: true)
        let differing = zip(separate, chained).enumerated().filter { $0.element.0 != $0.element.1 }
        XCTAssertEqual(
            differing.count,
            0,
            "first differences (index, separate, chained): \(differing.prefix(8).map { ($0.offset, $0.element.0, $0.element.1) })"
        )
    }
}
