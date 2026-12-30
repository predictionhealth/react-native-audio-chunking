import Foundation
import AVFoundation
import UIKit
import React

@objc(AudioChunkingModule)
class AudioChunkingModule: RCTEventEmitter {
    // MARK: - Properties

    // A single AVAudioEngine instance spans the whole recording session — unlike the old
    // per-chunk AVAudioRecorder, the input tap is never stopped/restarted at a chunk
    // boundary, so iOS only has to accept this as "legitimate background audio" once, at
    // session start, instead of re-judging it every chunkDurationMs. That repeated judgment
    // call is what let the process get silently suspended mid-session (see git history /
    // the Dec 2026 incident notes on this file before the engine rewrite).
    private var engine: AVAudioEngine?
    // Non-nil only when the input bus's native format doesn't already match targetFormat
    // (e.g. a multi-channel input). Rebuilt whenever the native format changes.
    private var converter: AVAudioConverter?
    // Mono, at the input's native sample rate (deliberately not resampled — this module
    // has always shipped mono AAC, but forcing a specific sample rate here would require
    // an extra resampling pass for no real benefit).
    private var targetFormat: AVAudioFormat?
    private var currentFile: AVAudioFile?
    private var currentFileFrames: AVAudioFramePosition = 0
    // Highest absolute sample value written to the current chunk so far — cheap enough to
    // scan per-buffer, and reported on [ChunkFinished] so a silent chunk is visible straight
    // from Datadog (peak≈0) instead of only discoverable by downloading and playing the file.
    private var peakAmplitudeInCurrentChunk: Float = 0
    private var chunkFrameThreshold: AVAudioFramePosition = 0
    // Consecutive chunk-file write failures (reset on any success). A single transient
    // write error shouldn't tear down a live recording, but a sustained run means audio is
    // being silently dropped while the UI still shows recording in progress — once it crosses
    // the threshold below we escalate via failInterruption so the clinician is told.
    private var consecutiveWriteFailures = 0
    // ~1.5s of continuous dropped audio at ~10 buffers/sec before we give up and escalate.
    private let maxConsecutiveWriteFailures = 15
    // Serializes every read/write of the properties above: the tap delivers buffers on a
    // dedicated thread, while start/stop/interruption/config-change handling runs on the
    // main thread. Without this, a route change could rotate the chunk file out from under
    // an in-flight write.
    private let engineQueue = DispatchQueue(label: "com.isaacgrey.audiochunking.engine")

    private var isRecording = false
    // Makes starting and ending a recording atomic: JS calls arrive on the module's method queue,
    // the lock screen stop on the main thread. Never wait on another queue while holding it.
    private let recordingLock = NSLock()
    // Bumped by each start, so a slow start that was stopped and superseded can tell.
    private var recordingSession = 0
    private struct StartCancelled: Error {}
    private var chunkCounter = 0
    private let chunkDurationMs: Int = 120000
    private var sampleRate: Double = 44100

    // Interruption state (e.g. incoming phone call). When an interruption begins the
    // system stops our engine; we suspend the chunk loop and resume it when the
    // interruption ends rather than letting the chain die silently.
    private var wasInterrupted = false
    // Guards against emitting onLastChunkReady more than once so JS never double-transcribes.
    private var lastChunkEmitted = false
    // Bumped each time a resume attempt starts; a stale retry from an earlier attempt
    // (e.g. after stopRecording() or a fresh interruption) checks this before acting.
    private var resumeAttemptToken = 0
    // Delays (seconds) between reactivation retries after an interruption ends. iOS either
    // lets us reactivate almost immediately or not at all for a while (e.g. the system audio
    // session hasn't fully released after a declined call) — four attempts over ~2.6s catches
    // the former without materially delaying the "tell the clinician" failure path.
    private let resumeRetryDelays: [TimeInterval] = [0, 0.3, 0.8, 1.5]

    private var preferredInputUid: String?

    private let lockScreenPlayer = LockScreenPlayer()

    // MARK: - RCTEventEmitter
    @objc
    override static func requiresMainQueueSetup() -> Bool {
        return false
    }

    @objc
    override func supportedEvents() -> [String]! {
        return ["onChunkReady", "onLastChunkReady", "onDebug", "onAudioRouteChange", "onRecordingInterruption", "onRemoteStop"]
    }

    @objc
    override func constantsToExport() -> [AnyHashable: Any]! {
        return [:]
    }

