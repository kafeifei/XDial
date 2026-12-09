import Darwin
import Foundation
import Network
@preconcurrency import NetworkExtension
#if canImport(Libbox)
@preconcurrency import Libbox
#endif

private final class LockedErrorBox: @unchecked Sendable {
    private let lock = NSLock()
    var error: Error?
    func store(_ err: Error?) {
        lock.lock()
        error = err
        lock.unlock()
    }
}

/// Shared `NEPacketTunnelProvider` platform bridge across macOS, iOS, and tvOS.
public final class ExtensionPlatformInterface: NSObject, @unchecked Sendable {
    private struct UnderlayPathState: Equatable {
        var name: String
        var index: Int32
        var primaryIPSetSummary: String
        var physicalIPv6: Bool
    }

    private weak var provider: NEPacketTunnelProvider?
    private let stateLock = NSLock()
    private var myInterfaces: Set<String> = []
    private var pathMonitor: NWPathMonitor?
    private var lastUnderlayState: UnderlayPathState?
    private var _onUnderlayAddressChanged: (() -> Void)?
    private let monitorQueue = DispatchQueue(label: "com.kafeifei.xdial.extension.path-monitor")

    public var onUnderlayAddressChanged: (() -> Void)? {
        get {
            stateLock.lock()
            defer { stateLock.unlock() }
            return _onUnderlayAddressChanged
        }
        set {
            stateLock.lock()
            _onUnderlayAddressChanged = newValue
            stateLock.unlock()
        }
    }

    #if canImport(Libbox)
    private var interfaceListener: (any LibboxInterfaceUpdateListenerProtocol)?
    #endif

    public init(provider: NEPacketTunnelProvider) {
        self.provider = provider
        super.init()
    }

    deinit {
        stopMonitoring()
    }

    public func stopMonitoring() {
        stopInterfaceMonitor()
        stateLock.lock()
        _onUnderlayAddressChanged = nil
        stateLock.unlock()
    }

    private func stopInterfaceMonitor() {
        stateLock.lock()
        let monitor = pathMonitor
        pathMonitor = nil
        lastUnderlayState = nil
        #if canImport(Libbox)
        interfaceListener = nil
        #endif
        stateLock.unlock()
        monitor?.cancel()
    }

