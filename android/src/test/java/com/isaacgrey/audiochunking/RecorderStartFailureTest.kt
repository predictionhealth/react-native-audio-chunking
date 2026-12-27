package com.isaacgrey.audiochunking

import android.Manifest
import android.app.Application
import android.content.Context
import android.media.AudioManager
import android.media.AudioRecord
import android.os.Parcel
import com.facebook.react.bridge.Arguments
import com.facebook.react.bridge.BridgeReactContext
import com.facebook.react.bridge.JavaOnlyArray
import com.facebook.react.bridge.JavaOnlyMap
import com.facebook.react.bridge.JavaScriptModule
import com.facebook.react.bridge.Promise
import com.facebook.react.bridge.ReadableMap
import com.facebook.react.bridge.WritableArray
import com.facebook.react.bridge.WritableMap
import com.facebook.react.modules.core.DeviceEventManagerModule
import java.lang.reflect.Proxy
import java.util.Timer
import java.util.TimerTask
import java.util.concurrent.CopyOnWriteArrayList
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config
import org.robolectric.annotation.Implementation
import org.robolectric.annotation.Implements

/**
 * A recorder that can't start must be reported: start() rejects, and a session that is already
 * running ends with onLastChunkReady and onRecordingInterruption "failed".
 */
@RunWith(RobolectricTestRunner::class)
@Config(
    sdk = [34],
    shadows = [FaultyAudioRecord::class, JvmArguments::class],
    instrumentedPackages = ["com.facebook.react.bridge"]
)
class RecorderStartFailureTest {
    private val app: Application = RuntimeEnvironment.getApplication()
    private val events = CopyOnWriteArrayList<Pair<String, Any?>>()
    private val promises = CopyOnWriteArrayList<String>()
    private lateinit var module: AudioChunkingModule

    @Before
    fun setUp() {
        FaultyAudioRecord.fault = null
        shadowOf(app).grantPermissions(Manifest.permission.RECORD_AUDIO)
        module = AudioChunkingModule(object : BridgeReactContext(app) {
            @Suppress("UNCHECKED_CAST")
            override fun <T : JavaScriptModule> getJSModule(jsInterface: Class<T>): T =
                object : DeviceEventManagerModule.RCTDeviceEventEmitter {
                    override fun emit(eventName: String, data: Any?) {
                        if (eventName != "onDebug") events += eventName to data
                    }
                } as T
        })
    }

    @After
    fun tearDown() {
        FaultyAudioRecord.fault = null
        module.stopRecording(promise())
    }

    @Test
    fun `a healthy recorder keeps recording across a chunk boundary`() {
        startRecording()

        reachChunkBoundary()

        assertEquals(listOf("resolved"), promises)
        assertEquals(listOf("onChunkReady"), eventNames())
    }

    @Test
    fun `start rejects when AudioRecord does not start`() {
        FaultyAudioRecord.fault = Fault.START

        module.startChunkedRecording(promise())

        assertEquals(listOf("AUDIO_SETUP_FAILED"), promises)
    }

    @Test
    fun `the session ends loudly when AudioRecord does not start at a chunk boundary`() {
        startRecording()
        FaultyAudioRecord.fault = Fault.START

        reachChunkBoundary()

        assertSessionFailed(afterEvents = listOf("onChunkReady"))
    }

    @Test
    fun `the session ends loudly when AudioRecord can not be created at a chunk boundary`() {
        startRecording()
        FaultyAudioRecord.fault = Fault.CREATE

        reachChunkBoundary()

        assertSessionFailed(afterEvents = listOf("onChunkReady"))
    }

    @Test
    fun `the session ends loudly when AudioRecord does not start after a phone call`() {
        startRecording()
        changeFocus(AudioManager.AUDIOFOCUS_LOSS_TRANSIENT)
        FaultyAudioRecord.fault = Fault.START

        changeFocus(AudioManager.AUDIOFOCUS_GAIN)

        assertSessionFailed(afterEvents = listOf("onChunkReady", "onRecordingInterruption"))
    }

