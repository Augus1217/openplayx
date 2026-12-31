// FlutterMethodNotImplemented is a constant sentinel that C exports as a
// mutable global; @preconcurrency keeps references to it from being flagged.
@preconcurrency import Flutter
import UIKit
import Network
import Darwin
import Photos

@main
// Flutter calls the implicit engine delegate on the main thread; the
// @preconcurrency conformance checks that at run time.
@objc class AppDelegate: FlutterAppDelegate, @preconcurrency FlutterImplicitEngineDelegate {
  private let networkMonitor = NWPathMonitor()
  private let networkQueue = DispatchQueue(label: "openplayx.network-policy")
  private var networkChannel: FlutterMethodChannel?
  private var sourceAccess: SourceAccess?
  private var orientationStream: DeviceOrientationStream?

  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    networkMonitor.start(queue: networkQueue)
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
    GeneratedPluginRegistrant.register(with: engineBridge.pluginRegistry)
    if let registrar = engineBridge.pluginRegistry.registrar(forPlugin: "OpenPlayXScreenAwake") {
      FlutterMethodChannel(name: "openplayx/screen_awake", binaryMessenger: registrar.messenger())
        .setMethodCallHandler { call, result in
          if call.method == "isEnabled" {
            result(UIApplication.shared.isIdleTimerDisabled)
            return
          }
          guard call.method == "setEnabled" else { result(FlutterMethodNotImplemented); return }
          guard let enabled = call.arguments as? Bool else {
            result(FlutterError(code: "invalid_arguments", message: "Expected a boolean", details: nil))
            return
          }
          UIApplication.shared.isIdleTimerDisabled = enabled
          result(nil)
        }
    }
    if let registrar = engineBridge.pluginRegistry.registrar(forPlugin: "OpenPlayXDeviceOrientation") {
      let stream = DeviceOrientationStream()
      orientationStream = stream
      FlutterEventChannel(name: "openplayx/device_orientation", binaryMessenger: registrar.messenger())
        .setStreamHandler(stream)
    }
    if let registrar = engineBridge.pluginRegistry.registrar(forPlugin: "OpenPlayXSourceAccess") {
      sourceAccess = SourceAccess(messenger: registrar.messenger())
    }
    if let registrar = engineBridge.pluginRegistry.registrar(forPlugin: "OpenPlayXNativeGlass") {
      registrar.register(
        NativeGlassViewFactory(messenger: registrar.messenger()),
        withId: NativeGlassViewFactory.viewType
      )
    }
    if let registrar = engineBridge.pluginRegistry.registrar(forPlugin: "OpenPlayXTransferStorage") {
      FlutterMethodChannel(name: "openplayx/transfer_storage", binaryMessenger: registrar.messenger())
        .setMethodCallHandler { call, result in
          guard call.method == "availableBytes" else { result(FlutterMethodNotImplemented); return }
          do {
            let attrs = try FileManager.default.attributesOfFileSystem(forPath: NSTemporaryDirectory())
            result((attrs[.systemFreeSize] as? NSNumber)?.int64Value)
          } catch { result(FlutterError(code: "storage_unavailable", message: "Unable to check cache space", details: nil)) }
        }
    }
    if let registrar = engineBridge.pluginRegistry.registrar(forPlugin: "OpenPlayXPhotoLibrary") {
      FlutterMethodChannel(name: "openplayx/photo_library", binaryMessenger: registrar.messenger())
        .setMethodCallHandler { call, result in
          guard call.method == "addPng" else { result(FlutterMethodNotImplemented); return }
          guard let args = call.arguments as? [String: Any],
                let png = args["bytes"] as? FlutterStandardTypedData,
                let name = args["name"] as? String else {
            result(FlutterError(code: "invalid_arguments", message: "Expected a picture and its name", details: nil))
            return
          }
          addPngToPhotos(png.data, name: name) { error in result(error) }
        }
    }
    if let registrar = engineBridge.pluginRegistry.registrar(forPlugin: "OpenPlayXLocalNetwork") {
      FlutterMethodChannel(name: "openplayx/local_network", binaryMessenger: registrar.messenger())
        .setMethodCallHandler { call, result in
          switch call.method {
          case "request":
            requestLocalNetworkAccess()
            result(nil)
          case "discoverBonjour":
            let args = call.arguments as? [String: Any]
            let types = args?["types"] as? [String] ?? []
            let timeoutMs = args?["timeoutMs"] as? Int ?? 2000
            BonjourScanner.search(types: types, timeoutMs: timeoutMs, completion: result)
          default:
            result(FlutterMethodNotImplemented)
          }
        }
    }
    if let registrar = engineBridge.pluginRegistry.registrar(forPlugin: "OpenPlayXNetworkPolicy") {
      let channel = FlutterMethodChannel(name: "openplayx/network_policy", binaryMessenger: registrar.messenger())
      networkChannel = channel
      networkMonitor.pathUpdateHandler = { [weak self] _ in
        Task { @MainActor [weak self] in
          self?.networkChannel?.invokeMethod("networkChanged", arguments: nil)
        }
      }
      channel.setMethodCallHandler { [weak self] call, result in
        guard call.method == "usingCellular" else { result(FlutterMethodNotImplemented); return }
        guard let self = self else { result(FlutterError(code: "network_unknown", message: "Network state unavailable", details: nil)); return }
        let path = self.networkMonitor.currentPath
        guard path.status == .satisfied else { result(FlutterError(code: "network_unknown", message: "Network is not ready", details: nil)); return }
        result(path.usesInterfaceType(.cellular))
      }
    }
  }
}

