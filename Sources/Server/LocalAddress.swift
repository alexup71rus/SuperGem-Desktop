import Darwin
import Foundation
import Network

/// Bind to a single interface and accept peers from its local subnet only.
struct LocalAddress: Hashable, Identifiable, Sendable {
    let interface: String
    let ip: String
    let mask: UInt32

    var id: String { interface }
    var isLoopback: Bool { self == .loopback }
    static let loopback = Self(interface: "lo0", ip: "127.0.0.1", mask: .max)

    static func available() -> [LocalAddress] {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0 else { return [.loopback] }
        defer { freeifaddrs(list) }
        var result: [Self] = []
        var next = list
        while let entry = next {
            let item = entry.pointee
            next = item.ifa_next
            guard item.ifa_flags & UInt32(IFF_UP) != 0,
                  item.ifa_flags & UInt32(IFF_LOOPBACK | IFF_POINTOPOINT) == 0,
                  let address = item.ifa_addr, address.pointee.sa_family == AF_INET,
                  let mask = item.ifa_netmask, mask.pointee.sa_family == AF_INET else { continue }
            let name = String(cString: item.ifa_name)
            guard (name.hasPrefix("en") || name.hasPrefix("bridge")),
                  !result.contains(where: { $0.interface == name }) else { continue }
            let raw = address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr }
            var networkOrder = raw
            var buffer = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            guard inet_ntop(AF_INET, &networkOrder, &buffer, socklen_t(buffer.count)) != nil else { continue }
            let ip = String(cString: buffer)
            let netmask = mask.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr.s_addr.bigEndian }
            guard netmask != 0, Self.privateAddress(raw.s_addr.bigEndian) else { continue }
            result.append(Self(interface: name, ip: ip, mask: netmask))
        }
        return result.sorted {
            if $0.interface.hasPrefix("en") != $1.interface.hasPrefix("en") {
                return $0.interface.hasPrefix("en")
            }
            return $0.interface.localizedStandardCompare($1.interface) == .orderedAscending
        } + [.loopback]
    }

    private static func privateAddress(_ value: UInt32) -> Bool {
        value >> 24 == 10 || value >> 20 == 0xAC1 || value >> 16 == 0xC0A8
    }

    func accepts(_ peer: IPv4Address) -> Bool {
        guard let local = IPv4Address(ip) else { return false }
        let source = peer.rawValue.reduce(UInt32.zero) { $0 << 8 | UInt32($1) }
        let host = local.rawValue.reduce(UInt32.zero) { $0 << 8 | UInt32($1) }
        if isLoopback { return source == host }
        return Self.privateAddress(host) && Self.privateAddress(source) &&
            mask != 0 && (source & mask) == (host & mask)
    }

    func accepts(_ endpoint: NWEndpoint) -> Bool {
        guard case .hostPort(let host, _) = endpoint else { return false }
        switch host {
        case .ipv4(let peer): return accepts(peer)
        case .ipv6(let peer): return peer.asIPv4.map(accepts) ?? false
        default: return false
        }
    }
}
