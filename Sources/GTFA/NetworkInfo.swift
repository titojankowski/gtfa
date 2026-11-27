import Foundation

enum NetworkInfo {
    /// True when internet traffic leaves through a VPN tunnel.
    ///
    /// Asks the kernel which interface it would route a public address
    /// through (a UDP `connect` sends nothing; it only picks a route and a
    /// source address), then checks whether that interface is a tunnel
    /// (utun, ipsec, ppp, tun, tap, wg).
    ///
    /// Not the system "primary interface": WireGuard VPNs usually route
    /// 0.0.0.0/1 + 128.0.0.0/1 through a utun and leave en0 as primary, so
    /// that view says "no VPN" while every packet goes through one. And not
    /// "any tunnel is up": a split tunnel carries only its own subnet.
    static func vpnActive() -> Bool {
        guard let source = sourceAddress(toward: "1.1.1.1") else { return false }
        var addrs: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&addrs) == 0, let first = addrs else { return false }
        defer { freeifaddrs(addrs) }
        let prefixes = ["utun", "ipsec", "ppp", "tun", "tap", "wg"]
        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let ifa = cursor {
            defer { cursor = ifa.pointee.ifa_next }
            guard let addr = ifa.pointee.ifa_addr, addr.pointee.sa_family == UInt8(AF_INET) else { continue }
            let ip = addr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr.s_addr }
            guard ip == source else { continue }
            let name = String(cString: ifa.pointee.ifa_name)
            return prefixes.contains { name.hasPrefix($0) }
        }
        return false
    }

    /// The local IPv4 address the kernel would send from to reach `host`.
    private static func sourceAddress(toward host: String) -> in_addr_t? {
        let fd = socket(AF_INET, SOCK_DGRAM, 0)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var dest = sockaddr_in()
        dest.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        dest.sin_family = sa_family_t(AF_INET)
        dest.sin_port = in_port_t(53).bigEndian
        guard inet_pton(AF_INET, host, &dest.sin_addr) == 1 else { return nil }
        let connected = withUnsafePointer(to: &dest) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard connected == 0 else { return nil }
        var local = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let ok = withUnsafeMutablePointer(to: &local) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &len) }
        }
        return ok == 0 ? local.sin_addr.s_addr : nil
    }
}
