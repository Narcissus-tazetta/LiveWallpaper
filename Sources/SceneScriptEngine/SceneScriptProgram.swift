import Darwin
import Foundation
import JavaScriptCore
import os

/// One scene script compiled for JavaScriptCore: a module bundle keeps one context for
/// its whole life, a plain script gets a fresh context for every evaluation.
///
/// Not thread-safe: one evaluation at a time. Different programs may run on different
/// threads, each has its own context group (its own heap and time limit).
public final class SceneScriptProgram {
    public struct Evaluation: Sendable {
        /// The tagged tree SceneScriptOutputReader reads, or other bytes it reports as
        /// unreadable; nil when `error` is set.
        public var output: [UInt8]?
        public var error: String?
        public var logs: String
        public var meshes: [UInt8]
        public var models: [UInt8]

        public init(
            output: [UInt8]?,
            error: String?,
            logs: String,
            meshes: [UInt8],
            models: [UInt8]
        ) {
            self.output = output
            self.error = error
            self.logs = logs
            self.meshes = meshes
            self.models = models
        }
    }

    public enum StorageResult {
        case value([UInt8])
        case status(Bool)
        case missing
    }

    /// operation 0 get, 1 set, 2 delete, 3 clear (key nil; global 0 screen, 1 global,
    /// 2 both). Called on the evaluating thread.
    public typealias StorageHandler = (
        _ operation: Int32, _ global: Int32, _ key: [UInt8]?, _ value: [UInt8]?
    ) -> StorageResult

    public static let timeLimitMessage = "Execution time limit exceeded"
    public static let memoryLimitMessage = "Script memory limit exceeded"
    static let maximumSourceBytes = 65536
    static let maximumMeshBytes = 32 * 1024 * 1024
    static let maximumLogBytes = 4096
    /// How often, in CPU time, the watchdog looks at the clock and the memory.
    static let watchdogSlice = 0.002

    private struct Context {
        let context: JSGlobalContextRef
        let run: JSObjectRef
        let typeError: JSObjectRef
        let rangeError: JSObjectRef
        var input: JSObjectRef?
        var inputCapacity = 0
    }

    private let group: JSContextGroupRef
    private let plainSource: JSStringRef?
    private var moduleContext: Context?
    private var current: Context?
    private var deadline = 0.0
    private var footprintBase: UInt64 = 0
    private var memoryAllowance: UInt64 = .max
    private var timedOut = false
    private var memoryExceeded = false
    private var logs: [UInt8] = []
    private var logCount = 0
    private var meshes: [UInt8] = []
    private var models: [UInt8] = []
    private var storage: StorageHandler?

    /// A plain script: `update` is a global function.
    public convenience init(source: String) throws {
        try self.init(source: source, modules: nil)
    }

    /// `modules` maps import names to ES module sources, imported from `source`, the entry
    /// module. Throws `SceneScriptEngineError` with the message to show.
    public init(source: String, modules: [String: String]?) throws {
        guard let spi = SPI.shared else {
            throw SceneScriptEngineError("The script engine is unavailable on this system")
        }
        group = JSContextGroupCreate()
        if modules == nil {
            guard source.utf8.count <= Self.maximumSourceBytes else {
                plainSource = nil
                throw SceneScriptEngineError("Script source exceeds 64 KiB")
            }
            // Plain scripts are strict; the directive shares
            // the first line so line numbers stay the script's own.
            plainSource = JSStringCreateWithCFString(("\"use strict\";" + source) as CFString)
        } else {
            plainSource = nil
        }
        Self.register(self)
        armWatchdog()
        if let plainSource {
            let context = JSGlobalContextCreateInGroup(group, nil)!
            defer { JSGlobalContextRelease(context) }
            var exception: JSValueRef?
            if !JSCheckScriptSyntax(context, plainSource, Self.string("script.js"), 1, &exception) {
                throw SceneScriptEngineError(describe(exception, in: context))
            }
            return
        }
        deadline = Self.now() + 30
        memoryAllowance = .max
        // A failed init is torn down by deinit, like any other.
        let names = modules!.keys.sorted()
        let transformed = try SceneScriptTransformer.shared.transform(
            entry: source,
            modules: names.map { ($0, modules![$0]!) }
        )
        defer { transformed.release() }
        moduleContext = try makeContext(modules: transformed)
    }

