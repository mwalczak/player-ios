# Bunny Player for iPhone and iPad

The iOS version of [Bunny Player](https://github.com/mwalczak/player), an IPTV player for Xtream
Codes providers. Favorites, lists, pins and playback settings are shared with the Android app: sign
in with the same login and they're there.

What's in so far: signing in, categories and search, favorites (and the lists, pins and saved
searches made on Android), and the player: zapping, other feeds and the next channel when one is
off, skipping silent channels, sound and subtitle tracks, what's on now and next, autoplay.

## How it's put together

- `Core/`: Swift package with everything that isn't screens or video (provider, channel list,
  library, sync, zapping and failover). Tested on Linux and macOS: `swift test --package-path Core`.
  On Linux with Swift 6.1 add `-Xlinker --allow-shlib-undefined`.
- `App/Sources/`: the SwiftUI app. Video is played by VLC (`VLCEngine.swift`), because Apple's
  player takes neither raw MPEG-TS nor the MP2 sound of much European TV.
- `App/UITests/`: the app on a simulator against `tools/mock_server.py`, a stand-in provider.
- `project.yml`: the Xcode project, made by [XcodeGen](https://github.com/yonaskolb/XcodeGen).

To open it in Xcode: `scripts/setup.sh`, then `open BunnyPlayer.xcodeproj`.

Sync against the real server program: run `server/sync_server.py` from the Android repository and
set `BUNNY_SYNC_URL=http://127.0.0.1:8080` for the Core tests.

## Installing

The newest unsigned [`bunny-player.ipa`](https://github.com/mwalczak/player-ios/releases/latest/download/bunny-player.ipa)
is in the releases: one for every push to main whose tests pass. A sideloading tool such as Sideloadly or AltStore signs it with your Apple ID and installs it. With a free Apple
ID it stops working after 7 days and has to be installed again.

## Licenses

Video is played by [VLCKit](https://code.videolan.org/videolan/VLCKit) (LGPL 2.1), downloaded from
VideoLAN by `scripts/fetch-vlckit.sh` and linked as a separate framework.
