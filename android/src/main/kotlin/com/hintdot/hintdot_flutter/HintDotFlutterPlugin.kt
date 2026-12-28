package com.hintdot.hintdot_flutter

import android.app.ActivityManager
import android.content.Context
import android.content.pm.PackageManager
import android.os.Build
import android.os.Process
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.common.MethodChannel.MethodCallHandler
import io.flutter.plugin.common.MethodChannel.Result
import java.io.File

/**
 * The SDK's native part on Android: the data folder, the device
 * and the app's version and build, which Dart cannot read on its own. Answers `info` on the
 * `hintdot_flutter` channel with a map: strings, booleans, this run's process id and Android's records of how
 * earlier runs ended. A value it cannot read is empty. `watch` and `unwatch` run the [HangWatch], which calls `freeze`
 * back.
 */
class HintDotFlutterPlugin : FlutterPlugin, MethodCallHandler {
    private lateinit var channel: MethodChannel
    private lateinit var context: Context
    private val hangs = HangWatch { since, duration, gap ->
        channel.invokeMethod("freeze", mapOf("since" to since, "duration" to duration, "gap" to gap))
    }

    override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        context = binding.applicationContext
        channel = MethodChannel(binding.binaryMessenger, "hintdot_flutter")
        channel.setMethodCallHandler(this)
    }

    override fun onMethodCall(call: MethodCall, result: Result) {
        when (call.method) {
            "info" -> result.success(info())
            "watch" -> {
                watch(call)
                result.success(null)
            }
            "unwatch" -> {
                hangs.stop()
                result.success(null)
            }
            else -> result.notImplemented()
        }
    }

    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        hangs.stop()
        channel.setMethodCallHandler(null)
    }

    /* Android 11 and later only, as the records: below it a freeze that killed the app would go without its reason. */
    private fun watch(call: MethodCall) {
        val mark = call.argument<String>("mark") ?: return
        val reportFrom = call.argument<Number>("report_from")?.toLong() ?: return
        val markFrom = call.argument<Number>("mark_from")?.toLong() ?: return
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            hangs.start(File(mark), reportFrom, markFrom)
        }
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
            "pid" to Process.myPid(),
            "exits" to exits(),
        )
    }

    /*
     * Android's records of how earlier runs of the app ended, Android 11 and later. Our own process needs no permission
     * for them. Neither the thread dump nor the description is read.
     */
    private fun exits(): List<Map<String, Any>> {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.R) {
            return emptyList()
        }
        return try {
            val manager = context.getSystemService(Context.ACTIVITY_SERVICE) as ActivityManager
            manager.getHistoricalProcessExitReasons(context.packageName, 0, MOST_EXITS).map {
                mapOf("pid" to it.pid, "at" to it.timestamp, "reason" to it.reason, "importance" to it.importance)
            }
        } catch (e: RuntimeException) {
            /* The system service failed: the last session ends without a reason, analytics never breaks the app. */
            emptyList()
        }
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

    private companion object {
        /* A user who opens the app often still finds the last session's run among these. */
        const val MOST_EXITS = 16
    }
}
