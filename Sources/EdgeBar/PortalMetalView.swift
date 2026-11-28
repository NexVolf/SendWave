import AppKit
import EdgeBarCore
import Metal
import MetalKit
import os
import SwiftUI

/// Thread-safe, Sendable physics driver holding the EdgePortal animation state machine outside MainActor
/// so 120 Hz Metal MTKView draw ticks and SwiftUI TimelineView read synchronized spring frames without contention.
final class PortalSimulationDriver: Sendable {
    private struct Storage: Sendable {
        var engine: PortalAnimationStateMachine
        var lastUptime: TimeInterval
        var cachedFrame: PortalRenderFrame
        var stepIntervals: [Double] = []
        var requestedMode: PortalAnimationMode = .auroraIsland
        var budgetMonitor = PortalFrameBudgetMonitor(budgetMs: 8.0, sustainedWindowSeconds: 2.0)
        var lastFrameDurationMs: Double = 1.2
        var isMetalSupported: Bool = true
        var batterySaverEnabled: Bool = false
        var simulateOverBudget: Bool = false
    }

    private let lock: OSAllocatedUnfairLock<Storage>

    init(
        edge: PortalEdge = .left,
        mode: PortalAnimationMode = .auroraIsland,
        reduceMotion: Bool = false,
        reduceTransparency: Bool = false,
        metalSupported: Bool = MTLCreateSystemDefaultDevice() != nil
    ) {
        let resolved = PortalCapabilityPolicy.resolvedMode(
            requested: mode,
            metalSupported: metalSupported,
            batterySaver: ProcessInfo.processInfo.isLowPowerModeEnabled,
            reduceMotion: reduceMotion
        )
        let machine = PortalAnimationStateMachine(
            spec: .shared,
            mode: resolved,
            edge: edge,
            gradientPhaseSeed: 0,
            reduceMotion: reduceMotion,
            reduceTransparency: reduceTransparency
        )
        let now = ProcessInfo.processInfo.systemUptime
        let initial = machine.renderFrame()
        self.lock = OSAllocatedUnfairLock(
            initialState: Storage(
                engine: machine,
                lastUptime: now,
                cachedFrame: initial,
                requestedMode: mode,
                isMetalSupported: metalSupported,
                batterySaverEnabled: ProcessInfo.processInfo.isLowPowerModeEnabled
            )
        )
    }

    func setAccessibilityFlags(reduceMotion: Bool, reduceTransparency: Bool) {
        lock.withLock { storage in
            storage.engine.reduceMotion = reduceMotion
            storage.engine.reduceTransparency = reduceTransparency
            storage.batterySaverEnabled = ProcessInfo.processInfo.isLowPowerModeEnabled
            storage.engine.mode = Self.resolveLocked(storage)
            storage.cachedFrame = storage.engine.renderFrame()
        }
    }

    func setMode(_ requested: PortalAnimationMode) {
        lock.withLock { storage in
            storage.requestedMode = requested
            if requested != .liquidMerge {
                storage.budgetMonitor.reset()
            }
            storage.engine.mode = Self.resolveLocked(storage)
            storage.cachedFrame = storage.engine.renderFrame()
        }
    }

    func setTransferContext(deviceLabel: String?, fileCount: Int) {
        lock.withLock { storage in
            storage.engine.deviceLabel = deviceLabel
            storage.engine.fileCount = max(1, fileCount)
            storage.cachedFrame = storage.engine.renderFrame()
        }
    }

    func setSimulateOverBudget(_ enabled: Bool) {
        lock.withLock { storage in
            storage.simulateOverBudget = enabled
            if !enabled {
                storage.budgetMonitor.reset()
            }
            storage.engine.mode = Self.resolveLocked(storage)
            storage.cachedFrame = storage.engine.renderFrame()
        }
    }

    func recordRenderDurationMs(_ ms: Double, dtSeconds: TimeInterval) {
        lock.withLock { storage in
            let measured = storage.simulateOverBudget ? max(ms, 10.5) : ms
            storage.lastFrameDurationMs = measured
            if storage.requestedMode == .liquidMerge {
                _ = storage.budgetMonitor.recordFrame(durationMs: measured, frameDtSeconds: dtSeconds)
                storage.engine.mode = Self.resolveLocked(storage)
                storage.cachedFrame = storage.engine.renderFrame()
            }
        }
    }

