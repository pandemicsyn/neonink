import AVFoundation
import Foundation
import Observation

enum WelcomeResources {
    static func url(_ name: String, extension ext: String) -> URL? {
        // The release packager places these next to the bundled icons.
        let bundle = Bundle.main.bundleURL.pathExtension == "app" ? Bundle.main : Bundle.module
        return bundle.url(forResource: name, withExtension: ext, subdirectory: "Welcome")
    }

    static var soundtrack: URL? {
        url("Night-Desk", extension: "mp3")
    }
}

@MainActor
@Observable
final class WelcomeMusic: NSObject, AVAudioPlayerDelegate {
    private var player: AVAudioPlayer?
    private(set) var failed = false

    static func makePlayer(_ url: URL) throws -> AVAudioPlayer {
        let player = try AVAudioPlayer(contentsOf: url)
        player.numberOfLoops = -1
        player.volume = 0
        return player
    }

    func play(_ url: URL) {
        do {
            let candidate = try player ?? Self.makePlayer(url)
            candidate.delegate = self
            failed = !candidate.play()
            if !failed {
                candidate.setVolume(0.25, fadeDuration: 0.6)
                player = candidate
            }
        } catch {
            failed = true
        }
    }

    func pause() {
        player?.pause()
    }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        let id = ObjectIdentifier(player)
        Task { @MainActor [weak self] in
            guard let self, let current = self.player, ObjectIdentifier(current) == id else { return }
            self.stop()
            self.failed = !flag
        }
    }

    func stop(fade: Bool = false) {
        if fade, let current = player, current.isPlaying {
            current.setVolume(0, fadeDuration: 0.8)
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(850))
                current.stop()
            }
        } else {
            player?.stop()
        }
        player = nil
    }
}
