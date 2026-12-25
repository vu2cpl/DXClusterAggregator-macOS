# DXClusterAggregator for macOS

> **Maintenance mode** (since 2026-08-27): superseded by **DXCA 2.0** — a
> Rust rewrite with a multi-user web GUI that runs the shack from a
> Raspberry Pi ([vu2cpl/dxca](https://github.com/vu2cpl/dxca), v2.1.1 —
> now also with a Windows build). This app remains the
> tested macOS fallback: fixes land as needed, no new features planned.
> Do not run it while a dxca instance holds the same UDP/telnet ports.

A native macOS application that aggregates FT8/FT4 spots from multiple WSJT-X/JTDX instances and DX Cluster nodes into a unified telnet cluster server.

## Features

- **Multiple UDP Sources** — Connect to several WSJT-X/JTDX instances simultaneously
- **DX Cluster Nodes** — Telnet DX cluster servers with auto-authentication and **auto-reconnect** (10s → 30s → 60s → 120s → 5 min backoff)
- **Honest connection status** — per-node badge turns green only when the session is *proven live* (login acknowledged or spots actually arriving), yellow while TCP is up but unproven, with a live **spot count + "last spot" age**; a watchdog recycles sessions that connect but never log in, or go silent for 15 min
- **ClubLog Integration** — Download your log and highlight spots for **New DXCC / New Slot / New Band / New Mode** (configurable). A `KG4` call with a one- or three-letter suffix (`KG4R`, `KG4OJT`) is a US station, not Guantanamo Bay; only `KG4` + two letters (`KG4AB`) is Guantanamo. (Since v1.8.11.) A call with a slash is placed where the station is: `K1ABC/P4` is Aruba, `W1AW/4AL` the USA, and calls Club Log lists by name (`LU8EKC/D`) follow its list. (Since v1.8.14.) The country file (`cty.xml`) refreshes itself at launch and then weekly; the log itself still comes only with **Refresh from ClubLog**, since it needs your App Password. (Since v1.8.12.)
- **LoTW User Marker** — Green dot after callsigns of known LoTW uploaders (downloaded from ARRL directly). The list refreshes itself at launch and weekly while the marker is on. (Since v1.8.13.)
- **Beacon Detection** — NCDXF/IBP + national beacon database; `/B` `/BCN` suffix handling; no false alerts
- **Digital modes grouped as DATA** — FT8/FT4/RTTY/JT65/PSK/MSK144 etc. share one DXCC slot, matching award rules
- **Built-in Telnet Cluster Server** — Feed aggregated spots to Logger32, N1MM+, Log4OM, DXKeeper, etc. A relayed cluster spot keeps its comment exactly as it arrived. A decoder's spot goes out the way RBN Aggregator spots FT8 — at the dial, with the comment `-7 dB   6 FT8  CQ MO13 1758` (SNR, the symbol rate in baud, mode, `CQ` and its grid, the DX station's audio offset in Hz last), so a logger made for Aggregator's lines reads it unchanged. The same line goes to DX-cluster-text UDP destinations. (Since v1.8.7.)
- **UDP Broadcast destinations** — forward aggregated spots to one or more UDP destinations in either DX-cluster text or WSJT-X binary format; or use the **Passthrough** format to relay every raw incoming decoder datagram verbatim, keeping downstream loggers' click-to-fill callsign lookup (e.g. RUMlog) working when decoders are pointed at DXCA instead of the logger directly
- **Telegram + macOS Notifications** — Per-callsign cooldown, selectable alert levels
- **Sortable / resizable spots table** — click any column to sort, drag between headers to resize
- **Live filters** — Sources dropdown, Bands dropdown, New Only, Hide Duplicates (60s window)
- **Auto Start on Launch + Hide on Start** — runs as a menu-bar background service
- **Auto-clear with disk log** — prune old spots (0-120 min); pruned spots are appended to `DXC Spots.txt`, size-capped (default 100 MB, configurable, 0 = unlimited) with the oldest entries trimmed away automatically
- **Universal binary** — native on both Apple Silicon and Intel Macs
- **Persistent settings** — all configuration saved automatically (backward-compatible Codable)
- **Update check** — tells you when a newer release is on GitHub (about 10 s after launch, then once a day while the app runs; **Check for Updates…** in the app menu; can be switched off — see [Updates](#updates))

## Requirements

### System

| | |
|---|---|
| **Operating System** | macOS 14.0 (Sonoma) or later — Sonoma / Sequoia / Tahoe |
| **Architecture** | Apple Silicon (M1–M4) **or** Intel (shipped as a universal binary) |
| **RAM** | ~50–100 MB runtime |
| **Disk** | < 5 MB for the app; ~15 MB for ClubLog cache (log + cty.xml + matrix) |
| **Network** | Local LAN for WSJT-X/JTDX UDP; Internet for DX Cluster telnet + ClubLog API |

### Software (optional integrations)

The app runs standalone — all these are optional depending on which features you use:

- **WSJT-X** and/or **JTDX** — recent version with UDP broadcast enabled, pointing at the aggregator's listen port (default `2237`)
- **ClubLog account** with an **App Password** (Settings → App Passwords) — only needed for the alert/highlight features. A **Developer API Key** is *not* required with a released build: it ships with one for the country-file download. The field for it lives under **ClubLog Integration → Advanced** and can be left blank; fill it in only if you'd rather the download used a key of your own ([request one here](https://clublog.org/requestapikey.php)) — or if you built the app yourself, in which case there is no built-in key (see [Build from source](#build-from-source-requirements)).
- **Telegram bot** (via @BotFather) + your Chat ID — only if you want Telegram push alerts
- **Logging software** that connects to a telnet DX cluster (Logger32, N1MM+, Log4OM, DXKeeper, etc.) — point it at `127.0.0.1:7575` (or whatever port you configure)

### Build-from-source Requirements

Only needed if you're compiling the app yourself; end users don't need these.

- **Xcode Command Line Tools** — `xcode-select --install` (provides the Swift 5.9+ compiler)
- **Any current macOS SDK** — the one that comes with Xcode or the Command Line Tools. The package's deployment target (macOS 14) is what lets the binary run on Sonoma and later; no older SDK is needed.
- **Python 3** with `Pillow` and `reportlab` — only required if you want to regenerate the app icon or PDF user manual (`generate_icon.py`, `generate_menubar_icon.py`, `generate_manual.py`).

> **No built-in ClubLog API key in a source build.** The key that fetches the country file is injected by
> `notarize.sh` when a release is built and is deliberately never committed — Club Log delete API keys they
> find published in a Git repository. A build from source therefore has an empty one, and the app falls back
> to whatever you put in **ClubLog Integration → Advanced → API Key** (that disclosure opens by default when
> no key is built in) — the app's original behaviour, fully functional.
> [Request a key](https://clublog.org/requestapikey.php) if you don't have one.

## Installation

### Option 1: Download Pre-built App

1. Download the release `.zip` from [Releases](https://github.com/vu2cpl/DXClusterAggregator-macOS/releases) and unzip it
2. Move `DXClusterAggregator.app` to your Applications folder (or anywhere you like)
3. Double-click to launch

   Release builds are signed and **notarised** with an Apple Developer ID (hardened runtime), so Gatekeeper accepts them and they open normally — no Terminal workaround needed.

   **Fallback:** if macOS still blocks it (e.g. an unstapled build, or a copy someone built from source themselves), run:

   ```bash
   xattr -cr /Applications/DXClusterAggregator.app
   ```

   then right-click the app and select **"Open"** for the first launch.

### Option 2: Build from Source and Create .app Bundle

Requires Xcode Command Line Tools (`xcode-select --install`).

#### Step 1: Clone and Build

```bash
git clone https://github.com/vu2cpl/DXClusterAggregator-macOS.git
cd DXClusterAggregator-macOS
# Universal build (runs on both Apple Silicon and Intel Macs)
swift build -c release --arch arm64 --arch x86_64
# Where SwiftPM put it (the folder differs between Swift versions)
BIN=$(swift build -c release --arch arm64 --arch x86_64 --show-bin-path)
```

> **Notes:**
> - `--arch arm64 --arch x86_64` produces a universal binary that runs on both
>   Intel Macs and Apple Silicon.
> - The universal binary goes to `$BIN` — `.build/out/Products/Release/` with
>   Swift 6.4, `.build/apple/Products/Release/` with older toolchains. Copy from
>   `$BIN`, not from a path you remember: an old build left in the other folder
>   would be copied without complaint.
> - Releases are built by `./notarize.sh`, which does all of this, checks the
>   result (both architectures, minimum macOS 14, no stale binary) and notarises.

#### Step 2: Create the .app Bundle

```bash
# Create bundle directory structure
mkdir -p DXClusterAggregator.app/Contents/MacOS
mkdir -p DXClusterAggregator.app/Contents/Resources

# Copy the built binary (universal)
cp "$BIN/DXClusterAggregator" DXClusterAggregator.app/Contents/MacOS/

# Copy the app icon
cp AppIcon.icns DXClusterAggregator.app/Contents/Resources/

# Copy the SwiftPM resource bundle (contains menu bar icon)
cp -R "$BIN/DXClusterAggregator_DXClusterAggregator.bundle" \
      DXClusterAggregator.app/Contents/Resources/

# Create minimal Info.plist for the resource bundle so codesign accepts it
cat > DXClusterAggregator.app/Contents/Resources/DXClusterAggregator_DXClusterAggregator.bundle/Info.plist << 'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleIdentifier</key>
    <string>com.vu2cpl.dxclusteraggregator.resources</string>
    <key>CFBundlePackageType</key>
    <string>BNDL</string>
    <key>CFBundleVersion</key>
    <string>1</string>
</dict>
</plist>
PLIST

# Create PkgInfo
echo -n "APPL????" > DXClusterAggregator.app/Contents/PkgInfo

# Create Info.plist
cat > DXClusterAggregator.app/Contents/Info.plist << 'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key>
    <string>DXClusterAggregator</string>
    <key>CFBundleDisplayName</key>
    <string>DX Cluster Aggregator</string>
    <key>CFBundleIdentifier</key>
    <string>com.vu2cpl.dxclusteraggregator</string>
    <key>CFBundleVersion</key>
    <string>1.8.14</string>
    <key>CFBundleShortVersionString</key>
    <string>1.8.14</string>
    <key>CFBundleExecutable</key>
    <string>DXClusterAggregator</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>LSMinimumSystemVersion</key>
    <string>14.0</string>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSLocalNetworkUsageDescription</key>
    <string>DX Cluster Aggregator needs network access to receive WSJT-X spots, connect to DX cluster nodes, and broadcast cluster data.</string>
    <key>NSAppTransportSecurity</key>
    <dict>
        <key>NSAllowsLocalNetworking</key>
        <true/>
        <key>NSAllowsArbitraryLoads</key>
        <true/>
    </dict>
</dict>
</plist>
EOF
```

#### Step 3: Sign and Run

```bash
# Ad-hoc code sign
codesign --force --deep --sign - DXClusterAggregator.app

# Launch the app
open DXClusterAggregator.app
```

#### Optional: Install to Applications

```bash
cp -r DXClusterAggregator.app /Applications/
```

> **Note:** If sharing the built `.app` with others, they will need to run
> `xattr -cr /path/to/DXClusterAggregator.app` and right-click > Open on first launch
> (see Option 1 above).

## Quick Start

1. Launch the app
2. Set your **Callsign**
3. Configure UDP sources (default: WSJT-X on port 2237)
4. Optionally add DX Cluster nodes
5. Click **Start Monitoring**
6. Connect your logging software to **127.0.0.1:7575** (telnet)

## Default Configuration

| Setting | Default |
|---------|---------|
| Callsign | VU2CPL |
| WSJT-X UDP Port | 2237 |
| TCP Cluster Port | 7575 |
| Broadcast 1 | 127.0.0.1:2236 |
| Spot Log Cap | 100 MB (0 = unlimited) |
| Check for updates automatically | On |

> **Why 7575?** CW Skimmer Server (SkimSrv) on Windows defaults to ports 7300 and 7550, so the aggregator's telnet server defaults to **7575** to avoid clashing when both run on the same network.

## Updates

About 10 seconds after launch, and then once a day for as long as it keeps running, the app asks GitHub whether a newer release exists. If one does, it shows the new version and its release notes: **Download** opens the release page in your browser (nothing is downloaded or installed automatically), **Skip This Version** keeps the automatic check quiet about that release, **Remind Me Later** asks again at the next daily check. Only a successful check counts towards the day: one that fails (offline, timeout, rate limit, any other error) stays silent and is tried again about an hour later, or at the next launch. Development builds (a version containing "dev") never check on their own. Untick **Check for updates automatically** in the settings panel to turn it off; **Check for Updates…** in the app menu (under About) checks right away. The only request is an anonymous `GET https://api.github.com/repos/vu2cpl/DXClusterAggregator-macOS/releases/latest` — no account or token, and nothing is sent beyond the app's name and version in the User-Agent. (Since v1.8.6.)

*Unreleased — ships with the next release:* when the update window appears on its own (the automatic check) it no longer takes the keyboard or brings the app forward — whatever you are typing in, in this app or another, keeps the keyboard — and none of its buttons is the default, so Return can never open the browser: **Download** needs a click, Esc is **Remind Me Later**. **Check for Updates…** still brings the window forward, also with no default button.

## Documentation

- [User Manual (PDF)](DXClusterAggregator_UserManual.pdf) — detailed feature reference.
- [Shack UDP Pipeline](docs/UDP-PIPELINE.md) — how to wire MSHV + JTDX + WSJT-X together with RUMlogNG through DXCA so they all run at once without port collisions. Screenshots of every panel. Start here if you're setting up a multi-decoder shack.

## Credits

- **Original Windows Application:** Vinod, VU3ESV / LB9KJ
- **macOS Version Conceptualised by:** Manoj, VU2CPL
- **macOS Development:** Built with Claude Code (Anthropic)

## License

Released under the [MIT License](LICENSE) — free to use, modify, and redistribute. Shared for amateur radio use. 73!
