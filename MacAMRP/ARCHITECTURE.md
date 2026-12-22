# MacAMRP — Technical Architecture Reference

This document is a complete technical reference for the MacAMRP codebase. It covers every component, how they connect, and the key decisions and gotchas discovered during development — including hard-won findings about macOS 26/27 platform limitations.

---

## What the App Does

MacAMRP is a macOS menu bar app that reads the currently playing track from Apple Music and sends it to Discord as Rich Presence. It runs entirely in the background as a menu bar extra with no Dock icon (except when the Settings or Onboarding windows are open).

---

## Project Structure

```
MacAMRP/
├── AppIconRenderer.swift          # Programmatic app icon (CGContext)
├── MacAMRP/
│   ├── MacAMRPApp.swift           # App entry point, menu bar extra, first-launch trigger
│   ├── ContentView.swift          # MenuBarView + SettingsWindowController
│   ├── RichPresenceManager.swift  # Central coordinator (settings, track→presence logic)
│   ├── MusicObserver.swift        # Apple Music observation (notifications + AppleScript)
│   ├── DiscordIPC.swift           # Discord Unix socket IPC protocol
│   ├── iTunesArtworkFetcher.swift # iTunes Search API for album artwork URLs
│   ├── SettingsView.swift         # Settings window UI (SwiftUI, tabbed)
│   ├── OnboardingView.swift       # First-launch splash screen
│   ├── Info.plist                 # NSAppleEventsUsageDescription, LSApplicationCategoryType
│   └── MacAMRP.entitlements       # com.apple.security.automation.apple-events
```

---

## Architecture Overview

```
Apple Music
    │  com.apple.Music.playerInfo (DistributedNotificationCenter)
    │  → immediate: name, artist, album, state, Total Time (duration in ms)
    │  → Player Position omitted on macOS 26/27 for streaming tracks
    ▼
MusicObserver
    │  ① handleNotification — instant update with notification data
    │  ② refresh (AppleScript) — playback position, seek detection,
    │     and the track already playing at launch
    │
    │ onTrackChange: TrackInfo?
    ▼
RichPresenceManager
    │  ├── iTunesArtworkFetcher (async, iTunes Search API → MZStatic CDN URL)
    │  └── builds DiscordActivity → discord.setActivity
    ▼
DiscordIPC ──Unix socket──► Discord desktop client
                             /var/folders/.../discord-ipc-0
```

---

## Components

### MacAMRPApp.swift

- `@main` SwiftUI App with a single `MenuBarExtra` scene (`.menuBarExtraStyle(.menu)`)
- `LSUIElement = true` in Info.plist suppresses the Dock icon by default
- On first launch (`!UserDefaults.standard.bool(forKey: "hasLaunchedBefore")`), shows `OnboardingWindowController` after a 0.3s delay
- **No `Window` scene** — settings window is managed manually by `SettingsWindowController`

---

### ContentView.swift

Contains two things:

**`MenuBarView`** — the dropdown menu shown when clicking the menu bar icon:
- Enable/disable toggle
- "Connected to Discord" / "Discord not connected" status (uses `.symbolRenderingMode(.palette)` to show green dot — required because menu bar strips `.foregroundStyle()` colors)
- Settings button → calls `SettingsWindowController.shared.open(manager:)`

**`SettingsWindowController`** — singleton `NSWindowController + NSWindowDelegate`:
- Opens a floating settings window
- On open: `NSApp.setActivationPolicy(.regular)` + `NSApp.activate(ignoringOtherApps: true)` + `window.orderFrontRegardless()` + `window.makeKeyAndOrderFront(nil)` — all needed for reliable focus
- On close (`windowWillClose`): reverts to `NSApp.setActivationPolicy(.accessory)`
- Sets `NSApp.applicationIconImage = AppIconRenderer.cachedIcon` so the custom icon appears in the Dock while settings is open

---

### RichPresenceManager.swift

The central `@Observable` class that owns all state. All settings are stored properties with `didSet` that write to `UserDefaults.standard`.

