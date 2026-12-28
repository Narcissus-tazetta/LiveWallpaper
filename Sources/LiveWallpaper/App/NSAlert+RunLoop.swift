import AppKit

extension NSAlert {
    /// Opens the alert from the run loop. Opened from a Task or a DispatchQueue.main block,
    /// it would hold the main queue until it is closed, and wallpapers could not switch.
    func showFromRunLoop() {
        RunLoop.main.perform(inModes: [.default]) {
            MainActor.assumeIsolated {
                _ = self.runModal()
            }
        }
    }
}
