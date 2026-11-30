import CryptoKit
import Darwin
import Foundation
import Network
import Security

struct PortalTLSIdentity: @unchecked Sendable {
    let secIdentity: SecIdentity
    let derCertificate: Data
    let sha256Fingerprint: String

    func makeTLSOptions() -> NWProtocolTLS.Options? {
        guard let nwIdentity = sec_identity_create(secIdentity) else {
            return nil
        }
        let options = NWProtocolTLS.Options()
        sec_protocol_options_set_local_identity(options.securityProtocolOptions, nwIdentity)
        sec_protocol_options_set_min_tls_protocol_version(options.securityProtocolOptions, .TLSv12)
        return options
    }
}

enum PortalIdentityManager {
    private static let passphrase = "edgeportal-local-identity"

    enum IdentityError: Error {
        case openSSLFailed(Int32)
        case importFailed(OSStatus)
        case missingIdentity
    }

    static func loadOrCreateIdentity(lanIP: String?) throws -> PortalTLSIdentity {
        let supportDir = FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask)
            .first!
            .appendingPathComponent("EdgeBar", isDirectory: true)
        try FileManager.default.createDirectory(at: supportDir, withIntermediateDirectories: true)

        let p12URL = supportDir.appendingPathComponent("portal-identity.p12")
        let derURL = supportDir.appendingPathComponent("portal-cert.der")

