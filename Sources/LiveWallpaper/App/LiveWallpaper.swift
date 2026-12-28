import AppKit

@main
struct LiveWallpaperApp {
    static func main() {
        let app = NSApplication.shared
        // Creating the delegate opens the wallpaper windows. Without a pool of its own, whatever
        // that autoreleases, the first wallpaper views included, stays until the app quits.
        let delegate = autoreleasepool { AppDelegate() }
        app.delegate = delegate
        // The application does not retain its delegate.
        withExtendedLifetime(delegate) { app.run() }
    }
}
