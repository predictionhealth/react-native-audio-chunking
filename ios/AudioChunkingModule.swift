import Foundation
import AVFoundation
import React

@objc(AudioChunkingModule)
class AudioChunkingModule: RCTEventEmitter, AVAudioRecorderDelegate {
    // MARK: - Properties
    private var recorder: AVAudioRecorder?
    private var isRecording = false
    private var chunkCounter = 0
    private let chunkDurationMs: Int = 120000
    private var sampleRate: Double = 22050

    // Interruption state (e.g. incoming phone call). When an interruption begins the
    // system stops our recorder; we suspend the chunk loop and resume it when the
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

    // Legacy properties (unused with recorder approach)
    private var audioEngine: AVAudioEngine?
    private var inputNode: AVAudioInputNode?
    private var recordingStartTime: TimeInterval = 0
    private var audioBuffer = Data()
    private let processingQueue = DispatchQueue(label: "audio.processing", qos: .userInitiated)
    private var preferredInputUid: String?

    // MARK: - RCTEventEmitter
    @objc
    override static func requiresMainQueueSetup() -> Bool {
        return false
    }

    @objc
    override func supportedEvents() -> [String]! {
        return ["onChunkReady", "onLastChunkReady", "onDebug", "onAudioRouteChange", "onRecordingInterruption"]
    }

    @objc
    override func constantsToExport() -> [AnyHashable: Any]! {
        return [:]
    }

