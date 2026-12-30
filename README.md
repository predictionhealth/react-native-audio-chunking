# React Native Audio Chunking

A React Native module for recording audio and automatically splitting it into 120-second chunks. Supports both iOS and Android platforms.

## Features

- **Cross-platform**: Works on both iOS and Android
- **Automatic chunking**: Records audio in 120-second segments
- **High-quality audio**: Uses AAC encoding in M4A format
- **Base64 encoding**: Returns audio data as base64 strings for easy transmission
- **Event-driven**: Emits events when chunks are ready
- **Permission handling**: Automatically handles microphone permissions
- **Lifecycle management**: Properly manages app lifecycle events

## Installation

### 1. Install the package

```bash
npm install react-native-audio-chunking
# or
yarn add react-native-audio-chunking
```

### 2. iOS Setup

For iOS only (Do not run for Expo managed React Native app), the module uses CocoaPods. Run:

```bash
cd ios && pod install
```

### 3. Android Setup

For Android, the module is automatically linked. Make sure your app has the necessary permissions in `android/app/src/main/AndroidManifest.xml`:

```xml
<uses-permission android:name="android.permission.RECORD_AUDIO" />
<uses-permission android:name="android.permission.WRITE_EXTERNAL_STORAGE" />
<uses-permission android:name="android.permission.READ_EXTERNAL_STORAGE" />
```

## Usage

### Basic Usage

```javascript
import { NativeEventEmitter } from "react-native";
import AudioChunkingModule from "react-native-audio-chunking";

// Create event emitter
const eventEmitter = new NativeEventEmitter(AudioChunkingModule);

// Setup event listeners
eventEmitter.addListener("onChunkReady", (chunk) => {
  console.log("Chunk ready:", chunk);
  // Process the chunk (e.g., send to server, save to file)
});

eventEmitter.addListener("onLastChunkReady", (chunk) => {
  console.log("Final chunk ready:", chunk);
  // Process the final chunk
});

eventEmitter.addListener("onDebug", (message) => {
  console.log("Debug:", message);
});

eventEmitter.addListener("onAudioRouteChange", (event) => {
  console.log("Audio route changed:", event);
});

eventEmitter.addListener("onRecordingInterruption", (event) => {
  console.log("Recording interruption:", event);
  // event.phase is "began" (a call or other higher-priority audio took the
  // mic), "resumed" (recording continued automatically), or "failed" (it
  // couldn't resume — the recording has stopped; onLastChunkReady already
  // fired with its terminal chunk)
});

eventEmitter.addListener("onRemoteStop", () => {
  // The user pressed Stop on the lock screen. Recording has already ended, so
  // run the same steps your own Stop button runs.
});

// Start recording
await AudioChunkingModule.startChunkedRecording();

// Stop recording
await AudioChunkingModule.stopRecording();
```

### Advanced Usage

See `example-usage.js` for a complete example with error handling and server upload.

## API Reference

### Methods

#### `startChunkedRecording(): Promise<void>`

Starts recording audio with automatic chunking. Each chunk will be 120 seconds long.

**Returns:** Promise that resolves when recording starts successfully.

**Throws:**

- `PERMISSION_DENIED` - If microphone permission is not granted
- `AUDIO_SETUP_FAILED` - If audio setup fails, or Android won't start the recording service (e.g. the app isn't open)
- `RECORDING_CANCELLED` - If `stopRecording()` is called before recording begins

#### `stopRecording(): Promise<void>`

Stops recording and finalizes the last chunk.

**Returns:** Promise that resolves when recording stops successfully.

**Throws:**

- `AUDIO_TEARDOWN_FAILED` - If audio teardown fails

#### `hideRecordingNotification(): Promise<void>` (Android only)