    private func isMyInterface(_ name: String) -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return myInterfaces.contains(name)
    }

    private static func isCellularPointToPointInterface(_ lowerName: String) -> Bool {
        lowerName.hasPrefix("pdp_ip")
    }

    private func isExcludedUnderlayInterfaceName(_ name: String) -> Bool {
        if name.isEmpty || isMyInterface(name) {
            return true
        }
        let lower = name.lowercased()
        return lower.hasPrefix("lo") ||
            lower.hasPrefix("utun") ||
            lower.hasPrefix("awdl") ||
            lower.hasPrefix("llw") ||
            lower.hasPrefix("anpi") ||
            lower.hasPrefix("gif") ||
            lower.hasPrefix("stf") ||
            lower.hasPrefix("xhc") ||
            lower.hasPrefix("ppp") ||
            lower.hasPrefix("ipsec")
    }

    /// Returns true only when an active physical (non-loopback, non-tunnel; cellular pdp_ip* allowed)
    /// interface holds a global unicast IPv6 address (2000::/3). Prevents installing a fake
    /// IPv6 default route on utun that would defeat Happy Eyeballs on IPv4-only Wi-Fi/Ethernet.
    private func hasPhysicalGlobalIPv6() -> Bool {
        var ifaddrsPtr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddrsPtr) == 0, let firstAddr = ifaddrsPtr else {
            return false
        }
        defer { freeifaddrs(firstAddr) }

        var cursor: UnsafeMutablePointer<ifaddrs>? = firstAddr
        while let entry = cursor {
            defer { cursor = entry.pointee.ifa_next }
            guard let cName = entry.pointee.ifa_name,
                  let addr = entry.pointee.ifa_addr,
                  addr.pointee.sa_family == UInt8(AF_INET6) else {
                continue
            }
            let name = String(cString: cName)
            let lower = name.lowercased()
            let flags = Int32(entry.pointee.ifa_flags)
            if (flags & Int32(IFF_UP)) == 0 ||
                (flags & Int32(IFF_LOOPBACK)) != 0 ||
                ((flags & Int32(IFF_POINTOPOINT)) != 0 && !Self.isCellularPointToPointInterface(lower)) ||
                isExcludedUnderlayInterfaceName(name) {
                continue
            }
            if let (firstByte, _) = Self.readIPv6HeaderBytes(addr: addr),
               (firstByte & 0xE0) == 0x20 {
                return true
            }
        }
        return false
    }

    // MARK: - Safe Unaligned Sockaddr Helpers

    internal static func readIPv6HeaderBytes(addr: UnsafePointer<sockaddr>) -> (first: UInt8, second: UInt8)? {
        guard addr.pointee.sa_family == UInt8(AF_INET6) else {
            return nil
        }
        let rawLen = Int(addr.pointee.sa_len)
        let effectiveLen = rawLen == 0 ? MemoryLayout<sockaddr_in6>.size : rawLen
        guard effectiveLen >= 24 else {
            return nil
        }
        let rawAddr = UnsafeRawPointer(addr)
        let first = rawAddr.load(fromByteOffset: 8, as: UInt8.self)
        let second = rawAddr.load(fromByteOffset: 9, as: UInt8.self)
        return (first, second)
    }

    internal static func formatIPv4Address(addr: UnsafePointer<sockaddr>) -> String? {
        guard addr.pointee.sa_family == UInt8(AF_INET) else {
            return nil
        }
        let rawLen = Int(addr.pointee.sa_len)
        let effectiveLen = rawLen == 0 ? MemoryLayout<sockaddr_in>.size : rawLen
        guard effectiveLen >= 8 else {
            return nil
        }
        let rawAddr = UnsafeRawPointer(addr)
        let b0 = rawAddr.load(fromByteOffset: 4, as: UInt8.self)
        let b1 = rawAddr.load(fromByteOffset: 5, as: UInt8.self)
        let b2 = rawAddr.load(fromByteOffset: 6, as: UInt8.self)
        let b3 = rawAddr.load(fromByteOffset: 7, as: UInt8.self)
        return "\(b0).\(b1).\(b2).\(b3)"
    }

    internal static func formatIPv6Address(addr: UnsafePointer<sockaddr>) -> String? {
        guard addr.pointee.sa_family == UInt8(AF_INET6) else {
            return nil
        }
        let rawLen = Int(addr.pointee.sa_len)
        let effectiveLen = rawLen == 0 ? MemoryLayout<sockaddr_in6>.size : rawLen
        guard effectiveLen >= 24 else {
            return nil
        }
        let rawAddr = UnsafeRawPointer(addr)
        var ipv6 = in6_addr()
        withUnsafeMutableBytes(of: &ipv6) { dst in
            dst.copyBytes(from: UnsafeRawBufferPointer(start: rawAddr.advanced(by: 8), count: 16))
        }
        var cBuffer = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
        return cBuffer.withUnsafeMutableBufferPointer { dstBuf in
            withUnsafeBytes(of: &ipv6) { srcRaw in
                guard let dstBase = dstBuf.baseAddress,
                      let srcBase = srcRaw.baseAddress,
                      inet_ntop(AF_INET6, srcBase, dstBase, socklen_t(dstBuf.count)) != nil else {
                    return nil
                }
                return String(cString: dstBase)
            }
        }
    }

    internal static func formatIPv4CIDR(addr: UnsafePointer<sockaddr>, mask: UnsafePointer<sockaddr>?) -> String? {
        guard let ipString = formatIPv4Address(addr: addr) else {
            return nil
        }
        var prefixLength = 32
        if let mask, mask.pointee.sa_family == UInt8(AF_INET) {
            let rawMask = UnsafeRawPointer(mask)
            let rawLen = Int(mask.pointee.sa_len)
            let effectiveLen = rawLen == 0 ? MemoryLayout<sockaddr_in>.size : rawLen
            let available = min(max(effectiveLen - 4, 0), 4)
            var bits = 0
            for offset in 0..<available {
                bits += rawMask.load(fromByteOffset: 4 + offset, as: UInt8.self).nonzeroBitCount
            }
            prefixLength = bits
        }
        return "\(ipString)/\(prefixLength)"
    }

    internal static func formatIPv6CIDR(addr: UnsafePointer<sockaddr>, mask: UnsafePointer<sockaddr>?) -> String? {
        guard let ipString = formatIPv6Address(addr: addr) else {
            return nil
        }
        var prefixLength = 128
        if let mask, mask.pointee.sa_family == UInt8(AF_INET6) {
            let rawMask = UnsafeRawPointer(mask)
            let rawLen = Int(mask.pointee.sa_len)
            let effectiveLen = rawLen == 0 ? MemoryLayout<sockaddr_in6>.size : rawLen
            let available = min(max(effectiveLen - 8, 0), 16)
            var bits = 0
            for offset in 0..<available {
                bits += rawMask.load(fromByteOffset: 8 + offset, as: UInt8.self).nonzeroBitCount
            }
            prefixLength = bits
        }
        return "\(ipString)/\(prefixLength)"
    }
}

#if canImport(Libbox)
extension ExtensionPlatformInterface: LibboxPlatformInterfaceProtocol {
    public func localDNSTransport() -> (any LibboxLocalDNSTransportProtocol)? {
        // Returning nil lets sing-box use its native Darwin local resolver (mDNSResponder
        // bound to the active physical default interface) without extra FFI hops.
        nil
    }

