import Foundation
import Network
import Darwin

public final class CastDiscovery: NSObject, ObservableObject {
    @Published public private(set) var devices: [DiscoveredCastDevice] = []
    @Published public private(set) var isScanning: Bool = false

    public var onDevicesChanged: (([DiscoveredCastDevice]) -> Void)?

    private var browser: NetServiceBrowser?
    private var resolvingServices: Set<NetService> = []
    private var resolvedByServiceName: [String: DiscoveredCastDevice] = [:]
    private let pathMonitor = NWPathMonitor()
    private let pathQueue = DispatchQueue(label: "com.casttap.pathmonitor")
    private var lastPathSignature: String = ""
    private var isStarted = false

    public override init() {
        super.init()
    }

    public func start() {
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.isStarted else { return }
            self.isStarted = true
            self.startBrowserOnMain()
            self.startPathMonitor()
        }
    }

    public func stop() {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.isStarted else { return }
            self.isStarted = false
            self.pathMonitor.cancel()
            self.stopBrowserOnMain()
        }
    }

    public func refresh() {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.stopBrowserOnMain()
            self.resolvedByServiceName.removeAll()
            self.publishDevices()
            if self.isStarted {
                self.startBrowserOnMain()
            }
        }
    }

    // MARK: - Private

    private func startBrowserOnMain() {
        stopBrowserOnMain()
        let b = NetServiceBrowser()
        b.delegate = self
        b.schedule(in: .main, forMode: .common)
        b.searchForServices(ofType: "_googlecast._tcp.", inDomain: "local.")
        browser = b
        isScanning = true
    }

    private func stopBrowserOnMain() {
        browser?.stop()
        browser?.delegate = nil
        browser = nil
        for svc in resolvingServices {
            svc.stop()
            svc.stopMonitoring()
            svc.delegate = nil
        }
        resolvingServices.removeAll()
        isScanning = false
    }

    private func startPathMonitor() {
        pathMonitor.pathUpdateHandler = { [weak self] path in
            let ifaceNames = path.availableInterfaces.map { "\($0.name):\($0.type)" }.sorted().joined(separator: ",")
            let sig = "\(path.status)-\(ifaceNames)"
            DispatchQueue.main.async {
                guard let self, self.isStarted else { return }
                if !self.lastPathSignature.isEmpty && self.lastPathSignature != sig {
                    // Network changed (e.g., switched Wi-Fi or returned home) — re-scan
                    self.refresh()
                }
                self.lastPathSignature = sig
            }
        }
        pathMonitor.start(queue: pathQueue)
    }

    private func publishDevices() {
        // Deduplicate by castId, preferring group entries or latest resolved
        var byCastId: [String: DiscoveredCastDevice] = [:]
        for dev in resolvedByServiceName.values {
            byCastId[dev.castId] = dev
        }
        let sorted = byCastId.values.sorted { lhs, rhs in
            if lhs.isGroup != rhs.isGroup {
                return lhs.isGroup && !rhs.isGroup
            }
            return lhs.friendlyName.localizedCaseInsensitiveCompare(rhs.friendlyName) == .orderedAscending
        }
        devices = sorted
        onDevicesChanged?(sorted)
    }

    private static func extractIPv4Address(from addresses: [Data]?) -> String? {
        guard let addresses else { return nil }
        for addrData in addresses {
            var hostname = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            let family: sa_family_t = addrData.withUnsafeBytes { raw in
                guard raw.count >= MemoryLayout<sockaddr>.size else { return sa_family_t(AF_UNSPEC) }
                return raw.bindMemory(to: sockaddr.self).baseAddress!.pointee.sa_family
            }
            if family == sa_family_t(AF_INET) {
                let res = addrData.withUnsafeBytes { raw -> Int32 in
                    let ptr = raw.bindMemory(to: sockaddr.self).baseAddress!
                    return getnameinfo(ptr, socklen_t(addrData.count), &hostname, socklen_t(hostname.count), nil, 0, NI_NUMERICHOST)
                }
                if res == 0 {
                    return String(cString: hostname)
                }
            }
        }
        return nil
    }
}

extension CastDiscovery: NetServiceBrowserDelegate {
    public func netServiceBrowser(_ browser: NetServiceBrowser, didFind service: NetService, moreComing: Bool) {
        resolvingServices.insert(service)
        service.delegate = self
        service.schedule(in: .main, forMode: .common)
        service.startMonitoring()
        service.resolve(withTimeout: 8.0)
    }

    public func netServiceBrowser(_ browser: NetServiceBrowser, didRemove service: NetService, moreComing: Bool) {
        service.stop()
        service.stopMonitoring()
        service.delegate = nil
        resolvingServices.remove(service)
        resolvedByServiceName.removeValue(forKey: service.name)
        if !moreComing {
            publishDevices()
        }
    }

    public func netServiceBrowser(_ browser: NetServiceBrowser, didNotSearch errorDict: [String: NSNumber]) {
        isScanning = false
    }
}

extension CastDiscovery: NetServiceDelegate {
    public func netServiceDidResolveAddress(_ sender: NetService) {
        updateFromService(sender)
    }

    public func netService(_ sender: NetService, didUpdateTXTRecord data: Data) {
        if resolvedByServiceName[sender.name] != nil {
            updateFromService(sender, txtOverride: data)
        } else {
            sender.resolve(withTimeout: 8.0)
        }
    }

    private func updateFromService(_ service: NetService, txtOverride: Data? = nil) {
        guard let ip = Self.extractIPv4Address(from: service.addresses),
              service.port > 0, service.port <= Int(UInt16.max) else {
            return
        }
        let txtData = txtOverride ?? service.txtRecordData() ?? Data()
        let txtDict = NetService.dictionary(fromTXTRecord: txtData)
        guard let device = DiscoveredCastDevice.parseTXTRecord(
            serviceName: service.name,
            txtDict: txtDict,
            host: ip,
            port: UInt16(service.port)
        ) else {
            return
        }
        resolvedByServiceName[service.name] = device
        publishDevices()
    }
}