    deinit {
        release()
    }

    private func release() {
        if let context = moduleContext {
            unprotect(context)
            JSGlobalContextRelease(context.context)
            moduleContext = nil
        }
        if let plainSource { JSStringRelease(plainSource) }
        Self.unregister(self)
        JSContextGroupRelease(group)
    }

    /// The heap of this program's context group.
    public func memoryUsage() -> Int {
        guard let spi = SPI.shared, let context = moduleContext?.context else { return 0 }
        return spi.memoryUsage(context)
    }

    /// Runs update(context) on `input` (the tagged tree SceneScriptInput writes), stopping
    /// it after `budget` seconds or once its heap is found to hold more than `memoryLimit` bytes.
    public func evaluate(
        input: UnsafeRawBufferPointer, budget: Double, memoryLimit: Int, storage: StorageHandler?
    ) -> Evaluation {
        logs.removeAll(keepingCapacity: true)
        logCount = 0
        meshes.removeAll(keepingCapacity: true)
        models.removeAll(keepingCapacity: true)
        timedOut = false
        memoryExceeded = false
        self.storage = storage
        defer { self.storage = nil }
        footprintBase = Self.physicalFootprint()
        memoryAllowance = UInt64(max(memoryLimit, 0))
        deadline = Self.now() + budget
        armWatchdog()

        var exception: JSValueRef?
        var output: [UInt8]?
        var context: Context
        if let moduleContext {
            context = moduleContext
        } else {
            do { context = try makeContext(modules: nil) } catch {
                return finish(
                    output: nil,
                    error: (error as? SceneScriptEngineError)?.message ?? "\(error)"
                )
            }
        }
        defer {
            if moduleContext == nil {
                unprotect(context)
                JSGlobalContextRelease(context.context)
            }
        }
        current = context
        defer { current = nil }
        let ctx = context.context
        if let plainSource {
            _ = JSEvaluateScript(ctx, plainSource, nil, Self.string("script.js"), 1, &exception)
        }
        if exception == nil {
            if context.inputCapacity < input.count || context.input == nil {
                if let old = context.input { JSValueUnprotect(ctx, old) }
                let capacity = max(input.count, context.inputCapacity * 2, 65536)
                context.input = JSObjectMakeTypedArray(
                    ctx,
                    kJSTypedArrayTypeUint8Array,
                    capacity,
                    nil
                )
                JSValueProtect(ctx, context.input)
                context.inputCapacity = capacity
                if moduleContext != nil { moduleContext = context }
            }
            let bytes = JSObjectGetTypedArrayBytesPtr(ctx, context.input, nil)!
                .advanced(by: JSObjectGetTypedArrayByteOffset(ctx, context.input, nil))
            if let source = input.baseAddress {
                bytes.copyMemory(from: source, byteCount: input.count)
            }
            let arguments: [JSValueRef?] = [
                context.input,
                JSValueMakeNumber(ctx, Double(input.count))
            ]
            let result = JSObjectCallAsFunction(ctx, context.run, nil, 2, arguments, &exception)
            if exception == nil, let result, let array = JSValueToObject(ctx, result, nil) {
                let count = JSObjectGetTypedArrayByteLength(ctx, array, nil)
                let start = JSObjectGetTypedArrayBytesPtr(ctx, array, nil)!
                    .advanced(by: JSObjectGetTypedArrayByteOffset(ctx, array, nil))
                output = Array(UnsafeRawBufferPointer(start: start, count: count))
            }
        }
        if output != nil { return finish(output: output, error: nil) }
        // Describing the error may run the script's own toString; it gets a moment, not
        // the frame's budget again.
        if !timedOut, !memoryExceeded { deadline = Self.now() + 0.05 }
        let message = timedOut ? Self.timeLimitMessage
            : memoryExceeded ? Self.memoryLimitMessage
            : describe(exception, in: ctx)
        return finish(output: nil, error: message)
    }

    private func finish(output: [UInt8]?, error: String?) -> Evaluation {
        Evaluation(
            output: output,
            error: error,
            logs: String(decoding: logs, as: UTF8.self),
            meshes: meshes,
            models: models
        )
    }

    // MARK: Contexts

