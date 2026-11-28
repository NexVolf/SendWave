import AppKit
import EdgeBarCore
import Observation
import SwiftUI

/// System-wide Mac drag observer (`NSEvent` global mouse-drag monitor + `NSPasteboard.Name.drag`
/// changeCount inspection while left mouse drags). Never polls when idle. Displays borderless
/// edge drop zones + a glass Device Picker Dock with hover portal preview and multi-select fan-out.
@MainActor
@Observable
final class MacGlobalDragDetector {
    var isDraggingFiles: Bool = false
    var draggedFileURLs: [URL] = []
    var hoveredTargetIds: Set<String> = []
    var dragMonitorStatusNote: String = "System drag detection active (Finder & macOS apps)"

    private weak var meshManager: PortalMeshManager?
    private weak var settings: EdgeSettings?
    private let monitorBox = GlobalMonitorBox()
    private var lastObservedDragChangeCount: Int = NSPasteboard(name: .drag).changeCount
    private var dropPanels: [PortalEdge: DropZonePanel] = [:]
    private var pickerPanel: PickerDockPanel?
    private var watchdogTask: Task<Void, Never>?
    private var lastDragEventAt: TimeInterval = 0

    init(meshManager: PortalMeshManager, settings: EdgeSettings) {
        self.meshManager = meshManager
        self.settings = settings
        installMonitors()
    }

