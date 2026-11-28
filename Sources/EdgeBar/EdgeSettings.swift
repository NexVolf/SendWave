import AppKit
import EdgeBarCore
import Foundation
import Observation
import ServiceManagement

@MainActor
@Observable
final class EdgeSettings {
    private enum Key {
        static let leftRole = "edgebar.leftRole"
        static let rightRole = "edgebar.rightRole"
        static let previewEnabled = "edgebar.previewEnabled"
        static let hapticsEnabled = "edgebar.hapticsEnabled"
        static let hapticIntensity = "edgebar.hapticIntensity"
        static let edgeWidth = "edgebar.edgeWidth"
        static let sensitivity = "edgebar.sensitivity"
        static let invertLeft = "edgebar.invertLeft"
        static let invertRight = "edgebar.invertRight"
        static let doubleTapMuteEnabled = "edgebar.doubleTapMuteEnabled"
        static let menuBarReadoutMode = "edgebar.menuBarReadoutMode"
        static let hotkeyEnabled = "edgebar.hotkeyEnabled"
        static let portalEdge = "edgeportal.edge"
        static let portalHotkeyEnabled = "edgeportal.debugHotkeyEnabled"
        static let portalMaxFileSizeMB = "edgeportal.maxFileSizeMB"
        static let portalSaveFolderPath = "edgeportal.saveFolderPath"
        static let portalAnimationMode = "sendwave.animationMode"
        static let clipboardShareEnabled = "sendwave.clipboardShareEnabled"
    }

    private let defaults = UserDefaults.standard

    var leftRole: EdgeRole {
        didSet { defaults.set(leftRole.rawValue, forKey: Key.leftRole) }
    }
    var rightRole: EdgeRole {
        didSet { defaults.set(rightRole.rawValue, forKey: Key.rightRole) }
    }
    var previewEnabled: Bool {
        didSet { defaults.set(previewEnabled, forKey: Key.previewEnabled) }
    }
    var hapticsEnabled: Bool {
        didSet { defaults.set(hapticsEnabled, forKey: Key.hapticsEnabled) }
    }
    var hapticIntensity: HapticIntensity {
        didSet { defaults.set(hapticIntensity.rawValue, forKey: Key.hapticIntensity) }
    }
    var edgeWidth: Double {
        didSet { defaults.set(edgeWidth, forKey: Key.edgeWidth) }
    }
    var sensitivity: Double {
        didSet { defaults.set(sensitivity, forKey: Key.sensitivity) }
    }
    var invertLeft: Bool {
        didSet { defaults.set(invertLeft, forKey: Key.invertLeft) }
    }
    var invertRight: Bool {
        didSet { defaults.set(invertRight, forKey: Key.invertRight) }
    }
    var doubleTapMuteEnabled: Bool {
        didSet { defaults.set(doubleTapMuteEnabled, forKey: Key.doubleTapMuteEnabled) }
    }
    var menuBarReadoutMode: MenuBarReadoutMode {
        didSet { defaults.set(menuBarReadoutMode.rawValue, forKey: Key.menuBarReadoutMode) }
    }
    var hotkeyEnabled: Bool {
        didSet { defaults.set(hotkeyEnabled, forKey: Key.hotkeyEnabled) }
    }
    var portalEdge: PortalEdge {
        didSet { defaults.set(portalEdge.rawValue, forKey: Key.portalEdge) }
    }
    var portalHotkeyEnabled: Bool {
        didSet { defaults.set(portalHotkeyEnabled, forKey: Key.portalHotkeyEnabled) }
    }
    var portalMaxFileSizeMB: Int {
        didSet { defaults.set(portalMaxFileSizeMB, forKey: Key.portalMaxFileSizeMB) }
    }
    var portalAnimationMode: PortalAnimationMode {
        didSet { defaults.set(portalAnimationMode.rawValue, forKey: Key.portalAnimationMode) }
    }
    var clipboardShareEnabled: Bool {
        didSet { defaults.set(clipboardShareEnabled, forKey: Key.clipboardShareEnabled) }
    }
    /// `nil` means the built-in default (`~/Downloads/Portal`).
    var portalSaveFolderPath: String? {
        didSet {
            if let path = portalSaveFolderPath {
                defaults.set(path, forKey: Key.portalSaveFolderPath)
            } else {
                defaults.removeObject(forKey: Key.portalSaveFolderPath)
            }
        }
    }
    var portalSaveFolderNote: String?

    /// Resolved fresh for each upload, so a folder change takes effect immediately
    /// and a moved/deleted custom folder gracefully falls back to the default.
    var portalSaveDirectory: URL {
        if let path = portalSaveFolderPath, !path.isEmpty {
            let url = URL(fileURLWithPath: path, isDirectory: true)
            if Self.isWritableDirectory(url) { return url }
        }
        return FileReceiver.defaultDirectory()
    }

    var portalSaveFolderLabel: String {
        let url = portalSaveDirectory
        let label = (url.path as NSString).abbreviatingWithTildeInPath
        return portalSaveFolderPath == nil ? "\(label) (default)" : label
    }

    var launchAtLoginEnabled: Bool = false
    var launchAtLoginStatusNote: String?

    var gestureConfig: EdgeGestureConfig {
        EdgeGestureConfig(
            edgeWidth: edgeWidth,
            sensitivity: sensitivity,
            invertLeft: invertLeft,
            invertRight: invertRight,
            leftEnabled: leftRole != .off,
            rightEnabled: rightRole != .off,
            doubleTapMuteEnabled: doubleTapMuteEnabled && (leftRole == .volume || rightRole == .volume)
        )
    }

