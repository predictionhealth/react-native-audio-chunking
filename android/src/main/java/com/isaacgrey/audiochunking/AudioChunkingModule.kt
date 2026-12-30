package com.isaacgrey.audiochunking

import android.Manifest
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.pm.PackageManager
import android.media.AudioAttributes
import android.media.AudioDeviceCallback
import android.media.AudioFocusRequest
import android.os.Handler
import android.os.HandlerThread
import android.os.Looper
import android.media.AudioDeviceInfo
import android.media.AudioFormat
import android.media.AudioManager
import android.media.AudioRecord
import android.media.MediaCodec
import android.media.MediaCodecInfo
import android.media.MediaFormat
import android.media.MediaMuxer
import android.media.MediaRecorder
import android.os.Build
import android.util.Base64
import androidx.core.app.ActivityCompat
import com.facebook.react.bridge.*
import com.facebook.react.modules.core.DeviceEventManagerModule
import java.io.File
import java.util.*

class AudioChunkingModule(reactContext: ReactApplicationContext) :
    ReactContextBaseJavaModule(reactContext), LifecycleEventListener {

    companion object {
        const val NAME = "AudioChunkingModule"
        private const val CHUNK_DURATION_MS = 120000L
        private const val SAMPLE_RATE = 44100
        private const val BIT_RATE = 128000
        private const val BT_SCO_CONNECT_TIMEOUT_MS = 5000L
    }

    private var audioRecord: AudioRecord? = null
    private var mediaCodec: MediaCodec? = null
    private var mediaMuxer: MediaMuxer? = null
    private var muxerTrackIndex = -1
    private var recordingThread: Thread? = null
    private var chunkTimer: Timer? = null
    private var currentChunkFile: File? = null
    @Volatile private var isRecording = false
    // Bumped by each start, so a slow start that was stopped and superseded can tell.
    @Volatile private var recordingSession = 0
    @Volatile private var stopChunkRequested = false
    private var chunkCounter = 0
    private var selectedDeviceId: Int? = null
    private var bluetoothScoStarted = false
    private var scoReceiver: BroadcastReceiver? = null
    // Set only while a start is waiting for Bluetooth to connect. Cancels it and rejects its promise.
    private var cancelScoWait: (() -> Unit)? = null
    private val mainHandler = Handler(Looper.getMainLooper())

    // Interruption state (e.g. incoming phone call, signalled on Android via audio
    // focus loss). When interrupted we flush the in-progress chunk and suspend the
    // loop, then resume on focus gain rather than letting it die or record silence.
    @Volatile private var wasInterrupted = false
    // Guards against emitting onLastChunkReady more than once so JS never double-transcribes.
    @Volatile private var lastChunkEmitted = false
    // Bumped each time a permanent-focus-loss give-up sequence starts, so a stale retry
    // (superseded by focus gain, a fresh loss, or an explicit stop) can tell it no longer
    // applies.
    @Volatile private var focusLossToken = 0
    // Reacquire attempts for AUDIOFOCUS_LOSS (permanent — e.g. another app took over media
    // playback for good) before giving up. Unlike AUDIOFOCUS_LOSS_TRANSIENT (a phone call,
    // which hands focus back on its own via AUDIOFOCUS_GAIN), nothing guarantees focus ever
    // comes back here, so we proactively re-request it a few times before surfacing failure.
    private val focusReacquireDelaysMs: List<Long> = listOf(0L, 500L, 1200L)
    // Serializes chunk transitions across the native-modules thread, the chunk Timer
    // thread, and the audio-focus handler thread so they can't tear down / spin up the
    // recorder concurrently.
    private val chunkLock = Any()
    private var audioFocusRequest: AudioFocusRequest? = null
    // Focus callbacks run here (not the UI thread) because handling one can join the
    // recording thread for up to 5s, which would risk an ANR on the main thread.
    private val focusHandlerThread = HandlerThread("audio-chunking-focus").also { it.start() }
    private val focusHandler = Handler(focusHandlerThread.looper)
    private val audioFocusListener = AudioManager.OnAudioFocusChangeListener { focusChange ->
        focusHandler.post { handleAudioFocusChange(focusChange) }
    }

    private val audioDeviceCallback = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
        object : AudioDeviceCallback() {
            override fun onAudioDevicesAdded(addedDevices: Array<out AudioDeviceInfo>) {
                sendDebugEvent("AudioDeviceCallback: devices added: ${addedDevices.joinToString { "${it.productName}(${audioDeviceTypeToString(it.type)})" }}")
                val payload = Arguments.createMap().apply { putArray("inputs", buildInputsList()) }
                sendEvent("onAudioRouteChange", payload)
            }
            override fun onAudioDevicesRemoved(removedDevices: Array<out AudioDeviceInfo>) {
                sendDebugEvent("AudioDeviceCallback: devices removed: ${removedDevices.joinToString { "${it.productName}(${audioDeviceTypeToString(it.type)})" }}")
                val payload = Arguments.createMap().apply { putArray("inputs", buildInputsList()) }
                sendEvent("onAudioRouteChange", payload)
            }
        }
    } else null

    override fun getName(): String = NAME

    override fun initialize() {
        super.initialize()
        reactApplicationContext.addLifecycleEventListener(this)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
            val audioManager = reactApplicationContext.getSystemService(Context.AUDIO_SERVICE) as AudioManager
            audioManager.registerAudioDeviceCallback(audioDeviceCallback, Handler(Looper.getMainLooper()))
        }
    }

    override fun onHostResume() {}
    override fun onHostPause() {}

    override fun onHostDestroy() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
            val audioManager = reactApplicationContext.getSystemService(Context.AUDIO_SERVICE) as AudioManager
            audioManager.unregisterAudioDeviceCallback(audioDeviceCallback)
        }
        if (isRecording) {
            isRecording = false
            wasInterrupted = false
            chunkTimer?.cancel()
            chunkTimer = null
            stopChunkRequested = true
            try { audioRecord?.stop() } catch (_: Exception) {}
            recordingThread?.join(3000)
            recordingThread = null
            releaseRecordingResources()
            cancelScoWait?.invoke()
            stopBluetoothScoIfStarted()
            abandonAudioFocus()
            hideNotificationIfNotRecording()
        }
    }

    @ReactMethod
    fun getAvailableInputs(promise: Promise) {
        promise.resolve(buildInputsList())
    }

    private fun buildInputsList(): WritableArray {
        val result = Arguments.createArray()
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
            val audioManager = reactApplicationContext.getSystemService(Context.AUDIO_SERVICE) as AudioManager
            for (device in audioManager.getDevices(AudioManager.GET_DEVICES_INPUTS)) {
                result.pushMap(Arguments.createMap().apply {
                    putString("name", device.productName.toString())
                    putString("uid", device.id.toString())
                    putString("portType", audioDeviceTypeToString(device.type))
                })
            }
        }
        return result
    }

    private fun audioDeviceTypeToString(type: Int): String {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.M) return "Unknown"
        return when (type) {
            AudioDeviceInfo.TYPE_BLUETOOTH_SCO -> "BluetoothSCO"
            AudioDeviceInfo.TYPE_BLUETOOTH_A2DP -> "BluetoothA2DP"
            AudioDeviceInfo.TYPE_BUILTIN_MIC -> "BuiltInMic"
            AudioDeviceInfo.TYPE_WIRED_HEADSET -> "WiredHeadset"
            AudioDeviceInfo.TYPE_USB_DEVICE -> "USBDevice"
            else -> "Unknown"
        }
    }

    @ReactMethod
    fun setPreferredInput(uid: String, promise: Promise) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.M) {
            promise.reject("UNSUPPORTED", "Requires API 23+")
            return
        }
        val deviceId = uid.toIntOrNull()
        if (deviceId == null) {
            promise.reject("INVALID_UID", "uid must be a numeric string")
            return
        }
        val audioManager = reactApplicationContext.getSystemService(Context.AUDIO_SERVICE) as AudioManager
        val device = audioManager.getDevices(AudioManager.GET_DEVICES_INPUTS).firstOrNull { it.id == deviceId }
        if (device == null) {
            promise.reject("INPUT_NOT_FOUND", "No device with id $deviceId")
            return
        }
        selectedDeviceId = deviceId
        sendDebugEvent("setPreferredInput: id=$deviceId name=${device.productName} type=${audioDeviceTypeToString(device.type)}")
        promise.resolve(null)
    }

    @ReactMethod
    fun startChunkedRecording(promise: Promise) {
        if (isRecording) { promise.resolve(null); return }
        if (ActivityCompat.checkSelfPermission(reactApplicationContext, Manifest.permission.RECORD_AUDIO) != PackageManager.PERMISSION_GRANTED) {
            promise.reject("PERMISSION_DENIED", "User denied microphone permission"); return
        }
        // Wait for a notification stop that's still flushing on the focus thread, so it can't
        // overwrite the new session's state.
        val session = synchronized(chunkLock) {
            isRecording = true
            chunkCounter = 0
            wasInterrupted = false
            lastChunkEmitted = false
            currentChunkFile = null
            ++recordingSession
        }
        // The microphone has to wait for the service: without it, Android feeds the recorder
        // silence as soon as the phone is locked.
        mainHandler.post {
            RecordingService.start(
                reactApplicationContext,
                onStopPressed = { focusHandler.post { stopFromNotification() } },
                onStarted = { error ->
                    reactApplicationContext.runOnNativeModulesQueueThread {
                        beginRecording(session, error, promise)
                    }
                }
            )
        }
    }

    // Holds the lock throughout, so a stop lands either before this (and cancels the start) or after
    // it (and ends the recording or the Bluetooth wait it began).
    private fun beginRecording(session: Int, serviceError: Exception?, promise: Promise) {
        synchronized(chunkLock) {
            if (!isRecording || session != recordingSession) {
                hideNotificationIfNotRecording()
                promise.reject("RECORDING_CANCELLED", "Stopped before recording began")
                return
            }
            if (serviceError != null) {
                failStart(promise, serviceError)
                return
            }
            try {
                requestAudioFocus()

                val isBtScoDevice = selectedDeviceId?.let { id ->
                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
                        val audioManager = reactApplicationContext.getSystemService(Context.AUDIO_SERVICE) as AudioManager
                        val device = audioManager.getDevices(AudioManager.GET_DEVICES_INPUTS).firstOrNull { it.id == id }
                        sendDebugEvent("startChunkedRecording: selectedDeviceId=$id name=${device?.productName} type=${device?.type?.let { audioDeviceTypeToString(it) } ?: "null"}")
                        device?.type == AudioDeviceInfo.TYPE_BLUETOOTH_SCO
                    } else false
                } ?: run {
                    sendDebugEvent("startChunkedRecording: no preferred device, using default mic")
                    false
                }

                if (isBtScoDevice) {
                    sendDebugEvent("Bluetooth SCO device — must call startBluetoothSco() before AudioRecord")
                    startBluetoothScoAndRecord(session, promise)
                } else {
                    sendDebugEvent("startChunkedRecording: non-SCO path, starting directly")
                    recordNextChunk()
                    promise.resolve(null)
                }
            } catch (e: Exception) {
                failStart(promise, e)
            }
        }
    }

    private fun failStart(promise: Promise, error: Exception) {
        isRecording = false
        unregisterScoReceiver()
        stopBluetoothScoIfStarted()
        abandonAudioFocus()
        hideNotificationIfNotRecording()
        promise.reject("AUDIO_SETUP_FAILED", error.message, error)
    }

    @ReactMethod
    fun stopRecording(promise: Promise) {
        try {
            endRecording()
            promise.resolve(null)
        } catch (e: Exception) {
            promise.reject("AUDIO_TEARDOWN_FAILED", e.message, e)
        }
    }

    // Does nothing if the recording has already ended. onEnding runs once it's certain this call is
    // the one ending it, before the final onLastChunkReady goes out.
    private fun endRecording(onEnding: () -> Unit = {}) {
        synchronized(chunkLock) {
            if (!isRecording) return
            isRecording = false
            onEnding()
            chunkTimer?.cancel()
            chunkTimer = null
            syncNotification()
            cancelScoWait?.invoke()
            if (wasInterrupted) {
                // The recorder was already torn down by an interruption, so there's no
                // live chunk to flush. Signal completion directly so JS doesn't hang in
                // "Processing" forever.
                wasInterrupted = false
                emitLastChunk(emptyLastChunkPayload())
            } else {
                finishCurrentChunk(isLast = true)
            }
            // Still under the lock, so a start waiting on it can't have its own Bluetooth
            // connection or audio focus released here.
            stopBluetoothScoIfStarted()
            abandonAudioFocus()
        }
    }

    // MARK: - Recording notification

    // Stops capture here instead of waiting for JS, so the press works even if JS is slow.
    // onRemoteStop goes out before the final onLastChunkReady, so JS can run its usual stop steps
    // first; its own stopRecording() call then does nothing.
    private fun stopFromNotification() {
        try {
            endRecording {
                sendDebugEvent("[RemoteStop] wasInterrupted=$wasInterrupted")
                sendEvent("onRemoteStop", null)
            }
        } catch (e: Exception) {
            sendDebugEvent("[RemoteStop] teardown failed: ${e.message}")
        }
    }

    // JS calls this once the last chunk is saved and uploaded. Until then the notification stays,
    // because it's what keeps the app running on a locked phone.
    @ReactMethod
    fun hideRecordingNotification(promise: Promise) {
        hideNotificationIfNotRecording()
        promise.resolve(null)
    }

    // Leaves the notification alone while recording, so a late call from the previous recording
    // can't cut off the current one's microphone.
    private fun hideNotificationIfNotRecording() {
        mainHandler.post { if (!isRecording) RecordingService.stop() }
    }

    // Makes the notification match the recorder. Call after any change to isRecording or
    // wasInterrupted. It reads both on the main thread, so the last call always wins.
    private fun syncNotification() {
        mainHandler.post {
            RecordingService.show(
                when {
                    !isRecording -> RecordingService.State.SAVING
                    wasInterrupted -> RecordingService.State.PAUSED
                    else -> RecordingService.State.RECORDING
                }
            )
        }
    }

    // Must be called holding chunkLock.
    private fun startBluetoothScoAndRecord(session: Int, promise: Promise) {
        val audioManager = reactApplicationContext.getSystemService(Context.AUDIO_SERVICE) as AudioManager
        var settled = false
        lateinit var timeoutRunnable: Runnable

        // Ends the wait. Connecting, timing out and cancelling can race; only the first one counts.
        fun settleOnce(block: () -> Unit) = synchronized(chunkLock) {
            if (!settled) {
                settled = true
                cancelScoWait = null
                mainHandler.removeCallbacks(timeoutRunnable)
                unregisterScoReceiver()
                block()
            }
        }

        fun cancelStart() {
            hideNotificationIfNotRecording()
            promise.reject("RECORDING_CANCELLED", "Stopped before recording began")
        }

        fun record() = settleOnce {
            if (!isRecording || session != recordingSession) {
                cancelStart()
            } else {
                try {
                    // Regaining audio focus during the wait may have started the recorder already.
                    if (recordingThread == null) recordNextChunk()
                    promise.resolve(null)
                } catch (e: Exception) {
                    failStart(promise, e)
                }
            }
        }

        timeoutRunnable = Runnable {
            sendDebugEvent("BT SCO connect timeout after ${BT_SCO_CONNECT_TIMEOUT_MS}ms — proceeding anyway")
            record()
        }

        val receiver = object : BroadcastReceiver() {
            override fun onReceive(context: Context, intent: Intent) {
                val state = intent.getIntExtra(AudioManager.EXTRA_SCO_AUDIO_STATE, -1)
                sendDebugEvent("SCO broadcast: state=$state (DISCONNECTED=0, CONNECTED=1, CONNECTING=2)")
                when (state) {
                    AudioManager.SCO_AUDIO_STATE_CONNECTED -> {
                        sendDebugEvent("BT SCO connected — starting AudioRecord")
                        record()
                    }
                    AudioManager.SCO_AUDIO_STATE_DISCONNECTED ->
                        sendDebugEvent("BT SCO DISCONNECTED — waiting for CONNECTED or timeout")
                    AudioManager.SCO_AUDIO_STATE_CONNECTING ->
                        sendDebugEvent("BT SCO CONNECTING — waiting...")
                    else -> sendDebugEvent("BT SCO unknown state=$state")
                }
            }
        }

        cancelScoWait = { settleOnce { cancelStart() } }
        try {
            scoReceiver = receiver
            reactApplicationContext.registerReceiver(receiver, IntentFilter(AudioManager.ACTION_SCO_AUDIO_STATE_UPDATED))

            bluetoothScoStarted = true
            audioManager.startBluetoothSco()
            @Suppress("DEPRECATION")
            audioManager.isBluetoothScoOn = true
            sendDebugEvent("startBluetoothSco() called — timeout in ${BT_SCO_CONNECT_TIMEOUT_MS}ms")
            mainHandler.postDelayed(timeoutRunnable, BT_SCO_CONNECT_TIMEOUT_MS)
        } catch (e: Exception) {
            settleOnce { failStart(promise, e) }
        }
    }

    private fun unregisterScoReceiver() {
        scoReceiver?.let {
            try { reactApplicationContext.unregisterReceiver(it) } catch (_: Exception) {}
            scoReceiver = null
        }
    }

    private fun stopBluetoothScoIfStarted() {
        if (bluetoothScoStarted) {
            sendDebugEvent("Stopping Bluetooth SCO")
            try {
                val audioManager = reactApplicationContext.getSystemService(Context.AUDIO_SERVICE) as AudioManager
                audioManager.stopBluetoothSco()
                @Suppress("DEPRECATION")
                audioManager.isBluetoothScoOn = false
            } catch (_: Exception) {}
            bluetoothScoStarted = false
        }
    }

    // MARK: - Interruption handling (audio focus)

    // Returns the synchronous request result (AudioManager.AUDIOFOCUS_REQUEST_GRANTED/FAILED/
    // DELAYED) so callers reacquiring focus after a permanent loss can tell immediately
    // whether it's back, rather than only waiting on the AUDIOFOCUS_GAIN callback (which an
    // immediate synchronous grant doesn't always re-fire).
    private fun requestAudioFocus(): Int {
        val audioManager = reactApplicationContext.getSystemService(Context.AUDIO_SERVICE) as AudioManager
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            val attributes = AudioAttributes.Builder()
                .setUsage(AudioAttributes.USAGE_MEDIA)
                .setContentType(AudioAttributes.CONTENT_TYPE_SPEECH)
                .build()
            val request = AudioFocusRequest.Builder(AudioManager.AUDIOFOCUS_GAIN)
                .setAudioAttributes(attributes)
                .setOnAudioFocusChangeListener(audioFocusListener, focusHandler)
                .build()
            audioFocusRequest = request
            val result = audioManager.requestAudioFocus(request)
            sendDebugEvent("requestAudioFocus result=$result")
            return result
        } else {
            @Suppress("DEPRECATION")
            val result = audioManager.requestAudioFocus(
                audioFocusListener,
                AudioManager.STREAM_MUSIC,
                AudioManager.AUDIOFOCUS_GAIN
            )
            sendDebugEvent("requestAudioFocus(legacy) result=$result")
            return result
        }
    }

    private fun abandonAudioFocus() {
        val audioManager = reactApplicationContext.getSystemService(Context.AUDIO_SERVICE) as AudioManager
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            audioFocusRequest?.let { audioManager.abandonAudioFocusRequest(it) }
            audioFocusRequest = null
        } else {
            @Suppress("DEPRECATION")
            audioManager.abandonAudioFocus(audioFocusListener)
        }
    }

    private fun handleAudioFocusChange(focusChange: Int) {
        sendDebugEvent("[Interruption] focusChange=$focusChange isRecording=$isRecording wasInterrupted=$wasInterrupted")
        when (focusChange) {
            // A phone call takes the mic transiently — it hands focus back on its own via
            // AUDIOFOCUS_GAIN, so just flush and wait. AUDIOFOCUS_LOSS_TRANSIENT_CAN_DUCK is
            // intentionally ignored (that's ducking, not an interruption).
            AudioManager.AUDIOFOCUS_LOSS_TRANSIENT -> synchronized(chunkLock) {
                beginInterruption()
            }
            // Permanent loss (another app took over media playback for good) is NOT
            // guaranteed to come back via AUDIOFOCUS_GAIN the way transient loss does, so
            // proactively retry reacquiring focus a few times before giving up and telling JS.
            AudioManager.AUDIOFOCUS_LOSS -> synchronized(chunkLock) {
                if (beginInterruption()) {
                    focusLossToken++
                    attemptFocusReacquire(focusLossToken, 0)
                }
            }
            // The call ended and we have focus again: restart the chunk loop so recording
            // continues and the terminal onLastChunkReady will still fire on stop. Also
            // invalidates any in-flight permanent-loss reacquire retries.
            AudioManager.AUDIOFOCUS_GAIN -> synchronized(chunkLock) {
                if (isRecording && wasInterrupted) {
                    focusLossToken++
                    wasInterrupted = false
                    if (!continueRecording()) return
                    syncNotification()
                    sendEvent("onRecordingInterruption", Arguments.createMap().apply { putString("phase", "resumed") })
                    sendDebugEvent("[Interruption] resumed recording")
                }
            }
        }
    }

    // Flushes the in-progress chunk and suspends the loop on the first focus-loss callback
    // for this interruption (duplicate callbacks while already interrupted are no-ops).
    // Returns whether this call actually entered the interrupted state.
    private fun beginInterruption(): Boolean {
        if (!isRecording || wasInterrupted) return false
        wasInterrupted = true
        syncNotification()
        chunkTimer?.cancel()
        chunkTimer = null
        finishCurrentChunk(isLast = false)
        sendEvent("onRecordingInterruption", Arguments.createMap().apply { putString("phase", "began") })
        return true
    }

    // Retries reacquiring audio focus after a permanent AUDIOFOCUS_LOSS. `token` guards
    // against acting on a stale retry superseded by a focus gain, a fresh loss, or an
    // explicit stop.
    private fun attemptFocusReacquire(token: Int, attempt: Int) {
        focusHandler.postDelayed({
            synchronized(chunkLock) {
                if (token == focusLossToken && isRecording && wasInterrupted) {
                    val result = requestAudioFocus()
                    if (result == AudioManager.AUDIOFOCUS_REQUEST_GRANTED) {
                        wasInterrupted = false
                        if (!continueRecording()) return@synchronized
                        syncNotification()
                        sendEvent("onRecordingInterruption", Arguments.createMap().apply { putString("phase", "resumed") })
                        sendDebugEvent("[Interruption] resumed recording (focus reacquired, attempt ${attempt + 1})")
                    } else if (attempt + 1 < focusReacquireDelaysMs.size) {
                        attemptFocusReacquire(token, attempt + 1)
                    } else {
                        sendDebugEvent("[Interruption] failed to reacquire audio focus after ${attempt + 1} attempts")
                        failInterruption("audio_focus_loss_permanent")
                    }
                }
            }
        }, focusReacquireDelaysMs[attempt])
    }

    // Gives up on the current recording after an unrecoverable interruption. Corrects
    // isRecording so the module stops claiming to record, flushes a terminal chunk so JS's
    // Stop-wait resolves even without an explicit Stop, and tells JS directly so it can alert
    // the clinician and finalize the day right away.
    private fun failInterruption(reason: String) = synchronized(chunkLock) {
        isRecording = false
        wasInterrupted = false
        syncNotification()
        cancelScoWait?.invoke()
        emitLastChunk(emptyLastChunkPayload())
        stopBluetoothScoIfStarted()
        abandonAudioFocus()
        sendEvent("onRecordingInterruption", Arguments.createMap().apply {
            putString("phase", "failed")
            putString("reason", reason)
        })
    }

    private fun emitLastChunk(payload: WritableMap) {
        if (lastChunkEmitted) return
        lastChunkEmitted = true
        sendEvent("onLastChunkReady", payload)
    }

    private fun emptyLastChunkPayload(): WritableMap = Arguments.createMap().apply {
        putString("audioData", "")
        putString("format", "m4a")
        putInt("chunkNumber", chunkCounter)
        putBoolean("empty", true)
    }

    // Opens the next chunk of a recording that's already running. There's no start promise left to
    // reject by then, so a failure is reported to JS as the end of the recording. Returns whether
    // recording continued.
    private fun continueRecording(): Boolean {
        try {
            recordNextChunk()
            return true
        } catch (e: Exception) {
            sendDebugEvent("Failed to continue recording: ${e.message}")
            failInterruption("recorder_start_failed")
            return false
        }
    }

    // Throws if the microphone or encoder can't be opened.
    private fun recordNextChunk(): Unit = synchronized(chunkLock) {
        if (!isRecording || wasInterrupted) return@synchronized

        val fileName = "chunk_${chunkCounter}.m4a"
        currentChunkFile = File(reactApplicationContext.cacheDir, fileName).also {
            if (it.exists()) it.delete()
        }

        val minBuf = AudioRecord.getMinBufferSize(SAMPLE_RATE, AudioFormat.CHANNEL_IN_MONO, AudioFormat.ENCODING_PCM_16BIT)
        val bufferSize = maxOf(minBuf * 4, SAMPLE_RATE * 4)

        val ar: AudioRecord = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
            AudioRecord.Builder()
                .setAudioSource(MediaRecorder.AudioSource.MIC)
                .setAudioFormat(
                    AudioFormat.Builder()
                        .setEncoding(AudioFormat.ENCODING_PCM_16BIT)
                        .setSampleRate(SAMPLE_RATE)
                        .setChannelMask(AudioFormat.CHANNEL_IN_MONO)
                        .build()
                )
                .setBufferSizeInBytes(bufferSize)
                .build()
                .also { record ->
                    selectedDeviceId?.let { id ->
                        val audioManager = reactApplicationContext.getSystemService(Context.AUDIO_SERVICE) as AudioManager
                        val device = audioManager.getDevices(AudioManager.GET_DEVICES_INPUTS).firstOrNull { it.id == id }
                        if (device != null) {
                            sendDebugEvent("recordNextChunk: setPreferredDevice name=${device.productName} type=${audioDeviceTypeToString(device.type)} chunk=$chunkCounter")
                            record.setPreferredDevice(device)
                        } else {
                            sendDebugEvent("recordNextChunk: preferred device id=$id not found — using default")
                        }
                    }
                }
        } else {
            AudioRecord(MediaRecorder.AudioSource.MIC, SAMPLE_RATE, AudioFormat.CHANNEL_IN_MONO, AudioFormat.ENCODING_PCM_16BIT, bufferSize)
        }

        if (ar.state != AudioRecord.STATE_INITIALIZED) {
            ar.release()
            throw IllegalStateException("AudioRecord failed to initialize")
        }

        val codecFormat = MediaFormat.createAudioFormat(MediaFormat.MIMETYPE_AUDIO_AAC, SAMPLE_RATE, 1).apply {
            setInteger(MediaFormat.KEY_BIT_RATE, BIT_RATE)
            setInteger(MediaFormat.KEY_MAX_INPUT_SIZE, bufferSize)
            setInteger(MediaFormat.KEY_AAC_PROFILE, MediaCodecInfo.CodecProfileLevel.AACObjectLC)
        }
        val codec = MediaCodec.createEncoderByType(MediaFormat.MIMETYPE_AUDIO_AAC).apply {
            configure(codecFormat, null, null, MediaCodec.CONFIGURE_FLAG_ENCODE)
            start()
        }

        val muxer = MediaMuxer(currentChunkFile!!.absolutePath, MediaMuxer.OutputFormat.MUXER_OUTPUT_MPEG_4)

        audioRecord = ar
        mediaCodec = codec
        mediaMuxer = muxer
        muxerTrackIndex = -1
        stopChunkRequested = false

        ar.startRecording()
        sendDebugEvent("recordNextChunk: AudioRecord started, recordingState=${ar.recordingState} (RECORDING=3) chunk=$chunkCounter")
        recordingThread = Thread { runRecordingLoop(ar, codec, muxer) }.also { it.start() }

        chunkTimer = Timer()
        chunkTimer?.schedule(object : TimerTask() {
            override fun run() {
                synchronized(chunkLock) {
                    if (isRecording && !wasInterrupted) {
                        finishCurrentChunk(isLast = false)
                        continueRecording()
                    }
                }
            }
        }, CHUNK_DURATION_MS)
    }

    private fun runRecordingLoop(ar: AudioRecord, codec: MediaCodec, muxer: MediaMuxer) {
        val readBuffer = ByteArray(4096)
        val bufferInfo = MediaCodec.BufferInfo()
        var eosSignaled = false
        var muxerStarted = false

        while (true) {
            if (!eosSignaled) {
                if (stopChunkRequested) {
                    val idx = codec.dequeueInputBuffer(10_000)
                    if (idx >= 0) {
                        codec.queueInputBuffer(idx, 0, 0, 0, MediaCodec.BUFFER_FLAG_END_OF_STREAM)
                        eosSignaled = true
                    }
                } else {
                    val bytesRead = ar.read(readBuffer, 0, readBuffer.size)
                    when {
                        bytesRead > 0 -> {
                            val idx = codec.dequeueInputBuffer(10_000)
                            if (idx >= 0) {
                                codec.getInputBuffer(idx)!!.apply {
                                    clear()
                                    put(readBuffer, 0, bytesRead)
                                }
                                codec.queueInputBuffer(idx, 0, bytesRead, System.nanoTime() / 1000, 0)
                            }
                        }
                        bytesRead < 0 -> {
                            val idx = codec.dequeueInputBuffer(10_000)
                            if (idx >= 0) {
                                codec.queueInputBuffer(idx, 0, 0, 0, MediaCodec.BUFFER_FLAG_END_OF_STREAM)
                                eosSignaled = true
                            }
                        }
                    }
                }
            }

            var reachedEos = false
            while (true) {
                val idx = codec.dequeueOutputBuffer(bufferInfo, 0)
                when {
                    idx == MediaCodec.INFO_TRY_AGAIN_LATER -> break
                    idx == MediaCodec.INFO_OUTPUT_FORMAT_CHANGED -> {
                        if (!muxerStarted) {
                            muxerTrackIndex = muxer.addTrack(codec.outputFormat)
                            muxer.start()
                            muxerStarted = true
                        }
                    }
                    idx >= 0 -> {
                        val out = codec.getOutputBuffer(idx)
                        if (muxerStarted && out != null && bufferInfo.size > 0 &&
                            (bufferInfo.flags and MediaCodec.BUFFER_FLAG_CODEC_CONFIG) == 0) {
                            muxer.writeSampleData(muxerTrackIndex, out, bufferInfo)
                        }
                        codec.releaseOutputBuffer(idx, false)
                        if ((bufferInfo.flags and MediaCodec.BUFFER_FLAG_END_OF_STREAM) != 0) {
                            reachedEos = true
                            break
                        }
                    }
                }
            }
            if (reachedEos) break
        }
    }

    private fun finishCurrentChunk(isLast: Boolean) = synchronized(chunkLock) {
        chunkTimer?.cancel()
        chunkTimer = null

        stopChunkRequested = true
        try { audioRecord?.stop() } catch (_: Exception) {}
        recordingThread?.join(5000)
        recordingThread = null

        releaseRecordingResources()

        var emitted = false
        // Forget and delete the file once it's read, so its audio can never be sent again as part
        // of a later recording.
        val finishedFile = currentChunkFile
        currentChunkFile = null
        finishedFile?.let { file ->
            if (file.exists() && file.length() > 0) {
                try {
                    val base64 = Base64.encodeToString(file.readBytes(), Base64.NO_WRAP)
                    val payload = Arguments.createMap().apply {
                        putString("audioData", base64)
                        putString("format", "m4a")
                        putInt("sampleRate", SAMPLE_RATE)
                        putInt("channels", 1)
                        putInt("bitsPerSample", 16)
                        putInt("chunkNumber", chunkCounter)
                    }
                    if (isLast) emitLastChunk(payload) else sendEvent("onChunkReady", payload)
                    chunkCounter++
                    emitted = true
                } catch (e: Exception) {
                    sendDebugEvent("Failed to read chunk: ${e.message}")
                }
            }
            file.delete()
        }

        // If this was the final chunk but it had no audio (or failed to read),
        // still signal completion so JS doesn't hang in "Processing".
        if (isLast && !emitted) {
            emitLastChunk(emptyLastChunkPayload())
        }
    }

    private fun releaseRecordingResources() {
        try { audioRecord?.release() } catch (_: Exception) {}
        audioRecord = null
        stopChunkRequested = false

        try {
            mediaCodec?.stop()
            mediaCodec?.release()
        } catch (_: Exception) {}
        mediaCodec = null

        try {
            if (muxerTrackIndex >= 0) mediaMuxer?.stop()
            mediaMuxer?.release()
        } catch (e: Exception) {
            sendDebugEvent("Muxer release error: ${e.message}")
        }
        mediaMuxer = null
        muxerTrackIndex = -1
    }

    private fun sendEvent(eventName: String, body: WritableMap?) {
        reactApplicationContext
            .getJSModule(DeviceEventManagerModule.RCTDeviceEventEmitter::class.java)
            .emit(eventName, body)
    }

    private fun sendDebugEvent(message: String) {
        reactApplicationContext
            .getJSModule(DeviceEventManagerModule.RCTDeviceEventEmitter::class.java)
            .emit("onDebug", message)
    }

    override fun getConstants(): MutableMap<String, Any> = mutableMapOf()
}
