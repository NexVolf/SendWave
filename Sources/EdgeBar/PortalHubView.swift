import AppKit
import EdgeBarCore
import SwiftUI

struct PortalHubView: View {
    @Bindable var model: EdgeBarModel
    @Bindable var settings: EdgeSettings

    var body: some View {
        let mesh = model.mesh
        let pairing = model.pairingStore

        VStack(alignment: .leading, spacing: 10) {
            Picker("", selection: $model.portalSubTab) {
                ForEach(PortalSubTab.allCases) { tab in
                    Text(tab.rawValue).tag(tab)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()

            if let pendingOffer = mesh.pendingIncomingOfferUI {
                incomingOfferBanner(offer: pendingOffer, mesh: mesh)
            }

            if let trustIntro = pairing.pendingTrustIntros.first {
                trustIntroBanner(intro: trustIntro, pairing: pairing)
            }

            switch model.portalSubTab {
            case .devices:
                devicesTab(mesh: mesh, pairing: pairing)
            case .arrange:
                arrangeTab(mesh: mesh, pairing: pairing)
            case .history:
                historyTab(mesh: mesh)
            case .pair:
                PairingQRView(
                    status: model.portalServerStatus,
                    pairingStore: pairing,
                    onRefreshNetwork: { model.refreshPortalNetwork() },
                    onRequestAPKServer: { model.ensureAPKServerRunning() },
                    onRevokeDevice: { model.revokePairedDevice(id: $0) }
                )

                LazyVGrid(
                    columns: [GridItem(.adaptive(minimum: 240), spacing: 12)],
                    alignment: .leading,
                    spacing: 12
                ) {
                    VStack(alignment: .leading, spacing: 7) {
                        HStack {
                            Label("Save Folder", systemImage: "folder.fill")
                                .font(.caption.weight(.semibold))
                            Spacer()
                            Button("Choose…") { settings.choosePortalSaveFolder() }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                        }
                        HStack(spacing: 6) {
                            Text(settings.portalSaveFolderLabel)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                                .truncationMode(.middle)
                            if settings.portalSaveFolderPath != nil {
                                Button("Reset") { settings.resetPortalSaveFolder() }
                                    .font(.caption2)
                                    .buttonStyle(.plain)
                                    .foregroundStyle(.cyan)
                            }
                        }
                        if let note = settings.portalSaveFolderNote {
                            Text(note)
                                .font(.caption2)
                                .foregroundStyle(.orange)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .glassSurfaceCard()

                    VStack(alignment: .leading, spacing: 7) {
                        Label("Transfer Security Limit", systemImage: "lock.shield.fill")
                            .font(.caption.weight(.semibold))
                        HStack {
                            Text("Max file size")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                            Spacer()
                            Picker("", selection: $settings.portalMaxFileSizeMB) {
                                Text("100 MB").tag(100)
                                Text("512 MB").tag(512)
                                Text("1 GB").tag(1024)
                                Text("2 GB").tag(2048)
                            }
                            .labelsHidden()
                            .frame(width: 96)
                        }
                        if let note = model.lastPortalTransferNote {
                            Text(note)
                                .font(.caption2.weight(.medium))
                                .foregroundStyle(.green)
                                .lineLimit(1)
                                .truncationMode(.tail)
                        } else {
                            Text("Encrypted TLS 1.3 + SHA-256 verified")
                                .font(.caption2)
                                .foregroundStyle(.tertiary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .glassSurfaceCard()
                }
            case .demo:
                studioTab()
            }
        }
    }

    // MARK: - Banners

    private func incomingOfferBanner(offer: PortalShareOfferPayload, mesh: PortalMeshManager) -> some View {
        let totalMB = Double(offer.files.reduce(0) { $0 + $1.size }) / (1024.0 * 1024.0)
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "tray.and.arrow.down.fill")
                    .foregroundStyle(.cyan)
                Text("Incoming from \(offer.senderName ?? "Peer")")
                    .font(.caption.weight(.semibold))
            }
            Text("\(offer.files.count) file(s) · \(String(format: "%.2f MB", totalMB))")
                .font(.caption2)
                .foregroundStyle(.secondary)
            HStack(spacing: 8) {
                Button("Accept") {
                    mesh.resolvePendingIncomingOffer(transferId: offer.transferId, accepted: true)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                Button("Decline") {
                    mesh.resolvePendingIncomingOffer(transferId: offer.transferId, accepted: false)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.cyan.opacity(0.14), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(.cyan.opacity(0.35), lineWidth: 0.75)
        }
    }

    private func trustIntroBanner(intro: PendingTrustIntroRequest, pairing: PortalPairingStore) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "person.2.badge.key.fill")
                    .foregroundStyle(.purple)
                Text("Trust Introduction: \(intro.payload.candidateName)")
                    .font(.caption.weight(.semibold))
            }
            Text("Introduced by \(intro.payload.introducedByName) · Confirm mutual SAS: \(intro.sasDigits)")
                .font(.caption2)
                .foregroundStyle(.secondary)
            HStack(spacing: 8) {
                Button("Trust Device") {
                    if let accepted = pairing.resolveTrustIntro(candidateId: intro.payload.candidateId, accepted: true) {
                        model.mesh.selectedTargetIds.insert(accepted.id)
                    }
                }
                .buttonStyle(.borderedProminent)
                .tint(.purple)
                .controlSize(.small)
                Button("Ignore") {
                    _ = pairing.resolveTrustIntro(candidateId: intro.payload.candidateId, accepted: false)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.purple.opacity(0.14), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(.purple.opacity(0.35), lineWidth: 0.75)
        }
    }

    // MARK: - Devices & Multi-Select Share Picker

    @ViewBuilder
    private func devicesTab(mesh: PortalMeshManager, pairing: PortalPairingStore) -> some View {
        let peers = mesh.allMeshPeers
        let onlineIds = peers.filter { $0.status != .offline }.map(\.deviceId)

        VStack(alignment: .leading, spacing: 12) {
            // Top Bento Config & Share Dock (responsive grid wraps cleanly if narrow)
            LazyVGrid(
                columns: [GridItem(.adaptive(minimum: 240), spacing: 12)],
                alignment: .leading,
                spacing: 12
            ) {
                VStack(alignment: .leading, spacing: 9) {
                    HStack(spacing: 8) {
                        Text("This Mac")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .fixedSize()
                        TextField(
                            "Device name",
                            text: Binding(
                                get: { mesh.editableDeviceName },
                                set: { mesh.editableDeviceName = $0 }
                            )
                        )
                        .textFieldStyle(.roundedBorder)
                        .font(.caption)
                    }

                    HStack(spacing: 6) {
                        Button {
                            let targets = Array(mesh.selectedTargetIds)
                            let clip = settings.clipboardShareEnabled && !model.portalClipboardNote.isEmpty ? model.portalClipboardNote : nil
                            model.pickAndSendFiles(toTargetIds: targets, clipboardText: clip)
                        } label: {
                            Label("Send Files…", systemImage: "paperplane.fill")
                                .font(.caption.weight(.semibold))
                                .lineLimit(1)
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .disabled(mesh.selectedTargetIds.isEmpty)

                        Button("All Online (\(onlineIds.count))") {
                            mesh.selectedTargetIds = Set(onlineIds)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .lineLimit(1)
                        .disabled(onlineIds.isEmpty)

                        Button("All") {
                            mesh.selectedTargetIds = Set(peers.map(\.deviceId))
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .lineLimit(1)
                        .disabled(peers.isEmpty)
                    }
                }
                .glassSurfaceCard()

                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 6) {
                        Text("Portal Style")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        Spacer(minLength: 4)
                        Picker("", selection: $settings.portalAnimationMode) {
                            ForEach(PortalAnimationMode.allCases) { mode in
                                Text(mode.shortTitle).tag(mode)
                            }
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .controlSize(.small)
                        .frame(width: 124)
                        .onChange(of: settings.portalAnimationMode) { _, newMode in
                            model.portal.setAnimationMode(newMode)
                        }
                    }

                    Toggle(
                        "Queue offline targets",
                        isOn: Binding(
                            get: { mesh.queueOfflineWhenUnreachable },
                            set: { mesh.queueOfflineWhenUnreachable = $0 }
                        )
                    )
                    .font(.caption2)

                    Toggle("Clipboard share (off by default)", isOn: $settings.clipboardShareEnabled)
                        .font(.caption2)
                }
                .glassSurfaceCard()
            }

            if settings.clipboardShareEnabled {
                HStack(spacing: 8) {
                    TextField("Optional clipboard snippet to send", text: $model.portalClipboardNote)
                        .textFieldStyle(.roundedBorder)
                        .font(.caption)
                    Button("Send Note") {
                        let note = model.portalClipboardNote.isEmpty ? (NSPasteboard.general.string(forType: .string) ?? "") : model.portalClipboardNote
                        guard !note.isEmpty else { return }
                        mesh.sendFiles([], toTargetIds: Array(mesh.selectedTargetIds), edge: settings.portalEdge, clipboardText: note)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(mesh.selectedTargetIds.isEmpty)
                }
                .glassSurfaceCard()
            }

            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("Trusted Mesh Devices (\(peers.count))")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Spacer()
                    if !mesh.offlineQueue.isEmpty {
                        Text("\(mesh.offlineQueue.count) queued")
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(.orange)
                    }
                }

                if peers.isEmpty {
                    HStack {
                        Text("No paired phones, Macs, or PCs yet.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button("Open Pair Tab") {
                            model.portalSubTab = .pair
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                    }
                    .padding(.vertical, 6)
                } else {
                    LazyVGrid(
                        columns: [GridItem(.adaptive(minimum: 235), spacing: 10)],
                        spacing: 10
                    ) {
                        ForEach(peers) { peer in
                            peerChipRow(peer: peer, mesh: mesh, pairing: pairing)
                        }
                    }
                }
            }
            .glassSurfaceCard()

            if !mesh.activeBatches.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Fan-Out Transfers")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)

                    ForEach(mesh.activeBatches.prefix(3)) { batch in
                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                Text(batch.fileSummary)
                                    .font(.caption.weight(.medium))
                                    .lineLimit(1)
                                Spacer()
                                Text("\(batch.overallPercent)%")
                                    .font(.caption2.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                            ProgressView(value: Double(batch.overallPercent), total: 100)

                            ForEach(batch.targets) { tp in
                                HStack(spacing: 6) {
                                    Text(tp.targetName)
                                        .font(.caption2)
                                        .lineLimit(1)
                                    Spacer()
                                    Text(tp.error ?? tp.state)
                                        .font(.caption2)
                                        .foregroundStyle(tp.state == "failed" ? .red : (tp.state == "done" ? .green : .secondary))
                                        .lineLimit(1)
                                    Text("\(tp.percent)%")
                                        .font(.caption2.monospacedDigit())
                                    if tp.state == "failed" && tp.retryable {
                                        Button("Retry") {
                                            mesh.retryTarget(batchId: batch.id, targetId: tp.targetId)
                                        }
                                        .buttonStyle(.bordered)
                                        .controlSize(.mini)
                                    }
                                }
                            }
                        }
                        Divider().opacity(0.2)
                    }
                }
                .glassSurfaceCard()
            }
        }
    }

    @ViewBuilder
    private func peerChipRow(peer: DiscoveredMeshPeer, mesh: PortalMeshManager, pairing: PortalPairingStore) -> some View {
        let isSelected = mesh.selectedTargetIds.contains(peer.deviceId)
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Button {
                    if isSelected {
                        mesh.selectedTargetIds.remove(peer.deviceId)
                    } else {
                        mesh.selectedTargetIds.insert(peer.deviceId)
                    }
                } label: {
                    HStack(spacing: 7) {
                        Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                            .foregroundStyle(isSelected ? .cyan : .secondary)
                        Image(systemName: iconForPlatform(peer.platform))
                            .font(.caption)
                            .foregroundStyle(.cyan)
                        VStack(alignment: .leading, spacing: 1) {
                            HStack(spacing: 5) {
                                Circle()
                                    .fill(colorForStatus(peer.status))
                                    .frame(width: 6, height: 6)
                                Text(peer.name)
                                    .font(.caption.weight(.semibold))
                                    .lineLimit(1)
                            }
                            HStack(spacing: 5) {
                                Text(peer.platform.rawValue.capitalized)
                                Text("· \(peer.arrangement.edge.shortTitle)#\(peer.arrangement.slotOrder + 1)")
                                if let bat = peer.batteryPct {
                                    Text("· \(bat)%")
                                }
                            }
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        }
                    }
                }
                .buttonStyle(.plain)

                Spacer()

                Button {
                    mesh.hoverTargetDevices([peer.deviceId], progress: 0.72, y: 0.5, edge: peer.arrangement.edge, previewName: "Portal Ping")
                } label: {
                    Image(systemName: "sparkles")
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
                .help("Open remote edge portal preview")
                .disabled(peer.status == .offline)
            }

            HStack(spacing: 6) {
                Toggle(
                    "Auto-accept",
                    isOn: Binding(
                        get: { peer.autoAccept },
                        set: { pairing.setAutoAccept(id: peer.deviceId, autoAccept: $0) }
                    )
                )
                .font(.caption2)

                Spacer()

                if model.editingPeerId == peer.deviceId {
                    TextField("Name", text: $model.editingPeerName)
                        .textFieldStyle(.roundedBorder)
                        .font(.caption2)
                        .frame(width: 110)
                    Button("Save") {
                        pairing.renameDevice(id: peer.deviceId, newName: model.editingPeerName)
                        model.editingPeerId = nil
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.mini)
                } else {
                    Button("Rename") {
                        model.editingPeerId = peer.deviceId
                        model.editingPeerName = peer.name
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                }

                Button("Revoke") {
                    mesh.selectedTargetIds.remove(peer.deviceId)
                    model.revokePairedDevice(id: peer.deviceId)
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
            }
        }
        .padding(10)
        .background(
            isSelected ? Color.cyan.opacity(0.11) : Color.white.opacity(0.045),
            in: RoundedRectangle(cornerRadius: 12, style: .continuous)
        )
        .overlay {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(
                    isSelected ? Color.cyan.opacity(0.42) : Color.white.opacity(0.10),
                    lineWidth: 0.85
                )
        }
    }

    // MARK: - Spatial Device Arrangement

    @ViewBuilder
    private func arrangeTab(mesh: PortalMeshManager, pairing: PortalPairingStore) -> some View {
        let peers = mesh.allMeshPeers
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 10) {
                Text("Display & Edge Arrangement")
                    .font(.caption.weight(.semibold))
                Text("Place phones & computers on the screen edge you drag toward. Multiple devices on one edge stack top-to-bottom or left-to-right.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)

                ZStack {
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .fill(.white.opacity(0.055))
                        .overlay {
                            RoundedRectangle(cornerRadius: 14, style: .continuous)
                                .strokeBorder(.white.opacity(0.18), lineWidth: 0.85)
                        }
                    VStack(spacing: 8) {
                        let topPeers = mesh.arrangedPeers(on: .top)
                        if !topPeers.isEmpty {
                            HStack(spacing: 6) {
                                ForEach(topPeers.prefix(4)) { p in
                                    edgeBadge(p.name, tint: .purple)
                                }
                            }
                        }
                        HStack(spacing: 8) {
                            VStack(alignment: .leading, spacing: 6) {
                                ForEach(mesh.arrangedPeers(on: .left)) { p in
                                    edgeBadge(p.name, tint: .cyan)
                                }
                            }
                            .frame(minWidth: 0, maxWidth: 118, alignment: .leading)
                            Spacer(minLength: 4)
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .fill(.white.opacity(0.09))
                                .overlay {
                                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                                        .strokeBorder(.white.opacity(0.22), lineWidth: 0.75)
                                }
                                .frame(minWidth: 150, maxWidth: 196, minHeight: 74, maxHeight: 74)
                                .overlay {
                                    VStack(spacing: 3) {
                                        Image(systemName: "laptopcomputer")
                                            .font(.system(size: 16, weight: .medium))
                                            .foregroundStyle(.secondary)
                                        Text(mesh.editableDeviceName)
                                            .font(.caption.weight(.semibold))
                                            .lineLimit(1)
                                            .truncationMode(.tail)
                                            .padding(.horizontal, 8)
                                    }
                                }
                            Spacer(minLength: 4)
                            VStack(alignment: .trailing, spacing: 6) {
                                ForEach(mesh.arrangedPeers(on: .right)) { p in
                                    edgeBadge(p.name, tint: .pink)
                                }
                            }
                            .frame(minWidth: 0, maxWidth: 118, alignment: .trailing)
                        }
                    }
                    .padding(14)
                }
                .frame(maxWidth: .infinity, minHeight: 164)
            }
            .glassSurfaceCard()

            VStack(alignment: .leading, spacing: 8) {
                if peers.isEmpty {
                    Text("No paired devices yet.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(peers) { peer in
                        HStack(spacing: 8) {
                            Text(peer.name)
                                .font(.caption.weight(.medium))
                                .lineLimit(1)
                                .truncationMode(.tail)
                            Spacer(minLength: 8)
                            Picker(
                                "",
                                selection: Binding(
                                    get: { peer.arrangement.edge },
                                    set: { newEdge in
                                        let slot = mesh.arrangedPeers(on: newEdge).count
                                        pairing.setArrangement(id: peer.deviceId, edge: newEdge, slotOrder: slot)
                                    }
                                )
                            ) {
                                ForEach(PortalEdge.allCases) { e in
                                    Text(e.shortTitle).tag(e)
                                }
                            }
                            .pickerStyle(.segmented)
                            .labelsHidden()
                            .frame(width: 138)

                            Stepper(
                                "",
                                value: Binding(
                                    get: { peer.arrangement.slotOrder },
                                    set: { pairing.setArrangement(id: peer.deviceId, edge: peer.arrangement.edge, slotOrder: max(0, $0)) }
                                ),
                                in: 0...8
                            )
                            .labelsHidden()
                        }
                    }
                }
            }
            .glassSurfaceCard()
        }
    }

    // MARK: - Replicated LWW Transfer History

    @ViewBuilder
    private func historyTab(mesh: PortalMeshManager) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Synced Mesh History (\(mesh.historyEvents.count))")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                Text("LWW · v\(mesh.logicalClock)")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.tertiary)
            }

            if mesh.historyEvents.isEmpty {
                Text("No transfers recorded yet across paired devices.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 8)
            } else {
                ForEach(mesh.historyEvents.prefix(25), id: \.eventId) { ev in
                    HStack(spacing: 8) {
                        Image(systemName: ev.direction == "incoming" ? "arrow.down.circle.fill" : "arrow.up.circle.fill")
                            .foregroundStyle(ev.direction == "incoming" ? .cyan : .purple)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(ev.fileSummary)
                                .font(.caption.weight(.medium))
                                .lineLimit(1)
                            Text("\(ev.senderName) · \(ev.fileCount) file(s) · \(ev.targetIds.count) target(s)")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Text(ev.status)
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(ev.status == "done" ? .green : (ev.status.contains("fail") ? .red : .orange))
                    }
                    .padding(.vertical, 2)
                }
            }
        }
        .glassSurfaceCard()
    }

    // MARK: - Animation Studio & System Drag Note

    @ViewBuilder
    private func studioTab() -> some View {
        VStack(alignment: .leading, spacing: 12) {
            LazyVGrid(
                columns: [GridItem(.adaptive(minimum: 240), spacing: 12)],
                alignment: .leading,
                spacing: 12
            ) {
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Text("Animation Mode")
                            .font(.caption.weight(.semibold))
                            .lineLimit(1)
                        Spacer(minLength: 4)
                        Picker("", selection: $settings.portalAnimationMode) {
                            ForEach(PortalAnimationMode.allCases) { mode in
                                Text(mode.shortTitle).tag(mode)
                            }
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .frame(width: 132)
                        .onChange(of: settings.portalAnimationMode) { _, newMode in
                            model.portal.setAnimationMode(newMode)
                        }
                    }

                    HStack {
                        Text("Screen edge")
                            .font(.caption.weight(.semibold))
                            .lineLimit(1)
                        Spacer(minLength: 4)
                        Picker("", selection: $settings.portalEdge) {
                            ForEach(PortalEdge.allCases) { edge in
                                Text(edge.shortTitle).tag(edge)
                            }
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .frame(width: 156)
                    }

                    HStack(spacing: 8) {
                        Button {
                            model.triggerPortalDropDemo()
                        } label: {
                            Label("Preview Portal (⌥⌘P)", systemImage: "sparkles")
                                .font(.caption.weight(.semibold))
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 7)
                                .background(
                                    LinearGradient(
                                        colors: [
                                            Color(red: 0.42, green: 0.68, blue: 1.0),
                                            Color(red: 0.72, green: 0.50, blue: 0.98)
                                        ],
                                        startPoint: .leading,
                                        endPoint: .trailing
                                    ),
                                    in: RoundedRectangle(cornerRadius: 9, style: .continuous)
                                )
                                .foregroundStyle(.white)
                        }
                        .buttonStyle(.plain)
                        .contentShape(Rectangle())

                        Button {
                            model.triggerPortalCancelDemo()
                        } label: {
                            Label("Cancel", systemImage: "arrow.uturn.left")
                                .font(.caption.weight(.medium))
                                .padding(.horizontal, 12)
                                .padding(.vertical, 7)
                                .background(.white.opacity(0.09), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                        }
                        .buttonStyle(.plain)
                        .contentShape(Rectangle())
                    }

                    Button {
                        model.openPortalDebugWindow()
                    } label: {
                        Label("Open Animation Studio (⌥⌘D)", systemImage: "slider.horizontal.3")
                            .font(.caption.weight(.medium))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 6)
                            .background(.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .contentShape(Rectangle())
                }
                .glassSurfaceCard()

                VStack(alignment: .leading, spacing: 9) {
                    VStack(alignment: .leading, spacing: 3) {
                        HStack {
                            Text("Emerge Progress")
                                .font(.caption.weight(.medium))
                            Spacer()
                            Text("\(Int((model.portalManualProgress * 100).rounded()))%")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                        Slider(
                            value: Binding(
                                get: { model.portalManualProgress },
                                set: {
                                    model.portalManualProgress = $0
                                    model.updatePortalManualScrub()
                                }
                            ),
                            in: 0...1
                        )
                    }

                    VStack(alignment: .leading, spacing: 3) {
                        HStack {
                            Text(settings.portalEdge == .top ? "Horizontal Position" : "Vertical Position")
                                .font(.caption.weight(.medium))
                            Spacer()
                            Text("\(Int((model.portalManualY * 100).rounded()))%")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                        Slider(
                            value: Binding(
                                get: { model.portalManualY },
                                set: {
                                    model.portalManualY = $0
                                    model.updatePortalManualScrub()
                                }
                            ),
                            in: 0...1
                        )
                    }

                    HStack(spacing: 8) {
                        Button("Drop & Complete") {
                            model.finishPortalManual(drop: true)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(!model.portal.state.isPresented)

                        Button("Slide Out") {
                            model.finishPortalManual(drop: false)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(!model.portal.state.isPresented)
                    }

                    Toggle("Portal debug hotkey (⌥⌘P)", isOn: $settings.portalHotkeyEnabled)
                        .font(.caption)

                    Text(model.dragDetector.dragMonitorStatusNote)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .glassSurfaceCard()
            }
        }
    }

    private func iconForPlatform(_ platform: PortalPlatform) -> String {
        switch platform {
        case .mac: "laptopcomputer"
        case .windows: "desktopcomputer"
        case .android: "iphone.gen3"
        }
    }

    private func colorForStatus(_ status: PortalPeerStatus) -> Color {
        switch status {
        case .online: .green
        case .busy: .orange
        case .offline: .gray
        }
    }

    private func edgeBadge(_ title: String, tint: Color) -> some View {
        Text(title)
            .font(.system(size: 10, weight: .semibold))
            .lineLimit(1)
            .truncationMode(.tail)
            .padding(.horizontal, 6)
            .padding(.vertical, 3)
            .frame(maxWidth: 112)
            .background(tint.opacity(0.24), in: Capsule())
    }
}

private extension View {
    func glassSurfaceCard() -> some View {
        self
            .padding(12)
            .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(.white.opacity(0.065), in: RoundedRectangle(cornerRadius: 15, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 15, style: .continuous)
                    .strokeBorder(
                        LinearGradient(
                            colors: [.white.opacity(0.18), .white.opacity(0.06)],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        ),
                        lineWidth: 0.85
                    )
            }
    }
}
