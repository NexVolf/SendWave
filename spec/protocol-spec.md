# SendWave / EdgePortal Cross-Platform Protocol Specification (`v2`)

Status: **Phase 0 Specification (for review — no application code modified yet)**  
Applies to: **macOS** (Swift 6.2), **Android** (Kotlin / Jetpack Compose), **Windows** (Client v1+)

---

## 1. Design Principles & Wire Compatibility
1. **Versioned JSON + Binary Data Plane**: Control channel runs over TLS 1.3 WebSockets (`v = 2`, backwards-compatible negotiation with `v = 1` peers). Data channel streams encrypted binary chunks over dedicated TLS 1.3 HTTP/WebSocket streams with byte-offset resumption.
2. **Forward Compatibility**: Every peer **MUST ignore unknown JSON keys** and **MUST ignore unknown message `type` values** (returning `.unknown(type, version)` rather than tearing down the session).
3. **Never Send Frames or Wall Clocks**: Animation sync messages transmit only quantized/normalized state `{transferId, targetId?, state, progress, y, phaseSeed, mode, fileCount}`. Receivers run local 60/120 Hz spring physics to smooth `<= 50 ms` network bursts invisibly.
4. **Overlay vs. Transfer Decoupling**: Portal/overlay UI ALWAYS closes on commit (`<= 500 ms`) or cancel (`<= 2000 ms`). File transfer progress continues exclusively in notifications / Island pill.

---

## 2. Device Identity, Keys & Capabilities

Each installation provisions and persists (once at first launch):
- `deviceId`: RFC 4122 UUIDv4 stored in macOS Keychain (`App Support` fallback for ad-hoc dev), Android `EncryptedSharedPreferences`, Windows DPAPI Credential Locker.
- `ed25519Identity`: Ed25519 long-term signing keypair. Public key hex/base64url (`ed25519Pub`) identifies the device across IP changes.
- `x25519Static`: X25519 key-agreement keypair (used with ephemeral nonces for HKDF session/transfer keys).
- `name`: User-editable display name (default: host/device model name, sanitized max 48 chars).
- `platform`: `"mac" | "windows" | "android"`.
- `caps` object:
  ```json
  {
    "animationModes": ["proximity_bloom", "liquid_merge", "aurora_island"],
    "preferredMode": "proximity_bloom",
    "maxParallelTransfers": 3,
    "maxRefreshRateHz": 120,
    "protocolMin": 1,
    "protocolMax": 2,
    "resumableChunks": true,
    "clipboardSupported": true,
    "clipboardEnabled": false
  }
  ```

---

## 3. LAN Discovery & Mesh Topology

### 3.1 Bonjour / mDNS Service
- Service type: `_edgeportal._tcp` (preserved for seamless discovery with existing v1 installs).
- Service instance name: `<SanitizedDeviceName>-<ShortDeviceId>` (`SendWave`).
- Required TXT records (`<= 255 bytes` per key-value):
  - `v=2` (or `1,2`)
  - `id=<deviceId>`
  - `pf=mac|windows|android`
  - `ws=<wsTlsPort>`
  - `http=<httpsUploadPort>`
  - `apk=<plainHttpBootstrapPort>` (optional; Mac only when hosting installer/APK)
  - `ed=<first 16 hex chars of SHA-256(ed25519Pub)>`
- **Windows DNS-SD**: Use Windows `DnsServiceBrowse` / `DnsServiceRegister` (`windns.h`) with multicast UDP `5353` fallback when OS mDNS responder is blocked.

### 3.2 Peer-to-Peer Trusted Mesh
- Every device resolves mDNS records for any `id` in its local **Trust Store** and opens a **1:1 TLS 1.3 WebSocket** connection (deterministic tie-breaker so only the lexicographically smaller `deviceId` initiates the persistent socket, preventing duplicate half-open sockets while still accepting incoming fallback connects).
- Reconnect policy: exponential backoff `1s -> 2s -> 4s -> 8s -> 16s -> 30s` with `±25%` jitter; immediate wake attempt on `NWPathMonitor` / `ConnectivityManager` / `NetworkChange` LAN transition.
- Live peer states tracked locally: `online`, `offline`, `busy` (active upload/download slots saturated).

