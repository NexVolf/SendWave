import AppKit
import CoreImage.CIFilterBuiltins
import SwiftUI

struct PairingQRView: View {
    let status: PortalServerStatus
    @Bindable var pairingStore: PortalPairingStore
    let onRefreshNetwork: () -> Void
    let onRevokeDevice: (String) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let pending = pairingStore.pendingApproval {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 6) {
                        Image(systemName: "iphone.radiowaves.left.and.right")
                            .foregroundStyle(.cyan)
                        Text("Approve New Phone?")
                            .font(.caption.weight(.semibold))
                    }
                    Text("\(pending.deviceName) · \(pending.remoteAddress)")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    if let sas = pending.sasDigits, !sas.isEmpty {
                        Text("Confirm SAS on phone: \(sas)")
                            .font(.caption.monospacedDigit().weight(.bold))
                            .foregroundStyle(.cyan)
                    }
                    HStack(spacing: 8) {
                        Button("Approve") {
                            pairingStore.resolvePendingApproval(approved: true)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(.cyan)
                        .controlSize(.small)

                        Button("Deny") {
                            pairingStore.resolvePendingApproval(approved: false)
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

            if status.isRunning, let ip = status.lanIP {
                VStack(alignment: .leading, spacing: 10) {
                    Picker("", selection: $pairingStore.showAPKQR) {
                        Text("Pair Peer").tag(false)
                        Text("Download APK").tag(true)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()

                    let qrString = pairingStore.showAPKQR
                        ? "http://\(ip):\(status.apkHttpPort)/sendwave.apk"
                        : pairPayloadURI(ip: ip)

                    HStack(alignment: .center, spacing: 18) {
                        if let qrImage = generateQRImage(from: qrString) {
                            Image(nsImage: qrImage)
                                .interpolation(.none)
                                .resizable()
                                .scaledToFit()
                                .frame(width: 146, height: 146)
                                .padding(9)
                                .background(.white, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                                .shadow(color: .black.opacity(0.28), radius: 10, y: 4)
                        }

                        VStack(alignment: .leading, spacing: 7) {
                            Text(pairingStore.showAPKQR ? "Install SendWave Android APK" : "Scan QR in SendWave App")
                                .font(.system(size: 14, weight: .semibold))

                            if pairingStore.showAPKQR {
                                if status.apkAvailable {
                                    HStack(spacing: 5) {
                                        Circle().fill(.green).frame(width: 7, height: 7)
                                        Text(apkBadgeText)
                                            .font(.caption.weight(.semibold))
                                            .foregroundStyle(.green)
                                    }
                                    .padding(.horizontal, 9)
                                    .padding(.vertical, 3)
                                    .background(.green.opacity(0.14), in: Capsule())
                                } else {
                                    Text("APK missing — run package-app.py")
                                        .font(.caption2)
                                        .foregroundStyle(.orange)
                                }
                                Text("http://\(ip):\(status.apkHttpPort)/sendwave.apk")
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                            } else {
                                Text("6-Digit PIN: \(pairingStore.activePairingPin6)")
                                    .font(.system(size: 16, weight: .bold, design: .rounded).monospacedDigit())
                                    .foregroundStyle(.cyan)
                                Text("Secret: \(pairingStore.activePairingSecret.prefix(16))…")
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(.secondary)
                                Text("Control WSS \(ip):\(status.wsPort)  ·  TLS Upload :\(status.httpPort)")
                                    .font(.caption2.monospacedDigit())
                                    .foregroundStyle(.secondary)
                                Text("Fingerprint: \(String(status.fingerprint.prefix(14)))…")
                                    .font(.caption2.monospacedDigit())
                                    .foregroundStyle(.tertiary)
                            }

                            HStack(spacing: 8) {
                                if !pairingStore.showAPKQR {
                                    Button("New Secret") {
                                        pairingStore.rotatePairingSecret()
                                    }
                                    .buttonStyle(.bordered)
                                    .controlSize(.small)
                                }

                                Button {
                                    NSPasteboard.general.clearContents()
                                    NSPasteboard.general.setString(qrString, forType: .string)
                                } label: {
                                    Label("Copy URL", systemImage: "doc.on.doc")
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                            }
                            .padding(.top, 2)
                        }
                    }

                    if !status.connectedDevices.isEmpty {
                        HStack(spacing: 6) {
                            Circle()
                                .fill(.green)
                                .frame(width: 7, height: 7)
                            Text("Connected: \(status.connectedDevices.joined(separator: ", "))")
                                .font(.caption2.weight(.medium))
                                .foregroundStyle(.green)
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(.green.opacity(0.12), in: Capsule())
                    }
                }
                .padding(10)
                .background(.white.opacity(0.055), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(.white.opacity(0.11), lineWidth: 0.75)
                }
            } else {
                HStack {
                    Image(systemName: "wifi.exclamationmark")
                        .foregroundStyle(.orange)
                    Text(status.errorMessage ?? "Starting LAN server…")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Retry") { onRefreshNetwork() }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                }
                .padding(10)
                .background(.white.opacity(0.055), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(.white.opacity(0.11), lineWidth: 0.75)
                }
            }

            if !pairingStore.pairedDevices.isEmpty {
                VStack(alignment: .leading, spacing: 7) {
                    Text("Paired Devices")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)

                    ForEach(pairingStore.pairedDevices) { device in
                        HStack(spacing: 8) {
                            Image(systemName: "iphone.gen3")
                                .font(.caption)
                                .foregroundStyle(.cyan)
                                .frame(width: 22, height: 22)
                                .background(.cyan.opacity(0.14), in: Circle())
                            VStack(alignment: .leading, spacing: 1) {
                                Text(device.name)
                                    .font(.caption.weight(.medium))
                                Text("Paired \(device.pairedAt.formatted(.relative(presentation: .named)))")
                                    .font(.caption2)
                                    .foregroundStyle(.tertiary)
                            }
                            Spacer()
                            Button("Revoke") {
                                onRevokeDevice(device.id)
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.mini)
                        }
                    }
                }
                .padding(10)
                .background(.white.opacity(0.055), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(.white.opacity(0.11), lineWidth: 0.75)
                }
            }
        }
    }

    private var apkBadgeText: String {
        let ver = status.apkVersionName.isEmpty || status.apkVersionName == "unknown"
            ? "Latest APK"
            : "v\(status.apkVersionName)"
        if status.apkSizeBytes > 0 {
            let mb = Double(status.apkSizeBytes) / (1024.0 * 1024.0)
            return String(format: "%@ · %.1f MB", ver, mb)
        }
        return ver
    }

    private func pairPayloadURI(ip: String) -> String {
        var comps = URLComponents()
        comps.scheme = "sendwave"
        comps.host = "pair"
        comps.queryItems = [
            URLQueryItem(name: "ip", value: ip),
            URLQueryItem(name: "port", value: "\(status.wsPort)"),
            URLQueryItem(name: "http", value: "\(status.httpPort)"),
            URLQueryItem(name: "secret", value: pairingStore.activePairingSecret),
            URLQueryItem(name: "fp", value: status.fingerprint)
        ]
        return comps.string ?? ""
    }

    private func generateQRImage(from text: String) -> NSImage? {
        let context = CIContext()
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(text.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage else { return nil }
        let scaled = output.transformed(by: CGAffineTransform(scaleX: 6, y: 6))
        guard let cgImage = context.createCGImage(scaled, from: scaled.extent) else { return nil }
        return NSImage(cgImage: cgImage, size: NSSize(width: 112, height: 112))
    }
}