**Settings:**
| Property | Key | Default | Notes |
|---|---|---|---|
| `isEnabled` | `richPresenceEnabled` | `true` | Clears activity when disabled |
| `largeImageMode` | `largeImageMode` | `"albumart"` | `"albumart"` / `"applemusic"` / `"none"` |
| `smallImageMode` | `smallImageMode` | `"applemusic"` | `"artist"` / `"applemusic"` / `"none"` |
| `showTimestamp` | `showTimestamp` | `true` | Progress bar via start+end timestamps |
| `showArtistInState` | `showArtistInState` | `true` | Artist name on second line |
| `artistAsPresenceName` | `artistAsPresenceName` | `false` | Sets `activity.name` to artist — Discord shows "Listening to [Artist]" |
| `useListeningType` | `useListeningType` | `false` | Activity type 2 vs 0 |
| `hideWhenPaused` | `pauseBehaviour` | `false` | Clears presence when paused |
| `discordClientID` | `discordClientID` | `"1483608868809605140"` | Custom app ID |
| `launchAtLogin` | — | — | `SMAppService.mainApp`, not UserDefaults |

**Track flow:**
1. `MusicObserver.onTrackChange` fires → `handleTrackChange(track)`
2. Artwork cache check: if same name + artist + album (`TrackInfo.artworkKey`) → `updatePresence` directly
3. Otherwise: start async `iTunesArtworkFetcher` task, send immediate update with fallback icon, send full update when artwork arrives. A failed request clears the key so the next update retries
4. `updatePresence(for:artworkURL:)` builds `DiscordActivity` and calls `discord.setActivity`

**Presence layout:**
- `details` = track name (line 1)
- `state` = artist name, or `"Artist · Paused"` when paused
- `largeImageText` = album name
- `smallImageText` = `"Apple Music"`, or the artist name when their photo is shown
- `activity.name` = artist name (when `artistAsPresenceName` enabled) — overrides the Discord app name in the "Listening to" line

**Timestamp anchoring:**

`lastPositionDate` records the wall-clock time when `playerPosition` was captured. Discord's progress bar is then anchored as:
```
trackStart = lastPositionDate − playerPosition
endTimestamp = trackStart + duration
```
This stays accurate even if `updatePresence` is called seconds after position was captured (e.g. after artwork fetch), because `trackStart` is a fixed point in time.

---

### MusicObserver.swift

**`TrackInfo` struct:**
```swift
struct TrackInfo: Equatable {
    let name: String
    let artist: String
    let album: String
    let duration: TimeInterval?      // seconds; nil for streams where unavailable
    let playerPosition: TimeInterval? // current position in seconds
    let playbackState: PlaybackState  // .playing / .paused
}
```

**Two public sources:**

#### 1. `com.apple.Music.playerInfo` distributed notification

Fires on play, pause, stop and track change. Provides `Name`, `Artist`, `Album`, `Player State` and `Total Time` (milliseconds). `Player Position` is omitted for streaming tracks. This source decides the current track and state, and is published immediately.

#### 2. AppleScript snapshot

One script returns the player state, `player position`, and the name, artist, album and duration of `current track`. It runs at launch, after every notification, and every 5 seconds while playing. It supplies:
- the track already playing when the app launches
- the playback position
- seek detection (Music sends no notification for seeks): a jump of more than 5 seconds from the expected position

The script checks that Music is running first, because a bare `tell` would launch it. `current track` is read inside its own `try`, so if it fails the position is still returned.

The script runs on the main thread, as `NSAppleScript` requires. On a background queue it hangs if it runs before the app's event loop has started. A 3-second timeout limits how long an unresponsive Music can block the app.

---

### DiscordIPC.swift

Communicates with the Discord desktop client over a local Unix domain socket.

**Socket path**: Tries `discord-ipc-0` through `discord-ipc-9` under the system temp directory (`$TMPDIR` / `$TMP` / `$TEMP` / `/tmp`).

**Protocol**:
- Each message is a frame: `[opcode: UInt32 LE][length: UInt32 LE][json payload: UTF-8]`
- Opcodes: 0 = handshake, 1 = frame, 2 = close, 3 = ping, 4 = pong