    // MARK: - Session Setup
    override init() {
        super.init()
        configureAudioSessionCategory()
        // Also activate right away — see the note on activateAudioSession's call sites below.
        // Without this, a chunk boundary reached while backgrounded (a fresh AVAudioRecorder
        // starting every chunkDurationMs) isn't treated by iOS as a continuation of an
        // already-running recording: audiomxd rejects it
        // (CMSUtility_IsAllowedToStartRecording: sessionIsWithinGracePeriodAfterStoppedInBackground
        // =NO), RunningBoard suspends the whole process a few seconds later, and recording
        // silently stops until something else happens to wake the app back up. Confirmed via a
        // device sysdiagnose during a Sidekick Live screen-locked recording that stopped exactly
        // at the first chunk boundary. This regressed when activation was deferred out of init
        // (see activateAudioSession below) to stop silencing the user's other audio on launch —
        // that tradeoff is intentionally reaccepted here: a session that's merely configured but
        // never activated apparently isn't enough for iOS's background-continuation grace
        // period, only one that's been active since init.
        do {
            try activateAudioSession()
        } catch {
            sendEvent(withName: "onDebug", body: "Failed to activate audio session at init: \(error)")
        }
        lockScreenPlayer.onStop = { [weak self] in
            self?.stopFromLockScreen()
        }
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(routeDidChange(_:)),
            name: AVAudioSession.routeChangeNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(audioInterruption(_:)),
            name: AVAudioSession.interruptionNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(mediaServicesWereReset(_:)),
            name: AVAudioSession.mediaServicesWereResetNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(engineConfigurationChanged(_:)),
            name: .AVAudioEngineConfigurationChange,
            object: nil
        )
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
        // The player belongs to the app, not to this instance, so a JS reload mid-recording
        // would otherwise leave "Sidekick is recording" on the lock screen.
        let player = lockScreenPlayer
        DispatchQueue.main.async { player.hide() }
    }

    // Sets the category only. Called once at init (before activation) so
    // getAvailableInputs()/permission UI etc. have the right category even if activation
    // below ever fails.
    private func configureAudioSessionCategory() {
        do {
            try AVAudioSession.sharedInstance().setCategory(.playAndRecord, mode: .default, options: [.allowBluetooth])
        } catch {
            sendEvent(withName: "onDebug", body: "Failed to configure audio session category: \(error)")
        }
    }

    // Called at init (see above — required to keep backgrounded chunk boundaries alive) and
    // again at actual recording start / interruption resume, where failures need to be caught
    // and acted on (unlike the best-effort init call, which only logs on failure).
    private func activateAudioSession() throws {
        try AVAudioSession.sharedInstance().setActive(true)
    }

    // Emits the terminal onLastChunkReady event at most once per recording session so the
    // JS layer always leaves its "Processing" state, even when the final chunk is missing
    // (e.g. the engine was already torn down by an interruption).
    private func emitLastChunk(_ payload: [String: Any]) {
        guard !lastChunkEmitted else { return }
        lastChunkEmitted = true
        sendEvent(withName: "onLastChunkReady", body: payload)
    }

    // MARK: - Route Change
    @objc private func routeDidChange(_ notification: Notification) {
        let reasonValue = notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt ?? 999
        let session = AVAudioSession.sharedInstance()
        let availableInputs = availableInputsList()
        let activeInputs = session.currentRoute.inputs.map { port in
            ["name": port.portName, "uid": port.uid, "portType": port.portType.rawValue]
        }
        sendEvent(withName: "onDebug", body: "[RouteChange] reason=\(reasonValue) preferredInputUid=\(preferredInputUid ?? "nil") isRecording=\(isRecording) available=\(availableInputs.map { $0["name"] ?? "" }) active=\(activeInputs.map { $0["name"] ?? "" })")
        sendEvent(withName: "onAudioRouteChange", body: [
            "inputs": availableInputs,
            "activeInputs": activeInputs,
            "reason": reasonValue
        ])
    }

    @objc private func audioInterruption(_ notification: Notification) {
        let info = notification.userInfo
        let typeValue = info?[AVAudioSessionInterruptionTypeKey] as? UInt ?? 999
        sendEvent(withName: "onDebug", body: "[Interruption] type=\(typeValue) isRecording=\(isRecording) wasInterrupted=\(wasInterrupted) preferredInputUid=\(preferredInputUid ?? "nil")")

        guard let type = AVAudioSession.InterruptionType(rawValue: typeValue) else { return }

        switch type {
        case .began:
            // The system has paused/stopped our engine. Suspend the chunk loop, flush
            // whatever audio was captured before the interruption as a normal (non-final)
            // chunk, and wait for .ended to resume.
            guard isRecording, !wasInterrupted else { return }
            wasInterrupted = true
            engineQueue.async { [weak self] in
                self?.stopEngineTap()
                self?.finishCurrentChunk(final: false)
            }
            updateLockScreenPlayer()
            sendEvent(withName: "onRecordingInterruption", body: ["phase": "began"])

        case .ended:
            // Kick off the resume-with-retry sequence below. wasInterrupted stays true
            // until a retry actually succeeds, so stopRecording()'s existing fast path still
            // correctly flushes a terminal chunk if the user stops mid-retry.
            guard isRecording, wasInterrupted else { return }
            resumeAttemptToken += 1
            attemptResume(token: resumeAttemptToken, attempt: 0)

        @unknown default:
            break
        }
    }

    // Retries engine restart after an interruption ends. iOS sometimes refuses to
    // reactivate (`!int` / NSOSStatusErrorDomain 560557684, "can't interrupt others") for a
    // brief window right after a call's audio tears down even in the background; a few
    // short retries recovers most of those without materially delaying the terminal-failure
    // path for the rest. `token` guards against acting on a stale attempt superseded by a
    // newer interruption cycle or an explicit stop.
    private func attemptResume(token: Int, attempt: Int) {
        guard token == resumeAttemptToken, isRecording, wasInterrupted else { return }
        do {
            try activateAudioSession()
            reapplyPreferredInput()
            try engineQueue.sync { try self.startEngine() }
            wasInterrupted = false
            updateLockScreenPlayer()
            sendEvent(withName: "onDebug", body: "[Interruption] resumed recording (attempt \(attempt + 1))")
            sendEvent(withName: "onRecordingInterruption", body: ["phase": "resumed"])
        } catch {
            guard attempt + 1 < resumeRetryDelays.count else {
                sendEvent(withName: "onDebug", body: "[Interruption] failed to resume after \(attempt + 1) attempts: \(error)")
                failInterruption(reason: "\(error)")
                return
            }
            let delay = resumeRetryDelays[attempt + 1]
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                self?.attemptResume(token: token, attempt: attempt + 1)
            }
        }
    }

    // Gives up on the current recording after an unrecoverable interruption (resume retries
    // exhausted, or a media-services reset). Corrects isRecording so the module stops
    // claiming to record, flushes a terminal chunk so JS's Stop-wait resolves even without
    // an explicit Stop, and tells JS directly so it can alert the clinician and finalize the
    // day right away instead of waiting on a Stop that would otherwise hang forever.
    private func failInterruption(reason: String) {
        isRecording = false
        wasInterrupted = false
        updateLockScreenPlayer()
        engineQueue.async { [weak self] in
            self?.stopEngineTap()
            self?.discardCurrentChunk()
        }
        emitLastChunk([
            "audioData": "",
            "format": "m4a",
            "chunkNumber": chunkCounter,
            "empty": true
        ])
        sendEvent(withName: "onRecordingInterruption", body: ["phase": "failed", "reason": reason])
    }

    @objc private func mediaServicesWereReset(_ notification: Notification) {
        sendEvent(withName: "onDebug", body: "[MediaServicesReset] isRecording=\(isRecording)")
        guard isRecording else { return }
        // The whole audio engine/session graph is invalid now — retrying in place isn't
        // meaningful, and Apple's guidance is to rebuild the AVAudioEngine from scratch, not
        // just reconfigure the session. Reconfigure the category fresh so the *next*
        // recording start (a new AudioChunkingModule session) works.
        resumeAttemptToken += 1
        configureAudioSessionCategory()
        failInterruption(reason: "media_services_reset")
    }

    // AVAudioEngine's own notification for when its node graph was reconfigured out from
    // under it (e.g. a Bluetooth device switching sample rate, or a route change that doesn't
    // also fire an interruption). Contrary to what you might expect, the engine does NOT keep
    // running: AVAudioEngine stops itself on a configuration change (isRunning becomes false)
    // and will not resume on its own, and the installed tap stops delivering buffers. So the
    // only correct recovery is to rebuild: flush whatever we captured before the change, tear
    // down the now-dead engine/tap, and start a fresh engine against the new hardware format.
    @objc private func engineConfigurationChanged(_ notification: Notification) {
        guard isRecording, !wasInterrupted, let activeEngine = engine else { return }
        sendEvent(withName: "onDebug", body: "[EngineConfigChange] engine stopped by config change — restarting against new format")
        engineQueue.async { [weak self] in
            guard let self = self, self.engine === activeEngine else { return }
            // Flush the audio captured before the change as a normal (non-final) chunk so it
            // isn't lost, then rebuild from scratch. startEngine() re-reads the (new) native
            // format, rebuilds targetFormat/converter, opens a fresh chunk file in that format,
            // installs a new tap, and starts — so it both fixes the stopped engine and avoids
            // the stale-file format mismatch that would otherwise stall chunk rotation.
            self.finishCurrentChunk(final: false)
            self.stopEngineTap()
            do {
                try self.startEngine()
            } catch {
                self.sendEvent(withName: "onDebug", body: "[EngineConfigChange] failed to restart engine: \(error)")
                DispatchQueue.main.async { [weak self] in
                    self?.failInterruption(reason: "engine_config_restart_failed")
                }
            }
        }
    }

    private func availableInputsList() -> [[String: String]] {
        let session = AVAudioSession.sharedInstance()
        return (session.availableInputs ?? []).map { port in
            [
                "name": port.portName,
                "uid": port.uid,
                "portType": port.portType.rawValue
            ]
        }
    }

    // MARK: - Input Selection
    @objc(getAvailableInputs:rejecter:)
    func getAvailableInputs(_ resolve: @escaping RCTPromiseResolveBlock,
                            rejecter reject: @escaping RCTPromiseRejectBlock) {
        resolve(availableInputsList())
    }

    @objc(setPreferredInput:resolver:rejecter:)
    func setPreferredInput(_ uid: String,
                           resolver resolve: @escaping RCTPromiseResolveBlock,
                           rejecter reject: @escaping RCTPromiseRejectBlock) {
        let session = AVAudioSession.sharedInstance()
        guard let port = session.availableInputs?.first(where: { $0.uid == uid }) else {
            reject("INPUT_NOT_FOUND", "No input with uid \(uid)", nil)
            return
        }
        do {
            try session.setPreferredInput(port)
            preferredInputUid = uid
            resolve(nil)
        } catch {
            reject("SET_INPUT_FAILED", error.localizedDescription, error)
        }
    }

    @objc(clearPreferredInput:rejecter:)
    func clearPreferredInput(_ resolve: @escaping RCTPromiseResolveBlock,
                             rejecter reject: @escaping RCTPromiseRejectBlock) {
        do {
            try AVAudioSession.sharedInstance().setPreferredInput(nil)
            preferredInputUid = nil
            resolve(nil)
        } catch {
            reject("CLEAR_INPUT_FAILED", error.localizedDescription, error)
        }
    }

    private func reapplyPreferredInput() {
        guard let uid = preferredInputUid else { return }
        let session = AVAudioSession.sharedInstance()
        guard let port = session.availableInputs?.first(where: { $0.uid == uid }) else { return }
        try? session.setPreferredInput(port)
    }

    // MARK: - Recording Control
    @objc(startChunkedRecording:rejecter:)
    func startChunkedRecording(_ resolve: @escaping RCTPromiseResolveBlock,
                               rejecter reject: @escaping RCTPromiseRejectBlock) {
        recordingLock.lock()
        guard !isRecording else {
            recordingLock.unlock()
            resolve(nil)
            return
        }
        isRecording = true
        recordingSession += 1
        let session = recordingSession
        wasInterrupted = false
        // chunkCounter / lastChunkEmitted / consecutiveWriteFailures live in the engineQueue
        // domain (finishCurrentChunk and handleCapturedBuffer own them). Reset them ON
        // engineQueue rather than here on the module queue: a session that was just Stopped has
        // a finishCurrentChunk(final: true) still queued on engineQueue (reading + base64-encoding
        // a 2-minute chunk takes a while), and because engineQueue is serial this reset lands
        // AFTER it. That ordering is what prevents the Stop-then-Start race where the old
        // session's terminal emit would otherwise set lastChunkEmitted back to true and bump
        // chunkCounter after a new session cleared them — mis-numbering the new session's chunks
        // and permanently suppressing its real onLastChunkReady. Scheduled unconditionally (before
        // the async permission request) so it runs regardless of how this start resolves.
        engineQueue.async { [weak self] in
            guard let self = self else { return }
            self.chunkCounter = 0
            self.lastChunkEmitted = false
            self.consecutiveWriteFailures = 0
        }
        recordingLock.unlock()

        AVAudioSession.sharedInstance().requestRecordPermission { granted in
            guard granted else {
                self.abandonStart(session)
                reject("PERMISSION_DENIED", "User denied microphone", nil)
                return
            }
            do {
                try self.checkStillStarting(session)
                try self.activateAudioSession()

                // Guard against stale preferred input: the device may have been removed while the
                // session was inactive (iOS doesn't fire oldDeviceUnavailable in that case).
                // If preferredInput is no longer in the active route, clear it so we fall back
                // to built-in, and notify JS so its state catches up before recording starts.
                if let uid = self.preferredInputUid {
                    let session = AVAudioSession.sharedInstance()
                    let activeInputs = session.currentRoute.inputs
                    if !activeInputs.contains(where: { $0.uid == uid }) {
                        self.sendEvent(withName: "onDebug", body: "[StartChunked] preferredInput \(uid) not in active route — clearing to built-in")
                        try? session.setPreferredInput(nil)
                        self.preferredInputUid = nil
                        let availList = self.availableInputsList()
                        let activeList = activeInputs.map { p in
                            ["name": p.portName, "uid": p.uid, "portType": p.portType.rawValue]
                        }
                        self.sendEvent(withName: "onAudioRouteChange", body: [
                            "inputs": availList,
                            "activeInputs": activeList,
                            "reason": 2  // signal to JS: treat as oldDeviceUnavailable
                        ])
                    }
                }

                self.sendEvent(withName: "onDebug", body: "[StartChunked] preferredInputUid=\(self.preferredInputUid ?? "nil")")
                // Checked on engineQueue because a stop queues its teardown there: one that lands
                // after this check still shuts down the engine started here.
                try self.engineQueue.sync {
                    try self.checkStillStarting(session)
                    try self.startEngine()
                }
                self.updateLockScreenPlayer()
                DispatchQueue.main.async { resolve(nil) }
            } catch is StartCancelled {
                reject("RECORDING_CANCELLED", "Stopped before recording began", nil)
            } catch {
                self.abandonStart(session)
                reject("AUDIO_SETUP_FAILED", error.localizedDescription, error)
            }
        }
    }

    // Throws if the recording was stopped while it was still starting, e.g. while iOS was asking
    // for microphone permission.
    private func checkStillStarting(_ session: Int) throws {
        recordingLock.lock()
        defer { recordingLock.unlock() }
        guard isRecording, session == recordingSession else { throw StartCancelled() }
    }

    // Marks a failed start as not recording, unless a newer recording has replaced it.
    private func abandonStart(_ session: Int) {
        recordingLock.lock()
        if session == recordingSession { isRecording = false }
        recordingLock.unlock()
        updateLockScreenPlayer()
    }

    @objc(stopRecording:rejecter:)
    func stopRecording(_ resolve: @escaping RCTPromiseResolveBlock,
                       rejecter reject: @escaping RCTPromiseRejectBlock) {
        endRecording()
        resolve(nil)
    }

    // Shared by stopRecording() and the lock screen stop. Does nothing if not recording. onEnding
    // runs once it's certain this call is the one ending the recording, before the final
    // onLastChunkReady goes out.
    private func endRecording(onEnding: () -> Void = {}) {
        // Held until the final chunk is queued, so a new recording can't start ahead of it.
        recordingLock.lock()
        defer { recordingLock.unlock() }
        guard isRecording else { return }
        isRecording = false
        onEnding()
        updateLockScreenPlayer()

        if wasInterrupted {
            // The engine was already torn down by an interruption and will not produce a
            // final chunk, so tearing it down again would never emit one. Signal completion
            // directly so JS doesn't hang in "Processing" forever.
            wasInterrupted = false
            emitLastChunk([
                "audioData": "",
                "format": "m4a",
                "chunkNumber": chunkCounter,
                "empty": true
            ])
            return
        }

        // Fire-and-forget, matching the old recorder.stop() behavior: return immediately so
        // JS isn't blocked on the file read, and let onLastChunkReady report completion
        // whenever the last chunk's base64 encoding actually finishes.
        engineQueue.async { [weak self] in
            self?.stopEngineTap()
            self?.finishCurrentChunk(final: true)
        }
    }

    // MARK: - Lock Screen Stop
    // Makes the player match the recorder. Call after any change to isRecording or
    // wasInterrupted. It reads both on the main thread, so the last call always wins.
    private func updateLockScreenPlayer() {
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            if self.isRecording {
                self.lockScreenPlayer.show(isPaused: self.wasInterrupted)
            } else {
                self.lockScreenPlayer.hide()
            }
        }
    }

    // Stops capture here instead of waiting for JS, so the press works even if JS is slow or
    // isn't listening. onRemoteStop goes out before the final onLastChunkReady, so JS can run
    // its usual stop steps first; its own stopRecording() call then does nothing.
    private func stopFromLockScreen() {
        endRecording {
            requestTimeToFinish()
            sendEvent(withName: "onDebug", body: "[RemoteStop] wasInterrupted=\(wasInterrupted)")
            sendEvent(withName: "onRemoteStop", body: nil)
        }
    }

    // Recording is what keeps the app running while the phone is locked, so iOS may suspend it
    // as soon as capture stops. Ask for time so JS can save and upload the last chunk. iOS
    // gives about 30 seconds and kills apps that overrun it, so hand it back before then.
    private func requestTimeToFinish() {
        var task = UIBackgroundTaskIdentifier.invalid
        let end = {
            guard task != .invalid else { return }
            UIApplication.shared.endBackgroundTask(task)
            task = .invalid
        }
        task = UIApplication.shared.beginBackgroundTask(withName: "FinishRecording", expirationHandler: end)
        DispatchQueue.main.asyncAfter(deadline: .now() + 25, execute: end)
    }

    // MARK: - Chunking Logic via AVAudioEngine
    // Everything below runs only on engineQueue (either dispatched there, or called via
    // engineQueue.sync from the methods above) so the tap callback thread and the
    // start/stop/interruption control flow never touch `engine`/`currentFile`/`converter`
    // concurrently.

    // Builds the mono capture format once a session starts (or restarts, after an
    // interruption or a native-format change), and a converter if the input's native format
    // doesn't already match it. The sample rate is kept at whatever the input reports —
    // not resampled — since this module has always shipped mono AAC and there's no reason
    // to pay for a resampling pass just to pin a specific rate.
    private func rebuildTargetFormat(for native: AVAudioFormat) throws {
        sampleRate = native.sampleRate
        chunkFrameThreshold = AVAudioFramePosition(native.sampleRate * Double(chunkDurationMs) / 1000.0)

        if native.channelCount == 1 {
            // Already mono — use the native format exactly as the tap will deliver it,
            // rather than a separately-constructed AVAudioFormat with the same channel
            // count/sample rate. Two formats can still differ in channel *layout* even when
            // count and rate match, which makes AVAudioConverter treat this as a real
            // conversion with no defined channel correspondence — the same "no error, writes
            // zero" failure mode as the multi-channel downmix case below, just without a
            // channel-count change to hint at it.
            targetFormat = native
            converter = nil
            sendEvent(withName: "onDebug", body: "[EngineFormat] native sampleRate=\(native.sampleRate) channels=\(native.channelCount) — using native format directly, no conversion")
            return
        }

        guard let target = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: native.sampleRate,
            channels: 1,
            interleaved: false
        ) else {
            throw NSError(domain: "AudioChunkingModule", code: 1, userInfo: [NSLocalizedDescriptionKey: "Could not construct mono capture format"])
        }
        targetFormat = target
        converter = makeDownmixConverter(from: native, to: target)
        sendEvent(withName: "onDebug", body: "[EngineFormat] native sampleRate=\(native.sampleRate) channels=\(native.channelCount) — downmixing to mono")
    }

    // AVAudioConverter does not mix channels on a channel-count reduction unless told to —
    // by default it just remaps/drops channels, which for several real multi-channel input
    // layouts (including some built-in/USB mics) means every output sample is silently 0.0,
    // with no error from convert(). `downmix = true` is the documented opt-in to actually
    // mix the channels together instead.
    private func makeDownmixConverter(from native: AVAudioFormat, to target: AVAudioFormat) -> AVAudioConverter? {
        let conv = AVAudioConverter(from: native, to: target)
        conv?.downmix = true
        return conv
    }

    private func openNewChunkFile(format: AVAudioFormat) throws -> AVAudioFile {
        let fileName = "chunk_\(chunkCounter).m4a"
        let fileURL = FileManager.default.temporaryDirectory.appendingPathComponent(fileName)
        try? FileManager.default.removeItem(at: fileURL)
        let settings: [String: Any] = [
            AVFormatIDKey: Int(kAudioFormatMPEG4AAC),
            AVSampleRateKey: format.sampleRate,
            AVNumberOfChannelsKey: Int(format.channelCount),
            AVEncoderAudioQualityKey: AVAudioQuality.high.rawValue
        ]
        return try AVAudioFile(forWriting: fileURL, settings: settings, commonFormat: format.commonFormat, interleaved: format.isInterleaved)
    }

    // Starts (or restarts, after an interruption) one continuous capture for the whole
    // recording session. Must be called on engineQueue.
    private func startEngine() throws {
        let newEngine = AVAudioEngine()
        let input = newEngine.inputNode
        // prepare() must come before reading the input's format: inputNode.outputFormat(forBus:)
        // isn't reliably negotiated against the real hardware route until the engine has been
        // prepared, so reading it earlier can hand back a format that doesn't match what the
        // tap actually delivers once running — the file (and any downmix converter) then get
        // built for the wrong channel count/sample rate, silently producing an empty/silent
        // chunk with no error anywhere, since the write itself still "succeeds".
        newEngine.prepare()
        let native = input.outputFormat(forBus: 0)
        try rebuildTargetFormat(for: native)
        guard let target = targetFormat else { return }

        currentFile = try openNewChunkFile(format: target)
        currentFileFrames = 0
        peakAmplitudeInCurrentChunk = 0

        // format: nil — let the engine hand the tap whatever format the bus is currently
        // running, rather than pinning one at install time. Pinning crashes when, e.g., a
        // Bluetooth headset switches into its low-rate HFP "phone call" mode mid-session;
        // handleCapturedBuffer rebuilds the converter in place if the format drifts.
        input.installTap(onBus: 0, bufferSize: 4096, format: nil) { [weak self] buffer, _ in
            guard let self = self else { return }
            self.engineQueue.async {
                self.handleCapturedBuffer(buffer)
            }
        }

        do {
            try newEngine.start()
        } catch {
            // start() failed after we already installed the tap and opened the chunk file, but
            // before `engine` was assigned — so stopEngineTap() (which works off the `engine`
            // property) can't reach this one. Release deterministically here instead of leaning
            // on ARC to tear down the un-referenced engine and leaving currentFile open until the
            // next retry overwrites it.
            newEngine.inputNode.removeTap(onBus: 0)
            newEngine.stop()
            discardCurrentChunk()
            throw error
        }
        engine = newEngine
    }

    // Must be called on engineQueue.
    private func stopEngineTap() {
        engine?.inputNode.removeTap(onBus: 0)
        engine?.stop()
        engine = nil
        converter = nil
        targetFormat = nil
    }

    // Drops whatever chunk is currently open without reading/emitting it — used on an
    // unrecoverable failure where failInterruption already reports the terminal state as
    // empty, so the (likely incomplete or already-stale) in-progress file isn't useful.
    // Must be called on engineQueue.
    private func discardCurrentChunk() {
        if let url = currentFile?.url {
            try? FileManager.default.removeItem(at: url)
        }
        currentFile = nil
        currentFileFrames = 0
    }

    // Must be called on engineQueue. Deliberately never binds `currentFile` to a local
    // `let` that could outlive this function's call to finishCurrentChunk() below — doing
    // that was the previous bug: finishCurrentChunk nils the *property*, but a surviving
    // local reference to the same AVAudioFile kept it alive (and therefore still open,
    // un-flushed) through the read that follows, so the chunk that ends via rotation (this
    // path) came back silent while the chunk that ends via stopRecording (which never binds
    // a local like that) came back fine. Always go through the `currentFile` property
    // itself so finishCurrentChunk's `currentFile = nil` is genuinely the last strong
    // reference.
    private func handleCapturedBuffer(_ buffer: AVAudioPCMBuffer) {
        guard let target = targetFormat, currentFile != nil else { return }

        let bufferToWrite: AVAudioPCMBuffer
        if buffer.format == target {
            bufferToWrite = buffer
        } else {
            // The native format changed (e.g. Bluetooth HFP) without a matching
            // engineConfigurationChanged notification having rebuilt things yet — rebuild
            // the converter in place rather than drop audio.
            if converter == nil || converter?.inputFormat != buffer.format {
                converter = makeDownmixConverter(from: buffer.format, to: target)
            }
            guard let conv = converter else { return }
            let ratio = target.sampleRate / buffer.format.sampleRate
            guard let outBuffer = AVAudioPCMBuffer(
                pcmFormat: target,
                frameCapacity: AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 16
            ) else { return }

            var consumed = false
            var conversionError: NSError?
            let status = conv.convert(to: outBuffer, error: &conversionError) { _, outStatus in
                if consumed {
                    outStatus.pointee = .noDataNow
                    return nil
                }
                consumed = true
                outStatus.pointee = .haveData
                return buffer
            }
            guard status != .error else {
                sendEvent(withName: "onDebug", body: "[CaptureConvert] failed: \(conversionError?.localizedDescription ?? "unknown")")
                return
            }
            bufferToWrite = outBuffer
        }

        guard bufferToWrite.frameLength > 0 else { return }

        if let samples = bufferToWrite.floatChannelData?[0] {
            let frameCount = Int(bufferToWrite.frameLength)
            var localPeak: Float = 0
            for i in 0..<frameCount {
                let magnitude = abs(samples[i])
                if magnitude > localPeak { localPeak = magnitude }
            }
            if localPeak > peakAmplitudeInCurrentChunk { peakAmplitudeInCurrentChunk = localPeak }
        }

        do {
            try currentFile?.write(from: bufferToWrite)
            currentFileFrames += AVAudioFramePosition(bufferToWrite.frameLength)
            consecutiveWriteFailures = 0
        } catch {
            consecutiveWriteFailures += 1
            sendEvent(withName: "onDebug", body: "[CaptureWrite] failed (\(consecutiveWriteFailures)/\(maxConsecutiveWriteFailures)): \(error)")
            if consecutiveWriteFailures >= maxConsecutiveWriteFailures {
                // Reset so buffers already queued behind us (the tap keeps firing until the
                // main-thread failInterruption gets back here to nil out currentFile) don't
                // each dispatch another redundant escalation.
                consecutiveWriteFailures = 0
                DispatchQueue.main.async { [weak self] in
                    self?.failInterruption(reason: "chunk_write_failed")
                }
            }
            return
        }

        if currentFileFrames >= chunkFrameThreshold {
            finishCurrentChunk(final: false)
            guard let target = targetFormat else { return }
            currentFile = try? openNewChunkFile(format: target)
            currentFileFrames = 0
            peakAmplitudeInCurrentChunk = 0
            if currentFile == nil {
                sendEvent(withName: "onDebug", body: "Recorder failed to start: could not open next chunk file")
                DispatchQueue.main.async { [weak self] in
                    self?.failInterruption(reason: "chunk_file_open_failed")
                }
            }
        }
    }

    // Closes `currentFile` (if any), reads it back, and emits it as a finished chunk —
    // onChunkReady if the session is continuing, onLastChunkReady if this is the terminal
    // chunk. Leaves currentFile nil; the caller reopens the next chunk file if recording
    // continues. Mirrors the old delegate's completion payload shape exactly so the JS side
    // needs no changes. Must be called on engineQueue.
    private func finishCurrentChunk(final: Bool) {
        guard let url = currentFile?.url else {
            // No open file to flush. For a terminal call we must still emit something, or JS
            // waits on onLastChunkReady forever and hangs in "Processing". Every path that
            // reaches here with nil currentFile today is already covered elsewhere (failInterruption,
            // or stopRecording's wasInterrupted fast path), but keep this as the explicit
            // invariant that final always emits — emitLastChunk is idempotent, so it can't
            // double-fire alongside those. Harmless to skip for a non-final rotation.
            if final {
                emitLastChunk([
                    "audioData": "",
                    "format": "m4a",
                    "chunkNumber": chunkCounter,
                    "empty": true
                ])
            }
            return
        }
        let chunkNumber = chunkCounter
        // Releasing the *only* strong reference to the AVAudioFile here — not holding a
        // separate `file` local across the read below — is load-bearing: AVAudioFile only
        // flushes the AAC encoder's trailing frames and finalizes the container's
        // duration/headers when it deallocates. Reading the URL's bytes while any reference
        // to the instance is still alive reads a file that's still open mid-encode: the
        // earlier peak-amplitude logging confirmed real, non-silent samples were being
        // written, yet the chunks came back silent — this is why.
        currentFile = nil

        sendEvent(withName: "onDebug", body: "[ChunkFinished] isRecording=\(isRecording) wasInterrupted=\(wasInterrupted) chunk=\(chunkNumber) peak=\(peakAmplitudeInCurrentChunk)")
        peakAmplitudeInCurrentChunk = 0

        do {
            let data = try Data(contentsOf: url)
            let payload: [String: Any] = [
                "audioData": data.base64EncodedString(),
                "format": "m4a",
                "sampleRate": Int(sampleRate),
                "channels": 1,
                "bitsPerSample": 16,
                "chunkNumber": chunkNumber
            ]
            if final {
                emitLastChunk(payload)
            } else {
                sendEvent(withName: "onChunkReady", body: payload)
            }
        } catch {
            sendEvent(withName: "onDebug", body: "Failed to read chunk file: \(error)")
            if final {
                emitLastChunk([
                    "audioData": "",
                    "format": "m4a",
                    "chunkNumber": chunkNumber,
                    "empty": true
                ])
            }
        }
        chunkCounter += 1
    }
}