        // Keep the TLS identity stable across Wi-Fi / hotspot switches so pinned phones
        // retain trust even if the Mac restarts on a different network.
        if FileManager.default.fileExists(atPath: p12URL.path),
           FileManager.default.fileExists(atPath: derURL.path),
           let loaded = try? importIdentity(p12URL: p12URL, derURL: derURL) {
            return loaded
        }

        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("edgeportal-cert-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let keyPath = tmp.appendingPathComponent("key.pem").path
        let certPath = tmp.appendingPathComponent("cert.pem").path
        var sanEntries = ["DNS:EdgePortal.local"]
        let candidateIPs = Set((lanIP.map { [$0] } ?? []) + allLANIPv4s())
        for ip in candidateIPs.sorted() {
            sanEntries.append("IP:\(ip)")
        }
        let sanValue = sanEntries.joined(separator: ",")

        try runOpenSSL([
            "req", "-x509",
            "-newkey", "rsa:2048",
            "-nodes",
            "-keyout", keyPath,
            "-out", certPath,
            "-days", "3650",
            "-subj", "/CN=EdgePortal.local",
            "-addext", "subjectAltName=\(sanValue)"
        ])
        try runOpenSSL([
            "x509", "-in", certPath, "-outform", "der", "-out", derURL.path
        ])
        // Use 3DES/SHA1 PBE so Apple SecPKCS12Import imports cleanly without OpenSSL 3 PBES2 mismatch.
        try runOpenSSL([
            "pkcs12", "-export",
            "-out", p12URL.path,
            "-inkey", keyPath,
            "-in", certPath,
            "-passout", "pass:\(passphrase)",
            "-keypbe", "PBE-SHA1-3DES",
            "-certpbe", "PBE-SHA1-3DES",
            "-macalg", "sha1"
        ])

        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: p12URL.path)
        return try importIdentity(p12URL: p12URL, derURL: derURL)
    }

    static func primaryLANIPv4() -> String? {
        allLANIPv4s().first
    }

    static func allLANIPv4s() -> [String] {
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return [] }
        defer { freeifaddrs(ifaddr) }

        struct Candidate {
            let ip: String
            let rank: Int
        }

        let ignoredPrefixes = ["lo", "utun", "awdl", "llw", "gif", "stf", "anpi", "vmenet", "vmnet", "docker", "tun", "tap", "tailscale", "wg"]
        var candidates: [Candidate] = []
        var ptr: UnsafeMutablePointer<ifaddrs>? = first
        while let current = ptr {
            let interface = current.pointee
            let flags = Int32(interface.ifa_flags)
            let isUp = (flags & (IFF_UP | IFF_RUNNING)) == (IFF_UP | IFF_RUNNING)
            let isLoopback = (flags & IFF_LOOPBACK) != 0

            if isUp, !isLoopback, let addr = interface.ifa_addr, addr.pointee.sa_family == UInt8(AF_INET) {
                var hostname = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                let rc = getnameinfo(
                    addr,
                    socklen_t(addr.pointee.sa_len),
                    &hostname,
                    socklen_t(hostname.count),
                    nil,
                    0,
                    NI_NUMERICHOST
                )
                if rc == 0 {
                    let utf8Bytes = hostname.prefix(while: { $0 != 0 }).map { UInt8(bitPattern: $0) }
                    let ip = String(decoding: utf8Bytes, as: UTF8.self)
                    let name = String(cString: interface.ifa_name)
                    if isPrivateLANIPv4(ip) || isCGNATIPv4(ip),
                       !ignoredPrefixes.contains(where: { name.hasPrefix($0) }) {
                        let isLinkLocal = ip.hasPrefix("169.254.")
                        let ifaceScore: Int
                        if name == "en0" {
                            ifaceScore = 0
                        } else if name.hasPrefix("en") {
                            ifaceScore = 10
                        } else if name.hasPrefix("bridge") {
                            ifaceScore = 20
                        } else {
                            ifaceScore = 30
                        }
                        let addrScore = isLinkLocal ? 100 : (isCGNATIPv4(ip) ? 40 : 0)
                        candidates.append(Candidate(ip: ip, rank: ifaceScore + addrScore))
                    }
                }
            }
            ptr = interface.ifa_next
        }

        var seen = Set<String>()
        return candidates
            .sorted { $0.rank < $1.rank }
            .compactMap { seen.insert($0.ip).inserted ? $0.ip : nil }
    }

    static func isLANHost(_ host: String) -> Bool {
        var trimmed = host.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("[") && trimmed.hasSuffix("]") {
            trimmed = String(trimmed.dropFirst().dropLast())
        }
        trimmed = trimmed.split(separator: "%").first.map(String.init) ?? trimmed
        if trimmed.lowercased().hasPrefix("::ffff:") {
            trimmed = String(trimmed.dropFirst(7))
        }
        if trimmed == "127.0.0.1" || trimmed == "::1" || trimmed == "localhost" {
            return true
        }
        if isPrivateLANIPv4(trimmed) || isSameLocalSubnetIPv4(trimmed) {
            return true
        }
        let lower = trimmed.lowercased()
        return lower.hasPrefix("fe80:") || lower.hasPrefix("fc") || lower.hasPrefix("fd")
    }

    private static func isPrivateLANIPv4(_ ip: String) -> Bool {
        let parts = ip.split(separator: ".").compactMap { Int($0) }
        guard parts.count == 4 else { return false }
        let (a, b) = (parts[0], parts[1])
        if a == 10 { return true }
        if a == 172 && (16...31).contains(b) { return true }
        if a == 192 && b == 168 { return true }
        if a == 169 && b == 254 { return true }
        return false
    }

    private static func isCGNATIPv4(_ ip: String) -> Bool {
        let parts = ip.split(separator: ".").compactMap { Int($0) }
        guard parts.count == 4 else { return false }
        return parts[0] == 100 && (64...127).contains(parts[1])
    }

    private static func isSameLocalSubnetIPv4(_ ip: String) -> Bool {
        var peerAddr = in_addr()
        guard inet_pton(AF_INET, ip, &peerAddr) == 1 else { return false }

        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return false }
        defer { freeifaddrs(ifaddr) }

        var ptr: UnsafeMutablePointer<ifaddrs>? = first
        while let current = ptr {
            let interface = current.pointee
            let flags = Int32(interface.ifa_flags)
            let isUp = (flags & (IFF_UP | IFF_RUNNING)) == (IFF_UP | IFF_RUNNING)
            let isLoopback = (flags & IFF_LOOPBACK) != 0
            if isUp, !isLoopback,
               let addr = interface.ifa_addr, addr.pointee.sa_family == UInt8(AF_INET),
               let mask = interface.ifa_netmask, mask.pointee.sa_family == UInt8(AF_INET) {
                let localBits = addr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr.s_addr }
                let maskBits = mask.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr.s_addr }
                if maskBits != 0 && (peerAddr.s_addr & maskBits) == (localBits & maskBits) {
                    return true
                }
            }
            ptr = interface.ifa_next
        }
        return false
    }

    private static func importIdentity(p12URL: URL, derURL: URL) throws -> PortalTLSIdentity {
        let p12Data = try Data(contentsOf: p12URL) as CFData
        let derData = try Data(contentsOf: derURL)
        var items: CFArray?
        let status = SecPKCS12Import(
            p12Data,
            [kSecImportExportPassphrase as String: passphrase] as CFDictionary,
            &items
        )
        guard status == errSecSuccess else {
            throw IdentityError.importFailed(status)
        }
        guard let list = items as? [[String: Any]],
              let rawIdentity = list.first?[kSecImportItemIdentity as String] else {
            throw IdentityError.missingIdentity
        }
        let secIdentity = rawIdentity as! SecIdentity
        let fingerprint = SHA256.hash(data: derData).map { String(format: "%02x", $0) }.joined()
        return PortalTLSIdentity(
            secIdentity: secIdentity,
            derCertificate: derData,
            sha256Fingerprint: fingerprint
        )
    }

    private static func runOpenSSL(_ arguments: [String]) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/openssl")
        process.arguments = arguments
        process.standardOutput = Pipe()
        process.standardError = Pipe()
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw IdentityError.openSSLFailed(process.terminationStatus)
        }
    }
}
