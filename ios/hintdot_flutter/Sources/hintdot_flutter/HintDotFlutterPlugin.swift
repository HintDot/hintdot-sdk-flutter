import Flutter
import UIKit

/// The SDK's native part on iOS: the data folder, the device and
/// the app's version and build, which Dart cannot read on its own. Answers `info` on the
/// `hintdot_flutter` channel with a dictionary of strings and booleans. A value it cannot read is empty.
public class HintDotFlutterPlugin: NSObject, FlutterPlugin {
  public static func register(with registrar: FlutterPluginRegistrar) {
    let channel = FlutterMethodChannel(name: "hintdot_flutter", binaryMessenger: registrar.messenger())
    registrar.addMethodCallDelegate(HintDotFlutterPlugin(), channel: channel)
  }

  public func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    switch call.method {
    case "info":
      result(info())
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  private func info() -> [String: Any] {
    let bundle = Bundle.main
    #if targetEnvironment(simulator)
      let simulator = true
      /* On the simulator uname says the Mac's CPU. The simulated device's id is in the environment. */
      let model = ProcessInfo.processInfo.environment["SIMULATOR_MODEL_IDENTIFIER"] ?? machine()
    #else
      let simulator = false
      let model = machine()
    #endif
    return [
      "data_dir": dataDirectory(),
      "model": model,
      "manufacturer": "Apple",
      "os_version": "iOS " + UIDevice.current.systemVersion,
      "version": bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "",
      "build": bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "",
      "emulator": simulator,
      "tablet": UIDevice.current.userInterfaceIdiom == .pad,
    ]
  }

  /* Application Support: private to the app, backed up, never shown in the Files app. */
  private func dataDirectory() -> String {
    guard
      let url = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
    else {
      return ""
    }
    try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url.path
  }

  /* The hardware id, `iPhone15,2`: UIDevice only says "iPhone". */
  private func machine() -> String {
    var info = utsname()
    uname(&info)
    return withUnsafeBytes(of: &info.machine) { raw in
      String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self)
    }
  }
}