    public func usePlatformAutoDetectControl() -> Bool {
        false
    }

    public func autoDetectControl(_ fd: Int32) throws {
        _ = fd
    }

    public func openTun(_ options: (any LibboxTunOptionsProtocol)?, ret0_: UnsafeMutablePointer<Int32>?) throws {
        guard let provider else {
            throw NSError(domain: "com.kafeifei.xdial.tunnel", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "NEPacketTunnelProvider 已释放"
            ])
        }
        guard let options, let ret0_ else {
            throw NSError(domain: "com.kafeifei.xdial.tunnel", code: 2, userInfo: [
                NSLocalizedDescriptionKey: "TunOptions 参数为空"
            ])
        }

        let settings = NEPacketTunnelNetworkSettings(tunnelRemoteAddress: "127.0.0.1")
        let mtu = options.getMTU()
        if mtu > 0 {
            settings.mtu = NSNumber(value: mtu)
        }

        let autoRoute = options.getAutoRoute()
        let physicalIPv6 = hasPhysicalGlobalIPv6()

        let inet4Addresses = drainRoutePrefixes(options.getInet4Address())
        if !inet4Addresses.isEmpty {
            let ipv4 = NEIPv4Settings(
                addresses: inet4Addresses.map { $0.address() },
                subnetMasks: inet4Addresses.map { $0.mask() }
            )
            if autoRoute {
                let explicitRoutes = drainRoutePrefixes(options.getInet4RouteAddress())
                let autoRoutes = drainRoutePrefixes(options.getInet4RouteRange())
                let chosenRoutes = !explicitRoutes.isEmpty ? explicitRoutes : autoRoutes
                if chosenRoutes.isEmpty {
                    ipv4.includedRoutes = [NEIPv4Route.default()]
                } else {
                    ipv4.includedRoutes = chosenRoutes.map { prefix in
                        NEIPv4Route(destinationAddress: prefix.address(), subnetMask: prefix.mask())
                    }
                }
                let excluded = drainRoutePrefixes(options.getInet4RouteExcludeAddress())
                var ipv4ExcludedRoutes = excluded.map { prefix in
                    NEIPv4Route(destinationAddress: prefix.address(), subnetMask: prefix.mask())
                }
                Self.appendStandardIPv4Exclusions(&ipv4ExcludedRoutes)
                ipv4.excludedRoutes = ipv4ExcludedRoutes
            }
            settings.ipv4Settings = ipv4
        }

        let inet6Addresses = drainRoutePrefixes(options.getInet6Address())
        if !inet6Addresses.isEmpty && physicalIPv6 {
            let ipv6 = NEIPv6Settings(
                addresses: inet6Addresses.map { $0.address() },
                networkPrefixLengths: inet6Addresses.map { NSNumber(value: Int($0.prefix())) }
            )
            if autoRoute {
                let explicitRoutes = drainRoutePrefixes(options.getInet6RouteAddress())
                let autoRoutes = drainRoutePrefixes(options.getInet6RouteRange())
                let chosenRoutes = !explicitRoutes.isEmpty ? explicitRoutes : autoRoutes
                if chosenRoutes.isEmpty {
                    ipv6.includedRoutes = [NEIPv6Route.default()]
                } else {
                    ipv6.includedRoutes = chosenRoutes.map { prefix in
                        NEIPv6Route(destinationAddress: prefix.address(), networkPrefixLength: NSNumber(value: Int(prefix.prefix())))
                    }
                }
                let excluded = drainRoutePrefixes(options.getInet6RouteExcludeAddress())
                var ipv6ExcludedRoutes = excluded.map { prefix in
                    NEIPv6Route(destinationAddress: prefix.address(), networkPrefixLength: NSNumber(value: Int(prefix.prefix())))
                }
                Self.appendStandardIPv6Exclusions(&ipv6ExcludedRoutes)
                ipv6.excludedRoutes = ipv6ExcludedRoutes
            }
            settings.ipv6Settings = ipv6
        } else if !inet6Addresses.isEmpty && !physicalIPv6 {
            // Keep utun's ULA IPv6 address (e.g. fd00::1) assigned so sing-tun's dual-stack TCP6
            // listener binds without EADDRNOTAVAIL, while omitting ::/0 default routing on IPv4-only networks.
            let ipv6 = NEIPv6Settings(
                addresses: inet6Addresses.map { $0.address() },
                networkPrefixLengths: inet6Addresses.map { NSNumber(value: Int($0.prefix())) }
            )
            ipv6.includedRoutes = []
            if autoRoute {
                var ipv6ExcludedRoutes: [NEIPv6Route] = []
                Self.appendStandardIPv6Exclusions(&ipv6ExcludedRoutes)
                ipv6.excludedRoutes = ipv6ExcludedRoutes
            }
            settings.ipv6Settings = ipv6
        } else if inet6Addresses.isEmpty && physicalIPv6 {
            // Roamed from an IPv4-only cold start into a dual-stack network (e.g. 5G cellular)
            // while the host app is suspended: capture ::/0 on utun to prevent cellular IPv6 bypass leaks.
            let ipv6 = NEIPv6Settings(
                addresses: ["fd00::1"],
                networkPrefixLengths: [126]
            )
            if autoRoute {
                ipv6.includedRoutes = [NEIPv6Route.default()]
                var ipv6ExcludedRoutes: [NEIPv6Route] = []
                Self.appendStandardIPv6Exclusions(&ipv6ExcludedRoutes)
                ipv6.excludedRoutes = ipv6ExcludedRoutes
            }
            settings.ipv6Settings = ipv6
        }

