import Flutter
import Foundation

/// Finds LAN services with Apple's resolver, which needs no multicast
/// entitlement. Same behavior as `BonjourScanner` of the iOS runner.
@MainActor
final class BonjourScanner: NSObject, @preconcurrency NetServiceBrowserDelegate, @preconcurrency NetServiceDelegate {
  private static var active: [ObjectIdentifier: BonjourScanner] = [:]
  private var browsers: [NetServiceBrowser] = []
  private var pending: [NetService] = []
  private var resolved: [String: [String: Any]] = [:]
  private var finished = false
  private let completion: FlutterResult

  private init(completion: @escaping FlutterResult) {
    self.completion = completion
    super.init()
  }

  static func search(types: [String], timeoutMs: Int, completion: @escaping FlutterResult) {
    guard !types.isEmpty else { completion([]); return }
    let scanner = BonjourScanner(completion: completion)
    active[ObjectIdentifier(scanner)] = scanner
    scanner.start(types: types, timeoutMs: max(500, min(timeoutMs, 8000)))
  }

  private func start(types: [String], timeoutMs: Int) {
    for rawType in types {
      let type = rawType.hasSuffix(".") ? rawType : "\(rawType)."
      let browser = NetServiceBrowser()
      browser.delegate = self
      browsers.append(browser)
      browser.searchForServices(ofType: type, inDomain: "local.")
    }
    DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(timeoutMs)) { [weak self] in
      self?.finish()
    }
  }

  func netServiceBrowser(_ browser: NetServiceBrowser, didFind service: NetService, moreComing: Bool) {
    guard !finished else { return }
    service.delegate = self
    pending.append(service)
    service.resolve(withTimeout: 1.5)
  }

  func netServiceDidResolveAddress(_ sender: NetService) {
    guard !finished else { return }
    let hostName = sender.hostName?.trimmingCharacters(in: CharacterSet(charactersIn: ".")) ?? ""
    let host = Self.ipv4Address(from: sender.addresses) ?? hostName
    guard !host.isEmpty else { return }
    var path = ""
    if let txtData = sender.txtRecordData() {
      let dict = NetService.dictionary(fromTXTRecord: txtData)
      if let rawPath = dict["path"], let str = String(data: rawPath, encoding: .utf8) {
        path = str
      }
    }
    let key = "\(sender.type)|\(host)|\(sender.port)|\(path)".lowercased()
    resolved[key] = [
      "name": sender.name,
      "host": host,
      "hostName": hostName,
      "port": sender.port,
      "type": sender.type,
      "path": path,
    ]
  }

  private func finish() {
    guard !finished else { return }
    finished = true
    for browser in browsers {
      browser.stop()
      browser.delegate = nil
    }
    for service in pending {
      service.stop()
      service.delegate = nil
    }
    browsers.removeAll()
    pending.removeAll()
    let results = Array(resolved.values)
    Self.active.removeValue(forKey: ObjectIdentifier(self))
    completion(results)
  }

  private static func ipv4Address(from addresses: [Data]?) -> String? {
    guard let addresses = addresses else { return nil }
    for data in addresses {
      guard data.count >= MemoryLayout<sockaddr_in>.size else { continue }
      let family: sa_family_t = data.withUnsafeBytes { raw in
        raw.load(as: sockaddr.self).sa_family
      }
      guard Int32(family) == AF_INET else { continue }
      var sin = sockaddr_in()
      _ = withUnsafeMutableBytes(of: &sin) { dst in
        data.copyBytes(to: dst, count: MemoryLayout<sockaddr_in>.size)
      }
      var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
      var inAddr = sin.sin_addr
      if inet_ntop(AF_INET, &inAddr, &buf, socklen_t(INET_ADDRSTRLEN)) != nil {
        return String(cString: buf)
      }
    }
    return nil
  }
}