// Device notifications continue while the interface orientation is locked.
// Flutter calls the stream handler on the main thread; the @preconcurrency
// conformance checks that at run time.
@MainActor
private final class DeviceOrientationStream: NSObject, @preconcurrency FlutterStreamHandler {
  private var observer: NSObjectProtocol?
  private var events: FlutterEventSink?

  func onListen(withArguments arguments: Any?, eventSink events: @escaping FlutterEventSink) -> FlutterError? {
    UIDevice.current.beginGeneratingDeviceOrientationNotifications()
    self.events = events
    observer = NotificationCenter.default.addObserver(
      forName: UIDevice.orientationDidChangeNotification, object: nil, queue: .main
    ) { [weak self] _ in MainActor.assumeIsolated { self?.emit() } }
    emit()
    return nil
  }

  private func emit() {
    guard let events = events else { return }
    switch UIDevice.current.orientation {
    case .portrait: events("portraitUp")
    case .portraitUpsideDown: events("portraitDown")
    case .landscapeLeft: events("landscapeLeft")
    case .landscapeRight: events("landscapeRight")
    default: break // Face-up/down and unknown readings have no screen direction.
    }
  }

  func onCancel(withArguments arguments: Any?) -> FlutterError? {
    if let observer = observer { NotificationCenter.default.removeObserver(observer) }
    observer = nil
    events = nil
    UIDevice.current.endGeneratingDeviceOrientationNotifications()
    return nil
  }
}

// Asks for add-only access, which never lets the app read the library. Photos
// calls back on its own queues; completion runs on the main thread.
private func addPngToPhotos(
  _ data: Data, name: String, completion: @escaping (FlutterError?) -> Void
) {
  let finish: (FlutterError?) -> Void = { error in
    DispatchQueue.main.async { completion(error) }
  }
  PHPhotoLibrary.requestAuthorization(for: .addOnly) { status in
    guard status == .authorized || status == .limited else {
      finish(FlutterError(code: "permission_denied", message: "Photos access was not granted", details: nil))
      return
    }
    PHPhotoLibrary.shared().performChanges({
      let options = PHAssetResourceCreationOptions()
      options.originalFilename = name
      PHAssetCreationRequest.forAsset().addResource(with: .photo, data: data, options: options)
    }, completionHandler: { saved, error in
      finish(saved ? nil : FlutterError(
        code: "save_failed", message: "Unable to save the picture", details: error?.localizedDescription))
    })
  }
}

// Best-effort LAN privacy trigger following Apple TN3179. Connecting UDP
// sends no packets; the OS owns the prompt and remembers the user's decision.
private func requestLocalNetworkAccess() {
  var interfaces: UnsafeMutablePointer<ifaddrs>?
  guard getifaddrs(&interfaces) == 0, let first = interfaces else { return }
  defer { freeifaddrs(first) }
  for entry in sequence(first: first, next: { $0.pointee.ifa_next }) {
    guard entry.pointee.ifa_flags & UInt32(IFF_BROADCAST) != 0,
          let raw = entry.pointee.ifa_addr,
          raw.pointee.sa_family == UInt8(AF_INET6),
          Int(raw.pointee.sa_len) >= MemoryLayout<sockaddr_in6>.size else { continue }
    let original = UnsafeRawPointer(raw).load(as: sockaddr_in6.self)
    let bytes = original.sin6_addr.__u6_addr.__u6_addr8
    guard bytes.0 == 0xfe, bytes.1 & 0xc0 == 0x80 else { continue }
    for _ in 0..<2 {
      var address = original
      address.sin6_port = UInt16(9).bigEndian
      withUnsafeMutableBytes(of: &address.sin6_addr) { buffer in
        for index in 8..<16 { buffer[index] = UInt8.random(in: 0...255) }
      }
      let descriptor = socket(AF_INET6, SOCK_DGRAM, 0)
      guard descriptor >= 0 else { continue }
      withUnsafePointer(to: address) { pointer in
        pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
          _ = connect(descriptor, $0, socklen_t($0.pointee.sa_len))
        }
      }
      close(descriptor)
    }
  }
}

@MainActor
private final class BonjourScanner: NSObject, @preconcurrency NetServiceBrowserDelegate, @preconcurrency NetServiceDelegate {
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