    func telemetrySnapshot() -> (requested: PortalAnimationMode, resolved: PortalAnimationMode, lastFrameMs: Double, downgraded: Bool) {
        lock.withLock { storage in
            (
                storage.requestedMode,
                storage.engine.mode,
                storage.lastFrameDurationMs,
                storage.budgetMonitor.didTriggerDowngrade
            )
        }
    }

    private static func resolveLocked(_ storage: Storage) -> PortalAnimationMode {
        PortalCapabilityPolicy.resolvedMode(
            requested: storage.requestedMode,
            metalSupported: storage.isMetalSupported,
            is120Hz: true,
            batterySaver: storage.batterySaverEnabled,
            reduceMotion: storage.engine.reduceMotion,
            frameBudgetDowngraded: storage.budgetMonitor.didTriggerDowngrade
        )
    }

    func setEdge(_ edge: PortalEdge) {
        lock.withLock { storage in
            storage.engine.edge = edge
            storage.cachedFrame = storage.engine.renderFrame()
        }
    }

    func transition(
        to nextState: PortalAnimationState,
        progress: Double? = nil,
        y: Double? = nil,
        gradientPhaseSeed: Double? = nil,
        autoDismissOnSuccess: Bool = true
    ) {
        lock.withLock { storage in
            let now = ProcessInfo.processInfo.systemUptime
            let dt = now - storage.lastUptime
            if dt > 0.0005 && dt < 0.2 {
                storage.engine.step(dt: dt)
            }
            storage.lastUptime = now
            storage.engine.transition(
                to: nextState,
                progress: progress,
                y: y,
                gradientPhaseSeed: gradientPhaseSeed,
                autoDismissOnSuccess: autoDismissOnSuccess
            )
            storage.cachedFrame = storage.engine.renderFrame()
        }
    }

    func applySync(_ snapshot: PortalSyncSnapshot, edge: PortalEdge, autoDismissOnSuccess: Bool = true) {
        lock.withLock { storage in
            let now = ProcessInfo.processInfo.systemUptime
            let dt = now - storage.lastUptime
            if dt > 0.0005 && dt < 0.2 {
                storage.engine.step(dt: dt)
            }
            storage.lastUptime = now
            storage.engine.applySync(snapshot, edge: edge, autoDismissOnSuccess: autoDismissOnSuccess)
            storage.cachedFrame = storage.engine.renderFrame()
        }
    }

    /// Steps physics at most once per display refresh tick; both MTKView and SwiftUI Card share the same frame.
    @discardableResult
    func stepAndSample(at uptime: TimeInterval = ProcessInfo.processInfo.systemUptime) -> PortalRenderFrame {
        lock.withLock { storage in
            let dt = uptime - storage.lastUptime
            if dt >= 0.0012 {
                storage.lastUptime = uptime
                storage.engine.step(dt: dt)
                storage.cachedFrame = storage.engine.renderFrame()
                storage.stepIntervals.append(dt)
                if storage.stepIntervals.count > 48 {
                    storage.stepIntervals.removeFirst(storage.stepIntervals.count - 48)
                }
            }
            return storage.cachedFrame
        }
    }

    func currentFrame() -> PortalRenderFrame {
        lock.withLock { $0.cachedFrame }
    }

    func currentSyncSnapshot() -> PortalSyncSnapshot {
        lock.withLock { $0.engine.syncSnapshot() }
    }

    func measuredFPS() -> Double {
        lock.withLock { storage in
            guard !storage.stepIntervals.isEmpty else { return 0 }
            let avg = storage.stepIntervals.reduce(0, +) / Double(storage.stepIntervals.count)
            guard avg > 0.001 else { return 120 }
            return min(120, 1.0 / avg)
        }
    }
}

