import Darwin
import Foundation
import Network
import NetworkExtension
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
    private weak var provider: NEPacketTunnelProvider?
    private let stateLock = NSLock()
    private var myInterfaces: Set<String> = []
    private var pathMonitor: NWPathMonitor?
    private let monitorQueue = DispatchQueue(label: "com.kafeifei.xdial.extension.path-monitor")

    #if canImport(Libbox)
    private var interfaceListener: (any LibboxInterfaceUpdateListenerProtocol)?
    #endif

    public init(provider: NEPacketTunnelProvider) {
        self.provider = provider
        super.init()
    }

    public func stopMonitoring() {
        stateLock.lock()
        let monitor = pathMonitor
        pathMonitor = nil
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
                if !excluded.isEmpty {
                    ipv4.excludedRoutes = excluded.map { prefix in
                        NEIPv4Route(destinationAddress: prefix.address(), subnetMask: prefix.mask())
                    }
                }
            }
            settings.ipv4Settings = ipv4
        }

        let inet6Addresses = drainRoutePrefixes(options.getInet6Address())
        if !inet6Addresses.isEmpty {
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
                if !excluded.isEmpty {
                    ipv6.excludedRoutes = excluded.map { prefix in
                        NEIPv6Route(destinationAddress: prefix.address(), networkPrefixLength: NSNumber(value: Int(prefix.prefix())))
                    }
                }
            }
            settings.ipv6Settings = ipv6
        }

        var dnsServers: [String] = []
        if let dnsIter = try? options.getDNSServerAddress() {
            dnsServers = drainStrings(dnsIter)
        }
        if dnsServers.isEmpty {
            dnsServers = ["172.19.0.2"]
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
        semaphore.wait()

        if let applyError = errorBox.error {
            throw applyError
        }

        var tunFD = LibboxGetTunnelFileDescriptor()
        if tunFD < 0 {
            if let fallbackFD = provider.packetFlow.value(forKeyPath: "socket.fileDescriptor") as? Int32, fallbackFD >= 0 {
                tunFD = fallbackFD
            }
        }
        guard tunFD >= 0 else {
            throw NSError(domain: "com.kafeifei.xdial.tunnel", code: 3, userInfo: [
                NSLocalizedDescriptionKey: "无法获取 utun 文件描述符"
            ])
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
        handlePathUpdate(monitor.currentPath, listener: listener)
    }

    public func closeDefaultInterfaceMonitor(_ listener: (any LibboxInterfaceUpdateListenerProtocol)?) throws {
        _ = listener
        stopMonitoring()
    }

    public func getInterfaces() throws -> any LibboxNetworkInterfaceIteratorProtocol {
        let currentInterfaces = pathMonitor?.currentPath.availableInterfaces ?? []
        var typeByName: [String: Int32] = [:]
        for iface in currentInterfaces {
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
            if name.isEmpty || isMyInterface(name) {
                continue
            }

            let flags = Int32(entry.pointee.ifa_flags)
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
                if family == UInt8(AF_INET), let cidr = formatIPv4CIDR(addr: addr, mask: entry.pointee.ifa_netmask) {
                    acc.addresses.append(cidr)
                } else if family == UInt8(AF_INET6), let cidr = formatIPv6CIDR(addr: addr, mask: entry.pointee.ifa_netmask) {
                    acc.addresses.append(cidr)
                }
            }
            accumulators[name] = acc
        }

        var items: [LibboxNetworkInterface] = []
        for (name, acc) in accumulators.sorted(by: { $0.value.index < $1.value.index }) {
            guard !acc.addresses.isEmpty else { continue }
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
        myInterfaces.insert(name)
        stateLock.unlock()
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
        return ProcessInfo.processInfo.hostName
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

    private func handlePathUpdate(_ path: Network.NWPath, listener: any LibboxInterfaceUpdateListenerProtocol) {
        let candidates = path.availableInterfaces.filter { !isMyInterface($0.name) }
        guard path.status != .unsatisfied, let primary = candidates.first else {
            listener.updateDefaultInterface("", interfaceIndex: -1, isExpensive: false, isConstrained: false)
            listener.updateNetworkPath("unsatisfied")
            return
        }

        let ifIndex = Int32(if_nametoindex(primary.name))
        listener.updateDefaultInterface(
            primary.name,
            interfaceIndex: ifIndex > 0 ? ifIndex : -1,
            isExpensive: path.isExpensive,
            isConstrained: path.isConstrained
        )
        listener.updateNetworkPath("\(primary.name):\(path.isExpensive ? "expensive" : "normal")")
    }

    private func drainStrings(_ iterator: (any LibboxStringIteratorProtocol)?) -> [String] {
        guard let iterator else { return [] }
        var values: [String] = []
        while iterator.hasNext() {
            values.append(iterator.next())
        }
        return values
    }

    private func drainRoutePrefixes(_ iterator: (any LibboxRoutePrefixIteratorProtocol)?) -> [LibboxRoutePrefix] {
        guard let iterator else { return [] }
        var values: [LibboxRoutePrefix] = []
        while iterator.hasNext() {
            if let prefix = iterator.next() {
                values.append(prefix)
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

private func formatIPv4CIDR(addr: UnsafePointer<sockaddr>, mask: UnsafePointer<sockaddr>?) -> String? {
    var sin = addr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee }
    var buffer = [UInt8](repeating: 0, count: Int(INET_ADDRSTRLEN))
    guard inet_ntop(AF_INET, &sin.sin_addr, &buffer, socklen_t(INET_ADDRSTRLEN)) != nil else {
        return nil
    }
    let ipString = String(decoding: buffer.prefix { $0 != 0 }, as: UTF8.self)
    var prefixLength = 32
    if let mask, mask.pointee.sa_family == UInt8(AF_INET) {
        let sinMask = mask.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee }
        let maskBits = UInt32(bigEndian: sinMask.sin_addr.s_addr)
        prefixLength = maskBits.nonzeroBitCount
    }
    return "\(ipString)/\(prefixLength)"
}

private func formatIPv6CIDR(addr: UnsafePointer<sockaddr>, mask: UnsafePointer<sockaddr>?) -> String? {
    var sin6 = addr.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { $0.pointee }
    var buffer = [UInt8](repeating: 0, count: Int(INET6_ADDRSTRLEN))
    guard inet_ntop(AF_INET6, &sin6.sin6_addr, &buffer, socklen_t(INET6_ADDRSTRLEN)) != nil else {
        return nil
    }
    let ipString = String(decoding: buffer.prefix { $0 != 0 }, as: UTF8.self)
    var prefixLength = 128
    if let mask, mask.pointee.sa_family == UInt8(AF_INET6) {
        var sin6Mask = mask.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { $0.pointee }
        let count = withUnsafeBytes(of: &sin6Mask.sin6_addr) { raw -> Int in
            raw.reduce(0) { $0 + $1.nonzeroBitCount }
        }
        prefixLength = count
    }
    return "\(ipString)/\(prefixLength)"
}
#endif