    private func installMonitors() {
        monitorBox.drag = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDragged]) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.handleGlobalMouseDragged()
            }
        }
        monitorBox.up = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseUp]) { [weak self] _ in
            Task { @MainActor [weak self] in
                // Allow AppKit drop callbacks a 120ms beat to accept before closing overlay drop zones.
                try? await Task.sleep(for: .milliseconds(140))
                self?.teardownDragZones(reason: "mouse_up")
            }
        }
    }

    private func handleGlobalMouseDragged() {
        guard (NSEvent.pressedMouseButtons & 1) != 0 else { return }
        let dragPB = NSPasteboard(name: .drag)
        let currentCount = dragPB.changeCount
        if currentCount != lastObservedDragChangeCount {
            lastObservedDragChangeCount = currentCount
            let urls = (dragPB.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]) ?? []
            if !urls.isEmpty {
                beginDragSession(urls: urls)
            }
        }
        if isDraggingFiles {
            lastDragEventAt = ProcessInfo.processInfo.systemUptime
            updateHoverTargeting()
        }
    }

    private func beginDragSession(urls: [URL]) {
        draggedFileURLs = urls
        isDraggingFiles = true
        lastDragEventAt = ProcessInfo.processInfo.systemUptime
        showEdgeDropZonesAndPicker()
        startDragWatchdog()
    }

    private func updateHoverTargeting() {
        guard let meshManager, let screen = activeScreen() else { return }
        let mouse = NSEvent.mouseLocation
        let frame = screen.frame
        let edgeBand: CGFloat = 120
        var candidateTargets: [String] = []
        var activeEdge: PortalEdge = settings?.portalEdge ?? .left

        if mouse.x <= frame.minX + edgeBand {
            activeEdge = .left
            candidateTargets = meshManager.arrangedPeers(on: .left).map(\.deviceId)
        } else if mouse.x >= frame.maxX - edgeBand {
            activeEdge = .right
            candidateTargets = meshManager.arrangedPeers(on: .right).map(\.deviceId)
        } else if mouse.y >= frame.maxY - edgeBand {
            activeEdge = .top
            candidateTargets = meshManager.arrangedPeers(on: .top).map(\.deviceId)
        }

        if !candidateTargets.isEmpty {
            let normY = Double(1.0 - ((mouse.y - frame.minY) / max(1.0, frame.height)))
            meshManager.hoverTargetDevices(candidateTargets, progress: 0.72, y: normY, edge: activeEdge, previewName: draggedFileURLs.first?.lastPathComponent)
        }
    }

    private func startDragWatchdog() {
        watchdogTask?.cancel()
        watchdogTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(200))
                guard let self, self.isDraggingFiles else { break }
                let idleFor = ProcessInfo.processInfo.systemUptime - self.lastDragEventAt
                if (NSEvent.pressedMouseButtons & 1) == 0 && idleFor >= 0.2 {
                    self.teardownDragZones(reason: "mouse_button_released")
                    break
                }
                if idleFor >= 8.0 {
                    self.teardownDragZones(reason: "drag_watchdog_8s")
                    break
                }
            }
        }
    }

    func teardownDragZones(reason: String) {
        watchdogTask?.cancel()
        watchdogTask = nil
        guard isDraggingFiles else { return }
        isDraggingFiles = false
        draggedFileURLs = []
        hoveredTargetIds = []
        for panel in dropPanels.values { panel.orderOut(nil) }
        pickerPanel?.orderOut(nil)
        _ = reason
    }

    func completeDrop(urls: [URL], edge: PortalEdge? = nil, explicitTargetIds: [String]? = nil) {
        guard let meshManager else { return }
        let resolvedUrls = urls.isEmpty ? draggedFileURLs : urls
        guard !resolvedUrls.isEmpty else {
            teardownDragZones(reason: "empty_drop")
            return
        }
        let targetIds: [String]
        if let explicitTargetIds, !explicitTargetIds.isEmpty {
            targetIds = explicitTargetIds
        } else if let edge {
            let onEdge = meshManager.arrangedPeers(on: edge).map(\.deviceId)
            targetIds = onEdge.isEmpty ? Array(meshManager.selectedTargetIds) : onEdge
        } else {
            targetIds = Array(meshManager.selectedTargetIds)
        }
        teardownDragZones(reason: "drop_committed")
        if !targetIds.isEmpty {
            meshManager.sendFiles(resolvedUrls, toTargetIds: targetIds, edge: edge ?? (settings?.portalEdge ?? .left))
        }
    }

    private func showEdgeDropZonesAndPicker() {
        guard let screen = activeScreen(), let meshManager else { return }
        let peers = meshManager.allMeshPeers
        guard !peers.isEmpty else { return }

        for edge in PortalEdge.allCases {
            let edgePeers = meshManager.arrangedPeers(on: edge)
            if edgePeers.isEmpty && settings?.portalEdge != edge { continue }
            let panel = dropPanels[edge] ?? DropZonePanel(edge: edge, detector: self)
            panel.setFrame(edgeZoneFrame(for: edge, on: screen.frame), display: true)
            panel.orderFrontRegardless()
            dropPanels[edge] = panel
        }

        let picker = pickerPanel ?? PickerDockPanel(meshManager: meshManager, detector: self)
        let width: CGFloat = min(screen.frame.width - 48, 520)
        picker.setFrame(NSRect(x: screen.frame.midX - width * 0.5, y: screen.frame.maxY - 96, width: width, height: 64), display: true)
        picker.orderFrontRegardless()
        pickerPanel = picker
    }

    private func activeScreen() -> NSScreen? {
        let mouse = NSEvent.mouseLocation
        return NSScreen.screens.first(where: { NSMouseInRect(mouse, $0.frame, false) }) ?? NSScreen.main ?? NSScreen.screens.first
    }

    private func edgeZoneFrame(for edge: PortalEdge, on screenFrame: NSRect) -> NSRect {
        let thickness: CGFloat = 54
        switch edge {
        case .left: return NSRect(x: screenFrame.minX, y: screenFrame.minY + 40, width: thickness, height: screenFrame.height - 80)
        case .right: return NSRect(x: screenFrame.maxX - thickness, y: screenFrame.minY + 40, width: thickness, height: screenFrame.height - 80)
        case .top: return NSRect(x: screenFrame.minX + 120, y: screenFrame.maxY - thickness, width: screenFrame.width - 240, height: thickness)
        }
    }
}

private final class DropZonePanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    init(edge: PortalEdge, detector: MacGlobalDragDetector) {
        super.init(
            contentRect: NSRect(x: 0, y: 0, width: 54, height: 500),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        level = .screenSaver
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        let view = DropZoneNSView(edge: edge, detector: detector)
        contentView = view
    }
}

private final class DropZoneNSView: NSView {
    private let edge: PortalEdge
    private weak var detector: MacGlobalDragDetector?
    private var hovered = false { didSet { needsDisplay = true } }