/// GPU-backed 120 Hz ProMotion Metal view rendering the Apple Intelligence rotating half-ring,
/// dark glass interior, 3-layer outer glow, moving specular highlight, 1 px inner white stroke,
/// and anti-banding dither noise directly from `PortalShaders.metal`.
struct PortalMetalLayerView: NSViewRepresentable {
    let driver: PortalSimulationDriver
    let isActive: Bool

    func makeCoordinator() -> Coordinator {
        Coordinator(driver: driver)
    }

    func makeNSView(context: Context) -> MTKView {
        let view = MTKView()
        view.device = MTLCreateSystemDefaultDevice()
        view.clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
        view.colorPixelFormat = .bgra8Unorm
        view.framebufferOnly = true
        view.isPaused = !isActive
        view.enableSetNeedsDisplay = false
        view.preferredFramesPerSecond = 120

        if let layer = view.layer as? CAMetalLayer {
            layer.isOpaque = false
            layer.backgroundColor = NSColor.clear.cgColor
            layer.pixelFormat = .bgra8Unorm
            layer.maximumDrawableCount = 3
        }

        context.coordinator.configure(view: view)
        view.delegate = context.coordinator
        return view
    }

    func updateNSView(_ view: MTKView, context: Context) {
        view.isPaused = !isActive
        if isActive {
            view.preferredFramesPerSecond = 120
        }
    }

    final class Coordinator: NSObject, MTKViewDelegate {
        private struct Uniforms {
            var viewSize: SIMD2<Float>
            var center: SIMD2<Float>
            var radii: SIMD2<Float>
            var edge: Int32
            var mode: Int32
            var ringScale: Float
            var glowIntensity: Float
            var anticipationAmount: Float
            var successFlash: Float
            var gradientAngle: Float
            var specularAngle: Float
            var strokeWidth: Float
            var innerStrokePxWidth: Float
            var innerStrokeOpacity: Float
            var grainAmplitude: Float
            var reduceMotion: Float
            var reduceTransparency: Float
            var scaleFactor: Float
            var progress: Float
            var timeSec: Float
            var islandMorph: Float
        }

        private let driver: PortalSimulationDriver
        private var commandQueue: MTLCommandQueue?
        private var pipelineState: MTLRenderPipelineState?
        private var lastDrawTime: CFTimeInterval = CACurrentMediaTime()
        private let spec = EdgePortalAnimationSpec.shared

        init(driver: PortalSimulationDriver) {
            self.driver = driver
        }

        @MainActor
        func configure(view: MTKView) {
            guard let device = view.device else { return }
            commandQueue = device.makeCommandQueue()

            guard let source = Self.loadMetalShaderSource(),
                  let library = try? device.makeLibrary(source: source, options: nil),
                  let vertexFn = library.makeFunction(name: "portalVertex"),
                  let fragmentFn = library.makeFunction(name: "portalFragment") else {
                return
            }

            let desc = MTLRenderPipelineDescriptor()
            desc.vertexFunction = vertexFn
            desc.fragmentFunction = fragmentFn
            desc.colorAttachments[0].pixelFormat = view.colorPixelFormat
            desc.colorAttachments[0].isBlendingEnabled = true
            desc.colorAttachments[0].rgbBlendOperation = .add
            desc.colorAttachments[0].alphaBlendOperation = .add
            desc.colorAttachments[0].sourceRGBBlendFactor = .one
            desc.colorAttachments[0].destinationRGBBlendFactor = .oneMinusSourceAlpha
            desc.colorAttachments[0].sourceAlphaBlendFactor = .one
            desc.colorAttachments[0].destinationAlphaBlendFactor = .oneMinusSourceAlpha

            pipelineState = try? device.makeRenderPipelineState(descriptor: desc)
        }

        func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

        func draw(in view: MTKView) {
            let drawStart = CACurrentMediaTime()
            guard let pipelineState,
                  let commandQueue,
                  let descriptor = view.currentRenderPassDescriptor,
                  let drawable = view.currentDrawable,
                  let commandBuffer = commandQueue.makeCommandBuffer(),
                  let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: descriptor) else {
                return
            }