    // MARK: - Session Setup
    override init() {
        super.init()
        configureAudioSessionCategory()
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
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    // Sets the category only — this does not take the audio session from other apps.
    // Called once at init so getAvailableInputs()/permission UI etc. work before the
    // first recording starts; actual activation (which does interrupt other audio) is
    // deferred to activateAudioSession(), called only when a recording is really about
    // to run. Doing setActive(true) here too (as this module used to) silenced the
    // user's music the moment the app launched, not when they started recording.
    private func configureAudioSessionCategory() {
        do {
            try AVAudioSession.sharedInstance().setCategory(.playAndRecord, mode: .default, options: [.allowBluetooth])
        } catch {
            sendEvent(withName: "onDebug", body: "Failed to configure audio session category: \(error)")
        }
    }

    private func activateAudioSession() throws {
        try AVAudioSession.sharedInstance().setActive(true)
    }

    private func resetModuleState() {
        isRecording = false
        chunkCounter = 0
        wasInterrupted = false
        lastChunkEmitted = false
    }

    // Emits the terminal onLastChunkReady event at most once per recording session so the
    // JS layer always leaves its "Processing" state, even when the final chunk is missing
    // (e.g. the recorder was already torn down by an interruption).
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
            // The system has paused/stopped our recorder. Suspend the chunk loop so the
            // delegate does NOT auto-advance onto a dead session, and flush whatever audio
            // was captured before the interruption. We resume on .ended.
            guard isRecording, !wasInterrupted else { return }
            wasInterrupted = true
            recorder?.stop()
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

    // Retries AVAudioSession reactivation after an interruption ends. iOS sometimes refuses
    // (`!int` / NSOSStatusErrorDomain 560557684, "can't interrupt others") for a brief window
    // right after a call's audio tears down even in the background; a few short retries
    // recovers most of those without materially delaying the terminal-failure path for the
    // rest. `token` guards against acting on a stale attempt superseded by a newer
    // interruption cycle or an explicit stop.
    private func attemptResume(token: Int, attempt: Int) {
        guard token == resumeAttemptToken, isRecording, wasInterrupted else { return }
        do {
            try activateAudioSession()
            wasInterrupted = false
            reapplyPreferredInput()
            recordNextChunk()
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
        recorder = nil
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
        // The whole audio engine/session is invalid now (recorder included) — retrying
        // reactivation isn't meaningful. Reconfigure the category fresh so the *next*
        // recording start (a new AudioChunkingModule session) works.
        resumeAttemptToken += 1
        configureAudioSessionCategory()
        failInterruption(reason: "media_services_reset")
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
        guard !isRecording else {
            resolve(nil)
            return
        }
        isRecording = true
        chunkCounter = 0
        wasInterrupted = false
        lastChunkEmitted = false

        AVAudioSession.sharedInstance().requestRecordPermission { granted in
            guard granted else {
                reject("PERMISSION_DENIED", "User denied microphone", nil)
                return
            }
            do {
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
                self.recordNextChunk()
                DispatchQueue.main.async { resolve(nil) }
            } catch {
                self.isRecording = false
                reject("AUDIO_SETUP_FAILED", error.localizedDescription, error)
            }
        }
    }

    @objc(stopRecording:rejecter:)
    func stopRecording(_ resolve: @escaping RCTPromiseResolveBlock,
                       rejecter reject: @escaping RCTPromiseRejectBlock) {
        guard isRecording else {
            resolve(nil)
            return
        }
        isRecording = false

        if wasInterrupted {
            // The recorder was already torn down by an interruption and will not flush a
            // final chunk, so stop() would never trigger the delegate. Signal completion
            // directly so JS doesn't hang in "Processing" forever.
            wasInterrupted = false
            emitLastChunk([
                "audioData": "",
                "format": "m4a",
                "chunkNumber": chunkCounter,
                "empty": true
            ])
            resolve(nil)
            return
        }

        recorder?.stop()
        resolve(nil)
    }

    // MARK: - Chunking Logic via AVAudioRecorder
    private func recordNextChunk() {
        let fileName = "chunk_\(chunkCounter).m4a"
        let fileURL = FileManager.default.temporaryDirectory.appendingPathComponent(fileName)
        try? FileManager.default.removeItem(at: fileURL)

        let settings: [String: Any] = [
            AVFormatIDKey: Int(kAudioFormatMPEG4AAC),
            AVSampleRateKey: 44_100,
            AVNumberOfChannelsKey: 1,
            AVEncoderAudioQualityKey: AVAudioQuality.high.rawValue
        ]

        do {
            recorder = try AVAudioRecorder(url: fileURL, settings: settings)
            recorder?.delegate = self
            recorder?.record(forDuration: TimeInterval(chunkDurationMs) / 1000.0)
        } catch {
            sendEvent(withName: "onDebug", body: "Recorder failed to start: \(error)")
            isRecording = false
        }
    }

    func audioRecorderDidFinishRecording(_ recorder: AVAudioRecorder, successfully flag: Bool) {
        sendEvent(withName: "onDebug", body: "[ChunkFinished] flag=\(flag) isRecording=\(isRecording) wasInterrupted=\(wasInterrupted) chunk=\(chunkCounter)")
        guard flag else {
            sendEvent(withName: "onDebug", body: "Chunk encoding failed (flag=false)")
            if !isRecording {
                // Stop was requested but the final chunk failed to encode. Still signal
                // completion so JS doesn't hang in "Processing".
                emitLastChunk([
                    "audioData": "",
                    "format": "m4a",
                    "chunkNumber": chunkCounter,
                    "empty": true
                ])
            } else if !wasInterrupted {
                // Unexpected failure while recording (not an interruption) — keep the loop
                // alive. While interrupted we wait for the .ended handler to restart it.
                recordNextChunk()
            }
            return
        }
        do {
            let data = try Data(contentsOf: recorder.url)
            let base64String = data.base64EncodedString()
            let payload: [String: Any] = [
                "audioData": base64String,
                "format": "m4a",
                "sampleRate": Int(sampleRate),
                "channels": 1,
                "bitsPerSample": 16,
                "chunkNumber": chunkCounter
            ]
            if isRecording {
                sendEvent(withName: "onChunkReady", body: payload)
                chunkCounter += 1
                // Don't start the next chunk while interrupted; the .ended handler
                // re-activates the session and restarts the loop.
                if !wasInterrupted {
                    recordNextChunk()
                }
            } else {
                emitLastChunk(payload)
                chunkCounter += 1
            }
        } catch {
            sendEvent(withName: "onDebug", body: "Failed to read chunk file: \(error)")
            if !isRecording {
                // Couldn't read the final chunk file, but Stop was requested — don't leave
                // JS hanging in "Processing".
                emitLastChunk([
                    "audioData": "",
                    "format": "m4a",
                    "chunkNumber": chunkCounter,
                    "empty": true
                ])
            }
        }
    }
}
