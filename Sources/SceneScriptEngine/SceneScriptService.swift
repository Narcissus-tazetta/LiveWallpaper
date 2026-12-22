import Foundation
import XPC

/// The keys of the messages between the app and the script helper.
public enum SceneScriptMessage {
    public static let serviceName = "com.sakana.livewallpaper.ScriptHelper"

    public static let operation = "op"
    public static let compile = "compile"
    public static let evaluate = "evaluate"
    public static let memory = "memory"
    public static let destroy = "destroy"
    /// Sent by the helper while a script runs; the app answers from the session's store.
    public static let storage = "storage"

    public static let id = "id"
    public static let source = "source"
    public static let modules = "modules"
    public static let input = "input"
    public static let budget = "budget"
    public static let memoryLimit = "memoryLimit"

    public static let error = "error"
    public static let output = "output"
    public static let logs = "logs"
    public static let meshes = "meshes"
    public static let models = "models"
    public static let bytes = "bytes"

    public static let storageOperation = "storageOperation"
    public static let storageGlobal = "storageGlobal"
    public static let storageKey = "storageKey"
    public static let storageValue = "storageValue"
    public static let storageResult = "storageResult"
    public static let storageStatus = "storageStatus"
}

/// The helper side of one app connection: its programs, run one message at a time on a
/// thread of its own (scripts get a deep stack, and XPC's queue stays free).
public final class SceneScriptService {
    private let peer: xpc_connection_t
    private let worker = Worker()
    private var programs: [UInt64: SceneScriptProgram] = [:]

    /// Serves `peer` until it closes.
    public static func serve(_ peer: xpc_connection_t) {
        let service = SceneScriptService(peer: peer)
        xpc_connection_set_event_handler(peer) { event in
            if xpc_get_type(event) == XPC_TYPE_DICTIONARY {
                service.worker.enqueue { service.handle(event) }
            } else {
                // The app went away: its programs go with it.
                service.worker.enqueue { service.programs.removeAll() }
                service.worker.stop()
            }
        }
        xpc_connection_resume(peer)
    }

    private init(peer: xpc_connection_t) {
        self.peer = peer
    }

    private func handle(_ message: xpc_object_t) {
        typealias Key = SceneScriptMessage
        let id = xpc_dictionary_get_uint64(message, Key.id)
        guard let reply = xpc_dictionary_create_reply(message) else {
            // The app does not wait for this one.
            if xpc_dictionary_get_string(message, Key.operation)
                .map({ String(cString: $0) }) == Key.destroy
            {
                programs[id] = nil
            }
            return
        }
        switch xpc_dictionary_get_string(message, Key.operation).map({ String(cString: $0) }) {
        case Key.compile:
            let source = xpc_dictionary_get_string(message, Key.source)
                .map { String(cString: $0) } ?? ""
            var modules: [String: String]?
            if let list = xpc_dictionary_get_value(message, Key.modules) {
                var collected: [String: String] = [:]
                xpc_dictionary_apply(list) { key, value in
                    if let text = xpc_string_get_string_ptr(value) {
                        collected[String(cString: key)] = String(cString: text)
                    }
                    return true
                }
                modules = collected
            }
            programs[id] = nil
            do {
                let program = try SceneScriptProgram(source: source, modules: modules)
                programs[id] = program
                xpc_dictionary_set_int64(reply, Key.memory, Int64(program.memoryUsage()))
            } catch {
                xpc_dictionary_set_string(
                    reply,
                    Key.error,
                    (error as? SceneScriptEngineError)?.message ?? "\(error)"
                )
            }
        case Key.evaluate:
            guard let program = programs[id] else {
                xpc_dictionary_set_string(reply, Key.error, "Script not prepared")
                break
            }
            var length = 0
            let bytes = xpc_dictionary_get_data(message, Key.input, &length)
            let input = UnsafeRawBufferPointer(start: bytes, count: bytes == nil ? 0 : length)
            let evaluation = program.evaluate(
                input: input,
                budget: xpc_dictionary_get_double(message, Key.budget),
                memoryLimit: Int(xpc_dictionary_get_int64(message, Key.memoryLimit)),
                storage: { [peer] operation, global, key, value in
                    Self.storage(peer, operation, global, key, value)
                }
            )
            if let output = evaluation.output { Self.set(output, Key.output, in: reply) }
            if let error = evaluation.error { xpc_dictionary_set_string(reply, Key.error, error) }
            xpc_dictionary_set_string(reply, Key.logs, evaluation.logs)
            Self.set(evaluation.meshes, Key.meshes, in: reply)
            Self.set(evaluation.models, Key.models, in: reply)
        case Key.memory:
            xpc_dictionary_set_int64(reply, Key.memory, Int64(programs[id]?.memoryUsage() ?? 0))
        default:
            xpc_dictionary_set_string(reply, Key.error, "Unknown request")
        }
        xpc_connection_send_message(peer, reply)
    }

    private static func set(_ bytes: [UInt8], _ key: String, in dictionary: xpc_object_t) {
        bytes.withUnsafeBytes { xpc_dictionary_set_data(
            dictionary,
            key,
            $0.baseAddress ?? UnsafeRawPointer(bitPattern: 1)!,
            $0.count
        ) }
    }

    /// Asks the app, which holds the scene's store, and waits: another instance of the
    /// scene sees a write in the same frame.
    private static func storage(
        _ peer: xpc_connection_t, _ operation: Int32, _ global: Int32, _ key: [UInt8]?,
        _ value: [UInt8]?
    ) -> SceneScriptProgram.StorageResult {
        typealias Key = SceneScriptMessage
        let request = xpc_dictionary_create(nil, nil, 0)
        xpc_dictionary_set_string(request, Key.operation, Key.storage)
        xpc_dictionary_set_int64(request, Key.storageOperation, Int64(operation))
        xpc_dictionary_set_int64(request, Key.storageGlobal, Int64(global))
        if let key { set(key, Key.storageKey, in: request) }
        if let value { set(value, Key.storageValue, in: request) }
        let reply = xpc_connection_send_message_with_reply_sync(peer, request)
        guard xpc_get_type(reply) == XPC_TYPE_DICTIONARY else { return .missing }
        var length = 0
        if let bytes = xpc_dictionary_get_data(reply, Key.storageResult, &length) {
            return .value(Array(UnsafeRawBufferPointer(start: bytes, count: length)))
        }
        if xpc_dictionary_get_value(reply, Key.storageStatus) != nil {
            return .status(xpc_dictionary_get_bool(reply, Key.storageStatus))
        }
        return .missing
    }
}

/// A thread with a deep stack that runs closures in order.
private final class Worker {
    private let condition = NSCondition()
    private var queue: [() -> Void] = []
    private var stopped = false

    init() {
        let thread = Thread { [self] in run() }
        // Scripts recurse, and JavaScriptCore's frames are large.
        thread.stackSize = 16 * 1024 * 1024
        thread.qualityOfService = .userInteractive
        thread.name = "SceneScriptService"
        thread.start()
    }

    func enqueue(_ work: @escaping () -> Void) {
        condition.lock()
        queue.append(work)
        condition.signal()
        condition.unlock()
    }

    func stop() {
        condition.lock()
        stopped = true
        condition.signal()
        condition.unlock()
    }

    private func run() {
        while true {
            condition.lock()
            while queue.isEmpty, !stopped {
                condition.wait()
            }
            if queue.isEmpty {
                condition.unlock()
                return
            }
            let work = queue.removeFirst()
            condition.unlock()
            work()
        }
    }
}
