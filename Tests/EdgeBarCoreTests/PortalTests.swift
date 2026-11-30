import CoreGraphics
import CryptoKit
import Foundation
import Testing
@testable import EdgeBarCore

@Suite("PortalProtocolAndMath")
struct PortalTests {
    @Test("Round-trips all protocol messages and ignores unknown fields")
    func protocolRoundTripAndUnknownFields() throws {
        let messages: [PortalMessage] = [
            .hello(PortalHelloPayload(deviceName: "Pixel 9", token: "secret-123", appVersion: "0.5.1", versionCode: 9)),
            .helloAck(PortalHelloAckPayload(
                accepted: true,
                deviceId: "dev-1",
                deviceToken: "tok-99",
                httpPort: 54321,
                apk: PortalAPKInfoPayload(
                    versionCode: 9,
                    versionName: "0.5.1",
                    sizeBytes: 1234,
                    sha256: "abc123",
                    appVersion: "0.5.1",
                    downloadURL: "http://192.168.1.2:51723/"
                )
            )),
            .apkUpdate(PortalAPKInfoPayload(
                versionCode: 9,
                versionName: "0.5.1",
                sizeBytes: 1234,
                sha256: "abc123",
                appVersion: "0.5.1",
                downloadURL: "http://192.168.1.2:51723/"
            )),
            .dragStart(PortalDragStartPayload(id: "d1", name: "photo.jpg", size: 2048, mime: "image/jpeg", thumbnail: "AQID")),
            .portalOpen(PortalOpenPayload(id: "d1", side: .left, y: 0.42)),
            .dragMove(PortalDragMovePayload(id: "d1", progress: 0.68, y: 0.45)),
            .dragCancel(PortalIDPayload(id: "d1")),
            .portalClose(PortalIDPayload(id: "d1")),
            .dragDrop(PortalIDPayload(id: "d1")),
            .transferProgress(PortalTransferProgressPayload(id: "d1", percent: 75)),
            .transferDone(PortalTransferDonePayload(id: "d1", path: "~/Downloads/Portal/photo.jpg")),
            .animSync(PortalSyncSnapshot(state: .emerging, progress: 0.64, y: 0.38, gradientPhaseSeed: 1.25)),
            .error(PortalErrorPayload(id: "d1", code: "file_too_large", message: "Too big"))
        ]

        for msg in messages {
            let encoded = try PortalCodec.encode(msg)
            let decoded = try PortalCodec.decode(from: encoded)
            #expect(decoded == msg)
        }

        // Unknown fields inside known message should be ignored.
        let jsonWithExtras = """
        {"v": 1, "type": "drag_move", "id": "d2", "progress": 0.5, "y": 0.25, "extraField": "ignored", "nested": {"x": 1}}
        """.data(using: .utf8)!
        let decodedMove = try PortalCodec.decode(from: jsonWithExtras)
        #expect(decodedMove == .dragMove(PortalDragMovePayload(id: "d2", progress: 0.5, y: 0.25)))

        // Unknown message type returns .unknown instead of throwing.
        let unknownType = """
        {"v": 1, "type": "future_ping", "foo": 42}
        """.data(using: .utf8)!
        #expect(try PortalCodec.decode(from: unknownType) == .unknown(type: "future_ping", version: 1))
    }

    @Test("Rejects unsupported protocol versions and missing fields")
    func protocolErrors() {
        let futureVersion = #"{"v": 99, "type": "hello", "deviceName": "X", "token": "Y"}"#.data(using: .utf8)!
        #expect(throws: PortalProtocolError.unsupportedVersion(99)) {
            _ = try PortalCodec.decode(from: futureVersion)
        }

