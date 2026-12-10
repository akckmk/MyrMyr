import Darwin
import Foundation

/// This Mac's IPv4 addresses, so the user can type one into the phone (handy over a VPN).
enum NetworkInfo {
    struct Address: Hashable {
        let interface: String
        let ip: String
        var kind: String {
            if interface.hasPrefix("utun") || interface.hasPrefix("ipsec") || interface.hasPrefix("ppp") || interface.hasPrefix("wg") {
                return "VPN"
            }
            if ip.hasPrefix("100.") , let second = Int(ip.split(separator: ".")[1]), (64...127).contains(second) {
                return "VPN" // Tailscale-style address
            }
            return interface.hasPrefix("en") ? "Wi-Fi / Ethernet" : interface
        }
    }

    static func addresses() -> [Address] {
        var result: [Address] = []
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let first = list else { return [] }
        defer { freeifaddrs(list) }
        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let entry = cursor {
            defer { cursor = entry.pointee.ifa_next }
            let flags = Int32(entry.pointee.ifa_flags)
            guard (flags & IFF_UP) != 0, (flags & IFF_LOOPBACK) == 0,
                  let addr = entry.pointee.ifa_addr, addr.pointee.sa_family == UInt8(AF_INET)
            else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            if getnameinfo(addr, socklen_t(addr.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 {
                let ip = String(cString: host)
                if ip.hasPrefix("169.254.") { continue } // self-assigned, not useful
                result.append(Address(interface: String(cString: entry.pointee.ifa_name), ip: ip))
            }
        }
        // Wi-Fi first, VPNs after.
        return result.sorted { ($0.kind == "VPN" ? 1 : 0, $0.interface) < ($1.kind == "VPN" ? 1 : 0, $1.interface) }
    }
}
