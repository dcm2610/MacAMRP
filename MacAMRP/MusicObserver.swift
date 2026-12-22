//
//  MusicObserver.swift
//  MacAMRP
//
//  Watches Music.app through two public sources:
//  - com.apple.Music.playerInfo notifications report track and state changes.
//  - AppleScript supplies the playback position, and the track already playing at launch.
//

import Foundation

// MARK: - Track Info

struct TrackInfo: Equatable {
    let name: String
    let artist: String
    let album: String
    let duration: TimeInterval?
    var playerPosition: TimeInterval?
    let playbackState: PlaybackState

    enum PlaybackState {
        case playing, paused
    }

    var isPlaying: Bool { playbackState == .playing }

    /// Identifies the cover to show. The name alone isn't enough: titles repeat across artists and albums.
    var artworkKey: [String] { [name, artist, album] }
}

// MARK: - MusicObserver

final class MusicObserver {
    var onTrackChange: ((TrackInfo?) -> Void)?
    private(set) var currentTrack: TrackInfo?

    private var notificationObserver: NSObjectProtocol?
    private var seekPollTimer: Timer?
    /// When `currentTrack.playerPosition` was captured.
    private var positionDate = Date()

    deinit { stop() }

    // MARK: - Lifecycle

    func start() {
        notificationObserver = DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name("com.apple.Music.playerInfo"), object: nil, queue: .main
        ) { [weak self] notification in
            self?.handleNotification(notification)
        }
        refresh()
    }

    func stop() {
        seekPollTimer?.invalidate()
        seekPollTimer = nil
        if let notificationObserver {
            DistributedNotificationCenter.default().removeObserver(notificationObserver)
        }
        notificationObserver = nil
    }

    func repoll() {
        refresh()
    }

    // MARK: - Notifications

    private func handleNotification(_ notification: Notification) {
        guard let info = notification.userInfo,
              let state = info["Player State"] as? String, state != "Stopped",
              let name = info["Name"] as? String, !name.isEmpty else {
            updateTrack(nil)
            return
        }

        // Publish at once so Discord shows the new track, then ask for the position,
        // which the notification leaves out for streaming tracks.
        updateTrack(TrackInfo(
            name: name,
            artist: info["Artist"] as? String ?? "",
            album: info["Album"] as? String ?? "",
            duration: (info["Total Time"] as? TimeInterval).map { $0 / 1000 },
            playerPosition: info["Player Position"] as? TimeInterval,
            playbackState: state == "Playing" ? .playing : .paused
        ))
        refresh()
    }

    // MARK: - AppleScript

    private struct Snapshot {
        let isPlaying: Bool
        let position: TimeInterval
        /// Nil if Music wouldn't describe the current track.
        let track: TrackInfo?
    }

    /// The `is running` check matters: a bare `tell` would launch Music.
    /// `current track` has its own `try` because on macOS 26 it failed with error -1728 for
    /// streaming tracks outside the library (FB19908171). The position still works in that case.
    private static let snapshotScript = """
    if application "Music" is not running then return {}
    with timeout of 3 seconds
        tell application "Music"
            if player state is stopped then return {}
            set snapshot to {player state is playing, player position}
            try
                set snapshot to snapshot & (get {name, artist, album, duration} of current track)
            end try
            return snapshot
        end tell
    end timeout
    """

    private static func takeSnapshot() -> [NSAppleEventDescriptor] {
        var error: NSDictionary?
        guard let result = NSAppleScript(source: snapshotScript)?.executeAndReturnError(&error), error == nil else {
            print("[MusicObserver] AppleScript failed: \(error ?? [:])")
            return []
        }
        return (0..<result.numberOfItems).compactMap { result.atIndex($0 + 1) }
    }

    private static func parse(_ items: [NSAppleEventDescriptor]) -> Snapshot? {
        guard items.count >= 2 else { return nil }
        let isPlaying = items[0].booleanValue
        let position = items[1].doubleValue

        var track: TrackInfo?
        if items.count == 6, let name = items[2].stringValue, !name.isEmpty {
            let duration = items[5].doubleValue
            track = TrackInfo(
                name: name,
                artist: items[3].stringValue ?? "",
                album: items[4].stringValue ?? "",
                duration: duration > 0 ? duration : nil,
                playerPosition: position,
                playbackState: isPlaying ? .playing : .paused
            )
        }
        return Snapshot(isPlaying: isPlaying, position: position, track: track)
    }

    /// Runs on the main thread because NSAppleScript requires it: on a background queue
    /// the script can hang forever if it runs before the app's event loop has started.
    private func refresh() {
        DispatchQueue.main.async { [weak self] in
            guard let self, let snapshot = Self.parse(Self.takeSnapshot()) else { return }
            self.apply(snapshot)
        }
    }

    private func apply(_ snapshot: Snapshot) {
        guard var track = currentTrack else {
            // Nothing known yet, e.g. the app was launched mid-song.
            if let track = snapshot.track { updateTrack(track) }
            return
        }

        // Notifications decide the track and state; the snapshot only corrects the position.
        // Skip it if it describes a different track, which can happen during a track change.
        guard track.isPlaying, snapshot.isPlaying,
              snapshot.track == nil || snapshot.track?.name == track.name else { return }

        if let known = track.playerPosition {
            let expected = known + Date().timeIntervalSince(positionDate)
            // Music sends no notification when the user seeks, so detect the jump.
            guard abs(snapshot.position - expected) > 5 else { return }
        }
        track.playerPosition = snapshot.position
        updateTrack(track)
    }

    // MARK: - Track Update

    private func updateTrack(_ track: TrackInfo?) {
        guard track != currentTrack else { return }
        currentTrack = track
        positionDate = Date()
        onTrackChange?(track)

        seekPollTimer?.invalidate()
        seekPollTimer = nil
        if track?.isPlaying == true {
            seekPollTimer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
                self?.refresh()
            }
        }
    }
}
