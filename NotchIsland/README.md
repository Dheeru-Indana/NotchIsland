# Notch Island

A lightweight, Dynamic-Island-style app for the MacBook notch. It runs quietly in the background as a
**menu-bar-only app** (no Dock icon) and turns the notch into a live, interactive island with Liquid Glass on macOS 26+.

## Features

- **Notch-shaped island** with concave "ears" that blends into the hardware notch
- **Hover to expand**, with bouncy spring animations. Opens straight to Media while something is playing
- **Liquid Glass** surface and glass controls on macOS 26+ (graceful fallback on macOS 14 and 15)
- **Live activities** in the compact state: timer, stopwatch, and album art with animated bars (up to two at once)
- **Transient peeks** for charging, unplugged, Low Power Mode, low battery and new song
- **Home**: clock, next calendar event, and CPU / RAM / battery gauges
- **Media**: Apple Music and Spotify with artwork, scrubbable progress and playback controls.
  YouTube / YouTube Music in Safari and Chrome are supported too.
  Play and pause changes show up instantly (system notifications, not slow polling)
- **Volume slider** that stays in sync with the keyboard keys and Control Centre
- **Timer and stopwatch**
- **Shelf**: drop files onto the notch, drag them out later
- **Low resource use**: pauses all background work when the Mac or display sleeps, and while its menu-bar menu is open

## Requirements

- macOS 14 (Sonoma) or later
- Apple Silicon or Intel
- Works on Macs with or without a notch
- Xcode 16.3 or later to build (Xcode 26 recommended for Liquid Glass)

## Build from source

1. Open `NotchIsland.xcodeproj` in Xcode.
2. Select the app target, then open **Signing & Capabilities**:
   - Remove **App Sandbox**
   - Under **Hardened Runtime**, tick **Apple Events**
   - Choose your **Team** (a free Apple ID works) or "Sign to Run Locally"
3. In the target's **Info** tab, make sure these exist:
   - `Application is agent (UIElement)` = `YES` (hides the Dock icon)
   - `NSAppleEventsUsageDescription` (Privacy - AppleEvents Sending Usage Description)
   - `NSCalendarsFullAccessUsageDescription` (Privacy - Calendars Full Access Usage Description)
4. Set **Minimum Deployments** to macOS 14.0.

## Export and install

1. **Product > Archive**
2. In the Organizer, choose **Distribute App > Custom > Copy App**
3. Drag `NotchIsland.app` into `/Applications` and open it
4. Click the capsule icon in the menu bar and tick **Launch at Login**

For the smoothest menu-bar experience, run the archived app from Applications rather than from Xcode's debugger.

## First launch and permissions

- **Media**: play something in Music or Spotify and hover the notch. macOS asks for **Automation** permission.
  If you missed it: menu bar icon > *Open Automation Settings…*
- **YouTube in Safari**: Safari > Settings > Advanced > show Develop menu, then
  Develop > *Allow JavaScript from Apple Events*
- **YouTube in Chrome**: View > Developer > *Allow JavaScript from Apple Events*
- **Calendar**: Home tab > *Connect Calendar*

## Menu bar controls

Show Island, Start 5-Minute Timer, Refresh Media, Detect YouTube in Safari / Chrome (toggle),
Open Automation Settings, Launch at Login (toggle), Quit.

## Sharing a build

Zip the exported `NotchIsland.app` and attach it to a GitHub Release. If it isn't notarized, the first open on
another Mac needs right-click > **Open** (or `xattr -cr /Applications/NotchIsland.app`).
Signing with a paid Apple Developer account and choosing *Direct Distribution* removes that warning.

## Privacy

Everything runs locally. The app does not collect, store or send any data. It only reads what is playing from the
apps you allow, your next calendar event if you grant access, and basic system stats.

## Contributing

Issues and pull requests are welcome.

## License

Add a license of your choice (for example MIT) as a `LICENSE` file.
