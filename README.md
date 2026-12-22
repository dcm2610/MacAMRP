# MacAMRP

A macOS menu bar app that displays your currently playing Apple Music track as Discord Rich Presence.

![macOS](https://img.shields.io/badge/macOS-26%2B-blue) ![Swift](https://img.shields.io/badge/Swift-6-orange) ![License](https://img.shields.io/badge/license-MIT-green) ![Version](https://img.shields.io/badge/version-1.3-brightgreen)

## Features

- **Now Playing** — automatically updates your Discord status with the current track and artist
- **Progress Bar** — real-time playback position, works correctly on macOS 26/27 for streaming tracks
- **Album Art** — fetches artwork via the iTunes Search API and only shows a cover when the artist and album both match
- **Artist as Presence Name** — shows "Listening to [Artist]" instead of the app name
- **Listening to / Playing** — choose between Discord activity types
- **Customisable Images** — pick what appears as the large and small image on the presence card
- **Hide When Paused** — optionally clear the presence while music is paused
- **Launch at Login** — starts automatically when you log in
- **First-launch Onboarding** — guided setup on first run

## Requirements

- macOS 26 Tahoe or later (built targeting macOS 27 Golden Gate Beta)
- [Discord](https://discord.com) desktop app running

## Installation

MacAMRP is built with Xcode and distributed directly — no App Store, no notarisation required for personal use.

1. Clone the repo and open `MacAMRP.xcodeproj` in Xcode
2. Select **Product → Archive**
3. In the Organiser, right-click the archive → **Show in Finder**
4. Right-click `MacAMRP.app` inside the `.xcarchive` → **Show in Finder**, then drag to `/Applications`

On first launch, macOS will ask for permission to control Music.app — this is required for the progress bar.

## How It Works

MacAMRP gets track data from Apple Music through two public sources:

1. **`com.apple.Music.playerInfo` distributed notifications** — report track and state changes instantly, with name, artist, album and duration.
2. **AppleScript** — supplies the playback position, detects seeking, and picks up the song already playing when the app launches.

Album artwork comes from the iTunes Search API: album search, then the artist's discography, then song search. If no result matches both the artist and the album, the Apple Music icon is shown instead.

Artist photos come from the artist's public Apple Music page. If the artist can't be identified or has no photo, the Apple Music icon is shown instead.

Discord communication happens over a local Unix socket (`/var/folders/.../discord-ipc-0`) using the Discord IPC protocol directly, with no OAuth or bot token required.

## macOS 26/27 Notes

macOS 26 Tahoe introduced a regression (Apple FB19908171) where AppleScript couldn't read `current track` for streaming tracks outside the library. It worked in testing on macOS 27.2.1. If it fails on your version, everything still works except picking up a song that was already playing at launch.

## Settings

Open the menu bar icon and click **Settings** to configure:

| Setting | Description |
|---|---|
| Enable Rich Presence | Show/hide your presence entirely |
| Activity type | "Playing" or "Listening to" |
| Show artist as presence name | Replaces the app name with the artist (e.g. "Listening to Radiohead") |
| Show artist name | Display artist on the second line of the presence card |
| Large image | Album art, Apple Music icon, or none |
| Small image | Artist photo, Apple Music icon, or none |
| Show progress bar | Real-time playback position |
| Hide when paused | Clear presence while music is paused |
| Launch at login | Start MacAMRP automatically |
| Discord Client ID | Use your own Discord application |

## Discord Developer Portal

The app uses client ID `1483608868809605140`. To use your own:
1. Create an application at [discord.com/developers](https://discord.com/developers)
2. Under **Rich Presence → Art Assets**, upload an image with the key `applemusic` (used as the small icon)
3. Copy your application ID into Settings → Discord Application → Client ID

## Architecture

See [ARCHITECTURE.md](MacAMRP/ARCHITECTURE.md) for a full technical reference including component design, macOS 26/27 findings, and Discord IPC protocol details.

## License

MIT
