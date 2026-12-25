package dev.fa1.app

import android.Manifest
import android.app.Activity
import android.content.Context
import android.content.pm.PackageManager
import android.media.AudioFormat
import android.media.AudioManager
import android.media.AudioRecord
import android.media.MediaRecorder
import android.media.audiofx.AcousticEchoCanceler
import android.media.audiofx.NoiseSuppressor
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.util.Log
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.io.FileOutputStream
import java.io.RandomAccessFile
import java.util.UUID
import kotlin.math.min
import kotlin.math.sqrt

private const val TAG = "FaMic"
private const val REQUEST_RECORD_AUDIO = 7811
private const val SAMPLE_RATE = 16000
private const val MAX_RECORD_MS = 120_000L

private var micChannel: MicChannel? = null

/** MainActivity.onRequestPermissionsResult forwards here. */
fun onMicPermissionResult(requestCode: Int, grantResults: IntArray) {
    if (requestCode != REQUEST_RECORD_AUDIO) return
    micChannel?.onPermissionResult(grantResults)
}

/**
 * `fah/mic`: native PCM16 16 kHz mono WAV capture for the live voice path
 * and the composer mic. Uses AudioRecord with the VOICE_COMMUNICATION
 * source (hardware AEC where the device supports it) plus the platform
 * AcousticEchoCanceler effect; writes the WAV progressively so Dart's
 * file tap can stream live PCM to AIN STT.
 */
private class MicChannel(private val activity: Activity) {
    private val main = Handler(Looper.getMainLooper())
    private val lock = Any()

    private var pendingPermission: MethodChannel.Result? = null
    private var recording = false
    private var stopping = false
    private var audioRecord: AudioRecord? = null
    private var aec: AcousticEchoCanceler? = null
    private var noise: NoiseSuppressor? = null
    private var worker: Thread? = null
    private var output: FileOutputStream? = null
    private var currentFile: File? = null
    private var currentPath: String? = null
    private var sampleCount = 0L
    private var startedAt = 0L
    private var level = 0f
    private var lastRecording: Map<String, Any>? = null
    private var previousMode = AudioManager.MODE_NORMAL
    private var previousSpeaker = false
    private var modeChanged = false

    fun register(messenger: BinaryMessenger) {
        val channel = MethodChannel(messenger, "fah/mic")
        channel.setMethodCallHandler { call: MethodCall, result: MethodChannel.Result ->
            when (call.method) {
                "isAvailable" -> result.success(true)
                "requestAccess" -> requestAccess(result)
                "startRecording" -> {
                    val res = startRecording()
                    val error = res as? Map<*, *>
                    if (error != null && error.containsKey("error")) {
                        result.error(
                            error["error"]?.toString() ?: "record_failed",
                            error["message"]?.toString(),
                            null,
                        )
                    } else {
                        result.success(null)
                    }
                }
                "stopRecording" -> {
                    val res = stopRecording()
                    val error = res as? Map<*, *>
                    if (error != null && error.containsKey("error")) {
                        result.error(
                            error["error"]?.toString() ?: "not_recording",
                            error["message"]?.toString(),
                            null,
                        )
                    } else {
                        result.success(res)
                    }
                }
                "recordingLevel" -> result.success(recordingLevel())
                "recordingPath" -> result.success(currentPath)
                else -> result.notImplemented()
            }
        }
    }

    private fun requestAccess(result: MethodChannel.Result) {
        val granted = activity.checkSelfPermission(Manifest.permission.RECORD_AUDIO) ==
            PackageManager.PERMISSION_GRANTED
        if (granted) {
            result.success(true)
            return
        }
        val existing = pendingPermission
        if (existing != null) {
            existing.success(false)
        }
        pendingPermission = result
        activity.requestPermissions(arrayOf(Manifest.permission.RECORD_AUDIO), REQUEST_RECORD_AUDIO)
    }

    fun onPermissionResult(grantResults: IntArray) {
        val granted = grantResults.isNotEmpty() &&
            grantResults[0] == PackageManager.PERMISSION_GRANTED
        val pending = pendingPermission
        pendingPermission = null
        main.post { pending?.success(granted) }
    }

