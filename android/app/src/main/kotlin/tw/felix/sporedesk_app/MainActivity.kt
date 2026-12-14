package tw.felix.sporedesk_app

import android.content.Context
import android.media.AudioAttributes
import android.media.AudioFormat
import android.media.AudioTrack
import android.media.MediaCodec
import android.media.MediaFormat
import android.os.Build
import android.os.Bundle
import android.view.Surface
import android.view.WindowManager
import io.flutter.embedding.android.FlutterFragmentActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import io.flutter.view.TextureRegistry
import java.nio.ByteBuffer
import java.util.concurrent.atomic.AtomicLong

class MainActivity : FlutterFragmentActivity() {
    companion object {
        private const val SCREEN_CHANNEL = "tw.felix.sporedesk/screen"

        init {
            System.loadLibrary("sporedesk_client")
        }

        @JvmStatic
        external fun nativeInitAndroidContext(context: Context)

        @JvmStatic
        external fun nativeStartH264Stream(
            width: Int,
            fps: Int,
            bitrateKbps: Int,
            callback: H264NalCallback,
        ): Int

        @JvmStatic
        external fun nativeStopH264Stream()

        @JvmStatic
        external fun nativeStartAudioStream(callback: AudioPcmCallback): Int

        @JvmStatic
        external fun nativeStopAudioStream()
    }

    private var h264Decoder: H264SurfaceDecoder? = null
    private var audioPlayer: AudioPcmPlayer? = null
    private var screenChannel: MethodChannel? = null

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        nativeInitAndroidContext(applicationContext)
    }

    override fun onDestroy() {
        stopH264Internal()
        stopAudioInternal()
        super.onDestroy()
    }

    private fun stopH264Internal() {
        try {
            nativeStopH264Stream()
        } catch (_: Throwable) {
        }
        h264Decoder?.release()
        h264Decoder = null
    }

    private fun stopAudioInternal() {
        try {
            nativeStopAudioStream()
        } catch (_: Throwable) {
        }
        audioPlayer?.release()
        audioPlayer = null
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        val channel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, SCREEN_CHANNEL)
        screenChannel = channel
        channel.setMethodCallHandler { call, result ->
            when (call.method) {
                "setKeepScreenOn" -> {
                    val enable = call.argument<Boolean>("enable") ?: false
                    runOnUiThread {
                        if (enable) {
                            window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
                        } else {
                            window.clearFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
                        }
                    }
                    result.success(null)
                }

                "startH264" -> {
                    val width = call.argument<Int>("width") ?: 1280
                    val fps = call.argument<Int>("fps") ?: 45
                    val bitrateKbps = call.argument<Int>("bitrateKbps") ?: 2500
                    val height = ((width * 9) / 16) and 0xFFFE
                    stopH264Internal()
                    val entry = flutterEngine.renderer.createSurfaceTexture()
                    val decoder = H264SurfaceDecoder(
                        entry = entry,
                        initWidth = width,
                        initHeight = height,
                        onEnded = { msg ->
                            runOnUiThread {
                                screenChannel?.invokeMethod("onH264Ended", msg)
                            }
                        },
                    )
                    h264Decoder = decoder
                    val rc = nativeStartH264Stream(width, fps, bitrateKbps, decoder)
                    if (rc != 0) {
                        decoder.release()
                        h264Decoder = null
                        result.error("H264_START_ERR", "啟動 H.264 推流失敗 (rc=$rc)", null)
                    } else {
                        result.success(
                            mapOf(
                                "textureId" to entry.id(),
                                "width" to width,
                                "height" to height,
                            ),
                        )
                    }
                }

                "stopH264" -> {
                    stopH264Internal()
                    result.success(null)
                }

                "getH264Frames" -> {
                    val count = h264Decoder?.decodedFrames?.get() ?: 0L
                    result.success(count)
                }

                "getEncoderTier" -> {
                    val tier = h264Decoder?.encoderTier ?: ""
                    result.success(tier)
                }

                "startAudio" -> {
                    stopAudioInternal()
                    val player = AudioPcmPlayer(
                        onEnded = { msg ->
                            runOnUiThread {
                                screenChannel?.invokeMethod("onAudioEnded", msg)
                            }
                        },
                    )
                    audioPlayer = player
                    val rc = nativeStartAudioStream(player)
                    if (rc != 0) {
                        player.release()
                        audioPlayer = null
                        result.error("AUDIO_START_ERR", "啟動音訊串流失敗 (rc=$rc)", null)
                    } else {
                        result.success(true)
                    }
                }

                "stopAudio" -> {
                    stopAudioInternal()
                    result.success(null)
                }

                "setAudioMuted" -> {
                    val muted = call.argument<Boolean>("muted") ?: false
                    audioPlayer?.setMuted(muted)
                    result.success(null)
                }

                else -> result.notImplemented()
            }
        }
    }
}

interface H264NalCallback {
    fun onH264Nal(nal: ByteArray)
    fun onH264Ended(reason: String)
}