    init(edge: PortalEdge, detector: MacGlobalDragDetector) {
        self.edge = edge
        self.detector = detector
        super.init(frame: .zero)
        registerForDraggedTypes([.fileURL])
    }

    required init?(coder: NSCoder) { fatalError() }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        hovered = true
        return .copy
    }

    override func draggingExited(_ sender: NSDraggingInfo?) {
        hovered = false
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        hovered = false
        let urls = (sender.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]) ?? []
        let targetEdge = edge
        Task { @MainActor [weak detector] in
            detector?.completeDrop(urls: urls, edge: targetEdge)
        }
        return true
    }

    override func draw(_ dirtyRect: NSRect) {
        let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 4, dy: 4), xRadius: 18, yRadius: 18)
        NSColor.systemBlue.withAlphaComponent(hovered ? 0.34 : 0.14).setFill()
        path.fill()
        NSColor.white.withAlphaComponent(hovered ? 0.72 : 0.32).setStroke()
        path.lineWidth = 1.5
        path.stroke()
    }
}

private final class PickerDockPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    init(meshManager: PortalMeshManager, detector: MacGlobalDragDetector) {
        super.init(
            contentRect: NSRect(x: 0, y: 0, width: 520, height: 64),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        level = .screenSaver
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        let hosting = NSHostingView(rootView: FloatingDevicePickerDockView(meshManager: meshManager, detector: detector))
        contentView = hosting
    }
}

private struct FloatingDevicePickerDockView: View {
    let meshManager: PortalMeshManager
    let detector: MacGlobalDragDetector

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "arrow.up.and.down.and.sparkles")
                .foregroundStyle(.cyan)
            ForEach(meshManager.allMeshPeers) { peer in
                let selected = meshManager.selectedTargetIds.contains(peer.deviceId)
                Button {
                    if selected {
                        meshManager.selectedTargetIds.remove(peer.deviceId)
                    } else {
                        meshManager.selectedTargetIds.insert(peer.deviceId)
                    }
                } label: {
                    HStack(spacing: 5) {
                        Circle()
                            .fill(peer.status == .offline ? .gray : .green)
                            .frame(width: 6, height: 6)
                        Text(peer.name)
                            .font(.caption.weight(.semibold))
                            .lineLimit(1)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(selected ? Color.accentColor.opacity(0.85) : Color.white.opacity(0.14), in: Capsule())
                }
                .buttonStyle(.plain)
                .onDrop(of: [.fileURL], isTargeted: nil) { providers in
                    extractDropURLs(providers) { urls in
                        Task { @MainActor in
                            detector.completeDrop(urls: urls, explicitTargetIds: [peer.deviceId])
                        }
                    }
                    return true
                }
            }
            Spacer(minLength: 4)
            Button("Send Selected") {
                detector.completeDrop(urls: [], explicitTargetIds: Array(meshManager.selectedTargetIds))
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(.ultraThinMaterial, in: Capsule())
        .overlay {
            Capsule().strokeBorder(.white.opacity(0.32), lineWidth: 1)
        }
    }

    private func extractDropURLs(_ providers: [NSItemProvider], completion: @escaping @Sendable ([URL]) -> Void) {
        let group = DispatchGroup()
        let box = LockedURLBox()
        for p in providers where p.canLoadObject(ofClass: URL.self) {
            group.enter()
            _ = p.loadObject(ofClass: URL.self) { url, _ in
                if let url { box.append(url) }
                group.leave()
            }
        }
        group.notify(queue: .main) {
            completion(box.values())
        }
    }
}

private final class LockedURLBox: @unchecked Sendable {
    private let lock = NSLock()
    private var urls: [URL] = []
    func append(_ u: URL) { lock.lock(); urls.append(u); lock.unlock() }
    func values() -> [URL] { lock.lock(); defer { lock.unlock() }; return urls }
}

private final class GlobalMonitorBox: @unchecked Sendable {
    var drag: Any?
    var up: Any?
    deinit {
        if let drag { NSEvent.removeMonitor(drag) }
        if let up { NSEvent.removeMonitor(up) }
    }
}
