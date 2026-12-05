import Foundation

/// Imported effects run on straight colour: their graph first turns the premultiplied
/// input straight and last turns the straight result premultiplied again. Between two such
/// graphs that round trip changes nothing but the rounding to 8 bits in the middle, so the
/// renderer hands the straight result on and the next graph repeats only that rounding.
extension SceneRenderGraph {
    static let unpremultiplySource = conversionSource("""
        return color.a > 0 ? float4(color.rgb / color.a, color.a) : float4(0);
    """)

    static let premultiplySource = conversionSource("""
        color = saturate(color); return float4(color.rgb * color.a, color.a);
    """)

    /// Reads a straight 8-bit picture and gives what `unpremultiplySource` gives for that
    /// picture premultiplied into an 8-bit target by `premultiplySource`.
    static let straightRoundTripSource = conversionSource("""
        color = saturate(color);
        color = unpack_unorm4x8_to_float(pack_float_to_unorm4x8(float4(color.rgb * color.a, color.a)));
        return color.a > 0 ? float4(color.rgb / color.a, color.a) : float4(0);
    """)

    private static func conversionSource(_ body: String) -> String {
        """
        #include <metal_stdlib>
        using namespace metal;
        struct Input { float3 position [[attribute(0)]]; float2 uv [[attribute(1)]]; };
        struct Output { float4 position [[position]]; float2 uv; };
        vertex Output fullScreen(Input v [[stage_in]]) { return {float4(v.position, 1), v.uv}; }
        fragment float4 convert(Output v [[stage_in]], texture2d<float> image [[texture(0)]], \
        sampler s [[sampler(0)]]) {
            float4 color = image.sample(s, v.uv);
        \(body)
        }
        """
    }

    /// A triangle over the whole target, UV matching the target's own pixels.
    static let fullScreenTriangle: Data = [
        Float(-1), -1, 0, 0, 0, 1, 0, 0,
        3, -1, 0, 0, 2, 1, 0, 0,
        -1, 3, 0, 0, 0, -1, 0, 0
    ].withUnsafeBytes { Data($0) }

    /// The first pass only turns `input` straight, and no other pass reads `input`.
    var opensWithUnpremultiply: Bool {
        guard passes.count >= 2,
              Self.isConversion(passes[0], source: Self.unpremultiplySource, reading: "input")
        else { return false }
        return !passes.dropFirst().contains { $0.resourceNames.contains("input") }
    }

    /// The target that the last pass premultiplies into `output`, when the graph can draw
    /// that target's content into `output` directly: nothing else touches `output`, the
    /// two have the same size and format, and every frame overwrites the target first.
    var premultipliedSource: String? {
        guard passes.count >= 2, let last = passes.last, last.target == output,
              let source = last.draw?.textures.first?.source, source != "input",
              Self.isConversion(last, source: Self.premultiplySource, reading: source),
              !passes.contains(where: { $0.operation == .swap }),
              !passes.dropLast().contains(where: {
                  $0.target == output || $0.resourceNames.contains(output)
              }),
              transientTargetNames().contains(source),
              let outputTarget = targets.first(where: { $0.name == output }),
              let sourceTarget = targets.first(where: { $0.name == source }),
              sourceTarget.format == outputTarget.format,
              sourceTarget.width == outputTarget.width,
              sourceTarget.height == outputTarget.height,
              sourceTarget.fit == outputTarget.fit,
              sourceTarget.scale == outputTarget.scale
        else { return nil }
        return source
    }

    private static func isConversion(_ pass: Pass, source: String, reading: String) -> Bool {
        guard pass.operation == .draw, let draw = pass.draw else { return false }
        return draw.vertex.source == source && draw.fragment.source == source
            && draw.vertex.entryPoint == "fullScreen" && draw.fragment.entryPoint == "convert"
            && draw.vertex.uniforms.isEmpty && draw.vertex.updates.isEmpty
            && draw.fragment.uniforms.isEmpty && draw.fragment.updates.isEmpty
            && draw.textures == [Texture(index: 0, source: reading, repeats: false, linear: false)]
            && draw.vertices == fullScreenTriangle && draw.vertexCount == 3
            && draw.vertexStride == 32
            && draw.attributes == [
                Attribute(location: 0, offset: 0, format: .float3),
                Attribute(location: 1, offset: 16, format: .float2)
            ]
            && draw.blend == nil && draw.clears != false && draw.writesAlpha != false
            && draw.indices == nil && draw.commands == nil && draw.dynamic == nil
            && draw.skeleton == nil && draw.skeletonID == nil
            && draw.depthTest != true && draw.depthWrite != true && draw.cull == nil
    }
}

private extension SceneRenderGraph.Pass {
    /// Every resource the pass reads.
    var resourceNames: [String] {
        var names = source.map { [$0] } ?? []
        if let draw {
            names += draw.textures.map(\.source)
            names += (draw.commands ?? []).flatMap { ($0.textures ?? []).map(\.source) }
            names += (draw.dynamic?.materials.values.flatMap { $0 } ?? []).map(\.source)
        }
        return names
    }
}