interface AudioPcmCallback {
    fun onAudioPcm(pcm: ByteArray)
    fun onAudioEnded(reason: String)
}

/**
 * 原生 Android AudioTrack 低延遲播放器：直接播放主機端 48kHz 16-bit 立體聲 PCM 串流。
 */
class AudioPcmPlayer(
    private val onEnded: (String) -> Unit,
) : AudioPcmCallback {
    private val lock = Any()
    private var track: AudioTrack? = null
    private var released = false
    @Volatile
    private var muted: Boolean = false

    // 4-byte 幀對齊殘餘暫存（16-bit 立體聲每幀 4 bytes，避免跨封包切斷造成相位錯位）
    private val remainder = ByteArray(4)
    private var remainderLen = 0
    private var writeBuf = ByteArray(4096)

    init {
        initTrackLocked()
    }

    private fun buildTrack(lowLatency: Boolean): AudioTrack {
        val sampleRate = 48000
        val channelMask = AudioFormat.CHANNEL_OUT_STEREO
        val encoding = AudioFormat.ENCODING_PCM_16BIT
        val minBuf = AudioTrack.getMinBufferSize(sampleRate, channelMask, encoding)
            .coerceAtLeast(3840 * 4)
        val attrs = AudioAttributes.Builder()
            .setUsage(AudioAttributes.USAGE_MEDIA)
            .setContentType(AudioAttributes.CONTENT_TYPE_MUSIC)
            .build()
        val fmt = AudioFormat.Builder()
            .setSampleRate(sampleRate)
            .setEncoding(encoding)
            .setChannelMask(channelMask)
            .build()
        val builder = AudioTrack.Builder()
            .setAudioAttributes(attrs)
            .setAudioFormat(fmt)
            .setBufferSizeInBytes(minBuf)
            .setTransferMode(AudioTrack.MODE_STREAM)
        if (lowLatency && Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            builder.setPerformanceMode(AudioTrack.PERFORMANCE_MODE_LOW_LATENCY)
        }
        return builder.build()
    }

    private fun initTrackLocked() {
        releaseTrackOnlyLocked()
        val candidate = try {
            buildTrack(lowLatency = true)
        } catch (_: Throwable) {
            try {
                buildTrack(lowLatency = false)
            } catch (_: Throwable) {
                null
            }
        }
        if (candidate != null && candidate.state == AudioTrack.STATE_INITIALIZED) {
            try {
                candidate.setVolume(if (muted) 0.0f else 1.0f)
                candidate.play()
                track = candidate
            } catch (_: Throwable) {
                try {
                    candidate.release()
                } catch (_: Throwable) {
                }
                track = null
            }
        } else {
            try {
                candidate?.release()
            } catch (_: Throwable) {
            }
            track = null
        }
    }

    private fun releaseTrackOnlyLocked() {
        val t = track ?: return
        track = null
        try {
            t.pause()
            t.flush()
            t.stop()
        } catch (_: Throwable) {
        }
        try {
            t.release()
        } catch (_: Throwable) {
        }
    }

    fun setMuted(mute: Boolean) {
        muted = mute
        synchronized(lock) {
            if (released) return
            try {
                // 直接調整原生混音音量，避免停寫導致 AudioTrack underrun 或解除靜音後卡頓
                track?.setVolume(if (mute) 0.0f else 1.0f)
            } catch (_: Throwable) {
            }
        }
    }

    override fun onAudioPcm(pcm: ByteArray) {
        if (released || pcm.isEmpty()) return
        synchronized(lock) {
            if (released) return
            if (track == null) {
                initTrackLocked()
                if (track == null) return
            }

            // 拼接前一次殘餘位元組，確保 4-byte 幀對齊且絕不丟棄位元組
            val total = remainderLen + pcm.size
            val alignedLen = total and 0x7FFFFFFC
            val newRem = total - alignedLen

            if (alignedLen > 0) {
                val src: ByteArray
                if (remainderLen == 0) {
                    src = pcm
                } else {
                    if (writeBuf.size < alignedLen) {
                        writeBuf = ByteArray(alignedLen)
                    }
                    System.arraycopy(remainder, 0, writeBuf, 0, remainderLen)
                    System.arraycopy(pcm, 0, writeBuf, remainderLen, alignedLen - remainderLen)
                    src = writeBuf
                }

                try {
                    // 使用 WRITE_NON_BLOCKING 避免阻塞 Rust Tokio 網路接收執行緒與 setMuted 搶鎖死鎖
                    val written = track?.write(src, 0, alignedLen, AudioTrack.WRITE_NON_BLOCKING) ?: 0
                    if (written == AudioTrack.ERROR_DEAD_OBJECT || written == AudioTrack.ERROR_INVALID_OPERATION) {
                        initTrackLocked()
                    }
                } catch (_: Throwable) {
                }
            }

            // 保存本次尾數（0..3 bytes）供下次拼接
            if (newRem > 0) {
                if (alignedLen == 0) {
                    System.arraycopy(pcm, 0, remainder, remainderLen, pcm.size)
                } else {
                    System.arraycopy(pcm, pcm.size - newRem, remainder, 0, newRem)
                }
            }
            remainderLen = newRem
        }
    }

    override fun onAudioEnded(reason: String) {
        if (!released) {
            onEnded(reason)
        }
    }

    fun release() {
        synchronized(lock) {
            if (released) return
            released = true
            remainderLen = 0
            releaseTrackOnlyLocked()
        }
    }
}

