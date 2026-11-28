# SendWave v0.5.0 (Cross-Platform P2P Mesh Portal & Touch Controls)

SendWave connects Macs, Windows 10/11 PCs, and Android phones on your LAN into a zero-cloud, encrypted peer-to-peer sharing mesh with three shared spring-physics portal animation modes (`Proximity Bloom`, `Liquid Glass Merge`, and `Aurora Edge + Island Morph`) plus native trackpad edge brightness/volume controls on macOS.

## 30-Second Quick Start

1. **Mac**: Open `/Applications/SendWave.app` (or run `python3 package-app.py --release --install`). Click the menu bar icon -> **Portal -> Pair** to show the QR code and 6-digit PIN.
2. **Android**: Install `android/app/build/outputs/apk/release/app-release.apk` (or scan the **Download APK** QR in the Mac app), grant Photos/Media + Notifications + Overlay permissions in **Connect**, then scan the **Pair Peer** QR or enter the 6-digit PIN.
3. **Windows**: Copy `windows/SendWave.Win/` (or extract `SendWave.app/Contents/Resources/SendWave-Windows.zip`) onto Windows 10/11 with **.NET 8 SDK + Windows App SDK 1.5**, and run `dotnet test` / `dotnet build`. Allow the one-time Windows Firewall rule on private Wi-Fi.
4. **Share anywhere**:
   - **Drag to screen edge**: macOS Finder / apps (`MacGlobalDragDetector`), Android Photos grid (`GalleryDragScreen`), or Windows Explorer edge drop zone (`Win32DropTarget`).
   - **Multi-Select Target Picker**: Tap/click multiple devices in **Mesh / Devices** (or Share Sheet) to fan out a single file read concurrently to N receivers. Each target reports independent progress & retries without blocking siblings.

## Architecture & Security

- **Specs**: [spec/anim-spec.json](spec/anim-spec.json), [spec/protocol-spec.md](spec/protocol-spec.md), [spec/threat-model.md](spec/threat-model.md).
- **Discovery**: mDNS/Bonjour (`_edgeportal._tcp`) with TXT metadata (`id`, `name`, `pf`, `ws`, `httpPort`, `fp`, `v`), plus QR / 6-digit PIN / manual IP fallback.
- **Cryptography & Anti-MITM**:
  - Each install persists a UUID, Ed25519 signing identity, X25519 key-agreement pair, and pinned X.509 TLS 1.3 leaf certificate fingerprint.
  - Pairing derives a mutual 6-digit Short Authentication String (`HKDF-SHA256`, `SendWave-SAS-v2`) shown on both screens before approval.
  - Trust Groups (`trust_intro`): Pairing A↔B and B↔C proposes introducing A↔C only via explicit mutual approval with SAS verification on both A and C — never silently.
  - Data transfers split files into 256 KB `SWC2` AES-256-GCM chunks (per-transfer HKDF keys, chunk offset bound in AAD), support byte-offset `.part` resume (`X-Portal-Offset`), verify full SHA-256 before moving files, and sanitize filenames against traversal.
- **Sync & Receive Folders**:
  - Mac: `~/Downloads/Portal/<SenderName>/`
  - Windows: `%USERPROFILE%\Downloads\Portal\<SenderName>\`
  - Android: `MediaStore` (`Pictures/SendWave`, `Movies/SendWave` for Gallery visibility, plus `Downloads/Portal`).
  - LWW History Ledger (`logicalClock`, `deviceId`) replicates recent transfer events across online peers; clipboard sharing is off by default.

## Honest Capability, Permission & Network Notes

- **Android Cross-Window Blur**: Real backdrop blur (`FLAG_BLUR_BEHIND`) depends on OEM/Android 12+ (`windowManager.isCrossWindowBlurEnabled`). Devices with GPU blur disabled or API 26–30 automatically render the translucent pearlescent mist fallback cleanly.
- **Android Global Drag Constraints**: Android third-party apps only emit OS drag events (`DRAG_FLAG_GLOBAL`) in specific contexts (e.g., Chrome, Files by Google, split screen); Google Photos does not emit global drags from its main grid. Use SendWave's **Photos** tab or **Share -> SendWave**.
- **Android Anti-Freeze Safety**: `DragPortalOverlayManager` keeps the overlay `FLAG_NOT_TOUCHABLE | FLAG_NOT_FOCUSABLE` when idle, during receive overlays, and immediately on commit, enforces `8s/500ms/3s/2s` watchdogs, and provides a persistent **Reset portal** notification action.
- **macOS Global Drag Detection & Private APIs**: Uses `NSEvent.addGlobalMonitorForEvents` + `NSPasteboard.Name.drag` (no Accessibility permission required for drag-monitor events on current macOS, though Screen Recording/Input Monitoring policies apply per OS version). Multitouch trackpad edge sliders use private `MultitouchSupport` / `DisplayServices` (App Sandbox disabled; unsuitable for Mac App Store).
- **Isolated / Guest Wi-Fi**: mDNS and direct peer sockets require local subnet reachability without client isolation. Guest networks with AP isolation block peer-to-peer connections in v2 (future relay / Wi-Fi Direct would be required).
- **Environment Build Verification Limits**: This host is macOS arm64 with Swift 6.4.2, OpenJDK 17, Gradle 9.9.2, and Android SDK, so the macOS app + tests and Android unit tests + debug/release APKs build and execute locally. The Windows C# `.NET 8 / WinUI 3` solution (`windows/SendWave.Win/`) was authored cleanly from spec and validated via static conformance checks, not compiled/executed natively here because no `.NET` SDK or Windows machine is attached; multi-device Wi-Fi runtime tests were likewise not executed on physical hardware here.
