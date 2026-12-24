import CoreGraphics
import CoreMedia
import Foundation

// Runtime bookkeeping of WallpaperModel that no view observes, so it is plain value state
// rather than `@Published`.

/// What the scene-silence watcher knows; see WallpaperModel+SceneSilence.
struct SceneSilenceTracking {
    /// When a shown scene that listens to sound last heard any.
    var lastSoundAt = Date.distantPast
    var listeningDisplayIDs: Set<String> = []
    var isWatching = false
    var pendingCheck: DispatchWorkItem?
}

/// The still captured when playback froze, reused while the same frame is requested again.
struct FreezeFrameCache {
    var videoPath: String?
    var time: CMTime?
    var image: CGImage?
}