### 3.3 Guest / Isolated Wi-Fi Limitation & Roadmap
- **v1/v2 LAN Requirement**: Both devices MUST be reachable on the same L2/L3 subnet without AP Client Isolation (`AP Isolation`, enterprise VLAN ACLs, or guest Wi-Fi drop mDNS multicast and block peer-to-peer TCP).
- **Diagnostics behavior**: When mDNS fails or TCP handshake times out (`io_timeout`), UI explicitly surfaces `"Same-subnet LAN peer unreachable (check Wi-Fi client isolation / Firewall)"` and offers **Manual IP + Port entry**.
- **Deferred Options**: Optional Wi-Fi Direct (`WifiP2pManager` Android <-> Windows `WiFiDirectDevice`) or encrypted relay tunnel (zero-knowledge end-to-end encrypted relay using existing X25519 keys).

---

## 4. Pairing, Short Authentication String (SAS) & Trust Groups

### 4.1 Pairing Flow (QR or 6-Digit Code)
1. **Initiator / Host** displays QR (`sendwave://pair?v=2&ip=<ip>&ws=<wsPort>&http=<httpPort>&id=<deviceId>&ed=<ed25519PubB64>&fp=<tlsCertSha256>&code=<6digitOrSecret>`) and a short-lived 6-digit pairing code (10-minute TTL, constant-time compare, max 5 failed guesses -> 60s lockout).
2. **Joiner** connects over TLS 1.3 (pinning `fp`), submits `pair_request {v: 2, deviceId, name, platform, ed25519Pub, x25519Pub, code, signature}`.
3. **Key Confirmation & SAS Derivation**: Both sides compute:
   ```
   transcript = "SendWave-SAS-v2" || min(idA,idB) || max(idA,idB)
                || pubForMin || pubForMax || code
   sasDigits  = uint32(HKDF-SHA256(ikm: x25519Shared, info: transcript)[0..3]) % 1_000_000
   ```
   formatted as **`000-000`** (6 digits) rendered simultaneously on **both screens**.
4. **Mutual Approval**: Both users confirm the 6-digit SAS matches (`pair_confirm {accepted: true}`), store the peer's `ed25519Pub`, `x25519Pub`, and `tlsSpkiSha256`, and immediately transition to authenticated WebSocket `hello` / `hello_ack`.

### 4.2 Trust Groups (Explicit Non-Silent Transitivity)
- Suppose `A` trusts `B` and `B` trusts `C`. When `B` sees both `A` and `C` online, `B` MAY send `trust_intro {candidateId, candidateName, candidatePlatform, candidateEd25519Pub, introducedBy: B.deviceId}` to `A` and `C`.
- Neither `A` nor `C` **EVER** silently adds the peer. Instead, both `A` and `C` show an explicit prompt:
  `"<B.name> suggests trusting <Candidate.name>. Confirm SAS <000-000> to pair?"`
- Trust is saved only if **both** `A` and `C` tap **Approve**.

### 4.3 Revoke, Rename & Forget
- Any device can **Rename** a peer locally (synced only if permitted or local override) or **Revoke / Forget**:
  - Sends best-effort `peer_revoked {deviceId, reason: "user_revoked"}` before closing socket.
  - Deletes peer public keys & bearer tokens from local Trust Store immediately; any future connection with that key is rejected with `unauthorized`.

---

## 5. Control Plane Messages (JSON over TLS 1.3 WebSocket)

Every message uses flat JSON (compatible with v1) with `"v": 2` and `"type"`:

| Message `type` | Direction | Required Fields | Optional Fields | Purpose & Behavior |
|---|---|---|---|---|
| `hello` | Client -> Peer | `deviceId`, `name`, `platform`, `protocol`, `caps` | `ed25519Pub`, `token`, `nonce`, `authSig` | Mutual authentication & capability negotiation. (`authSig` signs `nonce + deviceId` for Ed25519 auth; `token` supported for v1 peers). |
| `hello_ack` | Peer -> Client | `accepted`, `deviceId`, `httpPort`, `protocol` | `name`, `platform`, `ed25519Pub`, `caps`, `deviceToken`, `reason`, `apk`, `winInstaller`, `challengeNonce` | Confirms trust, advertises upload port & hosted installer/APK metadata. |
| `peers_snapshot` | Mesh sync | `senderId`, `peers[]` (`{deviceId, name, platform, status, caps, edgePlacement, logicalClock}`) | `batteryPct` | Full trusted-peer state snapshot sent upon session establishment. |
| `peer_update` | Mesh sync | `deviceId`, `status` (`online\|offline\|busy`), `logicalClock` | `name`, `platform`, `caps`, `batteryPct`, `edgePlacement` | Delta update when a peer comes online, renames, changes battery, or saturates transfer slots. |
| `share_offer` | Sender -> Target(s) | `transferId`, `senderId`, `targets[]`, `files[]` (`{id, name, size, mime}`) | `thumbnail`, `sha256Hint`, `animMode`, `clipboardText` | Pre-declares files + sanitized names + fan-out targets before streaming bytes. |
| `offer_accept` | Target -> Sender | `transferId`, `deviceId`, `acceptedFileIds[]` | `resumeOffsets` (`map<fileId, int64>`), `saveMode` | Target grants upload readiness (respecting per-device ask vs auto-accept) and reports any resumable offsets. |
| `offer_decline` | Target -> Sender | `transferId`, `deviceId`, `code` | `message` | Target explicitly declined or policy-rejected the offer (`offer_declined`, `file_too_large`). |
| `portal_open` | Sender -> Target | `transferId`, `side` (`left\|right\|top`), `y`, `targetId` | `phaseSeed`, `mode`, `fileCount` | Triggers receiver portal reveal on assigned arrangement edge. |
| `drag_move` | Sender -> Target | `transferId`, `progress` (`0..1`), `y` (`0..1`) | `targetId`, `phaseSeed`, `mode` | Throttled progress/anchor updates while user drags or hovers over device chip. |
| `portal_close` | Either | `transferId` | `reason`, `targetId` | Idempotent portal dismissal; triggers receiver smooth collapse & teardown. |
| `chunk_ack` | Target -> Sender | `transferId`, `fileId`, `deviceId`, `ackedOffset` | `windowBytes` | Sliding-window backpressure + persistent checkpoint acknowledgment for resume. |
| `transfer_progress` | Target -> Sender | `transferId`, `deviceId`, `percent` (`0..100`), `bytesPerSec` | `fileId`, `bytesTransferred`, `totalBytes` | Per-target transfer progress synced to sender + history model. |
| `transfer_done` | Target -> Sender | `transferId`, `deviceId`, `path`, `sha256` | `fileId`, `savedGalleryUri` | Sent ONLY after full file write, SHA-256 verification, and atomic `.part` rename. |
| `transfer_error` | Either | `transferId`, `deviceId`, `code` | `fileId`, `message`, `retryable` | Per-target terminal/retryable error; MUST NOT fail sibling fan-out targets. |
| `history_event` | Mesh sync | `eventId`, `deviceId`, `logicalClock`, `wallTimeMs`, `transferId`, `senderId`, `targetIds[]`, `status` | `fileName`, `totalBytes`, `fileCount`, `direction` | Replicated transfer ledger (LWW on `(logicalClock, deviceId)` tie-breaker). |
| `settings_sync` | Mesh sync | `deviceId`, `logicalClock` | `preferredMode`, `maxFileBytes`, `arrangement`, `autoAcceptMap`, `clipboardEnabled` | Synchronizes user preferences & device arrangement across owned devices via LWW. |
| `error` | Either | `code`, `message` | `id`, `transferId` | Protocol/session-level error diagnostic. |

*Legacy v1 Compatibility*: `drag_start`, `drag_cancel`, `drag_drop`, `anim_sync`, `apk_update` remain supported by the codec and mapped cleanly into `share_offer` / `portal_close` / `transfer_done` pipelines when talking to `v = 1` peers.

---

## 6. Data Plane: Chunked Streaming, Encryption, Resume & Fan-Out

### 6.1 Transport & Chunk Framing
- HTTPS `PUT /v2/upload` (TLS 1.3 with pinned cert) or multiplexed WebSocket binary stream authenticated by `transferId` + per-transfer session token.
- Query / Headers:
  - `X-Portal-Transfer-Id`, `X-Portal-File-Id`, `X-Portal-Offset` (resume start byte), `X-Portal-Filename`, `Content-Length`.