Removes the [recording notification](#recording-notification). Call it once you've saved and uploaded the last chunk. It does nothing while recording. If you never call it, the notification goes away 60 seconds after the recording ends.

### Events

#### `onChunkReady`

Emitted when a chunk is completed (except the last one).

**Payload:**

```javascript
{
  audioData: string,      // Base64 encoded audio data
  format: string,         // "m4a"
  sampleRate: number,     // 44100
  channels: number,       // 1
  bitsPerSample: number,  // 16
  chunkNumber: number     // Zero-based chunk index
}
```

#### `onLastChunkReady`

Emitted exactly once per recording session, as the terminal signal that recording has fully ended — whether because `stopRecording()` was called, because the user pressed Stop on the lock screen (see `onRemoteStop` below), or because an interruption couldn't be recovered from (see `onRecordingInterruption` below) and the module gave up on its own. Always listen for this event to know when it's safe to stop waiting on more audio for a session, rather than inferring it from `stopRecording()`'s promise resolving.

**Payload:** Same as `onChunkReady` when real audio was captured. If recording ended with nothing left to flush (e.g. an unrecoverable interruption with no in-progress chunk, or the final chunk's file couldn't be read), the payload is an empty marker instead:

```javascript
{
  audioData: "",
  format: "m4a",
  chunkNumber: number,
  empty: true
}
```

#### `onDebug`

Emitted for debugging information throughout the recording lifecycle (session setup, interruption handling, route changes, chunk boundaries, recorder errors).

**Payload:** `string` - Debug message

#### `onAudioRouteChange`

Emitted when the set of available or active audio input devices changes (e.g. a Bluetooth or wired mic connects/disconnects).

**Payload (iOS):**

```javascript
{
  inputs: [{ name: string, uid: string, portType: string }],       // all available inputs
  activeInputs: [{ name: string, uid: string, portType: string }], // inputs in the current route
  reason: number   // raw AVAudioSession.RouteChangeReason value (see Apple's docs);
                   // also synthesized as 2 ("oldDeviceUnavailable") when a previously
                   // selected preferred input is no longer connected at recording start
}
```

**Payload (Android):** `{ inputs: [{ name: string, uid: string, portType: string }] }` — only the available-inputs list is sent (no `activeInputs` or `reason`); fired whenever an audio device is added or removed.

#### `onRecordingInterruption`

Emitted for the lifecycle of an audio-session interruption — a phone call, another app taking Android audio focus, or an iOS media-services reset — so callers have a structured signal instead of having to parse `onDebug` strings.

**Payload:**

```javascript
{
  phase: "began" | "resumed" | "failed",
  reason: string   // present only when phase === "failed"
}
```

- **`began`** — the system took the microphone. Recording is paused; the module is retrying on its own.
- **`resumed`** — the module reactivated the session and recording continued automatically. No action needed.
- **`failed`** — the module could not recover (e.g. iOS's `AVAudioSession.setActive(true)` kept failing after a call ended, or Android couldn't reacquire audio focus after another app took it permanently). The recording has been stopped: `isRecording` is corrected internally and `onLastChunkReady` has already fired (or fires immediately after) with its terminal chunk. `reason` is a short machine-readable string, e.g. `"media_services_reset"`, `"audio_focus_loss_permanent"`, `"recorder_start_failed"` (Android couldn't reopen the microphone after an interruption or between chunks), or the underlying native error description. Callers should treat this as the recording having ended and surface it to the user — nothing will resume on its own after `failed`.

#### `onRemoteStop`

Emitted when the user presses Stop on the lock screen player on iOS (see [Lock screen player](#lock-screen-player)) or the recording notification on Android (see [Recording notification](#recording-notification)). It isn't emitted when you call `stopRecording()` yourself.

The recording has already ended by the time you get this event, and `onLastChunkReady` always comes after it. Run the same steps your own Stop button runs; calling `stopRecording()` again does nothing.

After the press, iOS keeps the app running for up to 25 seconds and Android for up to 60, so save and upload the last chunk right away.

**Payload:** none

## Platform Differences

### iOS

#### Lock screen player

While recording, iOS shows a player titled "Sidekick is recording" on the lock screen and in Control Center. Its Stop button ends the recording without unlocking the phone. The title changes to "Sidekick is paused" during an interruption. When recording ends, iOS shows "Not Playing" there until the screen next turns off.

- Every recording shows it; there's nothing to turn on.
- It shows the Prompt logo (`ios/PromptLogo.png`) where music apps show album art. iOS shows it small or full size: tapping it switches, and the phone remembers the choice for every app. The module can't set it.
- Pause and play/pause presses from headphones or a car are ignored, so they can't end a recording by accident.

#### Recording

- Uses `AVAudioRecorder` for recording
- Audio session management handled automatically
- Temporary files stored in app's temporary directory

### Android

#### Recording notification

While recording, the module runs a microphone foreground service, which Android needs to keep the microphone working in the background. Its notification, "Sidekick is recording", has a Stop button that ends the recording without unlocking the phone. The title changes to "Sidekick is paused" during an interruption, and to "Saving your recording" (with no button) after recording ends, until you call `hideRecordingNotification()`.

- Every recording shows it; there's nothing to turn on. Don't run your own foreground service as well.
- Android 13+ hides it until the user allows notifications, so request `POST_NOTIFICATIONS` before recording. Recording works either way.
- Users can hide an app's notifications on the lock screen in their phone's settings. The module can't override that.
- The module's manifest declares the service and its permissions. Google Play asks you to declare the `microphone` foreground service type.

#### Recording

- Uses `MediaRecorder` for recording
- Permission checking handled automatically
- Temporary files stored in app's cache directory
- Supports Android 5.0 (API 21) and above

## Audio Format

Both platforms record audio in the following format:

- **Container:** MPEG-4 (M4A)
- **Codec:** AAC
- **Sample Rate:** 44,100 Hz
- **Channels:** 1 (Mono)
- **Bit Depth:** 16-bit
- **Bit Rate:** 128 kbps

## Permissions

### iOS

The module automatically requests microphone permission when `startChunkedRecording()` is called.

### Android

Add the following permissions to your `AndroidManifest.xml`:

```xml
<uses-permission android:name="android.permission.RECORD_AUDIO" />
<uses-permission android:name="android.permission.WRITE_EXTERNAL_STORAGE" />
<uses-permission android:name="android.permission.READ_EXTERNAL_STORAGE" />
```

## Error Handling

Always wrap the module calls in try-catch blocks:

```javascript
try {
  await AudioChunkingModule.startChunkedRecording();
} catch (error) {
  if (error.code === "PERMISSION_DENIED") {
    // Handle permission denied
  } else if (error.code === "AUDIO_SETUP_FAILED") {
    // Handle audio setup failure
  }
}
```

## Troubleshooting

### Common Issues

1. **Permission denied on Android**
   - Make sure you've added the RECORD_AUDIO permission to AndroidManifest.xml
   - Request permission at runtime if targeting Android 6.0+

2. **Audio not recording**
   - Check if microphone permission is granted
   - Ensure no other app is using the microphone
   - Check debug events for error messages

3. **Chunks not being received**
   - Make sure event listeners are set up before starting recording
   - Check that the event emitter is properly configured

### Debug Events

Listen to the `onDebug` event to get detailed information about what's happening:

```javascript
eventEmitter.addListener("onDebug", (message) => {
  console.log("Debug:", message);
});
```

## Publishing

This package is published to the public npm registry (`registry.npmjs.org`) under the npm user `izakg11`.

### 1. Bump the version

Update the `version` field in `package.json` (npm refuses to republish an existing version). Use [semver](https://semver.org/):

```bash
npm version patch   # bug fix: 1.0.61 -> 1.0.62
npm version minor   # new feature: 1.0.61 -> 1.1.0
npm version major   # breaking change: 1.0.61 -> 2.0.0
```

`npm version` also creates a git commit and tag for the new version.

### 2. Log in as the package owner

```bash
npm login        # authenticate as izakg11 (NOT a different npm account)
npm whoami       # should print: izakg11
```

### 3. Verify what will be shipped

```bash
npm pack --dry-run
```

This lists the exact files that will be included in the tarball — confirm the native sources (`ios/AudioChunkingModule.swift`, the Android `.kt` files) and the bumped version are present.

### 4. Publish

```bash
npm publish
```

This is a public, unscoped package, so you do **not** need `--access public`. If the account has 2FA enabled, add the one-time code with `npm publish --otp=123456`.

### 5. Consume the new version

In the app that depends on this module:

```bash
npm install react-native-audio-chunking@latest
```

## Contributing

1. Fork the repository
2. Create a feature branch
3. Make your changes
4. Add tests if applicable
5. Submit a pull request

## License

ISC License - see LICENSE file for details.
