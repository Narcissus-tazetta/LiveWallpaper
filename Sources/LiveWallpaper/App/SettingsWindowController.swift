import AppKit

/// Fills the window when it is first shown. SwiftUI keeps a view in a closed window up to
/// date, so the settings would otherwise be built at launch and redrawn on every wallpaper
/// change for people who never open them.
final class SettingsWindowController: NSWindowController {
    private var makeContent: (() -> NSViewController)?

    init(window: NSWindow, makeContent: @escaping () -> NSViewController) {
        self.makeContent = makeContent
        super.init(window: window)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func showWindow(_ sender: Any?) {
        if let window, let makeContent {
            self.makeContent = nil
            // Taking the content resizes the window to it.
            let frame = window.frame
            window.contentViewController = makeContent()
            window.setFrame(frame, display: false)
            // The caller goes on to post which tab to open; the view listens once laid out.
            window.layoutIfNeeded()
        }
        super.showWindow(sender)
    }
}
