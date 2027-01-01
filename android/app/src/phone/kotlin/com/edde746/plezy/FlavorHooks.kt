package com.edde746.plezy

import android.app.Activity
import io.flutter.embedding.engine.FlutterEngine

/**
 * Custom fork: phone build. Intentionally empty — the Fire TV launcher
 * helpers exist only in the "tv" flavor (src/tv/).
 */
object FlavorHooks {
  @Suppress("UNUSED_PARAMETER")
  fun configure(engine: FlutterEngine, activity: Activity) = Unit

  @Suppress("UNUSED_PARAMETER")
  fun onUserInteraction(activity: Activity) = Unit
}
