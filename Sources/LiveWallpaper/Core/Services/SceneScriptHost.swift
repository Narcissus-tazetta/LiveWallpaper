import Foundation
import OSLog
import SceneScriptEngine
import XPC

/// Where scene scripts run. The shipped app runs them in its sandboxed helper, where
/// JavaScriptCore may compile JIT code; a build without the helper (swift run, tests) runs
/// them here, without JIT.
protocol SceneScriptHost: AnyObject {
    /// Throws SceneScriptEngineError with the message to show.
    func compile(source: String, modules: [String: String]?) throws -> SceneScriptHostProgram
}

protocol SceneScriptHostProgram: AnyObject {
    /// `lost` means the program is gone (the helper stopped): every program of the host
    /// has to be compiled again.
    func evaluate(
        input: [UInt8], budget: TimeInterval, memoryLimit: Int, storage: SceneScriptStorage.Session
    ) -> (evaluation: SceneScriptProgram.Evaluation, lost: Bool)
    func memoryUsage() -> Int
}

enum SceneScriptHosts {
    static let helperURL = Bundle.main.bundleURL
        .appendingPathComponent("Contents/XPCServices/LiveWallpaperScriptHelper.xpc")

    /// A host for one runtime: each gets its own connection, so its scripts run on a
    /// thread of their own in the helper.
    static func make() -> SceneScriptHost {
        if FileManager.default.fileExists(atPath: helperURL.path) {
            return HelperSceneScriptHost()
        }
        if Bundle.main.bundleURL.pathExtension == "app" {
            AppLog.sceneScript.warning(
                "Script helper missing at \(helperURL.path); running scene scripts in-process without JIT"
            )
        } else {
            AppLog.sceneScript.info("No script helper; running scene scripts in-process")
        }
        return LocalSceneScriptHost()
    }

    static func storageHandler(_ session: SceneScriptStorage.Session) -> SceneScriptProgram
        .StorageHandler
    {
        { operation, global, key, value in
            let name = key.map { Data($0) } ?? Data()
            let area = session.area(global: global != 0)
            switch operation {
            case 0:
                guard let found = session.store.get(name, in: area) else { return .missing }
                return .value(Array(found))
            case 1:
                guard let value else { return .status(false) }
                return .status(session.store.set(name, Data(value), in: area))
            case 2:
                return .status(session.store.delete(name, in: area))
            default:
                session.store.clear(global == 2 ? [
                    session.area(global: true),
                    session.area(global: false)
                ] : [area])
                return .status(true)
            }
        }
    }
}

final class LocalSceneScriptHost: SceneScriptHost {
    func compile(source: String, modules: [String: String]?) throws -> SceneScriptHostProgram {
        try Program(program: SceneScriptProgram(source: source, modules: modules))
    }

    private final class Program: SceneScriptHostProgram {
        let program: SceneScriptProgram

        init(program: SceneScriptProgram) {
            self.program = program
        }

        func evaluate(
            input: [UInt8], budget: TimeInterval, memoryLimit: Int,
            storage: SceneScriptStorage.Session
        ) -> (evaluation: SceneScriptProgram.Evaluation, lost: Bool) {
            let evaluation = withExtendedLifetime(storage) {
                input.withUnsafeBytes {
                    program.evaluate(
                        input: $0,
                        budget: budget,
                        memoryLimit: memoryLimit,
                        storage: SceneScriptHosts.storageHandler(storage)
                    )
                }
            }
            return (evaluation, false)
        }

        func memoryUsage() -> Int {
            program.memoryUsage()
        }
    }
}

/// Runs scripts in the helper over XPC. A helper that crashed or stopped answering takes
/// its programs with it; the next compile starts a new one.
final class HelperSceneScriptHost: SceneScriptHost {
    static let compileTimeout: TimeInterval = 60
    /// Past its budget a script is stopped by the helper's watchdog; one that is still
    /// running this much later is stuck where the watchdog cannot reach (a regular
    /// expression), and the helper is restarted.
    private let grace: TimeInterval

    /// A frame waits on this queue, so it must not run at a lower priority than the waiter.
    private let queue = DispatchQueue(
        label: "com.sakana.livewallpaper.script-helper",
        qos: .userInteractive
    )
    private let endpoint: xpc_endpoint_t?
    private let lock = NSLock()
    private var connection: xpc_connection_t?
    /// Counts connections, so a program knows whether the helper that compiled it is
    /// still the one running.
    private var generation = 0
    private var nextID: UInt64 = 0
    /// The session of the evaluation in flight; the helper's storage requests read it.
    private var storage: SceneScriptStorage.Session?