        var dnsServers: [String] = []
        if let dnsIter = try? options.getDNSServerAddress() {
            dnsServers = drainStrings(dnsIter)
        }
        if !physicalIPv6 {
            dnsServers.removeAll { $0.contains(":") }
        }
        if dnsServers.isEmpty {
            dnsServers = ["198.18.0.2"]
        }
        let dnsSettings = NEDNSSettings(servers: dnsServers)
        dnsSettings.matchDomains = [""]
        settings.dnsSettings = dnsSettings

        if options.isHTTPProxyEnabled() {
            let proxySettings = NEProxySettings()
            let server = NEProxyServer(
                address: options.getHTTPProxyServer(),
                port: Int(options.getHTTPProxyServerPort())
            )
            proxySettings.httpEnabled = true
            proxySettings.httpServer = server
            proxySettings.httpsEnabled = true
            proxySettings.httpsServer = server
            let bypass = drainStrings(options.getHTTPProxyBypassDomain())
            if !bypass.isEmpty {
                proxySettings.exceptionList = bypass
            }
            let matchDomains = drainStrings(options.getHTTPProxyMatchDomain())
            if !matchDomains.isEmpty {
                proxySettings.matchDomains = matchDomains
            }
            settings.proxySettings = proxySettings
        }

        let semaphore = DispatchSemaphore(value: 0)
        let errorBox = LockedErrorBox()
        provider.setTunnelNetworkSettings(settings) { error in
            errorBox.store(error)
            semaphore.signal()
        }
        if semaphore.wait(timeout: .now() + 15) == .timedOut {
            throw NSError(domain: "com.kafeifei.xdial.tunnel", code: 15, userInfo: [
                NSLocalizedDescriptionKey: "提交系统隧道网络设置超时（15 秒）"
            ])
        }

        if let applyError = errorBox.error {
            throw applyError
        }