    private fun startRecording(): Any? {
        synchronized(lock) {
            if (recording) {
                return mapOf<String, Any>(
                    "error" to "busy",
                    "message" to "a recording is already in progress",
                )
            }
            if (activity.checkSelfPermission(Manifest.permission.RECORD_AUDIO) !=
                PackageManager.PERMISSION_GRANTED
            ) {
                return mapOf<String, Any>(
                    "error" to "permission",
                    "message" to "microphone permission is not granted",
                )
            }
            val dir = activity.cacheDir
            val file = File(dir, "fah-mic-${UUID.randomUUID()}.wav")
            val stream = FileOutputStream(file)
            stream.write(wavHeader(0))
            stream.flush()
            val manager = activity.getSystemService(Context.AUDIO_SERVICE) as? AudioManager
            previousMode = manager?.mode ?: AudioManager.MODE_NORMAL
            previousSpeaker = manager?.isSpeakerphoneOn ?: false
            modeChanged = false
            if (manager != null) {
                try {
                    manager.mode = AudioManager.MODE_IN_COMMUNICATION
                    manager.isSpeakerphoneOn = true
                    modeChanged = true
                } catch (error: Exception) {
                    Log.w(TAG, "audio mode setup failed: $error")
                }
            }
            val record = createAudioRecord()
            if (record == null) {
                stream.close()
                file.delete()
                restoreAudioMode(manager)
                return mapOf<String, Any>(
                    "error" to "record_failed",
                    "message" to "the microphone could not start",
                )
            }
            try {
                record.startRecording()
            } catch (error: Exception) {
                record.release()
                stream.close()
                file.delete()
                restoreAudioMode(manager)
                return mapOf<String, Any>(
                    "error" to "record_failed",
                    "message" to (error.message ?: "AudioRecord.startRecording failed"),
                )
            }
            val session = record.audioSessionId
            val cancel = try {
                if (AcousticEchoCanceler.isAvailable()) {
                    AcousticEchoCanceler.create(session)?.also { it.enabled = true }
                } else {
                    null
                }
            } catch (error: Exception) {
                Log.w(TAG, "AEC unavailable: $error")
                null
            }
            val suppressor = try {
                if (NoiseSuppressor.isAvailable()) {
                    NoiseSuppressor.create(session)?.also { it.enabled = true }
                } else {
                    null
                }
            } catch (error: Exception) {
                Log.w(TAG, "NoiseSuppressor unavailable: $error")
                null
            }
            audioRecord = record
            aec = cancel
            noise = suppressor
            output = stream
            currentFile = file
            currentPath = file.absolutePath
            sampleCount = 0L
            startedAt = System.currentTimeMillis()
            level = 0f
            recording = true
            stopping = false
            lastRecording = null
            val thread = Thread({ readLoop(record, stream) }, "fa-mic-read")
            worker = thread
            thread.start()
            Log.i(TAG, "mic start source=${record.audioSource} session=$session aec=${cancel != null}")
            return null
        }
    }

