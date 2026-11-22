import SwiftUI

/// NMH-042: single poster for VoiceOver announcements and layout changes so
/// call sites do not duplicate availability guards.
enum HubAccessibilityAnnouncer {
    static func announce(_ message: String) {
        if #available(macOS 14, *) {
            AccessibilityNotification.Announcement(message).post()
        }
    }

    static func layoutChanged() {
        if #available(macOS 14, *) {
            AccessibilityNotification.LayoutChanged().post()
        }
    }
}

/// NMH-042: stable announcement copy. Tests assert these strings so CI does
/// not post real accessibility notifications.
enum HubAccessibilityCopy {
    static let recordingStarted = "Recording."
    static let recordingStopped = "Recording stopped."
    static let scanComplete = "Scan complete."
    static let downloadComplete = "Download complete."
}
