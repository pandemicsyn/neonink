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
    private(set) var isPlaying = false
    private(set) var failed = false

    func toggle(_ url: URL) {
        if isPlaying {
            stop()
            return
        }
        do {
            let candidate = try AVAudioPlayer(contentsOf: url)
            candidate.delegate = self
            candidate.volume = 0
            isPlaying = candidate.play()
            failed = !isPlaying
            if isPlaying {
                candidate.setVolume(0.25, fadeDuration: 0.6)
                player = candidate
            }
        } catch {
            failed = true
        }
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
        if fade, let current = player {
            current.setVolume(0, fadeDuration: 0.25)
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(260))
                current.stop()
            }
        } else {
            player?.stop()
        }
        player = nil
        isPlaying = false
    }
}
