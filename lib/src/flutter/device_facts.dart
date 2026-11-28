import 'dart:io';
import 'dart:ui';

import 'package:flutter/services.dart';

/// What the plugin's native part reports about the device and the app,
/// through its own platform channel rather than a third-party plugin.
final class DeviceFacts {
  /// Facts. See the fields.
  const DeviceFacts({
    required this.dataDirectory,
    this.model = '',
    this.manufacturer = '',
    this.osVersion = '',
    this.appVersion = '',
    this.appBuild = '',
    this.emulator = false,
    this.tablet = false,
  });

  /// The channel the native part answers on.
  static const channel = MethodChannel('hintdot_flutter');

  /// The app's private folder for the SDK's files (`filesDir`, Application Support).
  final String dataDirectory;

  /// `SM-S918B`, `iPhone15,2`.
  final String model;

  /// `samsung`, `Apple`.
  final String manufacturer;

  /// `Android 14 (API 34)`, `iOS 18.1`.
  final String osVersion;

  /// `versionName`, `CFBundleShortVersionString`.
  final String appVersion;

  /// `versionCode`, `CFBundleVersion`.
  final String appBuild;

  /// True on an Android emulator or the iOS simulator.
  final bool emulator;

  /// True on a tablet (Android: smallest width of 600 dp or more, iOS: an iPad).
  final bool tablet;

  /// Asks the native part. Throws a [PlatformException] or [MissingPluginException] when it does
  /// not answer.
  static Future<DeviceFacts> read() async {
    final info = await channel.invokeMapMethod<String, Object?>('info') ?? const {};
    String text(String key) => info[key] is String ? info[key] as String : '';
    return DeviceFacts(
      dataDirectory: text('data_dir'),
      model: text('model'),
      manufacturer: text('manufacturer'),
      osVersion: text('os_version'),
      appVersion: text('version'),
      appBuild: text('build'),
      emulator: info['emulator'] == true,
      tablet: info['tablet'] == true,
    );
  }

  /// The properties of `session_start`, under the keys the server moves into its own columns
  /// (`DeviceInfo`). A value the device does not know is left out.
  Map<String, Object?> sessionProps() {
    final view = PlatformDispatcher.instance.implicitView;
    final size = view?.physicalSize;
    return {
      if (osVersion.isNotEmpty) 'os_version': osVersion,
      if (model.isNotEmpty) 'device_model': model,
      if (manufacturer.isNotEmpty) 'device_manufacturer': manufacturer,
      'device_type': tablet ? 'tablet' : 'mobile',
      if (size != null && !size.isEmpty) 'screen': '${size.width.round()}x${size.height.round()}',
      'language': PlatformDispatcher.instance.locale.toLanguageTag(),
    };
  }

  /// `android` or `ios`. The OS name in lower case elsewhere.
  static String get platform => Platform.isIOS ? 'ios' : Platform.operatingSystem;
}