    /// `endpoint` connects to a listener in this process instead of the bundled service.
    init(endpoint: xpc_endpoint_t? = nil, grace: TimeInterval = 2) {
        self.endpoint = endpoint
        self.grace = grace
    }

    deinit {
        if let connection { xpc_connection_cancel(connection) }
    }

    func compile(source: String, modules: [String: String]?) throws -> SceneScriptHostProgram {
        typealias Key = SceneScriptMessage
        let message = xpc_dictionary_create(nil, nil, 0)
        let id = lock.withLock { () -> UInt64 in
            nextID += 1
            return nextID
        }
        xpc_dictionary_set_string(message, Key.operation, Key.compile)
        xpc_dictionary_set_uint64(message, Key.id, id)
        xpc_dictionary_set_string(message, Key.source, source)
        if let modules {
            let list = xpc_dictionary_create(nil, nil, 0)
            for (name, text) in modules {
                xpc_dictionary_set_string(list, name, text)
            }
            xpc_dictionary_set_value(message, Key.modules, list)
        }
        let (reply, generation) = send(message, timeout: Self.compileTimeout)
        guard let reply else { throw SceneScriptEngineError("The script helper stopped") }
        if let error = xpc_dictionary_get_string(reply, Key.error) {
            throw SceneScriptEngineError(String(cString: error))
        }
        return Program(host: self, id: id, generation: generation)
    }

    /// The reply, or nil when the helper stopped or did not answer in time (it is then
    /// restarted), and the connection generation it was sent on.
    fileprivate func send(_ message: xpc_object_t, timeout: TimeInterval) -> (xpc_object_t?, Int) {
        let (connection, generation) = lock.withLock { () -> (xpc_connection_t, Int) in
            if let connection = self.connection { return (connection, self.generation) }
            let connection = connect()
            self.connection = connection
            return (connection, self.generation)
        }
        let done = DispatchSemaphore(value: 0)
        var reply: xpc_object_t?
        xpc_connection_send_message_with_reply(connection, message, queue) { response in
            if xpc_get_type(response) == XPC_TYPE_DICTIONARY { reply = response }
            done.signal()
        }
        if done.wait(timeout: .now() + timeout) == .timedOut {
            AppLog.sceneScript
                .error("script helper did not answer within \(timeout)s; restarting it")
            reset(connection, kill: true)
            done.wait()
            return (nil, generation)
        }
        if reply == nil { reset(connection, kill: false) }
        return (reply, generation)
    }

    /// Without waiting: programs are also released on the main thread, and the helper may be
    /// in the middle of a frame.
    fileprivate func post(_ message: xpc_object_t, generation: Int) {
        let current = lock.withLock { self.generation == generation ? connection : nil }
        if let current { xpc_connection_send_message(current, message) }
    }

    fileprivate func isCurrent(_ generation: Int) -> Bool {
        lock.withLock { connection != nil && self.generation == generation }
    }

    fileprivate func evaluate(
        _ message: xpc_object_t,
        budget: TimeInterval,
        storage: SceneScriptStorage.Session
    ) -> xpc_object_t? {
        lock.withLock { self.storage = storage }
        defer { lock.withLock { self.storage = nil } }
        return send(message, timeout: budget + grace).0
    }

    private func connect() -> xpc_connection_t {
        let connection = endpoint.map { xpc_connection_create_from_endpoint($0) }
            ?? xpc_connection_create(SceneScriptMessage.serviceName, queue)
        xpc_connection_set_target_queue(connection, queue)
        xpc_connection_set_event_handler(connection) { [weak self] event in
            guard let self else { return }
            if xpc_get_type(event) == XPC_TYPE_DICTIONARY {
                answerStorage(event, on: connection)
            } else {
                reset(connection, kill: false)
            }
        }
        xpc_connection_resume(connection)
        return connection
    }

    /// Forgets `connection`, killing the helper when it is stuck; the next message starts
    /// another.
    private func reset(_ connection: xpc_connection_t, kill: Bool) {
        let isCurrent = lock.withLock { () -> Bool in
            guard self.connection === connection else { return false }
            self.connection = nil
            generation += 1
            return true
        }
        guard isCurrent else { return }
        let pid = xpc_connection_get_pid(connection)
        if kill, pid > 0, pid != getpid() { Darwin.kill(pid, SIGKILL) }
        xpc_connection_cancel(connection)
    }

