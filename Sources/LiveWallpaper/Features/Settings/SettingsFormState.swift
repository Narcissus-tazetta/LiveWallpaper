import Foundation

// Value-type groups of SettingsView's presentation and form state. Each group is held in a
// single `@State`, so writing any field still invalidates the view exactly as before.

/// The Store share sheet. `target` is kept apart from the trim tab's selection so a share
/// started from a context menu or the Store tab's picker always sends the chosen video.
struct StoreShareFormState {
    var target: StoreShareTarget?
    var title: String = ""
    var author: String = ""
    var license: String = ""
    var status: SettingsView.StoreShareStatus = .idle
}

struct TrimCopyPickerState {
    var isPresented: Bool = false
    var selection: Set<String> = []
    var searchText: String = ""
}

struct SuspendExclusionPickerState {
    var isPresented: Bool = false
    var searchText: String = ""
}

struct WebWallpaperInputState {
    var urlInput: String = ""
    var isURLPopoverPresented: Bool = false
    var isEmptyStatePopoverPresented: Bool = false
}
