import AppKit
// FlutterMethodNotImplemented is a constant sentinel that C exports as a
// mutable global; @preconcurrency keeps references to it from being flagged.
@preconcurrency import FlutterMacOS

/// System Liquid Glass surface (`NSGlassEffectView`, macOS 26+) rendered as a
/// native platform view so WindowServer refracts native video views underneath
/// (HDR / libVLC) that Flutter shaders cannot read.
///
/// Always returns `nil` from `hitTest` so Flutter handles all clicks, hover,
/// drag and scroll events above it.
@MainActor
final class NativeGlassViewFactory: NSObject, @preconcurrency FlutterPlatformViewFactory {
  static let viewType = "openplayx/native_glass"

  private let messenger: FlutterBinaryMessenger

  init(messenger: FlutterBinaryMessenger) {
    self.messenger = messenger
    super.init()
  }

  static func register(with controller: FlutterViewController) {
    let registrar = controller.registrar(forPlugin: "OpenPlayXNativeGlass")
    registrar.register(
      NativeGlassViewFactory(messenger: registrar.messenger),
      withId: viewType
    )
  }

  func create(
    withViewIdentifier viewId: Int64,
    arguments args: Any?
  ) -> NSView {
    if #available(macOS 26.0, *) {
      return NativeMacGlassView(
        viewId: viewId,
        arguments: args as? [String: Any],
        messenger: messenger
      )
    }
    return NonInteractiveGlassFallbackView()
  }

  func createArgsCodec() -> (FlutterMessageCodec & NSObjectProtocol)? {
    FlutterStandardMessageCodec.sharedInstance()
  }
}

@MainActor
private final class NonInteractiveGlassFallbackView: NSView {
  override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

@available(macOS 26.0, *)
@MainActor
private final class NativeMacGlassView: NSGlassEffectView {
  private let channel: FlutterMethodChannel
  private var isCapsule = false
  private var requestedRadius: CGFloat = 0

  init(
    viewId: Int64,
    arguments: [String: Any]?,
    messenger: FlutterBinaryMessenger
  ) {
    self.channel = FlutterMethodChannel(
      name: "\(NativeGlassViewFactory.viewType)/\(viewId)",
      binaryMessenger: messenger
    )
    super.init(frame: .zero)
    apply(arguments ?? [:])
    channel.setMethodCallHandler { [weak self] call, result in
      guard call.method == "update" else {
        result(FlutterMethodNotImplemented)
        return
      }
      self?.apply(call.arguments as? [String: Any] ?? [:])
      result(nil)
    }
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) {
    fatalError("init(coder:) is not supported")
  }

  override func hitTest(_ point: NSPoint) -> NSView? { nil }

  override func layout() {
    super.layout()
    updateCornerRadius()
  }

  private func apply(_ args: [String: Any]) {
    let styleName = args["style"] as? String ?? "clear"
    style = styleName == "regular" ? .regular : .clear

    let dark = args["dark"] as? Bool ?? true
    appearance = NSAppearance(named: dark ? .darkAqua : .aqua)

    if let tintArgb = (args["tintArgb"] as? NSNumber)?.uint32Value {
      tintColor = Self.color(fromArgb: tintArgb)
    } else {
      tintColor = nil
    }

    isCapsule = args["capsule"] as? Bool ?? false
    requestedRadius = CGFloat((args["cornerRadius"] as? NSNumber)?.doubleValue ?? 0)
    updateCornerRadius()
  }

  private func updateCornerRadius() {
    let maxRadius = min(bounds.width, bounds.height) / 2
    cornerRadius = isCapsule ? maxRadius : min(requestedRadius, maxRadius)
  }

  private static func color(fromArgb value: UInt32) -> NSColor {
    let a = CGFloat((value >> 24) & 0xFF) / 255.0
    let r = CGFloat((value >> 16) & 0xFF) / 255.0
    let g = CGFloat((value >> 8) & 0xFF) / 255.0
    let b = CGFloat(value & 0xFF) / 255.0
    return NSColor(srgbRed: r, green: g, blue: b, alpha: a)
  }
}