        let tunFD = resolveActiveTunnelFileDescriptor(
            expectedIPv4: inet4Addresses.first?.address(),
            expectedIPv6: settings.ipv6Settings?.addresses.first
        )
        guard tunFD >= 0 else {
            throw NSError(domain: "com.kafeifei.xdial.tunnel", code: 3, userInfo: [
                NSLocalizedDescriptionKey: "无法获取 utun 文件描述符"
            ])
        }
        if let utunName = queryUtunInterfaceName(fd: tunFD) {
            registerMyInterface(utunName)
        }
        ret0_.pointee = tunFD
    }

    public func findConnectionOwner(
        _ ipProtocol: Int32,
        sourceAddress: String?,
        sourcePort: Int32,
        destinationAddress: String?,
        destinationPort: Int32
    ) throws -> LibboxConnectionOwner {
        _ = (ipProtocol, sourceAddress, sourcePort, destinationAddress, destinationPort)
        throw NSError(domain: "com.kafeifei.xdial.tunnel", code: 4, userInfo: [
            NSLocalizedDescriptionKey: "Platform connection owner lookup is unavailable"
        ])
    }

    public func startDefaultInterfaceMonitor(_ listener: (any LibboxInterfaceUpdateListenerProtocol)?) throws {
        guard let listener else { return }

        let monitor = NWPathMonitor()
        stateLock.lock()
        self.pathMonitor?.cancel()
        self.pathMonitor = monitor
        self.interfaceListener = listener
        stateLock.unlock()

        monitor.pathUpdateHandler = { [weak self] path in
            guard let self else { return }
            self.stateLock.lock()
            let activeListener = self.interfaceListener
            self.stateLock.unlock()
            if let activeListener {
                self.handlePathUpdate(path, listener: activeListener)
            }
        }
        monitor.start(queue: monitorQueue)
    }

    public func closeDefaultInterfaceMonitor(_ listener: (any LibboxInterfaceUpdateListenerProtocol)?) throws {
        _ = listener
        stopInterfaceMonitor()
    }

    public func getInterfaces() throws -> any LibboxNetworkInterfaceIteratorProtocol {
        stateLock.lock()
        let activeMonitor = pathMonitor
        stateLock.unlock()
        let currentInterfaces = activeMonitor?.currentPath.availableInterfaces ?? []
        var activePathNames: Set<String> = []
        var typeByName: [String: Int32] = [:]
        for iface in currentInterfaces {
            activePathNames.insert(iface.name)
            switch iface.type {
            case .wifi:
                typeByName[iface.name] = LibboxInterfaceTypeWIFI
            case .cellular:
                typeByName[iface.name] = LibboxInterfaceTypeCellular
            case .wiredEthernet:
                typeByName[iface.name] = LibboxInterfaceTypeEthernet
            default:
                typeByName[iface.name] = LibboxInterfaceTypeOther
            }
        }

        var ifaddrsPtr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddrsPtr) == 0, let firstAddr = ifaddrsPtr else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        defer { freeifaddrs(firstAddr) }

        struct InterfaceAccumulator {
            var index: Int32
            var flags: Int32
            var mtu: Int32
            var addresses: [String]
        }

        var accumulators: [String: InterfaceAccumulator] = [:]
        var cursor: UnsafeMutablePointer<ifaddrs>? = firstAddr
        while let entry = cursor {
            defer { cursor = entry.pointee.ifa_next }
            guard let cName = entry.pointee.ifa_name else { continue }
            let name = String(cString: cName)
            let lower = name.lowercased()
            let flags = Int32(entry.pointee.ifa_flags)
            let isCellularP2P = Self.isCellularPointToPointInterface(lower) || typeByName[name] == LibboxInterfaceTypeCellular
            if (flags & Int32(IFF_UP)) == 0 ||
                (flags & Int32(IFF_LOOPBACK)) != 0 ||
                ((flags & Int32(IFF_POINTOPOINT)) != 0 && !isCellularP2P) ||
                isExcludedUnderlayInterfaceName(name) {
                continue
            }

            let index = Int32(if_nametoindex(cName))
            guard index > 0 else { continue }

            var acc = accumulators[name] ?? InterfaceAccumulator(
                index: index,
                flags: flags,
                mtu: queryInterfaceMTU(name: name),
                addresses: []
            )

            if let addr = entry.pointee.ifa_addr {
                let family = addr.pointee.sa_family
                if family == UInt8(AF_INET), let cidr = Self.formatIPv4CIDR(addr: addr, mask: entry.pointee.ifa_netmask) {
                    acc.addresses.append(cidr)
                } else if family == UInt8(AF_INET6), let cidr = Self.formatIPv6CIDR(addr: addr, mask: entry.pointee.ifa_netmask) {
                    acc.addresses.append(cidr)
                }
            }
            accumulators[name] = acc
        }

        var items: [LibboxNetworkInterface] = []
        for (name, acc) in accumulators.sorted(by: { $0.value.index < $1.value.index }) {
            guard !acc.addresses.isEmpty || activePathNames.contains(name) else { continue }
            let item = LibboxNetworkInterface()
            item.index = acc.index
            item.mtu = acc.mtu
            item.name = name
            item.flags = acc.flags
            item.type = typeByName[name] ?? LibboxInterfaceTypeOther
            item.addresses = StringIteratorAdapter(acc.addresses)
            item.dnsServer = StringIteratorAdapter([])
            item.gateway = StringIteratorAdapter([])
            item.metered = false
            items.append(item)
        }
        return NetworkInterfaceIteratorAdapter(items)
    }

    public func underNetworkExtension() -> Bool {
        true
    }

    public func includeAllNetworks() -> Bool {
        false
    }

    public func readWIFIState() -> LibboxWIFIState? {
        nil
    }

    public func clearDNSCache() {}

    public func send(_ notification: LibboxNotification?) throws {
        _ = notification
    }

    public func cancelNotification(_ identifier: String?, typeID: Int32) throws {
        _ = (identifier, typeID)
    }

    public func startNeighborMonitor(_ listener: (any LibboxNeighborUpdateListenerProtocol)?) throws {
        _ = listener
    }

    public func closeNeighborMonitor(_ listener: (any LibboxNeighborUpdateListenerProtocol)?) throws {
        _ = listener
    }

    public func registerMyInterface(_ name: String?) {
        guard let name, !name.isEmpty else { return }
        stateLock.lock()
        let inserted = myInterfaces.insert(name).inserted
        let hasActiveMonitor = pathMonitor != nil && interfaceListener != nil
        stateLock.unlock()
        if inserted, hasActiveMonitor {
            monitorQueue.async { [weak self] in
                guard let self else { return }
                self.stateLock.lock()
                let monitor = self.pathMonitor
                let activeListener = self.interfaceListener
                self.stateLock.unlock()
                if let monitor, let activeListener {
                    self.handlePathUpdate(monitor.currentPath, listener: activeListener)
                }
            }
        }
    }

    public func usePlatformShell() -> Bool {
        false
    }

    public func checkPlatformShell() throws {
        throw NSError(domain: "com.kafeifei.xdial.tunnel", code: 5, userInfo: [
            NSLocalizedDescriptionKey: "Platform shell is not enabled"
        ])
    }

    public func openShellSession(
        _ user: LibboxPlatformUser?,
        command: String?,
        environ: (any LibboxStringIteratorProtocol)?,
        term: String?,
        rows: Int32,
        cols: Int32
    ) throws -> any LibboxShellSessionProtocol {
        _ = (user, command, environ, term, rows, cols)
        throw NSError(domain: "com.kafeifei.xdial.tunnel", code: 6, userInfo: [
            NSLocalizedDescriptionKey: "Platform shell is not supported"
        ])
    }

    public func lookupUser(_ username: String?) throws -> LibboxPlatformUser {
        _ = username
        throw NSError(domain: "com.kafeifei.xdial.tunnel", code: 7, userInfo: [
            NSLocalizedDescriptionKey: "Platform user lookup is not supported"
        ])
    }

    public func lookupSFTPServer(_ error: NSErrorPointer) -> String {
        _ = error
        return ""
    }

    public func readSystemSSHHostKey(_ error: NSErrorPointer) -> String {
        _ = error
        return ""
    }

    public func tailscaleHostname() -> String {
        #if os(macOS)
        return Host.current().localizedName ?? ProcessInfo.processInfo.hostName
        #else
        let raw = ProcessInfo.processInfo.hostName.trimmingCharacters(in: .whitespacesAndNewlines)
        if raw.isEmpty || raw.lowercased().hasPrefix("localhost") {
            return "xdial-\(BuildIdentity.platform.rawValue)"
        }
        return raw
        #endif
    }

    public func usePlatformBridge() -> Bool {
        false
    }

    public func createBridge(_ options: LibboxBridgeOptions?) throws -> any LibboxBridgeSessionProtocol {
        _ = options
        throw NSError(domain: "com.kafeifei.xdial.tunnel", code: 8, userInfo: [
            NSLocalizedDescriptionKey: "Platform bridge is not supported"
        ])
    }

    // MARK: - Path & Socket Helpers

    private static func appendStandardIPv4Exclusions(_ routes: inout [NEIPv4Route]) {
        let mandatory: [(dest: String, mask: String)] = [
            ("169.254.0.0", "255.255.0.0"),
            ("224.0.0.0", "240.0.0.0"),
            ("255.255.255.255", "255.255.255.255")
        ]
        for entry in mandatory where !routes.contains(where: {
            $0.destinationAddress == entry.dest && $0.destinationSubnetMask == entry.mask
        }) {
            routes.append(NEIPv4Route(destinationAddress: entry.dest, subnetMask: entry.mask))
        }
    }

    private static func appendStandardIPv6Exclusions(_ routes: inout [NEIPv6Route]) {
        let mandatory: [(dest: String, prefix: Int)] = [
            ("fe80::", 10),
            ("ff00::", 8)
        ]
        for entry in mandatory where !routes.contains(where: {
            $0.destinationAddress.lowercased() == entry.dest && $0.destinationNetworkPrefixLength.intValue == entry.prefix
        }) {
            routes.append(NEIPv6Route(destinationAddress: entry.dest, networkPrefixLength: NSNumber(value: entry.prefix)))
        }
    }

    private func queryPrimaryIPSetSummaryAndPhysicalIPv6(primaryName: String) -> (summary: String, physicalIPv6: Bool) {
        var ifaddrsPtr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddrsPtr) == 0, let firstAddr = ifaddrsPtr else {
            return ("", false)
        }
        defer { freeifaddrs(firstAddr) }

        var primaryAddresses: Set<String> = []
        var hasGlobalV6 = false
        var cursor: UnsafeMutablePointer<ifaddrs>? = firstAddr
        while let entry = cursor {
            defer { cursor = entry.pointee.ifa_next }
            guard let cName = entry.pointee.ifa_name,
                  let addr = entry.pointee.ifa_addr else {
                continue
            }
            let name = String(cString: cName)
            let lower = name.lowercased()
            let flags = Int32(entry.pointee.ifa_flags)
            if (flags & Int32(IFF_UP)) == 0 ||
                (flags & Int32(IFF_LOOPBACK)) != 0 ||
                ((flags & Int32(IFF_POINTOPOINT)) != 0 && !Self.isCellularPointToPointInterface(lower)) ||
                isExcludedUnderlayInterfaceName(name) {
                continue
            }

            let family = addr.pointee.sa_family
            if family == UInt8(AF_INET6) {
                guard let (firstByte, secondByte) = Self.readIPv6HeaderBytes(addr: addr) else {
                    continue
                }
                if (firstByte & 0xE0) == 0x20 {
                    hasGlobalV6 = true
                }
                let isLinkLocal = firstByte == 0xFE && (secondByte & 0xC0) == 0x80
                if name == primaryName, !isLinkLocal, let cidr = Self.formatIPv6CIDR(addr: addr, mask: entry.pointee.ifa_netmask) {
                    primaryAddresses.insert(cidr)
                }
            } else if family == UInt8(AF_INET), name == primaryName {
                if let cidr = Self.formatIPv4CIDR(addr: addr, mask: entry.pointee.ifa_netmask) {
                    primaryAddresses.insert(cidr)
                }
            }
        }
        return (primaryAddresses.sorted().joined(separator: ","), hasGlobalV6)
    }

    private func handlePathUpdate(_ path: Network.NWPath, listener: any LibboxInterfaceUpdateListenerProtocol) {
        let candidates = path.availableInterfaces.filter { !isExcludedUnderlayInterfaceName($0.name) }
        let primary = candidates.first(where: { iface in
            switch iface.type {
            case .wiredEthernet, .wifi, .cellular:
                return true
            default:
                return false
            }
        }) ?? candidates.first
        guard path.status != .unsatisfied, let primary else {
            stateLock.lock()
            lastUnderlayState = nil
            stateLock.unlock()
            listener.updateDefaultInterface("", interfaceIndex: -1, isExpensive: false, isConstrained: false)
            listener.updateNetworkPath("unsatisfied")
            return
        }

        let ifIndex = Int32(if_nametoindex(primary.name))
        let resolvedIndex: Int32 = ifIndex > 0 ? ifIndex : -1
        let (primaryIPSetSummary, physicalIPv6) = queryPrimaryIPSetSummaryAndPhysicalIPv6(primaryName: primary.name)
        let nextState = UnderlayPathState(
            name: primary.name,
            index: resolvedIndex,
            primaryIPSetSummary: primaryIPSetSummary,
            physicalIPv6: physicalIPv6
        )

        stateLock.lock()
        let previousState = lastUnderlayState
        lastUnderlayState = nextState
        let addressChangedCallback = _onUnderlayAddressChanged
        stateLock.unlock()

        listener.updateDefaultInterface(
            primary.name,
            interfaceIndex: resolvedIndex,
            isExpensive: path.isExpensive,
            isConstrained: path.isConstrained
        )
        listener.updateNetworkPath(
            "\(primary.name):\(resolvedIndex):\(path.isExpensive ? "expensive" : "normal"):\(path.isConstrained ? "constrained" : "unconstrained"):\(physicalIPv6 ? "v6" : "v4"):\(primaryIPSetSummary)"
        )

        if let previousState,
           previousState.name == nextState.name,
           previousState.index == nextState.index,
           previousState.primaryIPSetSummary != nextState.primaryIPSetSummary {
            addressChangedCallback?()
        }
    }

    private func drainStrings(_ iterator: (any LibboxStringIteratorProtocol)?) -> [String] {
        guard let iterator else { return [] }
        var values: [String] = []
        while iterator.hasNext() {
            autoreleasepool {
                values.append(iterator.next())
            }
        }
        return values
    }

    private func drainRoutePrefixes(_ iterator: (any LibboxRoutePrefixIteratorProtocol)?) -> [LibboxRoutePrefix] {
        guard let iterator else { return [] }
        var values: [LibboxRoutePrefix] = []
        while iterator.hasNext() {
            autoreleasepool {
                if let prefix = iterator.next() {
                    values.append(prefix)
                }
            }
        }
        return values
    }
}

