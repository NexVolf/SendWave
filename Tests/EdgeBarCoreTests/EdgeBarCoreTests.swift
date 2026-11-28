import Testing
@testable import EdgeBarCore

@Suite("EdgeBarCore")
struct EdgeBarCoreTests {
    @Test("Delta summary stays mathematically consistent with rounded percentages")
    func deltaSummaryConsistency() {
        let up = LevelDeltaSummary.compute(value: 0.456, startValue: 0.404)
        #expect(up.startPercent == 40)
        #expect(up.currentPercent == 46)
        #expect(up.deltaPercent == 6)

        let down = LevelDeltaSummary.compute(value: 0.25, startValue: 0.40)
        #expect(down.deltaPercent == -15)
    }

    @Test("Requires dwell and travel before adjusting, then applies sensitivity and fine precision")
    func edgeGestureLifecycle() {
        var engine = EdgeGestureEngine()
        let config = EdgeGestureConfig(edgeWidth: 0.04, sensitivity: 1.5)

        let t0 = engine.process(
            touches: [EdgeTouchSample(id: 1, x: 0.02, y: 0.40, isActive: true)],
            uptime: 1.00,
            config: config,
            readCurrentValue: { _ in 0.50 }
        )
        #expect(t0.action == .none)
        #expect(t0.telemetry.phase == .waitingThreshold)

        let t1 = engine.process(
            touches: [EdgeTouchSample(id: 1, x: 0.02, y: 0.44, isActive: true)],
            uptime: 1.05,
            config: config,
            readCurrentValue: { _ in 0.50 }
        )
        #expect(t1.action == .none)
        #expect(t1.telemetry.phase == .waitingThreshold)

        let t2 = engine.process(
            touches: [EdgeTouchSample(id: 1, x: 0.02, y: 0.44, isActive: true)],
            uptime: 1.12,
            config: config,
            readCurrentValue: { _ in 0.50 }
        )
        #expect(t2.action == .activated(side: .left, value: 0.50))

        let t3 = engine.process(
            touches: [EdgeTouchSample(id: 1, x: 0.02, y: 0.54, isActive: true)],
            uptime: 1.20,
            finePrecision: false,
            config: config,
            readCurrentValue: { _ in 0.50 }
        )
        if case .adjusted(let side, let value) = t3.action {
            #expect(side == .left)
            #expect(abs(value - 0.65) < 0.0001)
        } else {
            Issue.record("Expected adjusted action")
        }

        let t4 = engine.process(
            touches: [EdgeTouchSample(id: 1, x: 0.02, y: 0.62, isActive: true)],
            uptime: 1.25,
            finePrecision: true,
            config: config,
            readCurrentValue: { _ in 0.50 }
        )
        if case .adjusted(_, let value) = t4.action {
            #expect(abs(value - 0.68) < 0.0001)
        } else {
            Issue.record("Expected fine adjusted action")
        }
    }

    @Test("Rejects multi-touch and detects intentional double-tap on edge")
    func multiTouchAndDoubleTap() {
        var engine = EdgeGestureEngine()
        let config = EdgeGestureConfig(edgeWidth: 0.04, doubleTapMuteEnabled: true)

        let multi = engine.process(
            touches: [
                EdgeTouchSample(id: 1, x: 0.98, y: 0.5, isActive: true),
                EdgeTouchSample(id: 2, x: 0.50, y: 0.5, isActive: true)
            ],
            uptime: 2.0,
            config: config,
            readCurrentValue: { _ in 0.5 }
        )
        #expect(multi.telemetry.phase == .blockedMultiTouch)
        _ = engine.process(touches: [], uptime: 2.1, config: config, readCurrentValue: { _ in 0.5 })

        _ = engine.process(touches: [EdgeTouchSample(id: 3, x: 0.98, y: 0.50, isActive: true)], uptime: 3.00, config: config, readCurrentValue: { _ in 0.5 })
        let lift1 = engine.process(touches: [], uptime: 3.08, config: config, readCurrentValue: { _ in 0.5 })
        #expect(lift1.action == .none)

        _ = engine.process(touches: [EdgeTouchSample(id: 4, x: 0.98, y: 0.51, isActive: true)], uptime: 3.22, config: config, readCurrentValue: { _ in 0.5 })
        let lift2 = engine.process(touches: [], uptime: 3.29, config: config, readCurrentValue: { _ in 0.5 })
        #expect(lift2.action == .doubleTapped(side: .right))
    }

    @Test("Haptic intensity levels tighten detents and pulse configuration monotonically")
    func hapticIntensityConfiguration() {
        #expect(HapticIntensity.soft.stepThreshold > HapticIntensity.medium.stepThreshold)
        #expect(HapticIntensity.medium.stepThreshold > HapticIntensity.strong.stepThreshold)
        #expect(HapticIntensity.strong.stepThreshold > HapticIntensity.max.stepThreshold)
        #expect(HapticIntensity.soft.cooldownSeconds > HapticIntensity.max.cooldownSeconds)
        #expect(!HapticIntensity.soft.doublePulseOnBoundary)
        #expect(HapticIntensity.strong.doublePulseOnBoundary)
        #expect(HapticIntensity.max.doublePulseOnStep)
    }
}