    @Test
    fun `a session that fails at a chunk boundary releases the Bluetooth headset`() {
        val audioManager = app.getSystemService(Context.AUDIO_SERVICE) as AudioManager
        startRecording()
        audioManager.isBluetoothScoOn = true
        AudioChunkingModule::class.java.getDeclaredField("bluetoothScoStarted")
            .apply { isAccessible = true }.setBoolean(module, true)
        FaultyAudioRecord.fault = Fault.START

        reachChunkBoundary()

        assertEquals(false, audioManager.isBluetoothScoOn)
    }

    private fun assertSessionFailed(afterEvents: List<String>) {
        assertEquals(afterEvents + listOf("onLastChunkReady", "onRecordingInterruption"), eventNames())
        val lastChunk = events[events.size - 2].second as ReadableMap
        assertEquals(true, lastChunk.getBoolean("empty"))
        val interruption = events.last().second as ReadableMap
        assertEquals("failed", interruption.getString("phase"))
        assertEquals("recorder_start_failed", interruption.getString("reason"))
    }

    private fun startRecording() {
        module.startChunkedRecording(promise())
        Thread.sleep(200) // let the recording thread write some audio
    }

    /** Runs the pending two-minute chunk timer task now, on this thread. */
    private fun reachChunkBoundary() {
        val timer = AudioChunkingModule::class.java.getDeclaredField("chunkTimer")
            .apply { isAccessible = true }.get(module) as Timer
        val queue = Timer::class.java.getDeclaredField("queue").apply { isAccessible = true }.get(timer)
        val task = queue.javaClass.getDeclaredMethod("getMin").apply { isAccessible = true }.invoke(queue)
        (task as TimerTask).run()
    }

    private fun changeFocus(change: Int) {
        AudioChunkingModule::class.java.getDeclaredMethod("handleAudioFocusChange", Int::class.java)
            .apply { isAccessible = true }.invoke(module, change)
    }

    private fun eventNames() = events.map { it.first }

    /** Records "resolved" or the reject code. PromiseImpl needs React Native's native library. */
    private fun promise() = Proxy.newProxyInstance(javaClass.classLoader, arrayOf(Promise::class.java)) { _, method, args ->
        promises += if (method.name == "resolve") "resolved" else args[0] as String
        null
    } as Promise
}

enum class Fault { CREATE, START }

@Suppress("UNUSED_PARAMETER")
/** Fails the native calls, so the framework's own AudioRecord code decides what the module sees. */
@Implements(AudioRecord::class)
class FaultyAudioRecord {
    @Implementation
    fun native_setup(
        audioRecordThis: Any?, attributes: Any?, sampleRate: IntArray?, channelMask: Int,
        channelIndexMask: Int, audioFormat: Int, buffSizeInBytes: Int, sessionId: IntArray?,
        attributionSource: Parcel?, nativeRecordInJavaObj: Long, maxSharedAudioHistoryMs: Int,
        halInputFlags: Int
    ): Int = if (fault == Fault.CREATE) AudioRecord.ERROR else AudioRecord.SUCCESS

    @Implementation
    fun native_start(syncEvent: Int, sessionId: Int): Int =
        if (fault == Fault.START) AudioRecord.ERROR_INVALID_OPERATION else AudioRecord.SUCCESS

    @Implementation
    fun native_read_in_byte_array(data: ByteArray, offset: Int, size: Int, blocking: Boolean): Int {
        Thread.sleep(5)
        return minOf(size, 512) // Robolectric's encoder takes 512 bytes at a time
    }

    companion object {
        @Volatile var fault: Fault? = null

        @JvmStatic @Implementation
        fun native_get_min_buff_size(sampleRate: Int, channelCount: Int, audioFormat: Int): Int = 4096
    }
}

/** Arguments needs React Native's native library; these are its plain-Java stand-ins. */
@Implements(Arguments::class)
class JvmArguments {
    companion object {
        @JvmStatic @Implementation
        fun createMap(): WritableMap = JavaOnlyMap()

        @JvmStatic @Implementation
        fun createArray(): WritableArray = JavaOnlyArray()
    }
}