- Chunk frame binary layout (each chunk decrypted & authenticated before writing):
  - `[4B magic "SWC2"] [8B offset uint64-BE] [4B cipherLen uint32-BE] [12B IV/nonce] [cipherLen bytes AEAD ciphertext (256 KB max plaintext chunk + 16B GCM tag)]`
- **Per-Transfer Content Key**: Derived via HKDF-SHA256 from X25519 ECDH shared key + `transferId` + `nonceA` + `nonceB`, adding defense-in-depth over TLS 1.3 transport encryption. AEAD AAD binds `transferId || fileId || offset`.

### 6.2 Multi-Target Fan-Out Engine
- Source reads each `256 KB` plaintext chunk from disk **once** into a pooled buffer (`max 3 concurrent files` per share batch).
- For `N` accepted targets in `targets[]`:
  - Dispatches each chunk independently to target worker `i` (bounded per-target ring buffer `<= 16 chunks / 4 MB` backpressure).
  - Target `j` experiencing slow Wi-Fi or `io_timeout` pauses only target `j`; targets `k != j` finish and receive `transfer_done`.
  - Failed/offline targets transition to `PAUSED_RETRYABLE` / `QUEUED_OFFLINE` preserving `ackedOffset` for one-tap retry or automatic resume upon reconnect.

### 6.3 Resumption Rules
- Receiver writes incoming bytes sequentially into `<destDir>/.<uuid>.part` and checkpoints `(transferId, fileId, expectedSize, runningSha256State/offset)` periodically.
- On reconnect within 24 h (`transferId` + `fileId` match), receiver returns `ackedOffset` inside `offer_accept`. Sender seeks file descriptor to `ackedOffset` and streams remaining chunks.
- Final commit: once `bytesWritten == declaredSize`, receiver verifies full SHA-256 against sender checksum, closes `.part`, and atomically renames to sanitized `uniqueDestinationURL`. On mismatch -> deletes `.part` and emits `transfer_error(code = "checksum_mismatch")`.

### 6.4 Receive Folders & Gallery Indexing
- **macOS**: `~/Downloads/Portal/<SanitizedPeerName>/<FileName>` (or user-selected bookmark folder). Notification offers **Show in Finder** / **Open**.
- **Windows**: `%USERPROFILE%\Downloads\Portal\<SanitizedPeerName>\<FileName>`. Toast offers **Show in Explorer** / **Open**.
- **Android**:
  - Documents/archives/APKs -> `MediaStore.Downloads` (`RELATIVE_PATH = "Download/Portal/<SenderName>"`).
  - Images (`image/*`) & Videos (`video/*`) -> `MediaStore.Images.Media` / `MediaStore.Video.Media` (`RELATIVE_PATH = "Pictures/SendWave/<SenderName>"` / `"Movies/SendWave/<SenderName>"`, falling back cleanly on `< API 29`), guaranteeing immediate visibility in Gallery apps with zero `WRITE_EXTERNAL_STORAGE` hacks on API 29+. Notification offers **Open** & **Share**.

---

## 7. State Machines

### 7.1 Sender Drag / Picker & Portal Overlay State Machine
```mermaid
stateDiagram-v2
    [*] --> IDLE
    IDLE --> PICKING_OR_DRAGGING : DragStarted / LongPress / FilePicked
    PICKING_OR_DRAGGING --> ANTICIPATION : Pointer enters near-edge band OR hovers target chip
    ANTICIPATION --> PORTAL_OPEN : Enters commit threshold / chip selected
    PORTAL_OPEN --> PICKING_OR_DRAGGING : Moves back away from edge (interruptible retarget)
    PORTAL_OPEN --> COMMITTING : Drop inside zone / Confirm Send
    PORTAL_OPEN --> CANCELLING : Drop outside / Esc / Back / Background
    PICKING_OR_DRAGGING --> CANCELLING : Cancel / ActionDragEnded(false)
    COMMITTING --> SUCCESS : Portal close flash complete (<=500ms overlay cap)
    SUCCESS --> IDLE : teardownPortal("commit_settled") (transfers continue in notif/pill)
    CANCELLING --> IDLE : teardownPortal("cancelled")
    PICKING_OR_DRAGGING --> IDLE : Watchdog 8s no drag events -> teardownPortal
    COMMITTING --> IDLE : Watchdog 500ms -> teardownPortal
    SUCCESS --> IDLE : Watchdog 3s -> teardownPortal
```

