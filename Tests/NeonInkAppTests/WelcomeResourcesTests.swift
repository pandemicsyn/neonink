import AppKit
import AVFoundation
@testable import NeonInk
import XCTest

@MainActor
final class WelcomeResourcesTests: XCTestCase {
    func testPackagedLandscapeAndSoundtrackDecode() throws {
        for name in ["aurora", "ridge"] {
            let url = try XCTUnwrap(WelcomeResources.url(name, extension: "png"))
            let bitmap = try XCTUnwrap(NSBitmapImageRep(data: try Data(contentsOf: url)))
            XCTAssertEqual(bitmap.pixelsWide, 1400)
            XCTAssertEqual(bitmap.pixelsHigh, 480)
        }
        let track = try WelcomeMusic.makePlayer(XCTUnwrap(WelcomeResources.soundtrack))
        XCTAssertEqual(track.numberOfLoops, -1)
        XCTAssertEqual(track.volume, 0)
        XCTAssertEqual(track.duration, 40, accuracy: 0.1)
    }

    func testMissingAudioCanBeStoppedSafely() {
        let music = WelcomeMusic()
        music.play(FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        XCTAssertTrue(music.failed)
        music.pause()
        music.stop(fade: true)
        XCTAssertTrue(music.failed)
    }
}
