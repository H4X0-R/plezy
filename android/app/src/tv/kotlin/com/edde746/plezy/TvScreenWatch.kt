package com.edde746.plezy

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.media.AudioDeviceCallback
import android.media.AudioDeviceInfo
import android.media.AudioFormat
import android.media.AudioManager
import android.os.Handler
import android.os.Looper
import android.util.Log
import androidx.core.content.ContextCompat
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

/**
 * Custom fork, TV build only: tells the player whether a TV is on at the other
 * end of the HDMI cable, and when the stick last went to sleep.
 *
 * Android has no "TV is off" of its own. What it has is the HDMI output that
 * goes away with the TV, told in two ways (the audio plug and the list of
 * audio devices); some TVs keep it up while they are off. An output counts as
 * gone only after this process has seen it, so that a device without HDMI is
 * never taken for one whose TV is off.
 */
object TvScreenWatch {
  private const val CHANNEL = "plezy/tv_screen"
  private const val TAG = "TvScreenWatch"

  private val main = Handler(Looper.getMainLooper())
  private var channel: MethodChannel? = null
  private var watching = false

  /** Null until the signal has told of a TV once. */
  private var plugged: Boolean? = null
  private var listed: Boolean? = null
  private var sleptAt = 0L
  private var sound: String? = null

  /** Seen before and not there any more. */
  val isTvGone: Boolean get() = plugged == false || listed == false

  fun configure(engine: FlutterEngine, context: Context) {
    watch(context)
    channel = MethodChannel(engine.dartExecutor.binaryMessenger, CHANNEL).apply {
      setMethodCallHandler { call, result ->
        when (call.method) {
          "state" -> result.success(state())
          else -> result.notImplemented()
        }
      }
    }
  }

  private fun state(): Map<String, Any?> = mapOf(
    "plugged" to plugged,
    "listed" to listed,
    "sleptAt" to sleptAt,
    "sound" to sound,
  )

  private fun watch(context: Context) {
    if (watching) return
    watching = true
    try {
      val receiver = object : BroadcastReceiver() {
        override fun onReceive(context: Context, intent: Intent) {
          when (intent.action) {
            AudioManager.ACTION_HDMI_AUDIO_PLUG -> onPlug(intent)
            Intent.ACTION_SCREEN_OFF -> {
              sleptAt = System.currentTimeMillis()
              tell("asleep")
            }
            Intent.ACTION_SCREEN_ON -> tell("awake")
          }
        }
      }
      val filter = IntentFilter().apply {
        addAction(AudioManager.ACTION_HDMI_AUDIO_PLUG)
        addAction(Intent.ACTION_SCREEN_OFF)
        addAction(Intent.ACTION_SCREEN_ON)
      }
      // The plug is sticky: its present state arrives with the registration.
      ContextCompat.registerReceiver(context, receiver, filter, ContextCompat.RECEIVER_NOT_EXPORTED)
      watchDevices(context)
    } catch (e: RuntimeException) {
      Log.w(TAG, "HDMI output not watched", e)
    }
  }

  private fun onPlug(intent: Intent) {
    val on = intent.getIntExtra(AudioManager.EXTRA_AUDIO_PLUG_STATE, 0) == 1
    if (!on && plugged == null) return
    if (on) sound = describe(intent.getIntArrayExtra(AudioManager.EXTRA_ENCODINGS))
    if (plugged == on) return
    plugged = on
    tell("plug")
  }

  private fun watchDevices(context: Context) {
    val audio = context.getSystemService(Context.AUDIO_SERVICE) as? AudioManager ?: return
    audio.registerAudioDeviceCallback(
      object : AudioDeviceCallback() {
        override fun onAudioDevicesAdded(added: Array<out AudioDeviceInfo>?) = onDevices(audio)
        override fun onAudioDevicesRemoved(removed: Array<out AudioDeviceInfo>?) = onDevices(audio)
      },
      main,
    )
    onDevices(audio)
  }

  private fun onDevices(audio: AudioManager) {
    val hdmi = audio.getDevices(AudioManager.GET_DEVICES_OUTPUTS).any { it.type in HDMI_TYPES }
    if (!hdmi && listed == null) return
    if (listed == hdmi) return
    listed = hdmi
    tell("devices")
  }

  /** Something else worth keeping for the start times. */
  fun note(what: String) = tell(what)

  private fun tell(what: String) {
    channel?.invokeMethod(what, state())
  }

  /** The Dolby formats the output takes undecoded, for the start times. */
  private fun describe(encodings: IntArray?): String? {
    if (encodings == null) return null
    val names = encodings.toSet().mapNotNull {
      when (it) {
        AudioFormat.ENCODING_AC3 -> "AC3"
        AudioFormat.ENCODING_E_AC3 -> "E-AC3"
        ENCODING_E_AC3_JOC -> "Atmos"
        ENCODING_DOLBY_TRUEHD -> "TrueHD"
        AudioFormat.ENCODING_DTS -> "DTS"
        else -> null
      }
    }
    return names.joinToString(", ").ifEmpty { "nur PCM" }
  }

  // Values of AudioDeviceInfo and AudioFormat that are newer than minSdk.
  private const val TYPE_HDMI_EARC = 29
  private const val ENCODING_DOLBY_TRUEHD = 14
  private const val ENCODING_E_AC3_JOC = 18
  private val HDMI_TYPES = setOf(AudioDeviceInfo.TYPE_HDMI, AudioDeviceInfo.TYPE_HDMI_ARC, TYPE_HDMI_EARC)
}