Hard invariants (Android & cross-platform):
- Overlay window stays `FLAG_NOT_TOUCHABLE | FLAG_NOT_FOCUSABLE` whenever `IDLE` or after `COMMITTING` finishes (`<= 500 ms`).
- **Single idempotent `teardownPortal(reason)`** cancels coroutines, stops animations, releases `ParcelFileDescriptor` + `DragAndDropPermissions`, removes view in `try/catch`, and resets `IDLE` — triggered by drop, drag end, cancel, transfer start/error, WebSocket drop, `onPause`/`onTrimMemory`/`onDestroy`, notification **Reset portal**, global uncaught exception hook, and 1 Hz watchdog.

### 7.2 Receiver HUD State Machine
```mermaid
stateDiagram-v2
    [*] --> idle
    idle --> anticipation : portal_open / edge hover
    anticipation --> opening : progress > 0.05
    opening --> active : opening spring settles
    active --> emerging : progress > 0.35 (card slides in)
    emerging --> commit : drag_drop / offer finish flash
    active --> cancel : drag_cancel / portal_close / 5s inactivity watchdog
    emerging --> cancel : drag_cancel / portal_close / 5s inactivity watchdog
    commit --> success : collapse flash -> checkmark (~0.40s)
    success --> idle : auto-hide <=3s
    cancel --> idle : spring settle <=0.4s
```

### 7.3 Per-Target Transfer State Machine (`TargetTransferState`)
```mermaid
stateDiagram-v2
    [*] --> QUEUED_OFFLINE : target offline & queue enabled
    [*] --> OFFERED : target online -> share_offer sent
    QUEUED_OFFLINE --> OFFERED : peer reconnects (hello_ack)
    OFFERED --> ACCEPTED : offer_accept (with resumeOffsets)
    OFFERED --> DECLINED : offer_decline
    OFFERED --> FAILED : 15s offer timeout
    ACCEPTED --> STREAMING : chunks flowing
    STREAMING --> PAUSED_RETRYABLE : Wi-Fi loss / io_timeout (part retained)
    PAUSED_RETRYABLE --> STREAMING : reconnect -> resume from ackedOffset
    STREAMING --> VERIFYING : all bytes sent -> SHA-256 verify
    VERIFYING --> DONE : checksum matches -> atomic rename -> transfer_done
    VERIFYING --> FAILED : checksum_mismatch
    OFFERED --> CANCELLED : user cancel
    STREAMING --> CANCELLED : user cancel
    PAUSED_RETRYABLE --> CANCELLED : user cancel / 24h TTL
```

### 7.4 Peer Connection & Pairing State Machine
```mermaid
stateDiagram-v2
    [*] --> UNPAIRED
    UNPAIRED --> PAIRING_SAS : QR / 6-digit code validated
    PAIRING_SAS --> CONNECTED : mutual SAS confirm -> Ed25519/X25519 keys stored
    PAIRING_SAS --> UNPAIRED : sas_rejected / pairing_expired
    CONNECTED --> BACKOFF_RECONNECT : WebSocket close / network change
    BACKOFF_RECONNECT --> CONNECTED : exponential backoff + jitter reconnect succeeds
    CONNECTED --> REVOKED : local revoke / peer_revoked / unauthorized
    BACKOFF_RECONNECT --> REVOKED : user forget/revoke
    REVOKED --> UNPAIRED : keys cleared
```

---

## 8. Canonical Error Codes