    private func makeContext(modules: SceneScriptTransformer.Bundle?) throws -> Context {
        let ctx = JSGlobalContextCreateInGroup(group, nil)!
        var exception: JSValueRef?
        let setup = JSEvaluateScript(
            ctx,
            Self.string(EngineScripts.runtime),
            nil,
            Self.string("runtime.js"),
            1,
            &exception
        )
        if exception == nil {
            _ = JSEvaluateScript(
                ctx,
                Self.string(EngineScripts.bootstrap),
                nil,
                Self.string("helpers.js"),
                1,
                &exception
            )
        }
        guard exception == nil,
              let setupFunction = setup.flatMap({ JSValueToObject(ctx, $0, nil) })
        else {
            let message = describe(exception, in: ctx)
            JSGlobalContextRelease(ctx)
            throw SceneScriptEngineError("Could not initialize JavaScript runtime: \(message)")
        }
        // The collector sees values on the stack, not in Swift's heap (arrays, objects):
        // anything kept across an allocation is protected or reachable from the global.
        var held: [JSValueRef] = [setupFunction]
        JSValueProtect(ctx, setupFunction)
        func release() {
            held.forEach { JSValueUnprotect(ctx, $0) }
        }
        let global = JSContextGetGlobalObject(ctx)
        let console = JSObjectMake(ctx, nil, nil)
        set(global, "console", console, in: ctx)
        for name in ["log", "info", "debug", "warn", "error"] {
            set(
                console,
                name,
                JSObjectMakeFunctionWithCallback(ctx, Self.string(name), consoleLog),
                in: ctx
            )
        }
        set(
            global,
            "__lwjs_emitMesh",
            JSObjectMakeFunctionWithCallback(ctx, Self.string("emitMesh"), emitMesh),
            in: ctx
        )
        set(
            global,
            "__lwjs_emitModels",
            JSObjectMakeFunctionWithCallback(ctx, Self.string("emitModels"), emitModels),
            in: ctx
        )
        set(
            global,
            "__lwjs_storage",
            JSObjectMakeFunctionWithCallback(ctx, Self.string("storage"), storageCallback),
            in: ctx
        )

        func array(_ count: Int, _ element: (Int) -> JSValueRef?) -> JSObjectRef {
            let array = JSObjectMakeArray(ctx, 0, nil, nil)!
            JSValueProtect(ctx, array)
            held.append(array)
            for index in 0 ..< count {
                JSObjectSetPropertyAtIndex(ctx, array, UInt32(index), element(index), nil)
            }
            return array
        }
        var arguments: [JSValueRef?] = [JSValueMakeBoolean(ctx, modules != nil)]
        if let modules {
            let count = modules.names.count
            arguments.append(array(count) { JSValueMakeString(ctx, modules.names[$0]) })
            arguments
                .append(array(count) {
                    modules.codes[$0]
                        .map { JSValueMakeString(ctx, $0) } ?? JSValueMakeUndefined(ctx)
                })
            arguments.append(array(count) { index in
                guard let error = modules.errors[index] else { return JSValueMakeUndefined(ctx) }
                let string = Self.makeString(error)
                defer { JSStringRelease(string) }
                return JSValueMakeString(ctx, string)
            })
        }
        let handles = JSObjectCallAsFunction(
            ctx,
            setupFunction,
            nil,
            arguments.count,
            arguments,
            &exception
        )
        guard exception == nil, let handles, let list = JSValueToObject(ctx, handles, nil),
              let run = JSValueToObject(ctx, JSObjectGetPropertyAtIndex(ctx, list, 0, nil), nil),
              let typeError = JSValueToObject(
                  ctx,
                  JSObjectGetPropertyAtIndex(ctx, list, 1, nil),
                  nil
              ),
              let rangeError = JSValueToObject(
                  ctx,
                  JSObjectGetPropertyAtIndex(ctx, list, 2, nil),
                  nil
              )
        else {
            let message = describe(exception, in: ctx)
            release()
            JSGlobalContextRelease(ctx)
            throw SceneScriptEngineError(message)
        }
        for object in [run, typeError, rangeError] {
            JSValueProtect(ctx, object)
        }
        release()
        return Context(context: ctx, run: run, typeError: typeError, rangeError: rangeError)
    }

