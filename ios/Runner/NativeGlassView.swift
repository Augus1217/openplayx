// FlutterMethodNotImplemented is a constant sentinel that C exports as a
// mutable global; @preconcurrency keeps references to it from being flagged.
@preconcurrency import Flutter
import UIKit

/// System Liquid Glass surface (`UIGlassEffect`, iOS 26+) rendered as a native
/// platform view so CoreAnimation refracts native video views underneath that
/// Flutter shaders cannot read.
///
/// The view never takes touches; Flutter paints the interactive controls above
/// it and handles all input.
@MainActor
final class NativeGlassViewFactory: NSObject, @preconcurrency FlutterPlatformViewFactory {
  static let viewType = "openplayx/native_glass"

  private let messenger: FlutterBinaryMessenger

  init(messenger: FlutterBinaryMessenger) {
    self.messenger = messenger
    super.init()
  }

  func create(
    withFrame frame: CGRect,
    viewIdentifier viewId: Int64,
    arguments args: Any?
  ) -> FlutterPlatformView {
    NativeGlassPlatformView(
      frame: frame,
      viewId: viewId,
      arguments: args as? [String: Any],
      messenger: messenger
    )
  }

  func createArgsCodec() -> FlutterMessageCodec & NSObjectProtocol {
    FlutterStandardMessageCodec.sharedInstance()
  }
}

@MainActor
private final class NativeGlassPlatformView: NSObject, @preconcurrency FlutterPlatformView {
  private let hostView: UIView
  private let channel: FlutterMethodChannel?

  init(
    frame: CGRect,
    viewId: Int64,
    arguments: [String: Any]?,
    messenger: FlutterBinaryMessenger
  ) {
    if #available(iOS 26.0, *) {
      let effectView = UIVisualEffectView(effect: nil)
      effectView.frame = frame
      effectView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
      effectView.isUserInteractionEnabled = false
      effectView.contentView.isUserInteractionEnabled = false
      effectView.backgroundColor = .clear
      effectView.isOpaque = false
      self.hostView = effectView
      self.channel = FlutterMethodChannel(
        name: "\(NativeGlassViewFactory.viewType)/\(viewId)",
        binaryMessenger: messenger
      )
      super.init()
      Self.apply(arguments ?? [:], to: effectView)
      self.channel?.setMethodCallHandler { [weak self] call, result in
        guard call.method == "update" else {
          result(FlutterMethodNotImplemented)
          return
        }
        if let effectView = self?.hostView as? UIVisualEffectView {
          Self.apply(call.arguments as? [String: Any] ?? [:], to: effectView)
        }
        result(nil)
      }
    } else {
      let fallback = UIView(frame: frame)
      fallback.isUserInteractionEnabled = false
      fallback.backgroundColor = .clear
      fallback.isOpaque = false
      self.hostView = fallback
      self.channel = nil
      super.init()
    }
  }

  func view() -> UIView { hostView }

  @available(iOS 26.0, *)
  private static func apply(_ args: [String: Any], to effectView: UIVisualEffectView) {
    let styleName = args["style"] as? String ?? "clear"
    let effect = UIGlassEffect(style: styleName == "regular" ? .regular : .clear)
    effect.isInteractive = false
    if let tintArgb = (args["tintArgb"] as? NSNumber)?.uint32Value {
      effect.tintColor = color(fromArgb: tintArgb)
    } else {
      effect.tintColor = nil
    }
    effectView.effect = effect

    let dark = args["dark"] as? Bool ?? true
    effectView.overrideUserInterfaceStyle = dark ? .dark : .light

    let capsule = args["capsule"] as? Bool ?? false
    let cornerRadius = CGFloat((args["cornerRadius"] as? NSNumber)?.doubleValue ?? 0)
    if capsule {
      effectView.cornerConfiguration = .capsule()
    } else if cornerRadius > 0 {
      effectView.cornerConfiguration = .capsule(maximumRadius: cornerRadius)
    } else {
      effectView.cornerConfiguration = .corners(radius: .fixed(0))
    }
  }

  private static func color(fromArgb value: UInt32) -> UIColor {
    let a = CGFloat((value >> 24) & 0xFF) / 255.0
    let r = CGFloat((value >> 16) & 0xFF) / 255.0
    let g = CGFloat((value >> 8) & 0xFF) / 255.0
    let b = CGFloat(value & 0xFF) / 255.0
    return UIColor(red: r, green: g, blue: b, alpha: a)
  }
}