| Code | Layer | Retryable | Trigger & Prescribed Handling |
|---|---|---|---|
| `unauthorized` | Auth | No | Missing/invalid bearer token or failed Ed25519 `authSig`. Close socket; mark peer revoked/needs re-pair. |
| `bad_signature` | Auth / Crypto | No | `authSig` or AEAD chunk GCM tag failed verification. Reject chunk/session; delete `.part`; alert user. |
| `pairing_expired` | Pairing | Yes | QR secret or 6-digit code expired (>10m) or exceeded 5 attempts lock. Refresh code and retry. |
| `sas_rejected` | Pairing | No | User indicated 6-digit SAS mismatch. Abort immediately; never store keys; warn possible MITM. |
| `peer_revoked` | Auth | No | Explicit revoke from user on either peer. Erase peer credentials & disconnect. |
| `unsupported_version` | Control | No | Wire `v` outside `[protocolMin, protocolMax]`. Surface update prompt. |
| `bad_message` | Control | No | Unparseable JSON or missing required field (unknown fields/types MUST NOT trigger this). |
| `file_too_large` | Transfer | No | File exceeds receiver `maxFileBytes` (default 512 MB, configurable up to 4 GB). Reject pre-stream with reason. |
| `invalid_filename` | Transfer | No | Empty or un-sanitizable name (`..`, path injection rejected if sanitization fails). Fallback or reject safely. |
| `disk_full` | Transfer | Retryable | Insufficient free storage on receiver (`available < size * 1.1`). Abort offer / pause cleanly. |
| `checksum_mismatch` | Data Plane | Yes | Final SHA-256 differs from sender digest. Discard `.part`, report retryable failure. |
| `io_timeout` | Transport | Yes | `withTimeout` hit on read/write (connect `5s`, frame/chunk `15s`, offer `15s`). Enter `PAUSED_RETRYABLE`. |
| `peer_offline` | Routing | Yes | Target not connected at send time. Offer "Queue until online" or cancel target cleanly. |
| `offer_declined` | Control | No | Receiver tapped Decline when prompt mode enabled. Mark target declined. |
| `cancelled` | Control/Data | No | Sender or receiver tapped Cancel; delete partial unless paused cleanly. |
| `transfer_limit_exceeded` | Rate Limit | Yes | Peer exceeded concurrent files (`maxParallelTransfers`) or `share_offer` flood guard. Backoff & retry. |
| `overlay_watchdog_timeout` | Safety | Recoverable | Stale drag (`8s`), stuck commit (`500ms`), stuck success (`3s`), stuck cancel (`2s`). Force `teardownPortal()`. |
| `drag_uri_unreadable` | Android OS | No | Source app omitted `DRAG_FLAG_GLOBAL_URI_READ` or revoked `ContentProvider` grant. Instruct user to use built-in Photos/Camera/Share sheet. |
| `capability_downgrade` | Animation | Automatic | Frame time > `8.0 ms` for `2.0 s` in Mode 2; auto-downgrade to Mode 1 (`proximity_bloom`). |

---

## 9. Multi-Device Arrangement & Fan-Out UX Specification
- **Spatial Arrangement Model**: Each Mac/Windows workstation stores an arrangement table `{deviceId -> {edge: left|right|top, slotOrder: int, normalizedYBand: [min, max]}}`. Multiple devices placed on the same edge partition the screen edge height equally (`slot 0` top band, `slot 1` middle band, etc.), updating `portal_open.y` relative to that slot.
- **Share-Time Device Picker Dock**:
  - Glass chip bar shows trusted peers (`icon, deviceName, platform, online dot, battery%`).
  - Tap selects single target; tap multiple chips toggles multi-select; shortcuts **`Select All Online`** & **`All Trusted (Queue Offline)`** persist last selection IDs in local preferences.
  - Dragging a file over the picker highlights the hovered chip and live-opens **only that target's remote portal**; dropping onto confirmed multi-selection triggers concurrent fan-out with per-target portal HUD + combined progress chip (`"2/3 complete · 1 retrying"`).

---

## 10. Phase 0 Review & Conformance Verification Plan
Since **Phase 0 intentionally contains zero code changes**, review verification consists of:
1. Validating [spec/anim-spec.json](file:///Users/silenx/Downloads/EdgeBar-main/spec/anim-spec.json) parses cleanly as valid JSON and preserves all existing v1 test constants (`paletteHex`, `rotationPeriodSeconds`, `opening` spring, `syncFields`).
2. Confirming existing Mac & Android test suites remain completely untouched and passing.
3. User review sign-off on wire schemas, crypto/SAS flow, error codes, and honest platform limitations before starting **Phase 1**.

