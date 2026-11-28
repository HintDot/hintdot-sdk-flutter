package com.hintdot.hintdot_flutter

import android.content.Context
import android.content.pm.PackageManager
import android.os.Build
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.common.MethodChannel.MethodCallHandler
import io.flutter.plugin.common.MethodChannel.Result

/**
 * The SDK's native part on Android: the data folder, the device
 * and the app's version and build, which Dart cannot read on its own. Answers `info` on the
 * `hintdot_flutter` channel with a map of strings and booleans. A value it cannot read is empty.
 */
class HintDotFlutterPlugin : FlutterPlugin, MethodCallHandler {
    private lateinit var channel: MethodChannel
    private lateinit var context: Context

    override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        context = binding.applicationContext
        channel = MethodChannel(binding.binaryMessenger, "hintdot_flutter")
        channel.setMethodCallHandler(this)
    }

    override fun onMethodCall(call: MethodCall, result: Result) {
        if (call.method == "info") {
            result.success(info())
        } else {
            result.notImplemented()
        }
    }

    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        channel.setMethodCallHandler(null)
    }

    private fun info(): Map<String, Any> {
        var version = ""
        var build = ""
        try {
            val pkg = context.packageManager.getPackageInfo(context.packageName, 0)
            version = pkg.versionName ?: ""
            build = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
                pkg.longVersionCode.toString()
            } else {
                @Suppress("DEPRECATION")
                pkg.versionCode.toString()
            }
        } catch (e: PackageManager.NameNotFoundException) {
            /* Our own package always exists. Left empty if the system says otherwise. */
        }
        return mapOf(
            "data_dir" to context.filesDir.absolutePath,
            "model" to (Build.MODEL ?: ""),
            "manufacturer" to (Build.MANUFACTURER ?: ""),
            "os_version" to "Android ${Build.VERSION.RELEASE} (API ${Build.VERSION.SDK_INT})",
            "version" to version,
            "build" to build,
            "emulator" to isEmulator(),
            "tablet" to (context.resources.configuration.smallestScreenWidthDp >= 600),
        )
    }

    /* The marks the stock Android emulator and Genymotion set. A device that hides them counts as real. */
    private fun isEmulator(): Boolean {
        val fingerprint = Build.FINGERPRINT ?: ""
        val hardware = Build.HARDWARE ?: ""
        val product = Build.PRODUCT ?: ""
        return fingerprint.startsWith("generic") || fingerprint.contains("emulator") ||
            hardware == "goldfish" || hardware == "ranchu" ||
            product.contains("sdk_gphone") || product.contains("emulator") || product.contains("simulator") ||
            (Build.MANUFACTURER ?: "").contains("Genymotion")
    }
}