**Connection flow**:
1. Connect to Unix socket
2. Send opcode 0 handshake: `{"v": 1, "client_id": "..."}`
3. Receive opcode 1 READY response → `isConnected = true`
4. Send `SET_ACTIVITY` commands as opcode 1 frames
5. Persistent read loop on a dedicated thread (not `queue`) so `sendFrame` can continue to run on `queue` without deadlock

**`DiscordActivity` struct** (built by `RichPresenceManager`):
```swift
var activityType: Int           // 0 = Playing, 2 = Listening to
var name: String?               // Overrides app name (e.g. "Listening to [Artist]")
var details: String?            // Line 1 (track name)
var state: String?              // Line 2 (artist)
var largeImageURL: String?      // Asset key or external HTTPS URL
var largeImageText: String?     // Tooltip / third line (album name)
var smallImageURL: String?      // Asset key or external HTTPS URL
var smallImageText: String?     // Tooltip on small image
var startTimestamp: Date?       // Progress bar start
var endTimestamp: Date?         // Progress bar end (required for countdown)
var buttons: [...]?
```

**`name` field behaviour:** Discord accepts the `name` field in the `SET_ACTIVITY` payload and uses it to override the application name shown in the presence (e.g. "Listening to Radiohead" instead of "Listening to MacAMRP"). This works as of the current Discord client.

**Progress bar:** Requires BOTH `startTimestamp` AND `endTimestamp`. Discord proxies external image URLs through `mp:external/...` CDN.

**Activity type 2:** "Listening to" — works via plain IPC without OAuth since mid-2024.

**Auto-reconnect:** Schedules a 5-second timer and retries if the socket disconnects.

---

### iTunesArtworkFetcher.swift

Fetches album artwork URLs from the iTunes Search API. Results cached in-memory per album key.

**A cover is only returned when both the artist and the album title match.** Otherwise the presence shows the Apple Music icon.

**Search order (stops at the first exact album title):**

1. **Album search** — one request, but Apple's index omits some albums.
2. **Artist discography** — `search?entity=musicArtist`, then `lookup?id={artistId}&entity=album`. Finds albums that search omits.
3. **Song search** — finds compilations, whose album artist differs from the track artist.

If none has the exact title, another edition of the same album (Deluxe, Remastered, "- Single", "- EP") is used. Labels such as "(Taylor's Version)" are not treated as editions. When the album title is unknown, a song search matching track and artist is used instead.

Requests use the storefront of the user's region. "No match" is cached; failed requests are not.

**Artist photos** (`fetchArtistImageURL`): the iTunes API has none, so the photo is read from the `og:image` tag of `music.apple.com/{storefront}/artist/{artistId}`. This is a web page, not a documented API, so it may break if Apple changes it; the Apple Music icon is then shown.

- Names aren't unique, so the artist ID comes from the matching song. A name search is the fallback, and if several artists share the name, one must have released the album.
- Artists without a photo get an album cover in `og:image`. Real photos have `AMCArtistImages` in the path; anything else is ignored.

---

### AppIconRenderer.swift

Renders the app icon entirely in code using `CGContext` — no image assets needed at runtime.

**Design**: Pink gradient rounded square with a white SF Symbol music note.

**Rendering approach**:
1. Create a grayscale `CGContext` mask with a white rounded rect on black background
2. Apply mask to main context via `ctx.clip(to: rect, mask: maskImage)` BEFORE drawing
3. Draw pink gradient (`drawLinearGradient` with `.drawsBeforeStartLocation` + `.drawsAfterEndLocation`)
4. Draw gloss overlay
5. Render SF Symbol `"music.note"` into a separate context, composite over

**Key gotcha**: `destinationIn` blend mode does NOT work correctly — produces asymmetric corner transparency due to CGContext's bottom-left coordinate origin. The `clip(to:mask:)` approach is correct.

**`cachedIcon`**: Static property, rendered once at app launch at 1024×1024.

**`writeIconAssets(to:)`**: Generates all 10 PNG sizes for the asset catalog. Run manually when the renderer changes — do NOT run at app startup.

---

### SettingsView.swift

SwiftUI view with three tabs: General, Display, About.

- Uses `@Bindable var manager: RichPresenceManager` for two-way bindings
- Styled with `ultraThinMaterial` background + Liquid Glass effects (`.glassEffect()`, `GlassEffectContainer`)
- Window is 480×540, managed by `SettingsWindowController`

