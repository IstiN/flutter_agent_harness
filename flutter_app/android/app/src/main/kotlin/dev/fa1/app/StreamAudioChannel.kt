package dev.fa1.app

import android.media.AudioAttributes
import android.media.AudioFormat
import android.media.AudioTrack
import android.os.Build
import android.os.Handler
import android.os.Looper
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.util.concurrent.Executors

/**
 * `fah/stream_audio`: one AudioTrack in MODE_STREAM for the live voice
 * path. Dart pushes PCM16 24 kHz mono frames; the track plays them
 * back-to-back without restarting between TTS chunks.
 */
private class StreamAudioPlayer {
    private val executor = Executors.newSingleThreadExecutor()
    private val main = Handler(Looper.getMainLooper())
    @Volatile private var track: AudioTrack? = null
    @Volatile private var started = false
    @Volatile private var totalFrames = 0L
    @Volatile private var speed = 1.0f
    private val pendingDrains = mutableListOf<Pair<Long, MethodChannel.Result>>()
    private var pollScheduled = false

    private val poll = object : Runnable {
        override fun run() {
            pollScheduled = false
            val t = track
            if (!started || t == null) {
                completeDrains()
                return
            }
            val head = try {
                t.playbackHeadPosition.toLong()
            } catch (_: Exception) {
                0L
            }
            val it = pendingDrains.iterator()
            while (it.hasNext()) {
                val drain = it.next()
                if (head >= drain.first) {
                    it.remove()
                    main.post { drain.second.success(null) }
                }
            }
            if (pendingDrains.isNotEmpty()) schedulePoll()
        }
    }

    private fun schedulePoll() {
        if (pollScheduled || pendingDrains.isEmpty()) return
        pollScheduled = true
        main.postDelayed(poll, 20)
    }

    private fun completeDrains() {
        val copy = pendingDrains.toList()
        pendingDrains.clear()
        for (drain in copy) main.post { drain.second.success(null) }
    }

    private fun applySpeed(t: AudioTrack) {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
            try {
                t.playbackParams = t.playbackParams.setSpeed(speed)
            } catch (_: Exception) {
                // Backend rejects rate changes — keep 1.0x.
            }
        }
    }

    fun start(sampleRate: Int, channels: Int, speed: Double, result: MethodChannel.Result) {
        executor.execute {
            try {
                releaseTrack()
                val channelMask = if (channels <= 1) {
                    AudioFormat.CHANNEL_OUT_MONO
                } else {
                    AudioFormat.CHANNEL_OUT_STEREO
                }
                val minBuf = AudioTrack.getMinBufferSize(
                    sampleRate,
                    channelMask,
                    AudioFormat.ENCODING_PCM_16BIT,
                )
                val bufferBytes = maxOf(minBuf.coerceAtLeast(0), 64 * 1024)
                val newTrack = AudioTrack.Builder()
                    .setAudioAttributes(
                        AudioAttributes.Builder()
                            .setUsage(AudioAttributes.USAGE_MEDIA)
                            .setContentType(AudioAttributes.CONTENT_TYPE_SPEECH)
                            .build(),
                    )
                    .setAudioFormat(
                        AudioFormat.Builder()
                            .setEncoding(AudioFormat.ENCODING_PCM_16BIT)
                            .setSampleRate(sampleRate)
                            .setChannelMask(channelMask)
                            .build(),
                    )
                    .setBufferSizeInBytes(bufferBytes)
                    .setTransferMode(AudioTrack.MODE_STREAM)
                    .build()
                this.speed = maxOf(0.5, minOf(2.0, speed)).toFloat()
                newTrack.play()
                applySpeed(newTrack)
                track = newTrack
                totalFrames = 0L
                started = true
                main.post { result.success(null) }
            } catch (e: Exception) {
                main.post { result.error("start_failed", e.message, null) }
            }
        }
    }

    private fun releaseTrack() {
        val old = track
        track = null
        if (old != null) {
            try {
                old.pause()
                old.flush()
                old.release()
            } catch (_: Exception) {
                // Best effort.
            }
        }
    }

    fun push(bytes: ByteArray, result: MethodChannel.Result) {
        executor.execute {
            val t = track
            if (started && t != null && bytes.isNotEmpty()) {
                try {
                    var offset = 0
                    while (offset < bytes.size) {
                        val written = t.write(bytes, offset, bytes.size - offset)
                        if (written <= 0) break
                        offset += written
                        totalFrames += written / 2
                    }
                } catch (_: Exception) {
                    // Track released/stopped mid-write.
                }
            }
            main.post { result.success(null) }
        }
    }

    fun drain(result: MethodChannel.Result) {
        main.post {
            val t = track
            val target = totalFrames
            if (!started || t == null || t.playbackHeadPosition.toLong() >= target) {
                result.success(null)
                return@post
            }
            pendingDrains.add(target to result)
            schedulePoll()
        }
    }

    fun setSpeed(value: Double, result: MethodChannel.Result) {
        speed = maxOf(0.5, minOf(2.0, value)).toFloat()
        executor.execute {
            track?.let { applySpeed(it) }
            main.post { result.success(null) }
        }
    }

    fun stop(result: MethodChannel.Result) {
        started = false
        totalFrames = 0L
        completeDrains()
        executor.execute { releaseTrack() }
        result.success(null)
    }
}

fun registerStreamAudioChannel(messenger: BinaryMessenger) {
    val player = StreamAudioPlayer()
    val channel = MethodChannel(messenger, "fah/stream_audio")
    channel.setMethodCallHandler { call: MethodCall, result: MethodChannel.Result ->
        when (call.method) {
            "start" -> player.start(
                call.argument<Int>("sampleRate") ?: 24000,
                call.argument<Int>("channels") ?: 1,
                call.argument<Double>("speed") ?: 1.0,
                result,
            )
            "push" -> {
                val bytes = call.arguments as? ByteArray
                if (bytes == null) {
                    result.success(null)
                } else {
                    player.push(bytes, result)
                }
            }
            "drain" -> player.drain(result)
            "setSpeed" -> player.setSpeed(
                call.argument<Double>("speed") ?: 1.0,
                result,
            )
            "stop" -> player.stop(result)
            else -> result.notImplemented()
        }
    }
}
