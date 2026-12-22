import Foundation

/// The version of a JSON file the app writes for itself (scene.json, preset.json).
///
/// Decoders here skip what they do not know (unknown layers, links and effects are
/// dropped, not rejected), so an older app reading a newer file would succeed and then
/// save it back without the parts it skipped. A file from a newer format is therefore
/// refused before decoding, and left on disk untouched.
struct StoredFormat {
    /// Turns the JSON of version `from` into version `from + 1`.
    struct Step {
        /// Only the number is added; the shape is the same, so the file is not re-parsed.
        let stampOnly: Bool
        let apply: (inout [String: Any]) throws -> Void

        static let stamp = Step(stampOnly: true) { _ in }
    }

    struct NewerVersionError: LocalizedError {
        let found: Int
        let supported: Int

        var errorDescription: String? {
            NSLocalizedString(
                "新しい版のLiveWallpaperで作られたため、この版では開けません。LiveWallpaperを更新してください。", comment: ""
            )
        }
    }

    struct InvalidVersionError: LocalizedError {
        var errorDescription: String? {
            "formatVersion must be a non-negative integer"
        }
    }

    /// What `prepare` made of a file.
    struct Prepared {
        let data: Data
        let storedVersion: Int
        /// The shape changed, so the stored file is worth keeping a copy of before it is
        /// overwritten.
        let reshaped: Bool
    }

    struct Decoded<Value> {
        let value: Value
        let storedVersion: Int
        /// See `Prepared.reshaped`.
        let reshaped: Bool
    }

    static let versionKey = "formatVersion"

    /// `steps[n]` upgrades version n to n + 1; a file without a number is version 0.
    let steps: [Step]

    var current: Int {
        steps.count
    }

    func prepare(_ data: Data) throws -> Prepared {
        let stored = try Self.storedVersion(of: data)
        guard stored <= current else {
            throw NewerVersionError(found: stored, supported: current)
        }
        let pending = steps[stored...]
        guard pending.contains(where: { !$0.stampOnly }) else {
            return Prepared(data: data, storedVersion: stored, reshaped: false)
        }
        guard var object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw DecodingError.dataCorrupted(.init(
                codingPath: [],
                debugDescription: "Top level must be an object"
            ))
        }
        for step in pending {
            try step.apply(&object)
        }
        object[Self.versionKey] = current
        return try Prepared(
            data: JSONSerialization.data(withJSONObject: object),
            storedVersion: stored,
            reshaped: true
        )
    }

    /// `prepare` and the decoding in one pass over the file, unless its shape has to change
    /// first. Scenes reach tens of megabytes, and reading the version alone parses it all.
    func decode<Value: Decodable>(
        _: Value.Type,
        from data: Data,
        using decoder: JSONDecoder
    ) throws -> Decoded<Value> {
        decoder.userInfo[Self.userInfoKey] = self
        let file = try decoder.decode(StoredFile<Value>.self, from: data)
        if let value = file.value {
            return Decoded(value: value, storedVersion: file.version, reshaped: false)
        }
        let prepared = try prepare(data)
        return try Decoded(
            value: decoder.decode(Value.self, from: prepared.data),
            storedVersion: prepared.storedVersion,
            reshaped: prepared.reshaped
        )
    }

    private static let userInfoKey = CodingUserInfoKey(rawValue: "storedFormat")!

    private struct StoredFile<Value: Decodable>: Decodable {
        let version: Int
        /// nil when the stored shape is an older one.
        let value: Value?

        init(from decoder: Decoder) throws {
            guard let format = decoder.userInfo[StoredFormat.userInfoKey] as? StoredFormat else {
                preconditionFailure("decoded without StoredFormat.decode")
            }
            version = try decoder.container(keyedBy: VersionKey.self)
                .decodeIfPresent(Int.self, forKey: .formatVersion) ?? 0
            guard version >= 0 else {
                throw InvalidVersionError()
            }
            guard version <= format.current else {
                throw NewerVersionError(found: version, supported: format.current)
            }
            value = try format.steps[version...].allSatisfy(\.stampOnly)
                ? Value(from: decoder) : nil
        }

        private enum VersionKey: String, CodingKey {
            case formatVersion
        }
    }

    func encode(_ value: some Encodable, using encoder: JSONEncoder) throws -> Data {
        try encoder.encode(Versioned(value: value, version: current))
    }

    /// The version only, which a newer file may carry next to a shape this app cannot decode.
    static func storedVersion(of data: Data) throws -> Int {
        struct Header: Decodable {
            var formatVersion: Int?
        }
        let version = try JSONDecoder().decode(Header.self, from: data).formatVersion ?? 0
        guard version >= 0 else {
            throw InvalidVersionError()
        }
        return version
    }

    private struct Versioned<Value: Encodable>: Encodable {
        struct Key: CodingKey {
            var stringValue: String
            var intValue: Int? {
                nil
            }

            init(stringValue: String) {
                self.stringValue = stringValue
            }

            init?(intValue _: Int) {
                nil
            }
        }

        let value: Value
        let version: Int

        func encode(to encoder: Encoder) throws {
            try value.encode(to: encoder)
            var container = encoder.container(keyedBy: Key.self)
            try container.encode(version, forKey: Key(stringValue: StoredFormat.versionKey))
        }
    }
}

extension StoredFormat {
    static let scene = StoredFormat(steps: [.stamp])
    static let scenePreset = StoredFormat(steps: [.stamp])
}