private final class StringIteratorAdapter: NSObject, LibboxStringIteratorProtocol {
    private var values: [String]
    private var index = 0

    init(_ values: [String]) {
        self.values = values
    }

    func len() -> Int32 {
        Int32(values.count)
    }

    func hasNext() -> Bool {
        index < values.count
    }

    func next() -> String {
        guard index < values.count else { return "" }
        defer { index += 1 }
        return values[index]
    }
}

private final class NetworkInterfaceIteratorAdapter: NSObject, LibboxNetworkInterfaceIteratorProtocol {
    private let values: [LibboxNetworkInterface]
    private var index = 0

    init(_ values: [LibboxNetworkInterface]) {
        self.values = values
    }

    func hasNext() -> Bool {
        index < values.count
    }

    func next() -> LibboxNetworkInterface? {
        guard index < values.count else { return nil }
        defer { index += 1 }
        return values[index]
    }
}

private func resolveActiveTunnelFileDescriptor(expectedIPv4: String?, expectedIPv6: String?) -> Int32 {
    let targetUtunName = findActiveUtunInterfaceName(expectedIPv4: expectedIPv4, expectedIPv6: expectedIPv6)
    var newestCandidate: (unit: Int, fd: Int32)?

    for rawFD: Int32 in 0..<1024 {
        var peer = sockaddr_storage()
        var peerLen = socklen_t(MemoryLayout<sockaddr_storage>.size)
        let peerOK = withUnsafeMutablePointer(to: &peer) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                getpeername(rawFD, sa, &peerLen) == 0
            }
        }
        // AF_SYSTEM = 32 on Darwin (macOS / iOS / tvOS kernel control socket)
        guard peerOK, peer.ss_family == sa_family_t(AF_SYSTEM) else {
            continue
        }
        guard let utunName = queryUtunInterfaceName(fd: rawFD), utunName.hasPrefix("utun") else {
            continue
        }
        if let targetUtunName, utunName == targetUtunName {
            return rawFD
        }
        if let unit = Int(utunName.dropFirst(4)) {
            if newestCandidate == nil || unit > newestCandidate!.unit {
                newestCandidate = (unit, rawFD)
            }
        }
    }

    if let newestCandidate {
        return newestCandidate.fd
    }
    return LibboxGetTunnelFileDescriptor()
}

