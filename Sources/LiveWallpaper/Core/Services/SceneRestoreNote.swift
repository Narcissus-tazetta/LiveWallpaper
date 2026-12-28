import Foundation

/// What a launch needs to know about a scene without reading its scene.json. Left in the
/// scene's folder by a launch that did read it, and good only for that very file and app
/// version. Not kept in the preferences: a path there counts as a use of the video.
struct SceneRestoreNote: Codable, Equatable {
    /// A dot name, which pruning skips.
    static let fileName = ".restore-note.json"

    private let sceneSize: Int
    private let sceneDate: Date
    private let appSignature: String
    let hasProperties: Bool?
    let requiresRealTimePlayback: Bool

    /// nil for a scene every launch has to read: one that follows the time of day may need
    /// a new video at any moment. A script counts before it is allowed to run, since
    /// allowing it leaves scene.json, and so this note, as they were.
    init?(_ document: SceneDocument, videoPath: String) throws {
        guard !document.usesTimeOfDay, !document.scripts.contains(where: \.usesTimeOfDay) else {
            return nil
        }
        (sceneSize, sceneDate) = try Self.stamp(videoPath: videoPath)
        appSignature = ExternalWallpaperProviderMonitor.currentAppSignature
        hasProperties = document.properties.map { !$0.isEmpty }
        requiresRealTimePlayback = document.requiresRealTimePlayback
    }

    /// nil when there is none or the scene has changed since. An unreadable one only costs
    /// reading the scene itself.
    static func current(videoPath: String) -> Self? {
        guard let data = try? Data(contentsOf: url(videoPath: videoPath)),
              let note = try? JSONDecoder().decode(Self.self, from: data),
              let stamp = try? stamp(videoPath: videoPath),
              note.sceneSize == stamp.0, note.sceneDate == stamp.1,
              note.appSignature == ExternalWallpaperProviderMonitor.currentAppSignature
        else {
            return nil
        }
        return note
    }

    func write(videoPath: String) throws {
        try JSONEncoder().encode(self).write(to: Self.url(videoPath: videoPath), options: .atomic)
    }

    private static func url(videoPath: String) -> URL {
        SceneStore.folderURL(forVideoPath: videoPath).appendingPathComponent(fileName)
    }

    private static func stamp(videoPath: String) throws -> (Int, Date) {
        let file = SceneStore.folderURL(forVideoPath: videoPath)
            .appendingPathComponent(SceneStore.documentFileName)
        let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
        guard let size = attributes[.size] as? Int,
              let date = attributes[.modificationDate] as? Date
        else {
            throw CocoaError(.fileReadUnknown, userInfo: [NSFilePathErrorKey: file.path])
        }
        return (size, date)
    }
}
