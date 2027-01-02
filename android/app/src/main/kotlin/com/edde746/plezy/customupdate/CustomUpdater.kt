package com.edde746.plezy.customupdate

import android.app.Activity
import android.content.ActivityNotFoundException
import android.content.Intent
import android.net.Uri
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.provider.Settings
import androidx.core.content.FileProvider
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.io.IOException
import java.security.MessageDigest
import kotlin.concurrent.thread

/**
 * Custom fork: installs an update APK downloaded from the home server.
 *
 * Android only allows this with a user confirmation: the system installer
 * shows "Update app?". Same package name and signing key, so it installs as
 * an update and keeps all app data.
 */
object CustomUpdater {
    private const val CHANNEL = "plezy/custom_updater"

    fun configure(engine: FlutterEngine, activity: Activity) {
        MethodChannel(engine.dartExecutor.binaryMessenger, CHANNEL).setMethodCallHandler { call, result ->
            when (call.method) {
                "canInstall" -> result.success(canInstall(activity))
                "openInstallSettings" -> result.success(openInstallSettings(activity))
                "installApk" -> {
                    val path = call.argument<String>("path")
                    if (path == null) {
                        result.error("ARG", "path missing", null)
                    } else {
                        result.success(installApk(activity, path))
                    }
                }
                "sha256" -> {
                    val path = call.argument<String>("path")
                    if (path == null) result.error("ARG", "path missing", null) else sha256(path, result)
                }
                else -> result.notImplemented()
            }
        }
    }

    /** In Dart this takes very long on the stick, here the processor helps. */
    private fun sha256(path: String, result: MethodChannel.Result) {
        val main = Handler(Looper.getMainLooper())
        thread(name = "UpdateChecksum") {
            try {
                val digest = MessageDigest.getInstance("SHA-256")
                File(path).inputStream().use { input ->
                    val buffer = ByteArray(1024 * 1024)
                    while (true) {
                        val count = input.read(buffer)
                        if (count < 0) break
                        digest.update(buffer, 0, count)
                    }
                }
                val hex = digest.digest().joinToString("") { "%02x".format(it) }
                main.post { result.success(hex) }
            } catch (e: IOException) {
                main.post { result.error("IO", e.message, null) }
            }
        }
    }

    private fun canInstall(activity: Activity): Boolean =
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            activity.packageManager.canRequestPackageInstalls()
        } else {
            true
        }

    private fun openInstallSettings(activity: Activity): Boolean {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            try {
                activity.startActivity(
                    Intent(Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES, Uri.parse("package:${activity.packageName}"))
                        .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK),
                )
                return true
            } catch (_: ActivityNotFoundException) {
                // Fire OS has no per-app screen here; fall through.
            }
        }
        return try {
            activity.startActivity(Intent(Settings.ACTION_SETTINGS).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
            false
        } catch (_: ActivityNotFoundException) {
            false
        }
    }

    private fun installApk(activity: Activity, path: String): Boolean {
        val file = File(path)
        if (!file.exists()) return false
        val uri = FileProvider.getUriForFile(activity, "${activity.packageName}.fileprovider", file)
        // Without MULTIPLE_TASK Android may only bring the installer of the last
        // update back, which is done and closes at once: no dialog appears.
        val flags = Intent.FLAG_GRANT_READ_URI_PERMISSION or
            Intent.FLAG_ACTIVITY_NEW_TASK or
            Intent.FLAG_ACTIVITY_MULTIPLE_TASK
        @Suppress("DEPRECATION")
        val intent = Intent(Intent.ACTION_INSTALL_PACKAGE)
            .setDataAndType(uri, "application/vnd.android.package-archive")
            .addFlags(flags)
        return try {
            activity.startActivity(intent)
            true
        } catch (_: ActivityNotFoundException) {
            try {
                activity.startActivity(
                    Intent(Intent.ACTION_VIEW)
                        .setDataAndType(uri, "application/vnd.android.package-archive")
                        .addFlags(flags),
                )
                true
            } catch (_: ActivityNotFoundException) {
                false
            }
        }
    }
}