private func findActiveUtunInterfaceName(expectedIPv4: String?, expectedIPv6: String?) -> String? {
    guard (expectedIPv4?.isEmpty == false) || (expectedIPv6?.isEmpty == false) else {
        return nil
    }
    var ifaddrsPtr: UnsafeMutablePointer<ifaddrs>?
    guard getifaddrs(&ifaddrsPtr) == 0, let firstAddr = ifaddrsPtr else {
        return nil
    }
    defer { freeifaddrs(firstAddr) }

    var ipv6Match: String?
    var cursor: UnsafeMutablePointer<ifaddrs>? = firstAddr
    while let entry = cursor {
        defer { cursor = entry.pointee.ifa_next }
        guard let cName = entry.pointee.ifa_name,
              let addr = entry.pointee.ifa_addr else {
            continue
        }
        let flags = Int32(entry.pointee.ifa_flags)
        guard (flags & Int32(IFF_UP)) != 0 else { continue }
        let name = String(cString: cName)
        guard name.hasPrefix("utun") else { continue }

        let family = addr.pointee.sa_family
        if family == UInt8(AF_INET), let expectedIPv4, !expectedIPv4.isEmpty {
            if let ip = ExtensionPlatformInterface.formatIPv4Address(addr: addr), ip == expectedIPv4 {
                return name
            }
        } else if family == UInt8(AF_INET6), let expectedIPv6, !expectedIPv6.isEmpty {
            if let ip = ExtensionPlatformInterface.formatIPv6Address(addr: addr),
               ip.caseInsensitiveCompare(expectedIPv6) == .orderedSame {
                ipv6Match = name
            }
        }
    }
    return ipv6Match
}