    init() {
        Self.migrateLegacyEdgeBarDefaultsIfNeeded(into: defaults)

        leftRole = defaults.string(forKey: Key.leftRole).flatMap(EdgeRole.init(rawValue:)) ?? .brightness
        rightRole = defaults.string(forKey: Key.rightRole).flatMap(EdgeRole.init(rawValue:)) ?? .volume
        previewEnabled = defaults.object(forKey: Key.previewEnabled) as? Bool ?? true
        hapticsEnabled = defaults.object(forKey: Key.hapticsEnabled) as? Bool ?? true
        hapticIntensity = defaults.string(forKey: Key.hapticIntensity)
            .flatMap(HapticIntensity.init(rawValue:)) ?? .strong
        let storedWidth = defaults.object(forKey: Key.edgeWidth) as? Double ?? 0.04
        edgeWidth = min(0.08, max(0.02, storedWidth))
        let storedSensitivity = defaults.object(forKey: Key.sensitivity) as? Double ?? 1.0
        sensitivity = min(2.0, max(0.5, storedSensitivity))
        invertLeft = defaults.object(forKey: Key.invertLeft) as? Bool ?? false
        invertRight = defaults.object(forKey: Key.invertRight) as? Bool ?? false
        doubleTapMuteEnabled = defaults.object(forKey: Key.doubleTapMuteEnabled) as? Bool ?? true
        menuBarReadoutMode = defaults.string(forKey: Key.menuBarReadoutMode)
            .flatMap(MenuBarReadoutMode.init(rawValue:)) ?? .iconOnly
        hotkeyEnabled = defaults.object(forKey: Key.hotkeyEnabled) as? Bool ?? true
        portalEdge = defaults.string(forKey: Key.portalEdge).flatMap(PortalEdge.init(rawValue:)) ?? .left
        portalHotkeyEnabled = defaults.object(forKey: Key.portalHotkeyEnabled) as? Bool ?? true
        let storedMaxMB = defaults.object(forKey: Key.portalMaxFileSizeMB) as? Int ?? 512
        portalMaxFileSizeMB = min(4096, max(10, storedMaxMB))
        portalAnimationMode = defaults.string(forKey: Key.portalAnimationMode)
            .flatMap(PortalAnimationMode.init(rawValue:)) ?? .auroraIsland
        clipboardShareEnabled = defaults.object(forKey: Key.clipboardShareEnabled) as? Bool ?? false
        portalSaveFolderPath = defaults.string(forKey: Key.portalSaveFolderPath)

        refreshLaunchAtLoginStatus()
    }

    /// Opens a native folder picker on the main actor; the next upload uses the
    /// selection right away without restarting the portal server.
    func choosePortalSaveFolder() {
        let panel = NSOpenPanel()
        panel.title = "Choose Portal Save Folder"
        panel.message = "Files received from your phone will be saved here."
        panel.prompt = "Choose"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.directoryURL = portalSaveDirectory

        NSApp.activate(ignoringOtherApps: true)
        guard panel.runModal() == .OK, let url = panel.url else { return }
        guard Self.isWritableDirectory(url) else {
            portalSaveFolderNote = "That folder is not writable. Please choose another one."
            return
        }
        portalSaveFolderPath = url.path
        portalSaveFolderNote = nil
    }

    func resetPortalSaveFolder() {
        portalSaveFolderPath = nil
        portalSaveFolderNote = nil
    }

    private static func isWritableDirectory(_ url: URL) -> Bool {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory),
              isDirectory.boolValue else { return false }
        return FileManager.default.isWritableFile(atPath: url.path)
    }

    func swapEdges() {
        let oldLeft = leftRole
        let oldInvertLeft = invertLeft
        leftRole = rightRole
        rightRole = oldLeft
        invertLeft = invertRight
        invertRight = oldInvertLeft
    }

    func role(for side: EdgeSide) -> EdgeRole {
        side == .left ? leftRole : rightRole
    }

    func refreshLaunchAtLoginStatus() {
        let status = SMAppService.mainApp.status
        launchAtLoginEnabled = (status == .enabled || status == .requiresApproval)
        launchAtLoginStatusNote = status == .requiresApproval
            ? "Approve SendWave in System Settings → Login Items"
            : nil
    }

    func setLaunchAtLogin(_ enabled: Bool) {
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
        } catch {
            launchAtLoginStatusNote = "Login item update failed: \(error.localizedDescription)"
        }
        refreshLaunchAtLoginStatus()
    }

    private static func migrateLegacyEdgeBarDefaultsIfNeeded(into defaults: UserDefaults) {
        let markerKey = "sendwave.migratedEdgeBarDefaults"
        guard Bundle.main.bundleIdentifier != "local.edgebar.app",
              !defaults.bool(forKey: markerKey),
              let legacy = UserDefaults(suiteName: "local.edgebar.app") else {
            return
        }
        let keysToCopy = [
            Key.leftRole, Key.rightRole, Key.previewEnabled, Key.hapticsEnabled,
            Key.hapticIntensity, Key.edgeWidth, Key.sensitivity,
            Key.invertLeft, Key.invertRight, Key.doubleTapMuteEnabled,
            Key.menuBarReadoutMode, Key.hotkeyEnabled,
            Key.portalEdge, Key.portalHotkeyEnabled, Key.portalMaxFileSizeMB,
            Key.portalSaveFolderPath
        ]
        for key in keysToCopy where defaults.object(forKey: key) == nil {
            if let value = legacy.object(forKey: key) {
                defaults.set(value, forKey: key)
            }
        }
        defaults.set(true, forKey: markerKey)
    }
}
