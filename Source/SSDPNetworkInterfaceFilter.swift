//
//  SSDPNetworkInterfaceFilter.swift
//  SwiftUPnP
//

import Darwin
import Foundation

public struct SSDPNetworkInterface: Equatable, Hashable, Sendable {
    public let name: String
    public let address: String
    public let interfaceIndex: UInt32
    public let flags: UInt32

    public init(name: String, address: String, interfaceIndex: UInt32, flags: UInt32) {
        self.name = name
        self.address = address
        self.interfaceIndex = interfaceIndex
        self.flags = flags
    }
}

public enum SSDPNetworkInterfaceFilter {
    private static let excludedInterfacePrefixes: [String] = [
        "lo",
        "utun",
        "ipsec",
        "ppp",
        "tun",
        "tap",
        "bridge",
        "awdl",
        "llw",
        "p2p",
        "anpi",
        "ap",
        "vmenet",
        "vmnet",
        "vboxnet",
        "docker",
        "feth",
        "gif",
        "stf",
        "xhc",
        "pktap",
    ]

    /// Enumerates active physical IPv4 network interfaces suitable for SSDP multicast discovery,
    /// filtering out loopback, VPN tunnels (`utun*`), virtual bridges (`bridge*`), Docker interfaces,
    /// and RFC 2544 Fake-IP addresses (`198.18.0.0/15`).
    public static func activePhysicalIPv4Interfaces() -> [SSDPNetworkInterface] {
        var ifaddrPointer: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddrPointer) == 0, let firstAddr = ifaddrPointer else {
            return []
        }
        defer { freeifaddrs(ifaddrPointer) }

        var candidates: [SSDPNetworkInterface] = []
        var cursor: UnsafeMutablePointer<ifaddrs>? = firstAddr
        while let current = cursor {
            defer { cursor = current.pointee.ifa_next }

            guard let addr = current.pointee.ifa_addr,
                  addr.pointee.sa_family == sa_family_t(AF_INET) else {
                continue
            }

            let name = String(cString: current.pointee.ifa_name)
            let flags = current.pointee.ifa_flags

            var hostname = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            let result = getnameinfo(
                addr,
                socklen_t(addr.pointee.sa_len),
                &hostname,
                socklen_t(hostname.count),
                nil,
                0,
                NI_NUMERICHOST
            )
            guard result == 0 else { continue }

            let address = String(cString: hostname)
            let index = if_nametoindex(name)
            candidates.append(
                SSDPNetworkInterface(
                    name: name,
                    address: address,
                    interfaceIndex: index,
                    flags: flags
                )
            )
        }

        return filter(candidates)
    }

    public static func filter(_ candidates: [SSDPNetworkInterface]) -> [SSDPNetworkInterface] {
        let requiredFlags = UInt32(IFF_UP | IFF_MULTICAST | IFF_RUNNING)
        let forbiddenFlags = UInt32(IFF_LOOPBACK | IFF_POINTOPOINT)

        var seen = Set<String>()
        var result: [SSDPNetworkInterface] = []

        for candidate in candidates {
            guard (candidate.flags & requiredFlags) == requiredFlags else { continue }
            guard (candidate.flags & forbiddenFlags) == 0 else { continue }
            guard !isExcludedInterfaceName(candidate.name) else { continue }
            guard isRoutableLANIPv4(candidate.address) else { continue }

            let dedupeKey = "\(candidate.name)|\(candidate.address)"
            if seen.insert(dedupeKey).inserted {
                result.append(candidate)
            }
        }

        return result.sorted {
            if $0.name != $1.name {
                return $0.name < $1.name
            }
            return $0.address < $1.address
        }
    }

    public static func isExcludedInterfaceName(_ name: String) -> Bool {
        let lowercased = name.lowercased()
        return excludedInterfacePrefixes.contains { lowercased.hasPrefix($0) }
    }

    public static func isRoutableLANIPv4(_ address: String) -> Bool {
        let parts = address.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return false }
        var octets: [UInt8] = []
        octets.reserveCapacity(4)
        for part in parts {
            guard let octet = UInt8(part) else { return false }
            octets.append(octet)
        }

        // 0.0.0.0/8 (unspecified)
        if octets[0] == 0 { return false }
        // 127.0.0.0/8 (loopback)
        if octets[0] == 127 { return false }
        // 169.254.0.0/16 (link-local / unassigned)
        if octets[0] == 169 && octets[1] == 254 { return false }
        // 198.18.0.0/15 (RFC 2544 benchmarking; widely used by Clash/Surge/mihomo Fake-IP VPNs)
        if octets[0] == 198 && (octets[1] == 18 || octets[1] == 19) { return false }
        // 224.0.0.0/4 (multicast) and 240.0.0.0/4 (reserved)
        if octets[0] >= 224 { return false }

        return true
    }
}

public enum SSDPLocalNetworkErrorClassifier {
    /// Returns `true` when `error` (or any nested underlying error) represents POSIX `EHOSTUNREACH` (errno 65),
    /// which macOS 15+ Local Network Privacy emits when local network access is denied.
    public static func isHostUnreachable(_ error: Error?) -> Bool {
        guard let error else { return false }

        if let posixError = error as? POSIXError, posixError.code == .EHOSTUNREACH {
            return true
        }

        let nsError = error as NSError
        if nsError.domain == NSPOSIXErrorDomain && nsError.code == Int(EHOSTUNREACH) {
            return true
        }

        if let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? Error {
            return isHostUnreachable(underlying)
        }

        return false
    }
}
