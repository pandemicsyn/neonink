import AppKit
import AVFoundation
@testable import NeonInk
import XCTest

@MainActor
final class WelcomeResourcesTests: XCTestCase {
    func testAutoplayWaitsForActivationAndDoesNotRepeat() {
        let flow = WelcomeFlow(isComplete: false)
        XCTAssertFalse(flow.shouldStartMusic(active: false, muted: false))
        XCTAssertTrue(flow.shouldStartMusic(active: true, muted: false))
        XCTAssertFalse(flow.shouldStartMusic(active: true, muted: false))
        XCTAssertFalse(WelcomeFlow(isComplete: true).shouldStartMusic(active: true, muted: false))
        XCTAssertFalse(WelcomeFlow(isComplete: false).shouldStartMusic(active: true, muted: true))
    }

    func testPackagedLandscapeAndSoundtrackDecode() throws {
        for name in ["aurora", "ridge"] {
            let url = try XCTUnwrap(WelcomeResources.url(name, extension: "png"))
            let bitmap = try XCTUnwrap(NSBitmapImageRep(data: try Data(contentsOf: url)))
            XCTAssertEqual(bitmap.pixelsWide, 1400)
            XCTAssertEqual(bitmap.pixelsHigh, 480)
        }
        let track = try AVAudioPlayer(contentsOf: XCTUnwrap(WelcomeResources.soundtrack))
        XCTAssertEqual(track.duration, 40, accuracy: 0.1)
        XCTAssertFalse(track.isPlaying)
    }

    func testMissingAudioCanBeStoppedSafely() {
        let music = WelcomeMusic()
        music.toggle(FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        XCTAssertTrue(music.failed)
        XCTAssertFalse(music.isPlaying)
        music.stop()
        XCTAssertFalse(music.isPlaying)
    }
}