    private func unprotect(_ context: Context) {
        let ctx = context.context
        for object in [context.run, context.typeError, context.rangeError] {
            JSValueUnprotect(
                ctx,
                object
            )
        }
        if let input = context.input { JSValueUnprotect(ctx, input) }
    }

    private func set(
        _ object: JSObjectRef?,
        _ name: String,
        _ value: JSValueRef?,
        in ctx: JSContextRef
    ) {
        JSObjectSetProperty(
            ctx,
            object,
            Self.string(name),
            value,
            JSPropertyAttributes(kJSPropertyAttributeNone),
            nil
        )
    }

    /// The exception's text and its stack.
    private func describe(_ exception: JSValueRef?, in ctx: JSContextRef) -> String {
        guard let exception else { return "JavaScript evaluation failed" }
        var failed: JSValueRef?
        let description = text(exception, in: ctx, exception: &failed) ?? "JavaScript evaluation failed"
        if timedOut { return Self.timeLimitMessage }
        var trace = ""
        if let object = JSValueToObject(ctx, exception, nil), JSValueIsObject(ctx, exception) {
            let stack = JSObjectGetProperty(ctx, object, Self.string("stack"), &failed)
            if failed == nil, let stack, JSValueIsString(ctx, stack) {
                trace = text(stack, in: ctx, exception: &failed) ?? ""
            }
        }
        if timedOut { return Self.timeLimitMessage }
        return String(description.prefix(2048)) + "\n" + String(trace.prefix(2048))
    }

    private func text(
        _ value: JSValueRef,
        in ctx: JSContextRef,
        exception: inout JSValueRef?
    ) -> String? {
        guard let string = JSValueToStringCopy(ctx, value, &exception) else { return nil }
        defer { JSStringRelease(string) }
        return JSStringCopyCFString(nil, string) as String
    }

    // MARK: Natives

    fileprivate func appendLog(
        _ arguments: [JSValueRef?],
        in ctx: JSContextRef,
        exception: UnsafeMutablePointer<JSValueRef?>?
    ) {
        logCount += 1
        guard logCount <= 16, logs.count < Self.maximumLogBytes - 2 else { return }
        for (index, value) in arguments.enumerated() {
            var failed: JSValueRef?
            guard let string = JSValueToStringCopy(ctx, value, &failed) else {
                exception?.pointee = failed
                return
            }
            var bytes = Self.utf8(string)
            JSStringRelease(string)
            let room = Self.maximumLogBytes - logs.count - 2
            if bytes.count > room { bytes.removeLast(bytes.count - room) }
            logs += bytes
            logs.append(index + 1 == arguments.count ? 0x0A : 0x20)
            if logs.count >= Self.maximumLogBytes - 2 { break }
        }
    }

    fileprivate func appendMesh(
        _ arguments: [JSValueRef?],
        in ctx: JSContextRef,
        exception: UnsafeMutablePointer<JSValueRef?>?
    ) {
        guard arguments.count == 4 else {
            return fail(
                context: ctx,
                type: true,
                "emitMesh expects a parent, a material, a Float32Array and a count",
                exception
            )
        }
        let kind = JSValueGetTypedArrayType(ctx, arguments[2], nil)
        guard kind == kJSTypedArrayTypeFloat32Array || kind == kJSTypedArrayTypeInt32Array
            || kind == kJSTypedArrayTypeUint32Array, let array = JSValueToObject(
                ctx,
                arguments[2],
                nil
            )
        else {
            return fail(
                context: ctx,
                type: true,
                "emitMesh expects a Float32Array of at least count floats",
                exception
            )
        }
        var failed: JSValueRef?
        var floats = JSValueToNumber(ctx, arguments[3], &failed)
        if let failed { exception?.pointee = failed; return }
        if floats.isNaN { floats = 0 }
        let byteLength = JSObjectGetTypedArrayByteLength(ctx, array, nil)
        guard floats.isFinite, floats >= 0,
              floats.rounded(.towardZero) * 4 <= Double(byteLength)
        else {
            return fail(
                context: ctx,
                type: true,
                "emitMesh expects a Float32Array of at least count floats",
                exception
            )
        }
        let count = Int(floats.rounded(.towardZero))
        guard let parent = meshString(arguments[0], in: ctx, exception: exception),
              let material = meshString(arguments[1], in: ctx, exception: exception)
        else { return }
        let start = JSObjectGetTypedArrayBytesPtr(ctx, array, nil)!
            .advanced(by: JSObjectGetTypedArrayByteOffset(ctx, array, nil))
        let size = 12 + parent.count + material.count + count * 4
        guard parent.count <= 4096, material.count <= 4096,
              size <= Self.maximumMeshBytes - meshes.count
        else {
            return fail(context: ctx, type: false, "Mesh output exceeds its limit", exception)
        }
        for text in [parent, material] {
            Self.appendCount(text.count, to: &meshes)
            meshes += text
        }
        Self.appendCount(count, to: &meshes)
        meshes += UnsafeRawBufferPointer(start: start, count: count * 4)
    }

