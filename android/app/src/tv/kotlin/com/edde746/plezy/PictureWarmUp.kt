package com.edde746.plezy

import android.content.Context
import android.graphics.SurfaceTexture
import android.media.MediaCodec
import android.media.MediaCodecList
import android.media.MediaFormat
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import android.util.Log
import android.view.Surface
import androidx.annotation.RequiresApi
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.nio.ByteBuffer
import java.util.concurrent.atomic.AtomicBoolean

/**
 * Custom fork: decodes four tiny black 4K HDR pictures without showing them.
 *
 * The decoder of a Fire TV asks for its large picture buffers only once it has
 * seen such a picture, and the first film after opening the app waited 1.6 s
 * for that, where the next one took 0.2 s. A decoder that is merely started,
 * as PlezyActivity.warmUpDecoder() does, does not get that far.
 */
object PictureWarmUp {
  private const val CHANNEL = "plezy/tv_warm_up"
  private const val TAG = "PictureWarmUp"

  // What res/raw/warm_up_picture.h265 holds.
  private const val MIME = MediaFormat.MIMETYPE_VIDEO_HEVC
  private const val WIDTH = 3840
  private const val HEIGHT = 2160
  private const val FRAME_US = 41_708L

  private const val LIMIT_MS = 5_000L

  /** Set to end the decoding under way; null while there is none. */
  private var stopRunning: AtomicBoolean? = null

  fun configure(engine: FlutterEngine, context: Context) {
    MethodChannel(engine.dartExecutor.binaryMessenger, CHANNEL).setMethodCallHandler { call, result ->
      when (call.method) {
        "start" -> start(context, result)
        "stop" -> {
          stopRunning?.set(true)
          result.success(null)
        }
        else -> result.notImplemented()
      }
    }
  }

  /** Answers once the decoder is gone again: the milliseconds until the first picture, or null without one. */
  private fun start(context: Context, result: MethodChannel.Result) {
    if (stopRunning != null || Build.VERSION.SDK_INT < Build.VERSION_CODES.O) {
      result.success(null)
      return
    }
    val stop = AtomicBoolean(false)
    stopRunning = stop
    Thread({
      val took = try {
        decode(context, stop)
      } catch (e: Exception) {
        Log.w(TAG, "No picture decoded ahead of time", e)
        null
      }
      Handler(Looper.getMainLooper()).post {
        stopRunning = null
        result.success(took)
      }
    }, "picture-warm-up").start()
  }

  @RequiresApi(Build.VERSION_CODES.O)
  private fun decode(context: Context, stop: AtomicBoolean): Int? {
    val name = hardwareDecoder() ?: return null
    val (setup, pictures) = split(context.resources.openRawResource(R.raw.warm_up_picture).use { it.readBytes() })
    val format = MediaFormat.createVideoFormat(MIME, WIDTH, HEIGHT).apply {
      setByteBuffer("csd-0", ByteBuffer.wrap(setup))
      setInteger(MediaFormat.KEY_COLOR_STANDARD, MediaFormat.COLOR_STANDARD_BT2020)
      setInteger(MediaFormat.KEY_COLOR_TRANSFER, MediaFormat.COLOR_TRANSFER_ST2084)
      setInteger(MediaFormat.KEY_COLOR_RANGE, MediaFormat.COLOR_RANGE_LIMITED)
    }
    val started = SystemClock.elapsedRealtime()
    fun elapsed() = SystemClock.elapsedRealtime() - started

    // A detached SurfaceTexture needs no GL context.
    val texture = SurfaceTexture(false)
    val surface = Surface(texture)
    var codec: MediaCodec? = null
    try {
      codec = MediaCodec.createByCodecName(name)
      codec.configure(format, surface, null, 0)
      codec.start()
      val info = MediaCodec.BufferInfo()
      var next = 0
      while (!stop.get() && elapsed() < LIMIT_MS) {
        val input = if (next <= pictures.size) codec.dequeueInputBuffer(0) else -1
        if (input >= 0) {
          val picture = pictures.getOrNull(next)
          if (picture == null) {
            codec.queueInputBuffer(input, 0, 0, next * FRAME_US, MediaCodec.BUFFER_FLAG_END_OF_STREAM)
          } else {
            codec.getInputBuffer(input)!!.put(picture)
            codec.queueInputBuffer(input, 0, picture.size, next * FRAME_US, 0)
          }
          next++
        }
        val output = codec.dequeueOutputBuffer(info, 5_000)
        if (output >= 0) {
          codec.releaseOutputBuffer(output, false)
          val onlyEnd = info.size == 0 && (info.flags and MediaCodec.BUFFER_FLAG_END_OF_STREAM) != 0
          return if (onlyEnd) null else elapsed().toInt()
        }
      }
      return null
    } finally {
      codec?.release()
      surface.release()
      texture.release()
    }
  }

  /** The device's own decoder for such pictures. Decoding them in software would warm up nothing. */
  private fun hardwareDecoder(): String? {
    val name = MediaCodecList(MediaCodecList.REGULAR_CODECS)
      .findDecoderForFormat(MediaFormat.createVideoFormat(MIME, WIDTH, HEIGHT)) ?: return null
    return name.takeUnless { it.startsWith("OMX.google.") || it.startsWith("c2.android.") || it.startsWith("c2.google.") }
  }

  /** The parameter sets, and what belongs to each picture. Every unit follows a four-byte start code. */
  private fun split(data: ByteArray): Pair<ByteArray, List<ByteArray>> {
    val starts = (0..data.size - 5).filter {
      data[it].toInt() == 0 && data[it + 1].toInt() == 0 && data[it + 2].toInt() == 0 && data[it + 3].toInt() == 1
    }
    var setup = ByteArray(0)
    var waiting = ByteArray(0)
    val pictures = mutableListOf<ByteArray>()
    starts.forEachIndexed { index, start ->
      val unit = data.copyOfRange(start, starts.getOrNull(index + 1) ?: data.size)
      when ((unit[4].toInt() shr 1) and 0x3F) {
        in 0..31 -> {
          pictures.add(waiting + unit)
          waiting = ByteArray(0)
        }
        in 32..34 -> setup += unit
        else -> waiting += unit
      }
    }
    return setup to pictures
  }
}
