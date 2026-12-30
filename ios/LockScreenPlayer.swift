import Foundation
import MediaPlayer
import UIKit

// The player iOS shows on the lock screen while we record, so the user can stop without
// unlocking the phone. iOS draws it, here and in Control Center. We supply the title and logo,
// and handle its Stop button.
//
// Call from the main thread only.
final class LockScreenPlayer {
    var onStop: (() -> Void)?

    private var stopTarget: Any?

    // The Prompt logo, where music apps show album art. If it can't be loaded, the player just
    // shows an empty square.
    private lazy var artwork: MPMediaItemArtwork? = {
        let bundle = Bundle(for: LockScreenPlayer.self)
        guard let logo = UIImage(named: "PromptLogo", in: bundle, compatibleWith: nil) else { return nil }
        return MPMediaItemArtwork(boundsSize: logo.size) { _ in logo }
    }()

    func show(isPaused: Bool) {
        listenForStop()
        let center = MPNowPlayingInfoCenter.default()
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: isPaused ? "Sidekick is paused" : "Sidekick is recording",
            // This is what makes iOS show Stop. Without it the button is Pause.
            MPNowPlayingInfoPropertyIsLiveStream: true,
            MPNowPlayingInfoPropertyPlaybackRate: 1.0
        ]
        info[MPMediaItemPropertyArtwork] = artwork
        center.nowPlayingInfo = info
        // Apple's docs call this macOS only, but in the iOS 18 and 26 simulators the player
        // never appears without it. It stays .playing when a phone call pauses the recording,
        // so that Stop stays available.
        center.playbackState = .playing
    }

    func hide() {
        guard let target = stopTarget else { return }
        MPRemoteCommandCenter.shared().stopCommand.removeTarget(target)
        stopTarget = nil
        let center = MPNowPlayingInfoCenter.default()
        center.playbackState = .stopped
        center.nowPlayingInfo = nil
    }

    // Registered only while recording. The audio session is active from app launch (see
    // AudioChunkingModule.init), so registering any earlier could make iOS show the player when
    // nothing is being recorded.
    //
    // Deliberately not pause or play/pause: headphones and cars send those, for example when an
    // AirPod is taken out, and that must not end a recording.
    private func listenForStop() {
        guard stopTarget == nil else { return }
        stopTarget = MPRemoteCommandCenter.shared().stopCommand.addTarget { [weak self] _ in
            DispatchQueue.main.async { self?.onStop?() }
            return .success
        }
    }
}
