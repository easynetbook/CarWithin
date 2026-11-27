//
//  YilianDiscovery.swift
//  CarWithin — 亿连通道：发现局域网内的亿连/AirPlay 视频接收端
//
//  背景：亿连车机端的 iPhone 通道是一个 AirPlay 接收器（mDNS 广播 _airplay._tcp）。
//  本模块浏览该服务、解析 TXT 记录并给出候选列表，引导用户在 AirPlay 路由
//  选择器（AVRoutePicker）中选中车机。iOS 无公开 API 可编程选择 AirPlay
//  视频路由，最终推流由 NativeReceiver + VideoOutputServer(CarPlayHLS) +
//  AVPlayer external playback 完成（与现有 airPlay 模式一致）。
//
//  集成：加入 Xcode 工程 App target。NetService 系 API 在 iOS 16 上仍可用
//  （官方标记 deprecated，仅为兼容保留；CarWithin 为侧载分发的个人工具，
//  可接受）。若未来移除，可改用 dnssd C API。
//

import Foundation

struct YilianReceiver: Identifiable, Equatable {
    let id: String              // "name|host|mac"，稳定标识
    let name: String            // Bonjour 服务名（一般是车机名/车型名）
    let host: String?           // 解析出的 IPv4 地址
    let port: Int
    let model: String?          // TXT "model"
    let featuresRaw: String?    // TXT "features"（形如 "0x…,0x…"）
    let srcvers: String?        // TXT "srcvers"（AirPlay 接收端固件版本）
    let deviceID: String?       // TXT "deviceid"（MAC）
    let flagsRaw: String?       // TXT "flags"

    /// AirPlay features 位：0x40（video v1）/ 0x8000 系（镜像）等与视频相关。
    /// 亿连各版本固件实现差异大，这里只做宽松标记，最终由用户在路由选择器确认。
    var likelyVideoCapable: Bool {
        guard let raw = featuresRaw?.lowercased() else { return false }
        let parts = raw.split(separator: ",").compactMap { UInt64($0.replacingOccurrences(of: "0x", with: ""), radix: 16) }
        guard let low = parts.first else { return false }
        return (low & 0x40) != 0            // AirPlay video v1 能力位
    }

    var summary: String {
        var parts = [name]
        if let model, !model.isEmpty { parts.append(model) }
        if let host { parts.append(host) }
        if let srcvers, !srcvers.isEmpty { parts.append("v" + srcvers) }
        return parts.joined(separator: " · ")
    }
}

final class YilianDiscovery: ObservableObject {
    @Published private(set) var receivers: [YilianReceiver] = []
    @Published private(set) var isBrowsing = false

    private let browser = NetServiceBrowser()
    private var pending: [String: NetService] = [:]
    private let lock = NSLock()

    func start() {
        stop()
        browser.delegate = self
        isBrowsing = true
        // includePeerToPeer 等价：NetServiceBrowser 默认走 mDNS，热点直连场景同样可发现
        browser.searchForServices(ofType: "_airplay._tcp.", inDomain: "local.")
    }

    func stop() {
        browser.stop()
        browser.delegate = nil
        lock.lock(); pending.removeAll(); lock.unlock()
        DispatchQueue.main.async {
            self.isBrowsing = false
            self.receivers = []
        }
    }

    private func finish(_ service: NetService) {
        lock.lock()
        pending[service.name] = nil
        lock.unlock()

        let txt = Self.txtDictionary(from: service.txtRecordData())
        let addresses = service.addresses ?? []
        var host: String?
        for item in addresses {
            if let addr = Self.ipv4(fromAddressData: item) { host = addr; break }
        }

        let receiver = YilianReceiver(
            id: "\(service.name)|\(host ?? "-")|\(txt["deviceid"] ?? "-")",
            name: service.name,
            host: host,
            port: service.port,
            model: txt["model"],
            featuresRaw: txt["features"],
            srcvers: txt["srcvers"],
            deviceID: txt["deviceid"],
            flagsRaw: txt["flags"])

        DispatchQueue.main.async {
            var list = self.receivers.filter { $0.id != receiver.id }
            list.append(receiver)
            self.receivers = list.sorted {
                if ($0.likelyVideoCapable ? 0 : 1) != ($1.likelyVideoCapable ? 0 : 1) {
                    return $0.likelyVideoCapable
                }
                return $0.name < $1.name
            }
        }
    }

    // MARK: - TXT / 地址解析

    /// 解析 mDNS TXT Record（NetService 格式：len,key=value,...）
    static func txtDictionary(from data: Data?) -> [String: String] {
        guard let data, !data.isEmpty else { return [:] }
        var result: [String: String] = [:]
        var offset = 0
        let bytes = [UInt8](data)
        while offset < bytes.count {
            let length = Int(bytes[offset]); offset += 1
            guard length > 0, offset + length <= bytes.count else { break }
            let segment = Data(bytes[offset..<(offset + length)])
            offset += length
            guard let entry = String(data: segment, encoding: .utf8) else { continue }
            if let eq = entry.firstIndex(of: "=") {
                result[String(entry[..<eq])] = String(entry[entry.index(after: eq)...])
            } else {
                result[entry] = ""
            }
        }
        return result
    }

    /// 从 NetService addressData（sockaddr_in 二进制）取 IPv4 点分字符串
    static func ipv4(fromAddressData data: Data) -> String? {
        guard data.count >= MemoryLayout<sockaddr_in>.size else { return nil }
        let sin = data.withUnsafeBytes { $0.load(as: sockaddr_in.self) }
        guard sin.sin_family == UInt8(AF_INET) else { return nil }
        var addr = sin.sin_addr
        var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
        guard inet_ntop(AF_INET, &addr, &buf, socklen_t(INET_ADDRSTRLEN)) != nil else { return nil }
        return String(cString: buf)
    }
}

extension YilianDiscovery: NetServiceBrowserDelegate {
    func netServiceBrowser(_ browser: NetServiceBrowser,
                           didFind service: NetService, moreComing: Bool) {
        lock.lock(); pending[service.name] = service; lock.unlock()
        service.delegate = self
        service.resolve(withTimeout: 5.0)
    }

    func netServiceBrowser(_ browser: NetServiceBrowser,
                           didRemove service: NetService, moreComing: Bool) {
        lock.lock(); pending[service.name] = nil; lock.unlock()
        DispatchQueue.main.async {
            self.receivers.removeAll { $0.name == service.name }
        }
    }

    func netServiceBrowser(_ browser: NetServiceBrowser,
                           didNotSearch errorDict: [String: NSNumber]) {
        DispatchQueue.main.async { self.isBrowsing = false }
    }
}

extension YilianDiscovery: NetServiceDelegate {
    func netServiceDidResolveAddress(_ sender: NetService) {
        finish(sender)
    }

    func netService(_ sender: NetService,
                    didNotResolve errorDict: [String: NSNumber]) {
        lock.lock(); pending[sender.name] = nil; lock.unlock()
    }
}