    private func meshString(
        _ value: JSValueRef?,
        in ctx: JSContextRef,
        exception: UnsafeMutablePointer<JSValueRef?>?
    ) -> [UInt8]? {
        var failed: JSValueRef?
        guard let string = JSValueToStringCopy(ctx, value, &failed) else {
            exception?.pointee = failed
            return nil
        }
        defer { JSStringRelease(string) }
        return Self.utf8(string)
    }

    fileprivate func appendModels(
        _ arguments: [JSValueRef?],
        in ctx: JSContextRef,
        exception: UnsafeMutablePointer<JSValueRef?>?
    ) {
        let kind = arguments
            .count == 1 ? JSValueGetTypedArrayType(ctx, arguments[0], nil) : kJSTypedArrayTypeNone
        guard kind == kJSTypedArrayTypeUint8Array || kind == kJSTypedArrayTypeInt8Array
            || kind == kJSTypedArrayTypeUint8ClampedArray, let array = JSValueToObject(
                ctx,
                arguments[0],
                nil
            )
        else {
            return fail(context: ctx, type: true, "emitModels expects a Uint8Array", exception)
        }
        let count = JSObjectGetTypedArrayByteLength(ctx, array, nil)
        guard count <= Self.maximumMeshBytes - models.count else {
            return fail(context: ctx, type: false, "Model output exceeds its limit", exception)
        }
        let start = JSObjectGetTypedArrayBytesPtr(ctx, array, nil)!
            .advanced(by: JSObjectGetTypedArrayByteOffset(ctx, array, nil))
        models += UnsafeRawBufferPointer(start: start, count: count)
    }

    fileprivate func callStorage(
        _ arguments: [JSValueRef?],
        in ctx: JSContextRef,
        exception: UnsafeMutablePointer<JSValueRef?>?
    ) -> JSValueRef? {
        guard let storage else {
            fail(context: ctx, type: true, "This script has no storage", exception)
            return nil
        }
        guard arguments.count >= 3 else {
            fail(
                context: ctx,
                type: true,
                "storage expects an operation, an area and a key",
                exception
            )
            return nil
        }
        var failed: JSValueRef?
        let operation = Self.int32(JSValueToNumber(ctx, arguments[0], &failed))
        let global = failed == nil ? Self.int32(JSValueToNumber(ctx, arguments[1], &failed)) : 0
        if let failed { exception?.pointee = failed; return nil }
        func string(_ value: JSValueRef?) -> [UInt8]? {
            guard JSValueIsString(ctx, value),
                  let text = JSValueToStringCopy(ctx, value, nil) else { return nil }
            defer { JSStringRelease(text) }
            return Self.utf8(text)
        }
        let key = string(arguments[2])
        let value = arguments.count > 3 ? string(arguments[3]) : nil
        switch storage(operation, global, key, value) {
        case let .value(bytes):
            let text = JSStringCreateWithCFString(String(
                decoding: bytes,
                as: UTF8.self
            ) as CFString)
            defer { JSStringRelease(text) }
            return JSValueMakeString(ctx, text)
        case let .status(ok):
            return JSValueMakeBoolean(ctx, ok)
        case .missing:
            return JSValueMakeUndefined(ctx)
        }
    }

    private func fail(
        context ctx: JSContextRef,
        type: Bool,
        _ message: String,
        _ exception: UnsafeMutablePointer<JSValueRef?>?
    ) {
        guard let current else { return }
        let constructor = type ? current.typeError : current.rangeError
        let argument: [JSValueRef?] = [JSValueMakeString(ctx, Self.string(message))]
        exception?.pointee = JSObjectCallAsConstructor(ctx, constructor, 1, argument, nil)
    }