    private func answerStorage(_ request: xpc_object_t, on connection: xpc_connection_t) {
        typealias Key = SceneScriptMessage
        guard let reply = xpc_dictionary_create_reply(request) else { return }
        defer { xpc_connection_send_message(connection, reply) }
        guard let session = lock.withLock({ storage }),
              xpc_dictionary_get_string(request, Key.operation).map({ String(cString: $0) }) == Key
              .storage
        else { return }
        func bytes(_ key: String) -> [UInt8]? {
            var length = 0
            guard let data = xpc_dictionary_get_data(request, key, &length) else { return nil }
            return Array(UnsafeRawBufferPointer(start: data, count: length))
        }
        let result = SceneScriptHosts.storageHandler(session)(
            Int32(truncatingIfNeeded: xpc_dictionary_get_int64(request, Key.storageOperation)),
            Int32(truncatingIfNeeded: xpc_dictionary_get_int64(request, Key.storageGlobal)),
            bytes(Key.storageKey),
            bytes(Key.storageValue)
        )
        switch result {
        case let .value(value):
            value.withUnsafeBytes {
                xpc_dictionary_set_data(
                    reply,
                    Key.storageResult,
                    $0.baseAddress ?? UnsafeRawPointer(bitPattern: 1)!,
                    $0.count
                )
            }
        case let .status(ok):
            xpc_dictionary_set_bool(reply, Key.storageStatus, ok)
        case .missing:
            break
        }
    }

    private final class Program: SceneScriptHostProgram {
        let host: HelperSceneScriptHost
        let id: UInt64
        let generation: Int

        init(host: HelperSceneScriptHost, id: UInt64, generation: Int) {
            self.host = host
            self.id = id
            self.generation = generation
        }

        deinit {
            host.post(request(SceneScriptMessage.destroy), generation: generation)
        }

        private func request(_ operation: String) -> xpc_object_t {
            let message = xpc_dictionary_create(nil, nil, 0)
            xpc_dictionary_set_string(message, SceneScriptMessage.operation, operation)
            xpc_dictionary_set_uint64(message, SceneScriptMessage.id, id)
            return message
        }

        func evaluate(
            input: [UInt8], budget: TimeInterval, memoryLimit: Int,
            storage: SceneScriptStorage.Session
        ) -> (evaluation: SceneScriptProgram.Evaluation, lost: Bool) {
            typealias Key = SceneScriptMessage
            let lost = SceneScriptProgram.Evaluation(
                output: nil, error: "The script helper stopped", logs: "", meshes: [], models: []
            )
            guard host.isCurrent(generation) else { return (lost, true) }
            let message = request(Key.evaluate)
            input.withUnsafeBytes { xpc_dictionary_set_data(
                message,
                Key.input,
                $0.baseAddress!,
                $0.count
            ) }
            xpc_dictionary_set_double(message, Key.budget, budget)
            xpc_dictionary_set_int64(message, Key.memoryLimit, Int64(memoryLimit))
            guard let reply = host.evaluate(message, budget: budget, storage: storage)
            else { return (
                lost,
                true
            ) }
            func bytes(_ key: String) -> [UInt8]? {
                var length = 0
                guard let data = xpc_dictionary_get_data(reply, key, &length) else { return nil }
                return Array(UnsafeRawBufferPointer(start: data, count: length))
            }
            let evaluation = SceneScriptProgram.Evaluation(
                output: bytes(Key.output),
                error: xpc_dictionary_get_string(reply, Key.error).map { String(cString: $0) },
                logs: xpc_dictionary_get_string(reply, Key.logs).map { String(cString: $0) } ?? "",
                meshes: bytes(Key.meshes) ?? [],
                models: bytes(Key.models) ?? []
            )
            // Not prepared: the helper was restarted under this program.
            return (evaluation, evaluation.error == "Script not prepared")
        }

        func memoryUsage() -> Int {
            guard host.isCurrent(generation),
                  let reply = host.send(
                      request(SceneScriptMessage.memory),
                      timeout: HelperSceneScriptHost.compileTimeout
                  ).0
            else { return 0 }
            return Int(xpc_dictionary_get_int64(reply, SceneScriptMessage.memory))
        }
    }
}
