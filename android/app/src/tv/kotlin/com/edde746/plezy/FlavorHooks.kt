package com.edde746.plezy

import android.app.Activity
import android.app.Application
import android.os.Bundle
import com.edde746.plezy.tvlauncher.TvLauncher
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

/**
 * Custom fork: TV build. Registers the "plezy/tv_launcher" channel used by the
 * Fire TV section in the settings. The phone build has an empty FlavorHooks,
 * so this channel does not exist there and the section stays hidden.
 */
object FlavorHooks {
  private const val CHANNEL = "plezy/tv_launcher"
  private var lifecycleRegistered = false

  fun configure(engine: FlutterEngine, activity: Activity) {
    val context = activity.applicationContext
    registerLifecycle(activity.application)
    PictureWarmUp.configure(engine, context)
    TvScreenWatch.configure(engine, context)

    MethodChannel(engine.dartExecutor.binaryMessenger, CHANNEL).setMethodCallHandler { call, result ->
      when (call.method) {
        "getState" -> result.success(
          mapOf(
            "bootStart" to TvLauncher.isEnabled(context, TvLauncher.KEY_BOOT_START),
            "afterStandby" to TvLauncher.isEnabled(context, TvLauncher.KEY_AFTER_STANDBY),
            "homeRedirect" to TvLauncher.isEnabled(context, TvLauncher.KEY_HOME_REDIRECT),
            "keepPicture" to TvLauncher.isEnabled(context, TvLauncher.KEY_KEEP_PICTURE),
            "serviceEnabled" to TvLauncher.isServiceEnabled(context),
            "serviceComponent" to TvLauncher.serviceComponent(context).flattenToShortString(),
          )
        )
        "set" -> {
          val key = call.argument<String>("key")
          val value = call.argument<Boolean>("value")
          if (key == null || value == null) {
            result.error("bad_args", "key and value required", null)
          } else {
            try {
              TvLauncher.setEnabled(context, key, value)
              result.success(true)
            } catch (e: IllegalArgumentException) {
              result.error("bad_key", e.message, null)
            }
          }
        }
        "openFireTvSettings" -> result.success(TvLauncher.openFireTvSettings(activity))
        "openAccessibilitySettings" -> result.success(TvLauncher.openAccessibilitySettings(activity))
        "openAmazonHome" -> result.success(TvLauncher.openAmazonHome(activity))
        else -> result.notImplemented()
      }
    }
  }

  /** A key arrived in the app. */
  @Suppress("UNUSED_PARAMETER")
  fun onUserInteraction(activity: Activity) = TvStillPicture.onUserInteraction()

  /** Back in Plezy ends a paused Home redirect ("Amazon-Startseite öffnen"). */
  private fun registerLifecycle(application: Application) {
    if (lifecycleRegistered) return
    lifecycleRegistered = true
    application.registerActivityLifecycleCallbacks(object : Application.ActivityLifecycleCallbacks {
      override fun onActivityResumed(activity: Activity) {
        TvLauncher.resumeRedirect(activity)
        if (activity is PlezyActivity) TvStillPicture.onResumed(activity)
      }
      override fun onActivityCreated(activity: Activity, savedInstanceState: Bundle?) = Unit
      override fun onActivityStarted(activity: Activity) = Unit
      override fun onActivityPaused(activity: Activity) {
        if (activity is PlezyActivity) TvStillPicture.onPaused()
      }
      override fun onActivityStopped(activity: Activity) = Unit
      override fun onActivitySaveInstanceState(activity: Activity, outState: Bundle) = Unit
      override fun onActivityDestroyed(activity: Activity) = Unit
    })
  }
}
