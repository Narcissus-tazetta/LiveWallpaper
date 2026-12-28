import Foundation

/// The scenes of the library by video path. A scene known to be unchanged since an earlier
/// launch is read from disk when something first asks for its document: a large one takes
/// a quarter of a second and leaves a hundred megabytes behind for minutes.
///
/// Ask `contains(_:)` whether a path is a scene; the subscript reads the document, holding
/// up the main thread. What only shows the scene uses `WallpaperModel.shownSceneDocument`.
struct SceneLibrary {
    private final class Deferred {
        enum State {
            case unread
            case read(SceneDocument?)
        }

        let note: SceneRestoreNote
        var state = State.unread
        var isBeingRead = false

        init(note: SceneRestoreNote) {
            self.note = note
        }

        func document(path: String) -> SceneDocument? {
            if case let .read(document) = state {
                return document
            }
            let document = SceneLibrary.read(path)
            state = .read(document)
            return document
        }
    }

    private enum Entry {
        case loaded(SceneDocument)
        case deferred(Deferred)
    }

    private var entries: [String: Entry] = [:]

    subscript(path: String) -> SceneDocument? {
        get {
            switch entries[path] {
            case let .loaded(document): document
            case let .deferred(deferred): deferred.document(path: path)
            case nil: nil
            }
        }
        set {
            entries[path] = newValue.map(Entry.loaded)
        }
    }

    static func read(_ path: String) -> SceneDocument? {
        do {
            return try SceneStore.loadMovingGeometry(videoPath: path)
                .map { SceneScriptPermissions.restored($0, path: path) }
        } catch {
            AppLog.windowRefresh.error(
                "scene unreadable path=\(path, privacy: .public) error=\(error.localizedDescription, privacy: .public)"
            )
            return nil
        }
    }

    func isUnread(_ path: String) -> Bool {
        guard case let .deferred(deferred) = entries[path], case .unread = deferred.state else {
            return false
        }
        return true
    }

    /// Whether the caller is the one to read the scene, and then call `finishReading`.
    func beginReading(_ path: String) -> Bool {
        guard case let .deferred(deferred) = entries[path], case .unread = deferred.state,
              !deferred.isBeingRead
        else {
            return false
        }
        deferred.isBeingRead = true
        return true
    }

    /// Does nothing when the scene was read, replaced or removed meanwhile.
    func finishReading(_ path: String, document: SceneDocument?) {
        guard case let .deferred(deferred) = entries[path], case .unread = deferred.state else {
            return
        }
        deferred.state = .read(document)
    }

    var paths: [String] {
        Array(entries.keys)
    }

    /// The documents already in memory. Every scene that follows the time of day is among
    /// them, and every scene on a screen.
    var loaded: [String: SceneDocument] {
        entries.compactMapValues { entry in
            switch entry {
            case let .loaded(document):
                return document
            case let .deferred(deferred):
                guard case let .read(document) = deferred.state else { return nil }
                return document
            }
        }
    }

    func contains(_ path: String) -> Bool {
        entries[path] != nil
    }

    /// Whether the author gave the scene settings; nil when its document does not say.
    func hasProperties(_ path: String) -> Bool? {
        switch entries[path] {
        case let .loaded(document): document.properties.map { !$0.isEmpty }
        case let .deferred(deferred): deferred.note.hasProperties
        case nil: nil
        }
    }

    func requiresRealTimePlayback(_ path: String) -> Bool {
        switch entries[path] {
        case let .loaded(document): document.requiresRealTimePlayback
        case let .deferred(deferred): deferred.note.requiresRealTimePlayback
        case nil: false
        }
    }

    mutating func addUnread(_ path: String, note: SceneRestoreNote) {
        entries[path] = .deferred(Deferred(note: note))
    }

    mutating func remove(_ path: String) {
        entries[path] = nil
    }

    mutating func removeAll() {
        entries.removeAll()
    }
}