private func queryUtunInterfaceName(fd: Int32) -> String? {
    var cBuffer = [CChar](repeating: 0, count: Int(IFNAMSIZ) + 1)
    var length = socklen_t(IFNAMSIZ)
    // SYSPROTO_CONTROL = 2, UTUN_OPT_IFNAME = 2 on Darwin
    let ok = cBuffer.withUnsafeMutableBytes { rawBuf -> Bool in
        guard let base = rawBuf.baseAddress else { return false }
        return getsockopt(fd, 2, 2, base, &length) == 0
    }
    guard ok, length > 0 else {
        return nil
    }
    cBuffer[Int(IFNAMSIZ)] = 0
    let name = cBuffer.withUnsafeBufferPointer { buf -> String in
        guard let base = buf.baseAddress else { return "" }
        return String(cString: base)
    }
    return name.isEmpty ? nil : name
}

private func queryInterfaceMTU(name: String) -> Int32 {
    let sock = socket(AF_INET, SOCK_DGRAM, 0)
    guard sock >= 0 else { return 1500 }
    defer { close(sock) }

    var req = ifreq()
    let nameBytes = Array(name.utf8.prefix(Int(IFNAMSIZ - 1)))
    withUnsafeMutableBytes(of: &req.ifr_name) { ptr in
        for (idx, byte) in nameBytes.enumerated() {
            ptr[idx] = byte
        }
        ptr[nameBytes.count] = 0
    }
    if ioctl(sock, 0xC0206933, &req) == 0 { // SIOCGIFMTU on Darwin
        return Int32(req.ifr_ifru.ifru_mtu)
    }
    return 1500
}
#endif