            let dt = max(0.001, drawStart - lastDrawTime)
            lastDrawTime = drawStart
            let frame = driver.stepAndSample()
            let boundsSize = view.bounds.size
            let scaleFactor = Float(view.window?.backingScaleFactor ?? view.layer?.contentsScale ?? 2.0)

            let ringSpan = CGFloat(spec.geometry.ringSpanPt)
            let ringDepth = CGFloat(spec.geometry.ringDepthPt)
            let center = PortalProgressMath.portalCenter(
                in: boundsSize,
                edge: frame.edge,
                normalizedPosition: frame.normalizedY,
                ringSpan: ringSpan
            )

            let open = max(0, frame.ringScale)
            let rx = Float(frame.edge == .top ? (ringSpan * 0.5) * open : ringDepth * open)
            let ry = Float(frame.edge == .top ? ringDepth * open : (ringSpan * 0.5) * open)
            let edgeInt: Int32 = switch frame.edge {
            case .left: 0
            case .right: 1
            case .top: 2
            }
            let modeInt: Int32 = switch frame.mode {
            case .liquidMerge: 1
            case .auroraIsland: 2
            }

            var uniforms = Uniforms(
                viewSize: SIMD2<Float>(Float(max(1, boundsSize.width)), Float(max(1, boundsSize.height))),
                center: SIMD2<Float>(Float(center.x), Float(center.y)),
                radii: SIMD2<Float>(rx, ry),
                edge: edgeInt,
                mode: modeInt,
                ringScale: Float(frame.ringScale),
                glowIntensity: Float(frame.glowIntensity),
                anticipationAmount: Float(frame.anticipationLineAmount),
                successFlash: Float(frame.successFlash),
                gradientAngle: Float(frame.gradientAngleRadians),
                specularAngle: Float(frame.specularAngleRadians),
                strokeWidth: Float(spec.geometry.ringStrokeWidthPt),
                innerStrokePxWidth: Float(spec.geometry.innerStrokeWidthPx),
                innerStrokeOpacity: Float(spec.geometry.innerStrokeWhiteOpacity),
                grainAmplitude: Float(spec.geometry.grainAmplitude),
                reduceMotion: frame.reduceMotion ? 1.0 : 0.0,
                reduceTransparency: frame.reduceTransparency ? 1.0 : 0.0,
                scaleFactor: scaleFactor,
                progress: Float(frame.progress),
                timeSec: Float(frame.elapsedSeconds),
                islandMorph: Float(frame.islandMorphProgress)
            )

            encoder.setRenderPipelineState(pipelineState)
            encoder.setFragmentBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: 0)
            encoder.setVertexBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: 0)
            encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6)
            encoder.endEncoding()

            commandBuffer.present(drawable)
            commandBuffer.commit()

            let drawMs = (CACurrentMediaTime() - drawStart) * 1000.0
            driver.recordRenderDurationMs(drawMs, dtSeconds: dt)
        }

        private static func loadMetalShaderSource() -> String? {
            let fileNames = [
                "PortalShaders.metal",
                "Shaders/PortalShaders.metal"
            ]
            var urls: [URL] = []
            if let direct = Bundle.main.url(forResource: "PortalShaders", withExtension: "metal") {
                urls.append(direct)
            }
            for name in fileNames {
                for bundleName in ["SendWave_EdgeBar.bundle", "EdgeBar_EdgeBar.bundle"] {
                    if let resURL = Bundle.main.resourceURL {
                        urls.append(resURL.appendingPathComponent(bundleName).appendingPathComponent(name))
                    }
                    urls.append(Bundle.main.bundleURL.appendingPathComponent(bundleName).appendingPathComponent(name))
                }
                if let resURL = Bundle.main.resourceURL {
                    urls.append(resURL.appendingPathComponent(name))
                }
            }
            let devPath = URL(fileURLWithPath: #filePath)
                .deletingLastPathComponent()
                .appendingPathComponent("Shaders/PortalShaders.metal")
            urls.append(devPath)

            for url in urls {
                if let source = try? String(contentsOf: url, encoding: .utf8) {
                    return source
                }
            }
            return nil
        }
    }
}