    @Suppress("DEPRECATION")
    private fun createAudioRecord(): AudioRecord? {
        val minBuf = AudioRecord.getMinBufferSize(
            SAMPLE_RATE,
            AudioFormat.CHANNEL_IN_MONO,
            AudioFormat.ENCODING_PCM_16BIT,
        )
        val bufferBytes = maxOf(minBuf.coerceAtLeast(0) * 2, 6400)
        val sources = listOf(
            MediaRecorder.AudioSource.VOICE_COMMUNICATION,
            MediaRecorder.AudioSource.VOICE_RECOGNITION,
            MediaRecorder.AudioSource.MIC,
        )
        for (source in sources) {
            val record = try {
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
                    AudioRecord.Builder()
                        .setAudioSource(source)
                        .setAudioFormat(
                            AudioFormat.Builder()
                                .setEncoding(AudioFormat.ENCODING_PCM_16BIT)
                                .setSampleRate(SAMPLE_RATE)
                                .setChannelMask(AudioFormat.CHANNEL_IN_MONO)
                                .build(),
                        )
                        .setBufferSizeInBytes(bufferBytes)
                        .build()
                } else {
                    AudioRecord(
                        source,
                        SAMPLE_RATE,
                        AudioFormat.CHANNEL_IN_MONO,
                        AudioFormat.ENCODING_PCM_16BIT,
                        bufferBytes,
                    )
                }
            } catch (error: Exception) {
                Log.w(TAG, "AudioRecord source=$source failed: $error")
                null
            }
            if (record != null && record.state == AudioRecord.STATE_INITIALIZED) {
                return record
            }
            record?.release()
        }
        return null
    }

    private fun readLoop(record: AudioRecord, stream: FileOutputStream) {
        val buffer = ShortArray(1600)
        try {
            while (true) {
                var stop = false
                synchronized(lock) {
                    stop = stopping || System.currentTimeMillis() - startedAt >= MAX_RECORD_MS
                    if (stop) stopping = true
                }
                if (stop) break
                val read = try {
                    record.read(buffer, 0, buffer.size)
                } catch (error: Exception) {
                    Log.w(TAG, "AudioRecord.read failed: $error")
                    -1
                }
                if (read < 0) break
                if (read == 0) continue
                val bytes = ByteArray(read * 2)
                var sum = 0.0
                var offset = 0
                for (i in 0 until read) {
                    val sample = buffer[i].toInt()
                    bytes[offset++] = (sample and 0xFF).toByte()
                    bytes[offset++] = ((sample shr 8) and 0xFF).toByte()
                    val v = sample / 32768.0
                    sum += v * v
                }
                stream.write(bytes)
                stream.flush()
                synchronized(lock) {
                    sampleCount += read
                    level = min(1.0, sqrt(sum / read) * 4.0).toFloat()
                }
            }
        } catch (error: Exception) {
            Log.w(TAG, "mic loop error: $error")
        } finally {
            finishCapture()
        }
    }

    private fun finishCapture() {
        synchronized(lock) {
            val record = audioRecord
            audioRecord = null
            try {
                record?.stop()
            } catch (_: Exception) {
            }
            try {
                record?.release()
            } catch (_: Exception) {
            }
            try {
                aec?.enabled = false
                aec?.release()
            } catch (_: Exception) {
            }
            try {
                noise?.enabled = false
                noise?.release()
            } catch (_: Exception) {
            }
            aec = null
            noise = null
            val stream = output
            output = null
            try {
                stream?.flush()
                stream?.close()
            } catch (_: Exception) {
            }
            val file = currentFile
            val path = currentPath
            val frames = sampleCount
            if (file != null && path != null) {
                try {
                    RandomAccessFile(file, "rw").use { raf ->
                        raf.seek(0)
                        raf.write(wavHeader((frames * 2).toInt()))
                    }
                } catch (error: Exception) {
                    Log.w(TAG, "WAV header update failed: $error")
                }
                val durationMs = (System.currentTimeMillis() - startedAt).toInt()
                lastRecording = mapOf<String, Any>(
                    "path" to path,
                    "durationMs" to durationMs,
                    "sampleRate" to SAMPLE_RATE,
                )
            }
            recording = false
            stopping = false
            currentFile = null
            currentPath = null
            level = 0f
            restoreAudioMode(activity.getSystemService(Context.AUDIO_SERVICE) as? AudioManager)
        }
    }

    private fun restoreAudioMode(manager: AudioManager?) {
        if (!modeChanged || manager == null) return
        modeChanged = false
        try {
            manager.mode = previousMode
            manager.isSpeakerphoneOn = previousSpeaker
        } catch (error: Exception) {
            Log.w(TAG, "audio mode restore failed: $error")
        }
    }

    private fun stopRecording(): Any? {
        var thread: Thread? = null
        synchronized(lock) {
            if (!recording) {
                val last = lastRecording
                lastRecording = null
                return last ?: mapOf<String, Any>(
                    "error" to "not_recording",
                    "message" to "no recording is in progress",
                )
            }
            stopping = true
            thread = worker
        }
        try {
            thread?.join(2500)
        } catch (_: InterruptedException) {
        }
        val last = synchronized(lock) {
            val result = lastRecording
            lastRecording = null
            if (recording && result == null) {
                // Worker did not finish in time; force cleanup on this thread.
                finishCapture()
                lastRecording.also { lastRecording = null }
            } else {
                result
            }
        }
        return last ?: mapOf<String, Any>(
            "error" to "not_recording",
            "message" to "no recording is in progress",
        )
    }

    private fun recordingLevel(): Double? = synchronized(lock) {
        if (!recording) null else level.toDouble()
    }

    private fun wavHeader(dataBytes: Int): ByteArray {
        val out = ByteArray(44)
        fun putAscii(offset: Int, value: String) {
            for (i in value.indices) out[offset + i] = value[i].code.toByte()
        }
        fun putLe32(offset: Int, value: Int) {
            out[offset] = (value and 0xFF).toByte()
            out[offset + 1] = ((value shr 8) and 0xFF).toByte()
            out[offset + 2] = ((value shr 16) and 0xFF).toByte()
            out[offset + 3] = ((value shr 24) and 0xFF).toByte()
        }
        fun putLe16(offset: Int, value: Int) {
            out[offset] = (value and 0xFF).toByte()
            out[offset + 1] = ((value shr 8) and 0xFF).toByte()
        }
        putAscii(0, "RIFF")
        putLe32(4, 36 + dataBytes)
        putAscii(8, "WAVEfmt ")
        putLe32(16, 16)
        putLe16(20, 1)
        putLe16(22, 1)
        putLe32(24, SAMPLE_RATE)
        putLe32(28, SAMPLE_RATE * 2)
        putLe16(32, 2)
        putLe16(34, 16)
        putAscii(36, "data")
        putLe32(40, dataBytes)
        return out
    }
}

fun registerMicChannel(activity: Activity, messenger: BinaryMessenger) {
    val channel = MicChannel(activity)
    micChannel = channel
    channel.register(messenger)
}