**Display tab cards:**
- **Images**: Large image picker (album art / Apple Music icon / none), Small image picker (artist photo / Apple Music icon / none)
- **Text**: Show artist name toggle
- **Activity Type**: "Listening to" toggle, "Show artist as presence name" toggle
- **Timestamps**: Show progress bar toggle

**General tab:**
- Rich Presence enable/disable
- Hide when paused toggle
- Launch at login toggle (`SMAppService.mainApp`)
- Discord Client ID edit field

---

### OnboardingView.swift

First-launch splash screen shown once.

**`OnboardingWindowController`** — singleton `NSWindowController + NSWindowDelegate`:
- 480×620 window with `hiddenTitleBar` + `fullSizeContentView`
- `show()`: sets `hasLaunchedBefore = true` immediately (so restarts don't re-show), then activates
- `windowWillClose()`: reverts `NSApp.setActivationPolicy(.accessory)`

---

## Key Decisions & Gotchas

### AppleScript `current track` on macOS 26/27

Apple bug FB19908171: from macOS 26.0 through at least macOS 27 Beta 4, reading `current track` properties failed with error -1728 for streaming tracks outside the library. `player position` was unaffected.

On macOS 27.2.1 (tested 2026-12-22) name, artist, album and duration all worked for a subscription track. Apple hasn't confirmed a fix, so the script still tolerates the failure. If it happens, only the track already playing at launch is missed; notifications cover everything else.

### MediaRemote — Removed

`MRMediaRemoteGetNowPlayingInfo` needs a private entitlement and returns an empty dictionary to third-party apps (still true on macOS 27.2.1). The known way round it is to go through an entitled system binary (`mediaremote-adapter` uses `/usr/bin/perl`). That isn't worth it here: the notification and AppleScript already provide everything the app needs.

### Artwork — No Partial Matches

Earlier versions scored results and accepted any positive score, so an artist match alone was enough. Apple's album search omits Nothing But Thieves' "Stray Dogs", so their self-titled debut was shown instead. Artist and album must now both match.

### Menu Bar App + Dock Visibility

- `LSUIElement = true` hides from Dock permanently
- To show Dock icon temporarily: `NSApp.setActivationPolicy(.regular)` before showing window, `.accessory` after closing
- Must call `window.orderFrontRegardless()` + `makeKeyAndOrderFront(nil)` — neither alone is sufficient for reliable foreground focus

### Apple Events Permission

- `com.apple.security.automation.apple-events` entitlement required
- `NSAppleEventsUsageDescription` in Info.plist required
- Without these, AppleScript silently fails with error -1743

### `@Observable` + Settings

- Settings properties must be stored properties with `didSet` (not computed) for `@Bindable` two-way bindings to work
- Toggling a setting that doesn't call `updatePresence` in its `didSet` won't take effect until the next track change — all settings `didSet` blocks that affect the presence must call `updatePresence(for: currentTrack, artworkURL: lastArtworkURL)`

### Discord Small Image URLs

- External HTTPS URLs work and are visible to other Discord users (checked from a second account, 2026-12-22)
- We use `"applemusic"` (pre-uploaded key) for the Apple Music icon

---

## Discord Developer Portal Setup

Application ID: `1483608868809605140`

Required assets uploaded:
- Key: `applemusic` — Apple Music icon (used as small image and large image fallback)

No OAuth required. Rich Presence type 2 ("Listening to") works via plain IPC.

---

## Build & Distribution

No App Store. Personal use / portfolio project.

**Build**: Product → Archive in Xcode  
**Distribute**: Right-click archive in Organiser → Show in Finder → reveal `.app` → drag to `/Applications`

Requires macOS 26+ (Liquid Glass APIs, macOS 27 Beta targeted).

**Version history:**
- `1.0` — initial release
- `1.1` — MediaRemote integration, macOS 26/27 resilience, artwork scorer fix, artist-as-presence-name
- `1.2` — strict artwork matching with discography lookup, MediaRemote removed, Client ID and Discord disconnect fixes
- `1.3` — artist photo option for the small image