/**
 * 原生 Android MediaCodec 硬體解碼器：直接將 H.264 Annex-B NAL 零拷貝渲染至 Flutter SurfaceTexture。
 */
class H264SurfaceDecoder(
    private val entry: TextureRegistry.SurfaceTextureEntry,
    private val initWidth: Int,
    private val initHeight: Int,
    private val onEnded: (String) -> Unit,
) : H264NalCallback {
    private val lock = Any()
    private val surface: Surface = Surface(entry.surfaceTexture().apply {
        setDefaultBufferSize(initWidth, initHeight)
    })
    private var codec: MediaCodec? = null
    private var sps: ByteArray? = null
    private var pps: ByteArray? = null
    private var released = false
    private var startNs = System.nanoTime()
    private val bufferInfo = MediaCodec.BufferInfo()
    val decodedFrames = AtomicLong(0)
    @Volatile
    var encoderTier: String = ""

    private fun extractNalType(nal: ByteArray): Int {
        if (nal.size >= 5 && nal[0].toInt() == 0 && nal[1].toInt() == 0 && nal[2].toInt() == 0 && nal[3].toInt() == 1) {
            return nal[4].toInt() and 0x1F
        }
        if (nal.size >= 4 && nal[0].toInt() == 0 && nal[1].toInt() == 0 && nal[2].toInt() == 1) {
            return nal[3].toInt() and 0x1F
        }
        return -1
    }

    private fun ensureCodecStarted() {
        if (codec != null || released) return
        val spsBytes = sps ?: return
        val ppsBytes = pps ?: return
        try {
            val fmt = MediaFormat.createVideoFormat("video/avc", initWidth, initHeight)
            fmt.setByteBuffer("csd-0", ByteBuffer.wrap(spsBytes))
            fmt.setByteBuffer("csd-1", ByteBuffer.wrap(ppsBytes))
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                fmt.setInteger(MediaFormat.KEY_LOW_LATENCY, 1)
            }
            val mc = MediaCodec.createDecoderByType("video/avc")
            mc.configure(fmt, surface, null, 0)
            mc.start()
            codec = mc
            startNs = System.nanoTime()
        } catch (_: Throwable) {
            codec?.release()
            codec = null
        }
    }

    override fun onH264Nal(nal: ByteArray) {
        synchronized(lock) {
            if (released || nal.size < 4) return
            val nalType = extractNalType(nal)
            if (nalType == 6) {
                val latin = String(nal, Charsets.ISO_8859_1)
                val marker = "SPORE_TIER:"
                val idx = latin.indexOf(marker)
                if (idx >= 0) {
                    val parsed = latin.substring(idx + marker.length)
                        .takeWhile { it.isLetterOrDigit() || it == '+' || it == '-' }
                    if (parsed.isNotEmpty()) {
                        encoderTier = parsed
                    }
                    return
                }
                if (encoderTier.isEmpty() && latin.contains("x264")) {
                    encoderTier = "CPU"
                }
            }
            if (nalType == 7) {
                sps = nal.copyOf()
                ensureCodecStarted()
                return
            }
            if (nalType == 8) {
                pps = nal.copyOf()
                ensureCodecStarted()
                return
            }
            val mc = codec ?: return
            try {
                val inIdx = mc.dequeueInputBuffer(15_000)
                if (inIdx >= 0) {
                    val inBuf = mc.getInputBuffer(inIdx)
                    if (inBuf != null) {
                        inBuf.clear()
                        inBuf.put(nal)
                        val ptsUs = (System.nanoTime() - startNs) / 1000L
                        mc.queueInputBuffer(inIdx, 0, nal.size, ptsUs, 0)
                    }
                }
                while (true) {
                    val outIdx = mc.dequeueOutputBuffer(bufferInfo, 0)
                    if (outIdx >= 0) {
                        mc.releaseOutputBuffer(outIdx, true)
                        decodedFrames.incrementAndGet()
                    } else {
                        break
                    }
                }
            } catch (_: Throwable) {
            }
        }
    }

    override fun onH264Ended(reason: String) {
        if (!released) {
            onEnded(reason)
        }
    }

    fun release() {
        synchronized(lock) {
            if (released) return
            released = true
            try {
                codec?.stop()
            } catch (_: Throwable) {
            }
            try {
                codec?.release()
            } catch (_: Throwable) {
            }
            codec = null
            try {
                surface.release()
            } catch (_: Throwable) {
            }
            try {
                entry.release()
            } catch (_: Throwable) {
            }
        }
    }
}
