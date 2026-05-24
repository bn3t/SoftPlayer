import Foundation
import AppKit
import UserNotifications
import Combine

/// Manages posting macOS user notifications when the playing track changes.
///
/// Debounces rapid track changes (e.g. quick skips) so only one notification
/// is delivered per burst. Authorization status is cached and refreshed
/// whenever the app becomes active.
final class TrackNotificationManager: ObservableObject {

    // MARK: - Properties

    private let notificationCenter = UNUserNotificationCenter.current()

    /// The most-recently-observed notification authorization status.
    /// SwiftUI views can observe this to reflect current permission state.
    @Published var authorizationStatus: UNAuthorizationStatus = .notDetermined

    /// Pending debounce work item. Cancelled and replaced on every
    /// `postTrackChange` call so that rapid skips produce only one
    /// notification.
    private var pendingWorkItem: DispatchWorkItem?

    /// Monotonically increasing counter used to discard stale artwork
    /// download callbacks when the track changes before the download
    /// completes.
    private var currentNotificationGeneration: Int = 0

    // MARK: - Authorization

    /// Fetches the current notification settings and updates
    /// `authorizationStatus`. Call this on app activation.
    func refreshAuthorizationStatus() {
        notificationCenter.getNotificationSettings { [weak self] settings in
            guard let self else { return }
            DispatchQueue.main.async {
                self.authorizationStatus = settings.authorizationStatus
            }
        }
    }

    /// Requests notification authorization with `.alert` and `.badge`
    /// options. Updates `authorizationStatus` based on the result.
    func requestAuthorization() {
        Loggers.trackNotifications.trace("Requesting notification authorization")
        notificationCenter.requestAuthorization(options: [.alert, .badge]) { [weak self] granted, error in
            guard let self else { return }
            if let error {
                Loggers.trackNotifications.error(
                    "Notification authorization request failed: \(error)"
                )
            } else {
                Loggers.trackNotifications.notice(
                    "Notification authorization granted: \(granted)"
                )
            }
            // Refresh to obtain the canonical UNAuthorizationStatus value.
            self.refreshAuthorizationStatus()
        }
    }

    // MARK: - Posting

    /// Posts a track-change notification, debounced by 1 second.
    ///
    /// - Parameters:
    ///   - trackName: The notification title (track name).
    ///   - albumArtistTitle: The notification body (album / artist info).
    ///   - artworkURLString: Optional remote URL string for the album artwork
    ///     (e.g. from Spotify CDN). The image will be downloaded and attached.
    ///   - popoverIsOpen: Pass `true` to suppress the notification while
    ///     the SoftPlayer popover is visible.
    ///   - notifyEnabled: Pass `false` to suppress notifications entirely
    ///     (e.g. when the user has disabled them in Settings).
    func postTrackChange(
        trackName: String,
        albumArtistTitle: String,
        artworkURLString: String?,
        popoverIsOpen: Bool,
        notifyEnabled: Bool
    ) {
        // Cancel any in-flight debounce work unconditionally so that a
        // previously scheduled notification is always discarded when a new
        // track change arrives, even if this call ends up suppressed below.
        pendingWorkItem?.cancel()

        // Bump generation immediately so any in-flight artwork download from a
        // previous track is invalidated, even before this track's debounce fires.
        currentNotificationGeneration &+= 1

        // Suppress based on caller-provided flags.
        guard notifyEnabled else {
            Loggers.trackNotifications.trace(
                "Notifications disabled by user preference; skipping"
            )
            return
        }
        guard !popoverIsOpen else {
            Loggers.trackNotifications.trace(
                "Popover is open; suppressing track-change notification"
            )
            return
        }
        // Suppress when not authorized.
        guard authorizationStatus == .authorized ||
              authorizationStatus == .provisional else {
            Loggers.trackNotifications.trace(
                "Notification authorization status is \(authorizationStatus); skipping"
            )
            return
        }

        let workItem = DispatchWorkItem { [weak self] in
            self?.deliverTrackChangeNotification(
                trackName: trackName,
                albumArtistTitle: albumArtistTitle,
                artworkURLString: artworkURLString
            )
        }
        pendingWorkItem = workItem

        DispatchQueue.main.asyncAfter(
            deadline: .now() + 1.0,
            execute: workItem
        )
    }

    // MARK: - Private Helpers

    private func deliverTrackChangeNotification(
        trackName: String,
        albumArtistTitle: String,
        artworkURLString: String?
    ) {
        // Capture the current generation (already bumped in postTrackChange).
        let generation = currentNotificationGeneration

        guard let urlString = artworkURLString,
              let artworkURL = URL(string: urlString) else {
            postNotification(trackName: trackName, albumArtistTitle: albumArtistTitle, attachment: nil)
            return
        }

        URLSession.shared.dataTask(with: artworkURL) { [weak self] data, _, error in
            guard let self else { return }

            var attachment: UNNotificationAttachment? = nil

            if let error {
                Loggers.trackNotifications.warning(
                    "Failed to download artwork: \(error.localizedDescription)"
                )
            } else if let data, let image = NSImage(data: data) {
                attachment = self.createAttachment(from: image)
            }

            DispatchQueue.main.async {
                // Discard the result if a newer notification has already been
                // triggered (i.e. the user skipped to another track while the
                // artwork was downloading).
                guard self.currentNotificationGeneration == generation else {
                    Loggers.trackNotifications.trace(
                        "Discarding stale artwork download (generation \(generation))"
                    )
                    return
                }
                self.postNotification(
                    trackName: trackName,
                    albumArtistTitle: albumArtistTitle,
                    attachment: attachment
                )
            }
        }.resume()
    }

    private func createAttachment(from image: NSImage) -> UNNotificationAttachment? {
        let tempDir = FileManager.default.temporaryDirectory
        let fileURL = tempDir.appendingPathComponent("softplayer-artwork.png")

        guard let tiffData = image.tiffRepresentation,
              let bitmap = NSBitmapImageRep(data: tiffData),
              let pngData = bitmap.representation(using: .png, properties: [:]) else {
            Loggers.trackNotifications.warning("Failed to convert artwork to PNG")
            return nil
        }

        do {
            try pngData.write(to: fileURL, options: .atomic)
            let attachment = try UNNotificationAttachment(
                identifier: "softplayer.track-change.artwork",
                url: fileURL,
                options: nil
            )
            return attachment
        } catch {
            Loggers.trackNotifications.error(
                "Failed to create notification attachment: \(error)"
            )
            return nil
        }
    }

    private func postNotification(
        trackName: String,
        albumArtistTitle: String,
        attachment: UNNotificationAttachment?
    ) {
        let content = UNMutableNotificationContent()
        content.title = trackName
        content.body = albumArtistTitle
        content.sound = nil

        if let attachment {
            content.attachments = [attachment]
        }

        let request = UNNotificationRequest(
            identifier: "softplayer.track-change",
            content: content,
            trigger: nil
        )

        notificationCenter.add(request) { error in
            if let error {
                Loggers.trackNotifications.error(
                    "Failed to post track-change notification: \(error)"
                )
            } else {
                Loggers.trackNotifications.trace(
                    "Track-change notification posted successfully"
                )
            }
        }
    }

}
