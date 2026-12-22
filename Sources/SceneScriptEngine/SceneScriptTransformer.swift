import Foundation
import JavaScriptCore

/// Turns a bundle's ES modules into CommonJS function bodies with sucrase: JavaScriptCore's
/// public API runs scripts but cannot load modules. Sucrase runs in a context of its own,
/// shared by every program in the process.
final class SceneScriptTransformer {
    /// Per module its transformed body, or the reason it could not be transformed (raised
    /// only if the bundle imports it).
    struct Bundle {
        var names: [JSStringRef]
        var codes: [JSStringRef?]
        var errors: [String?]

        func release() {
            names.forEach(JSStringRelease)
            codes.compactMap { $0 }.forEach(JSStringRelease)
        }
    }

    static let shared = SceneScriptTransformer()

    private let lock = NSLock()
    private var context: JSGlobalContextRef?
    private var transform: JSObjectRef?

    /// `entry` becomes the module "entry.js".
    func transform(entry: String, modules: [(String, String)]) throws -> Bundle {
        lock.lock()
        defer { lock.unlock() }
        let (ctx, function) = try prepare()
        var bundle = Bundle(names: [], codes: [], errors: [])
        for (name, source) in [("entry.js", entry)] + modules {
            let nameString = SceneScriptProgram.makeString(name)
            let sourceString = SceneScriptProgram.makeString(source)
            defer { JSStringRelease(sourceString) }
            var exception: JSValueRef?
            // Protected: making the second string may collect the first, which only a
            // Swift array holds.
            let source = JSValueMakeString(ctx, sourceString)!
            JSValueProtect(ctx, source)
            let arguments: [JSValueRef?] = [source, JSValueMakeString(ctx, nameString)]
            let result = JSObjectCallAsFunction(ctx, function, nil, 2, arguments, &exception)
            JSValueUnprotect(ctx, source)
            bundle.names.append(nameString)
            if exception == nil, let result, let code = JSValueToStringCopy(
                ctx,
                result,
                &exception
            ) {
                bundle.codes.append(code)
                bundle.errors.append(nil)
            } else {
                bundle.codes.append(nil)
                bundle.errors.append(Self.message(exception, in: ctx))
            }
        }
        return bundle
    }

    private func prepare() throws -> (JSGlobalContextRef, JSObjectRef) {
        if let context, let transform { return (context, transform) }
        let ctx = JSGlobalContextCreate(nil)!
        var exception: JSValueRef?
        let sucrase = SceneScriptProgram.makeString(SucraseSource.text)
        defer { JSStringRelease(sucrase) }
        _ = JSEvaluateScript(
            ctx,
            sucrase,
            nil,
            SceneScriptProgram.string("sucrase.js"),
            1,
            &exception
        )
        let function = exception == nil
            ? JSEvaluateScript(
                ctx,
                SceneScriptProgram.string(EngineScripts.transformer),
                nil,
                nil,
                1,
                &exception
            )
            : nil
        guard exception == nil, let function,
              let object = JSValueToObject(ctx, function, nil)
        else {
            let message = Self.message(exception, in: ctx)
            JSGlobalContextRelease(ctx)
            throw SceneScriptEngineError("Could not load the module transformer: \(message)")
        }
        JSValueProtect(ctx, object)
        context = ctx
        transform = object
        return (ctx, object)
    }

    private static func message(_ exception: JSValueRef?, in ctx: JSContextRef) -> String {
        guard let exception, let string = JSValueToStringCopy(ctx, exception, nil) else {
            return "Module transform failed"
        }
        defer { JSStringRelease(string) }
        return JSStringCopyCFString(nil, string) as String
    }
}