        let missingType = #"{"v": 1, "id": "1"}"#.data(using: .utf8)!
        #expect(throws: PortalProtocolError.missingType) {
            _ = try PortalCodec.decode(from: missingType)
        }
    }

    @Test("Sanitizes filenames, checks size limits, and resolves collisions")
    func fileSecurityAndCollisions() {
        #expect(PortalFileSecurity.sanitizeFileName("../../etc/passwd") == "passwd")
        #expect(PortalFileSecurity.sanitizeFileName("C:\\Users\\test\\..\\secret.pdf") == "secret.pdf")
        #expect(PortalFileSecurity.sanitizeFileName("...hidden.png") == "hidden.png")
        #expect(PortalFileSecurity.sanitizeFileName("   ") == "portal_file")

        #expect(PortalFileSecurity.isAllowedFileSize(1024, maxBytes: 2048))
        #expect(!PortalFileSecurity.isAllowedFileSize(-1, maxBytes: 2048))
        #expect(!PortalFileSecurity.isAllowedFileSize(4096, maxBytes: 2048))

        let dir = URL(fileURLWithPath: "/tmp/PortalTest", isDirectory: true)
        let taken = Set(["photo.jpg", "photo (2).jpg"])
        let resolved = PortalFileSecurity.uniqueDestinationURL(in: dir, sanitizedName: "photo.jpg") { url in
            taken.contains(url.lastPathComponent)
        }
        #expect(resolved.lastPathComponent == "photo (3).jpg")
    }

    @Test("Computes scale, slide offsets, anchor centers, and smoother interpolation")
    func progressMathAndSmoothing() {
        #expect(PortalProgressMath.cardScale(progress: 0, committed: false) == 0.30)
        #expect(abs(PortalProgressMath.cardScale(progress: 0.5, committed: false) - 0.65) < 0.0001)
        #expect(PortalProgressMath.cardScale(progress: 1.5, committed: false) == 1.0)
        #expect(PortalProgressMath.cardScale(progress: -0.2, committed: true) == 1.0)

        let leftOffset = PortalProgressMath.cardSlideOffset(progress: 0.5, edge: .left, committed: false, maxTravel: 100)
        let rightOffset = PortalProgressMath.cardSlideOffset(progress: 0.5, edge: .right, committed: false, maxTravel: 100)
        let topOffset = PortalProgressMath.cardSlideOffset(progress: 0.5, edge: .top, committed: false, maxTravel: 100)
        #expect(leftOffset == CGSize(width: 50, height: 0))
        #expect(rightOffset == CGSize(width: -50, height: 0))
        #expect(topOffset == CGSize(width: 0, height: 50))

        let center = PortalProgressMath.portalCenter(
            in: CGSize(width: 360, height: 900),
            edge: .left,
            normalizedPosition: 0.5,
            ringSpan: 220
        )
        #expect(center.x == 0)
        #expect(center.y == 450)

        #expect(PortalProgressMath.transferPercent(bytesReceived: 75, totalBytes: 100) == 75)

        // Smoothing should approach target smoothly across 16ms frames and settle cleanly.
        var smoother = PortalSmoother(initialProgress: 0, initialY: 0.2)
        smoother.setTargets(progress: 1.0, y: 0.8)
        for _ in 0..<4 {
            smoother.step(dt: 0.016)
        }
        #expect(smoother.currentProgress > 0.5 && smoother.currentProgress < 1.0)
        #expect(smoother.currentY > 0.4 && smoother.currentY < 0.8)

        for _ in 0..<60 {
            smoother.step(dt: 0.016)
        }
        #expect(smoother.currentProgress == 1.0)
        #expect(smoother.currentY == 0.8)
    }

    @Test("Loads shared animation spec with required Apple Intelligence palette and spring params")
    func animationSpecIntegrity() {
        let spec = EdgePortalAnimationSpec.shared
        #expect(spec.paletteHex == ["#FF6778", "#FFBA71", "#BC82F3", "#8D99FF", "#F5B9EA"])
        #expect(spec.paletteColors.count == 5)
        #expect(spec.rotationPeriodSeconds == 6.0)
        #expect(spec.geometry.glowLayers.count == 3)
        #expect(abs(spec.geometry.breathing.amplitude - 0.08) < 0.0001)
        #expect(abs(spec.geometry.innerStrokeWhiteOpacity - 0.30) < 0.0001)
        #expect(abs(spec.springs.opening.response - 0.45) < 0.0001)
        #expect(abs(spec.springs.opening.damping - 0.72) < 0.0001)
        #expect(spec.states == PortalAnimationState.allCases.map(\.rawValue))
        #expect(spec.syncFields == ["state", "progress", "y", "gradientPhaseSeed"])
    }

    @Test("Spring scalar provides critically damped smoothing and continuous mid-flight retargeting")
    func springPhysicsAndRetargeting() {
        // 1. Critically damped Y smoothing across 50 ms jittered bursts stays monotonic without overshoot.
        var ySpring = PortalSpringScalar(value: 0.2, response: 0.20, dampingRatio: 1.0)
        ySpring.retarget(0.8)
        var maxSeen = 0.2
        for _ in 0..<96 {
            ySpring.step(dt: 1.0 / 120.0)
            #expect(ySpring.value >= 0.2 - 1e-6)
            #expect(ySpring.value <= 0.805)
            maxSeen = max(maxSeen, ySpring.value)
        }
        #expect(abs(ySpring.value - 0.8) < 0.002)
        #expect(maxSeen <= 0.802)

        // 2. Underdamped spring retargeted mid-flight never teleports position or velocity.
        var ringSpring = PortalSpringScalar(value: 0.40, response: 0.45, dampingRatio: 0.72)
        ringSpring.retarget(1.05)
        for _ in 0..<18 {
            ringSpring.step(dt: 1.0 / 120.0)
        }
        let midValue = ringSpring.value
        let midVelocity = ringSpring.velocity
        #expect(midValue > 0.55 && midValue < 1.05)
        #expect(midVelocity > 0.1)

        // Interrupt toward 0 mid-flight (simulate sudden cancel)
        ringSpring.retarget(0.0, response: 0.36, dampingRatio: 0.88)
        #expect(ringSpring.value == midValue)
        #expect(ringSpring.velocity == midVelocity)
        for _ in 0..<140 {
            ringSpring.step(dt: 1.0 / 120.0)
        }
        #expect(ringSpring.value < 0.01)
    }

    @Test("Portal state machine drives all states, overshoot/collapse flash, and reversible cancel")
    func stateMachineFullLifecycleAndReversal() {
        var machine = PortalAnimationStateMachine(edge: .right, gradientPhaseSeed: 0.5)
        #expect(machine.state == .idle)
        #expect(!machine.renderFrame().isVisible)

        // Anticipation (~150ms pulse)
        machine.transition(to: .anticipation, y: 0.35)
        for _ in 0..<10 { machine.step(dt: 1.0 / 120.0) }
        let antFrame = machine.renderFrame()
        #expect(antFrame.isVisible)
        #expect(antFrame.anticipationLineAmount > 0.35)

        // Opening (0.4 -> 1.05 -> 1.0 with spring(0.45, 0.72))
        machine.transition(to: .opening, y: 0.35)
        var peakScale = 0.0
        for _ in 0..<90 {
            machine.step(dt: 1.0 / 120.0)
            peakScale = max(peakScale, machine.renderFrame().ringScale)
        }
        #expect(peakScale >= 1.015)
        #expect(abs(machine.renderFrame().ringScale - 1.0) < 0.04)

        // Emerging with 50 ms quantized steps interpolates smoothly without jumps
        machine.transition(to: .emerging, progress: 0.65, y: 0.62)
        var prevProgress = machine.renderFrame().progress
        for tick in 0..<60 {
            if tick % 6 == 0 {
                let targetP = min(1.0, 0.65 + Double(tick) * 0.005)
                machine.transition(to: .emerging, progress: targetP, y: 0.62)
            }
            machine.step(dt: 1.0 / 120.0)
            let curProgress = machine.renderFrame().progress
            #expect(abs(curProgress - prevProgress) < 0.08)
            prevProgress = curProgress
        }
        let emergingFrame = machine.renderFrame()
        #expect(emergingFrame.cardScale > 0.85)
        #expect(abs(emergingFrame.normalizedY - 0.62) < 0.03)

        // Commit pulse -> 1.08 ring + slight card overshoot
        machine.transition(to: .commit)
        var commitRingPeak = 0.0
        var commitCardPeak = 0.0
        for _ in 0..<50 {
            machine.step(dt: 1.0 / 120.0)
            let f = machine.renderFrame()
            commitRingPeak = max(commitRingPeak, f.ringScale)
            commitCardPeak = max(commitCardPeak, f.cardScale)
        }
        #expect(commitRingPeak > 1.02)
        #expect(commitCardPeak > 1.01)

        // Success checkmark (~0.4s) + collapse flash (~0.35s)
        machine.transition(to: .success, autoDismissOnSuccess: true)
        var flashPeak = 0.0
        for _ in 0..<60 {
            machine.step(dt: 1.0 / 120.0)
            flashPeak = max(flashPeak, machine.renderFrame().successFlash)
        }
        #expect(flashPeak > 0.45)
        #expect(machine.renderFrame().checkmarkProgress > 0.85)
        #expect(machine.renderFrame().ringScale < 0.20)

        // Interruptible mid-flight cancel -> reverse back to opening cleanly
        machine.transition(to: .opening, y: 0.5)
        for _ in 0..<24 { machine.step(dt: 1.0 / 120.0) }
        machine.transition(to: .emerging, progress: 0.5, y: 0.5)
        for _ in 0..<24 { machine.step(dt: 1.0 / 120.0) }
        machine.transition(to: .cancel)
        for _ in 0..<18 { machine.step(dt: 1.0 / 120.0) }
        let midCancelRing = machine.renderFrame().ringScale
        #expect(midCancelRing > 0.1 && midCancelRing < 0.95)
        // Re-open right out of cancel without snapping to 0
        machine.transition(to: .opening, y: 0.5)
        #expect(abs(machine.renderFrame().ringScale - midCancelRing) < 0.05)

        // Accessibility: Reduce Motion disables breathing modulation and card perspective tilt
        machine.reduceMotion = true
        machine.reduceTransparency = true
        machine.transition(to: .emerging, progress: 0.5, y: 0.5)
        for _ in 0..<30 { machine.step(dt: 1.0 / 120.0) }
        let a11yFrame = machine.renderFrame()
        #expect(abs(a11yFrame.breathingMultiplier - 1.0) < 0.0001)
        #expect(a11yFrame.cardTiltDegrees == 0)
        #expect(a11yFrame.reduceTransparency)
    }

    @Test("Mac inactivity watchdog auto-hides overlay after 5 seconds without remote messages")
    func macInactivityWatchdog() {
        var watchdog = PortalInactivityWatchdog(timeoutSeconds: 5.0)
        watchdog.beginRemoteSession(at: 100.0)
        #expect(!watchdog.shouldHideForInactivity(state: .emerging, now: 104.5))

        watchdog.recordActivity(at: 104.5)
        #expect(!watchdog.shouldHideForInactivity(state: .emerging, now: 109.0))
        #expect(watchdog.shouldHideForInactivity(state: .emerging, now: 109.6))

        watchdog.clear()
        #expect(!watchdog.shouldHideForInactivity(state: .emerging, now: 200.0))
    }

    @Test("Mode capability gating and 2-second frame budget auto-downgrade")
    func animationModeCapabilitiesAndBudgetDowngrade() throws {
        #expect(
            PortalCapabilityPolicy.resolvedMode(
                requested: .liquidMerge,
                metalSupported: true,
                is120Hz: true,
                batterySaver: false
            ) == .liquidMerge
        )
        #expect(
            PortalCapabilityPolicy.resolvedMode(
                requested: .liquidMerge,
                metalSupported: true,
                is120Hz: true,
                batterySaver: true
            ) == .auroraIsland
        )
        #expect(
            PortalCapabilityPolicy.resolvedMode(
                requested: .liquidMerge,
                metalSupported: false
            ) == .auroraIsland
        )

        var monitor = PortalFrameBudgetMonitor(budgetMs: 8.0, sustainedWindowSeconds: 2.0)
        // Brief spikes under 2 seconds must not downgrade.
        for _ in 0..<8 {
            let triggered = monitor.recordFrame(durationMs: 10.2, frameDtSeconds: 0.1)
            #expect(!triggered)
        }
        // Sustained overrun past 2.0 seconds triggers Mode 2 -> Aurora fallback.
        for _ in 0..<15 {
            _ = monitor.recordFrame(durationMs: 10.5, frameDtSeconds: 0.1)
        }
        #expect(monitor.didTriggerDowngrade)
        #expect(
            PortalCapabilityPolicy.resolvedMode(
                requested: .liquidMerge,
                metalSupported: true,
                frameBudgetDowngraded: monitor.didTriggerDowngrade
            ) == .auroraIsland
        )
        // Legacy "proximity_bloom" payloads decode safely to .auroraIsland.
        let legacyDecoded = try JSONDecoder().decode(PortalAnimationMode.self, from: Data("\"proximity_bloom\"".utf8))
        #expect(legacyDecoded == .auroraIsland)
    }

    @Test("Aurora Island morph spring interpolates smoothly and preserves sync v2 fields")
    func islandMorphAndV2Sync() throws {
        var machine = PortalAnimationStateMachine(mode: .auroraIsland, edge: .top, gradientPhaseSeed: 0.9)
        machine.fileCount = 4
        machine.deviceLabel = "Windows Desktop"
        machine.transition(to: .commit)
        for _ in 0..<40 {
            machine.step(dt: 1.0 / 120.0)
        }
        let frame = machine.renderFrame()
        #expect(frame.mode == .auroraIsland)
        #expect(frame.fileCount == 4)
        #expect(frame.islandMorphProgress > 0.7)

        let snap = machine.syncSnapshot()
        let encoded = try PortalCodec.encode(.animSync(snap))
        let decoded = try PortalCodec.decode(from: encoded)
        guard case .animSync(let back) = decoded else {
            Issue.record("Expected animSync")
            return
        }
        #expect(back.mode == .auroraIsland)
        #expect(back.fileCount == 4)
    }

    @Test("SAS derivation matches across peers and SWC2 AEAD detects tampering")
    func cryptoSasChunkEnvelopeAndLwwLedger() throws {
        let aX = Curve25519.KeyAgreement.PrivateKey()
        let bX = Curve25519.KeyAgreement.PrivateKey()
        let aSign = Curve25519.Signing.PrivateKey()
        let bSign = Curve25519.Signing.PrivateKey()

        let sharedAB = try aX.sharedSecretFromKeyAgreement(with: bX.publicKey).withUnsafeBytes { Data($0) }
        let sharedBA = try bX.sharedSecretFromKeyAgreement(with: aX.publicKey).withUnsafeBytes { Data($0) }
        #expect(sharedAB == sharedBA)

        let sasA = PortalIdentityCrypto.derive6DigitSAS(
            sharedSecret: sharedAB,
            idA: "dev-a",
            idB: "dev-b",
            pubA: aSign.publicKey.rawRepresentation,
            pubB: bSign.publicKey.rawRepresentation,
            code: "482910"
        )
        let sasB = PortalIdentityCrypto.derive6DigitSAS(
            sharedSecret: sharedBA,
            idA: "dev-b",
            idB: "dev-a",
            pubA: bSign.publicKey.rawRepresentation,
            pubB: aSign.publicKey.rawRepresentation,
            code: "482910"
        )
        #expect(sasA == sasB)
        #expect(sasA.contains("-"))

        // Ed25519 auth challenge sign & verify
        let sig = try PortalIdentityCrypto.signChallenge(
            privateKeyRaw: aSign.rawRepresentation,
            nonce: "nonce-1",
            senderId: "dev-a",
            peerId: "dev-b"
        )
        #expect(
            PortalIdentityCrypto.verifyChallenge(
                publicKeyB64: aSign.publicKey.rawRepresentation.base64EncodedString(),
                signatureB64: sig,
                nonce: "nonce-1",
                senderId: "dev-a",
                peerId: "dev-b"
            )
        )

        // Chunk AEAD SWC2 round-trip + tamper rejection
        let transferKey = PortalChunkEnvelope.deriveTransferKey(
            sharedSecret: sharedAB,
            transferId: "tf-9",
            nonceA: "na",
            nonceB: "nb"
        )
        let plaintext = Data(repeating: 0x5A, count: 4096)
        var frame = try PortalChunkEnvelope.sealChunk(
            plaintext: plaintext,
            key: transferKey,
            transferId: "tf-9",
            fileId: "f1",
            offset: 1024
        )
        let opened = try PortalChunkEnvelope.openChunk(frame, key: transferKey, transferId: "tf-9", fileId: "f1")
        #expect(opened.offset == 1024)
        #expect(opened.plaintext == plaintext)

        // Tamper ciphertext byte
        frame[frame.count - 20] ^= 0xFF
        #expect(throws: PortalChunkCryptoError.badSignature) {
            _ = try PortalChunkEnvelope.openChunk(frame, key: transferKey, transferId: "tf-9", fileId: "f1")
        }

        // LWW history ledger merges deterministically by (logicalClock, deviceId)
        var ledger = PortalHistoryLedger()
        let oldEv = PortalHistoryEventPayload(
            eventId: "ev-1",
            deviceId: "dev-a",
            logicalClock: 1,
            wallTimeMs: 1000,
            transferId: "tf-9",
            senderId: "dev-a",
            senderName: "Mac",
            targetIds: ["dev-b"],
            fileSummary: "clip.mp4",
            totalBytes: 5000,
            fileCount: 1,
            status: "streaming"
        )
        let newEv = PortalHistoryEventPayload(
            eventId: "ev-1",
            deviceId: "dev-a",
            logicalClock: 2,
            wallTimeMs: 1100,
            transferId: "tf-9",
            senderId: "dev-a",
            senderName: "Mac",
            targetIds: ["dev-b"],
            fileSummary: "clip.mp4",
            totalBytes: 5000,
            fileCount: 1,
            status: "done"
        )
        let mergedOldFirst = ledger.merge(oldEv)
        let mergedNew = ledger.merge(newEv)
        let mergedOldSecond = ledger.merge(oldEv)
        #expect(mergedOldFirst)
        #expect(mergedNew)
        #expect(!mergedOldSecond)
        #expect(ledger.events.first?.status == "done")
    }

    @Test("Protocol v2 multi-device messages round-trip across Codec")
    func protocolV2RoundTrip() throws {
        let msgs: [PortalMessage] = [
            .peersSnapshot(PortalPeersSnapshotPayload(
                senderId: "mac-1",
                peers: [
                    PortalPeerSummary(
                        deviceId: "android-1",
                        name: "Pixel",
                        platform: .android,
                        status: .online,
                        batteryPct: 84,
                        logicalClock: 5
                    )
                ]
            )),
            .shareOffer(PortalShareOfferPayload(
                transferId: "tf-1",
                senderId: "mac-1",
                senderName: "MacBook",
                targets: ["android-1", "win-1"],
                files: [PortalShareFileMeta(id: "f1", name: "video.mp4", size: 524_288_000, mime: "video/mp4")],
                animMode: .auroraIsland
            )),
            .offerAccept(PortalOfferAcceptPayload(
                transferId: "tf-1",
                deviceId: "android-1",
                acceptedFileIds: ["f1"],
                resumeOffsets: ["f1": 262_144]
            )),
            .chunkAck(PortalChunkAckPayload(transferId: "tf-1", fileId: "f1", deviceId: "android-1", ackedOffset: 524_288)),
            .transferError(PortalTransferErrorPayload(transferId: "tf-1", deviceId: "win-1", code: "io_timeout", message: "Lost Wi-Fi", retryable: true))
        ]
        for msg in msgs {
            let encoded = try PortalCodec.encode(msg, version: 2)
            let decoded = try PortalCodec.decode(from: encoded)
            #expect(decoded == msg)
        }
    }
}

