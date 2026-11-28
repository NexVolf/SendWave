# SendWave / EdgePortal Threat Model & Honest Limitations

Status: **Phase 0 Security Review**  
Scope: Local LAN mesh across **macOS**, **Android**, and **Windows** (`protocol v2`, zero cloud)

---

## 1. Security Assumptions & Trust Boundaries
1. **LAN Is Hostile / Untrusted**: Coffee-shop, campus, hotel, and shared home Wi-Fi attackers can sniff broadcast traffic (mDNS), spoof ARP/mDNS responses, inject unauthenticated TCP packets, or probe listening ports.
2. **No Cloud / No Central CA**: Devices authenticate purely via user-verified pairing ceremonies and locally pinned asymmetric public keys.
3. **Host OS Sandboxes**: Android/macOS/Windows protect private key storage (`EncryptedSharedPreferences` / Keychain / DPAPI) from other non-privileged apps unless the device itself is rooted/compromised.

---

## 2. Primary Threats & Mitigations (STRIDE)

| Threat Category | Concrete Attack Scenario | Protocol / Engineering Mitigation |
|---|---|---|
| **Spoofing / Rogue Peer** | Attacker advertises `_edgeportal._tcp` on LAN using the victim's device name & UUID (`id`), trying to receive files or hijack `hello`. | TLS 1.3 handshake pins the peer's certificate fingerprint (`tlsSpkiSha256`) **and** `hello` requires a fresh Ed25519 signature (`authSig`) over `sessionChallengeNonce + senderDeviceId + peerDeviceId` verified against the Trust Store's stored `ed25519Pub`. Unknown keys are dropped immediately (`unauthorized`). |
| **Pairing MITM Relay** | Attacker sits between Phone A and Mac B during initial QR scan / 6-digit PIN entry, swapping X25519 keys. | Pairing binds **both** Ed25519 keys + TLS cert hashes + X25519 shared secret into a visual **6-digit SAS (`HKDF-SHA256`)** shown simultaneously on both displays. A MITM swapping either public key produces a **different SAS on A vs B**, which the user spots and rejects (`sas_rejected`). Plus 6-digit pairing secrets expire in 10 minutes and lock after 5 wrong guesses. |
| **Transitive Trust Abuse (Silent Wormhole)** | Attacker compromises/tricks device `B` (trusted by `A` and `C`) into silently trusting `A <-> C` or injecting rogue peer `D`. | **Never silent transitivity**: `trust_intro` can only **propose** pairing between `A` and `C` by showing an approval UI with visual SAS confirmation on **both** `A` and `C`. Compromise of `B` cannot forge an `A <-> C` keypair approval without both users clicking Approve and confirming matching SAS. |
| **Tampering & Confidentiality on Wire** | Passive LAN capture or chunk modification mid-flight during 500 MB multi-target fan-out. | All control & data connections run inside **TLS 1.3** (min TLS 1.2 compat disabled for v2 pairs -> TLS 1.3 enforced for v2 peers) **plus** per-transfer chunk AEAD encryption (`AES-256-GCM` / `ChaCha20-Poly1305`) keyed via X25519 HKDF with `(transferId, fileId, offset)` AAD and full-file **SHA-256 verification** before committing `.part`. Tampered chunks fail GCM tag immediately (`bad_signature`). |
| **Path Traversal / Zip-Slip / Symlink Write** | Malicious or buggy peer sends `name: "../../.ssh/authorized_keys"`, `.bashrc`, trailing slashes, colon ADS (`evil.exe::$DATA` on Windows), or control characters. | Strict cross-platform `sanitizeFileName`: normalizes `\`->`/`, extracts basename, removes control chars/colons/Windows reserved device names (`CON`, `PRN`, `NUL`, `COM1`..`LPT9`), strips leading `.`, clamps to 180 chars preserving extension, prevents symlink escape (`O_NOFOLLOW` / canonical path containment check inside save directory), and assigns collision suffixes cleanly (`file (2).ext`). Hidden `.part` staging files are never opened or indexed until SHA-256 passes. |
| **DoS: Disk Exhaustion / Memory OOM / Floods** | Rogue peer or buggy client streams infinite bytes without `Content-Length`, sends 100 MB thumbnails in JSON `share_offer`, or floods 500 WebSocket frames/sec. | 1. Strict JSON size cap (`<= 512 KB` control frame, `thumbnail <= 128 KB`).<br>2. Pre-flight file size quota (`defaultMaxFileBytes = 512 MB`, user configurable) + free disk check (`available >= declaredSize * 1.1`, else `disk_full`).<br>3. Stream rejects bytes exceeding `declaredSize` (`413 Payload Too Large`).<br>4. Bounded I/O buffers (`256 KB` chunks, max `4 MB` buffered per target) + max concurrent files (`3`) + frame rate throttling (`drag_move` debounced). |
| **UI Freeze / Touch-Hijacking Overlay (Android Known Bug)** | `SYSTEM_ALERT_WINDOW` stays touchable after drag/error/disconnect, locking the entire phone screen until reboot. | Window defaults to `FLAG_NOT_TOUCHABLE \| FLAG_NOT_FOCUSABLE`; overlay closes immediately on commit (`<= 500 ms`), never stays up during file transfers; single idempotent `teardownPortal(reason)` triggered from 10 exit paths + 1 Hz watchdog (`8s` drag stale, `3s` success, `2s` cancel) + notification `"Reset portal"` escape + uncaught exception teardown hook + orphan-touch escape fallback. |
| **Privilege / Clipboard Snooping** | Unwanted automatic file writes from compromised peer or continuous clipboard harvesting. | Per-device **`ask before accepting` vs `auto-accept`** toggle (`ask` default for newly added peers or non-owned devices). Clipboard text sharing is **OFF by default**, strictly text-only (`<= 32 KB`), requires explicit Send action or opt-in toggle, and never auto-executes URLs/scripts. |
| **Stale Device / Lost Phone Access** | Paired phone is lost or sold; old bearer/Ed25519 credential remains trusted on Mac/Windows. | One-click **Revoke / Forget** in Mac, Android, and Windows Settings immediately wipes stored peer keys/tokens, broadcasts `peer_revoked`, and closes active sockets. Backup disabled (`android:allowBackup="false"`). |

---

## 3. Honest Platform & Environment Limitations (No Pretending)

1. **Android Global Cross-App Drag & Drop**:
   - Only apps that opt into `View.startDragAndDrop(..., View.DRAG_FLAG_GLOBAL)` **and** `DRAG_FLAG_GLOBAL_URI_READ` work for Path A (drag directly out of third-party apps): **Files by Google**, **Samsung My Files**, and **Chrome** (dragged images/links) typically emit global drags, though background `ClipData` URI read permission can still be denied (`drag_uri_unreadable`) by OEM security patches once the source stops holding foreground focus.
   - **Google Photos** (main photo grid) and most OEM galleries (**Samsung Gallery** outside split-screen, **Xiaomi / Oppo / Vivo** galleries) **do NOT emit global OS drag events at all**.
   - **Mitigation**: Keep the 100% reliable built-in **Photos Grid**, **Camera & Send** capture button, **Android Share Sheet (`Send to Mac / SendWave`)**, and **Quick Settings Tile** alongside Diagnostics logging showing exact source drag failures.

2. **Android Real Cross-Window Backdrop Blur**:
   - Real cross-window backdrop blur (`Window.setBackgroundBlurRadius`) was introduced only in **Android 12 (API 31)** and additionally **depends on OEM GPU/WindowManager composer support** (`WindowManager.isCrossWindowBlurEnabled()` returns `false` on many mid-range MediaTek/Samsung OneUI Core/battery-saver configurations).
   - **Honest fallback**: On API 26–30, Battery Saver, or devices reporting `isCrossWindowBlurEnabled == false`, Mode 1 uses an Apple-tuned **translucent frosted white/pastel scrim + Canvas/AGSL haze** rather than real behind-window pixel blur.

3. **macOS System-Wide Drag Detection Permissions**:
   - Observing global mouse-drag events (`NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDragged, .leftMouseUp])`) paired with polling `NSPasteboard(name: .drag).changeCount` works **without Accessibility or Input Monitoring** ONLY for detecting mouse movement + reading dragged file URLs in standard Finder/app drags on current macOS — **WAIT / Honest caveat**: macOS Sequoia/Sonoma TCC can restrict global key/synthetic event monitoring, and some sandboxed Electron/browser drags do not populate `NSPasteboard.Name.drag` until leaving the source window or holding trackpad button cleanly. Furthermore, Mac edge trackpad multitouch gestures (`OpenMultitouchSupport`) already require **App Sandbox disabled** (incompatible with Mac App Store) and may prompt for **Input Monitoring** if Apple tightens HID access.
   - **Fix in Phase 3**: Detect failures cleanly and display a guided Settings card (plus Menu Bar / Finder Share / Drag-to-Chip dock fallback).

4. **Windows Firewall & SmartScreen Prompts**:
   - Listening on ephemeral or fixed LAN ports for mDNS (`UDP 5353`), WebSocket (`TCP`), and HTTPS chunk upload (`TCP`) triggers the **Windows Defender Firewall** prompt on public/private networks unless an inbound firewall rule is added on first run (elevated UAC prompt or per-app private-network prompt). Unblocked public-network profiles will silently drop incoming phone offers.
   - Ad-hoc or unsigned `.exe`/MSIX installers trigger **Microsoft Defender SmartScreen** warnings unless signed with an EV/trusted code-signing certificate.

5. **Guest / Client-Isolated / Enterprise Wi-Fi**:
   - Any Wi-Fi access point with **AP/Client Isolation**, multi-SSID VLAN separation, VPN kill-switches (`Block connections without VPN`), or blocked multicast UDP 5353 breaks LAN discovery and direct P2P TLS sockets. No local LAN tweak can bypass L2 router isolation; only Manual IP (if L3 routing is open), Hotspot/USB tethering, or a future zero-knowledge relay / Wi-Fi Direct phase solves isolated networks.