    // MARK: Watchdog

    /// Asks shouldTerminate after every slice of CPU time the group's scripts run.
    private func armWatchdog() {
        SPI.shared!.setTimeLimit(
            group,
            Self.watchdogSlice,
            watchdogCallback,
            Unmanaged.passUnretained(self).toOpaque()
        )
    }

    fileprivate func shouldTerminate() -> Bool {
        if Self.now() >= deadline {
            timedOut = true
            return true
        }
        // The process's growth is cheap to read but includes other programs that run at the same
        // time, so it only says when to measure this program's own heap, which takes longer.
        let footprint = Self.physicalFootprint()
        if footprint > footprintBase, footprint - footprintBase > memoryAllowance {
            if let current, SPI.shared!.memoryUsage(current.context) <= memoryAllowance {
                footprintBase = footprint
            } else {
                memoryExceeded = true
                return true
            }
        }
        // A callback that lets the script go on has to set the limit again (measured: the
        // watchdog otherwise never asks again).
        armWatchdog()
        return false
    }

    // MARK: Helpers

    static func now() -> Double {
        var time = timespec()
        clock_gettime(CLOCK_MONOTONIC, &time)
        return Double(time.tv_sec) + Double(time.tv_nsec) / 1e9
    }

    static func physicalFootprint() -> UInt64 {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>
            .size / MemoryLayout<integer_t>.size)
        let status = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return status == KERN_SUCCESS ? info.phys_footprint : 0
    }

    /// JSStringRefs for property names and the engine's own scripts, made once and kept:
    /// only fixed texts come here.
    private static let strings = Locked([String: JSStringRef]())

    static func string(_ text: String) -> JSStringRef {
        if let cached = strings.withLock({ $0[text] }) { return cached }
        let string: JSStringRef = JSStringCreateWithCFString(text as CFString)
        return strings.withLock { cache in
            if let cached = cache[text] {
                JSStringRelease(string)
                return cached
            }
            cache[text] = string
            return string
        }
    }

    /// A string for text that is not fixed, released by the caller.
    static func makeString(_ text: String) -> JSStringRef {
        JSStringCreateWithCFString(text as CFString)!
    }

    static func utf8(_ string: JSStringRef) -> [UInt8] {
        let capacity = JSStringGetMaximumUTF8CStringSize(string)
        var bytes = [UInt8](repeating: 0, count: capacity)
        let written = bytes.withUnsafeMutableBufferPointer {
            $0.baseAddress!
                .withMemoryRebound(to: CChar.self, capacity: capacity) { JSStringGetUTF8CString(
                    string,
                    $0,
                    capacity
                ) }
        }
        bytes.removeLast(capacity - max(written - 1, 0))
        return bytes
    }

    private static func appendCount(_ count: Int, to bytes: inout [UInt8]) {
        withUnsafeBytes(of: UInt32(count).littleEndian) { bytes += $0 }
    }

    /// ECMAScript ToInt32.
    private static func int32(_ value: Double) -> Int32 {
        guard value.isFinite else { return 0 }
        let truncated = value.rounded(.towardZero).truncatingRemainder(dividingBy: 4_294_967_296)
        return Int32(truncatingIfNeeded: Int64(truncated))
    }

    // MARK: Registry

    /// Natives find their program through the context group they were called in.
    private static let programs = Locked([UnsafeRawPointer: Unmanaged<SceneScriptProgram>]())

    private static func register(_ program: SceneScriptProgram) {
        programs.withLock { $0[UnsafeRawPointer(program.group)!] = .passUnretained(program) }
    }

    private static func unregister(_ program: SceneScriptProgram) {
        programs.withLock { _ = $0.removeValue(forKey: UnsafeRawPointer(program.group)!) }
    }

    fileprivate static func program(for ctx: JSContextRef?) -> SceneScriptProgram? {
        guard let ctx else { return nil }
        let group = UnsafeRawPointer(JSContextGetGroup(ctx))!
        return programs.withLock { $0[group]?.takeUnretainedValue() }
    }
}

public struct SceneScriptEngineError: Error, CustomStringConvertible {
    public let message: String
    public init(_ message: String) {
        self.message = message
    }

    public var description: String {
        message
    }
}

private func arguments(_ count: Int, _ values: UnsafePointer<JSValueRef?>?) -> [JSValueRef?] {
    count == 0 ? [] : Array(UnsafeBufferPointer(start: values, count: count))
}

private let consoleLog: JSObjectCallAsFunctionCallback = { ctx, _, _, count, values, exception in
    SceneScriptProgram.program(for: ctx)?.appendLog(
        arguments(count, values),
        in: ctx!,
        exception: exception
    )
    return JSValueMakeUndefined(ctx)
}

private let emitMesh: JSObjectCallAsFunctionCallback = { ctx, _, _, count, values, exception in
    SceneScriptProgram.program(for: ctx)?.appendMesh(
        arguments(count, values),
        in: ctx!,
        exception: exception
    )
    return JSValueMakeUndefined(ctx)
}

private let emitModels: JSObjectCallAsFunctionCallback = { ctx, _, _, count, values, exception in
    SceneScriptProgram.program(for: ctx)?.appendModels(
        arguments(count, values),
        in: ctx!,
        exception: exception
    )
    return JSValueMakeUndefined(ctx)
}

private let storageCallback: JSObjectCallAsFunctionCallback =
    { ctx, _, _, count, values, exception in
        SceneScriptProgram.program(for: ctx)?.callStorage(
            arguments(count, values),
            in: ctx!,
            exception: exception
        )
            ?? JSValueMakeUndefined(ctx)
    }

private let watchdogCallback: SPI.ShouldTerminate = { _, info in
    Unmanaged<SceneScriptProgram>.fromOpaque(info!).takeUnretainedValue().shouldTerminate()
}

/// JavaScriptCore functions that are exported but not in its public headers.
struct SPI {
    typealias ShouldTerminate = @convention(c) (JSContextRef?, UnsafeMutableRawPointer?) -> Bool
    private typealias SetTimeLimit = @convention(c) (
        JSContextGroupRef,
        Double,
        ShouldTerminate?,
        UnsafeMutableRawPointer?
    ) -> Void
    private typealias MemoryStatistics = @convention(c) (JSContextRef) -> JSObjectRef?

    private let setExecutionTimeLimit: SetTimeLimit
    private let memoryStatistics: MemoryStatistics?

    static let shared: SPI? = {
        guard let handle = dlopen(nil, RTLD_NOW),
              let setTimeLimit = dlsym(handle, "JSContextGroupSetExecutionTimeLimit")
        else { return nil }
        return SPI(
            setExecutionTimeLimit: unsafeBitCast(setTimeLimit, to: SetTimeLimit.self),
            memoryStatistics: dlsym(handle, "JSGetMemoryUsageStatistics").map { unsafeBitCast(
                $0,
                to: MemoryStatistics.self
            ) }
        )
    }()

    /// The callback is asked whenever the group's scripts have run `limit` seconds of CPU
    /// time; returning false lets them run another `limit`.
    func setTimeLimit(
        _ group: JSContextGroupRef,
        _ limit: Double,
        _ callback: ShouldTerminate,
        _ info: UnsafeMutableRawPointer
    ) {
        setExecutionTimeLimit(group, limit, callback, info)
    }

    /// Without the statistics the memory limit cannot be enforced, so say so once.
    private static let warnMemoryLimitUnenforced: Void = {
        Logger(subsystem: "com.sakana.livewallpaper", category: "sceneScript").warning(
            "JSGetMemoryUsageStatistics is unavailable or returned nothing; script memory limit is not enforced"
        )
    }()

    func memoryUsage(_ ctx: JSContextRef) -> Int {
        guard let memoryStatistics, let object = memoryStatistics(ctx) else {
            _ = Self.warnMemoryLimitUnenforced
            return 0
        }
        func number(_ name: String) -> Int {
            let value = JSObjectGetProperty(ctx, object, SceneScriptProgram.string(name), nil)
            let number = JSValueToNumber(ctx, value, nil)
            return number.isFinite ? Int(number) : 0
        }
        return number("heapSize") + number("extraMemorySize")
    }
}

/// A value behind a lock, for the process-wide tables.
final class Locked<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value

    init(_ value: Value) {
        self.value = value
    }

    func withLock<T>(_ body: (inout Value) -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body(&value)
    }
}
