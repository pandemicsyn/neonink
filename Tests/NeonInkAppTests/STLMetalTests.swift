import AppKit
import CoreGraphics
import ImageIO
import Metal
@testable import NeonInk
@testable import NeonInkCore
import simd
import SwiftUI
import XCTest

final class STLMetalTests: XCTestCase {
    // MARK: - Deterministic camera & layout tests (no GPU required)

    func testCameraClampingWrappingAndReset() {
        var camera = STLMetalCamera.default
        XCTAssertEqual(camera.yaw, STLMetalCamera.defaultYaw)
        XCTAssertEqual(camera.pitch, STLMetalCamera.defaultPitch)
        XCTAssertEqual(camera.zoom, STLMetalCamera.defaultZoom)

        camera.orbit(deltaYaw: .pi * 3.0, deltaPitch: 10.0)
        XCTAssertLessThanOrEqual(abs(camera.yaw), .pi + 1e-5)
        XCTAssertEqual(camera.pitch, STLMetalCamera.pitchLimit, accuracy: 1e-5)

        camera.orbit(deltaYaw: .nan, deltaPitch: -.infinity)
        XCTAssertEqual(camera.pitch, STLMetalCamera.pitchLimit, accuracy: 1e-5)

        camera.orbit(deltaYaw: 0, deltaPitch: -10.0)
        XCTAssertEqual(camera.pitch, -STLMetalCamera.pitchLimit, accuracy: 1e-5)

        camera.zoom(by: 100.0)
        XCTAssertEqual(camera.zoom, STLMetalCamera.maxZoom, accuracy: 1e-5)
        camera.zoom(by: 0.001)
        XCTAssertEqual(camera.zoom, STLMetalCamera.minZoom, accuracy: 1e-5)
        camera.zoom(by: -2.0)
        camera.zoom(by: .nan)
        XCTAssertEqual(camera.zoom, STLMetalCamera.minZoom, accuracy: 1e-5)

        camera.reset()
        XCTAssertEqual(camera, STLMetalCamera.default)
    }

    func testCameraFramingFitsNonsquareMeshesAndViewportsInMetalNDC() {
        let boxes: [STLBounds] = [
            STLBounds(min: SIMD3(-1, -1, -1), max: SIMD3(1, 1, 1)),
            STLBounds(min: SIMD3(-50, -4, -2), max: SIMD3(50, 4, 2)),
            STLBounds(min: SIMD3(-3, -60, -3), max: SIMD3(3, 60, 3)),
            STLBounds(min: SIMD3(0, 0, 0), max: SIMD3(40, 20, 0)),
            STLBounds(min: SIMD3(50_000, -30_000, 12_000), max: SIMD3(50_002, -29_998, 12_002)),
            STLBounds(min: SIMD3(0, 0, 0), max: SIMD3(0.0005, 0.0004, 0.0003))
        ]
        let viewports = [CGSize(width: 512, height: 512), CGSize(width: 900, height: 300), CGSize(width: 300, height: 900)]
        let cameras = [
            STLMetalCamera.default,
            STLMetalCamera(yaw: -1.2, pitch: 0.8, zoom: 1.0),
            STLMetalCamera(yaw: 2.4, pitch: -0.7, zoom: 1.0)
        ]

        for bounds in boxes {
            let corners = aabbCorners(bounds)
            for viewport in viewports {
                for camera in cameras {
                    let framing = camera.framing(for: bounds, viewportSize: viewport)
                    for corner in corners {
                        let normalized = (corner - framing.modelCenter) * framing.modelScale
                        let clip = framing.viewProjectionMatrix * SIMD4<Float>(normalized, 1.0)
                        XCTAssertGreaterThan(clip.w, 0)
                        let ndc = SIMD3<Float>(clip.x, clip.y, clip.z) / clip.w
                        XCTAssertTrue(ndc.x > -1 && ndc.x < 1, "NDC x out of bounds: \(ndc.x)")
                        XCTAssertTrue(ndc.y > -1 && ndc.y < 1, "NDC y out of bounds: \(ndc.y)")
                        XCTAssertTrue(ndc.z > 0 && ndc.z < 1, "Metal NDC z out of bounds: \(ndc.z)")
                    }
                }
            }
        }

        let unit = STLBounds(min: SIMD3(-1, -1, -1), max: SIMD3(1, 1, 1))
        let baseFraming = STLMetalCamera.default.framing(for: unit, viewportSize: CGSize(width: 512, height: 512))
        let zoomedFraming = STLMetalCamera(zoom: 2.0).framing(for: unit, viewportSize: CGSize(width: 512, height: 512))
        XCTAssertLessThan(zoomedFraming.cameraDistance, baseFraming.cameraDistance)

        let tiny = STLBounds(min: .zero, max: SIMD3(1e-12, 1e-12, 1e-12))
        let framed = STLMetalCamera.default.framing(for: tiny, viewportSize: CGSize(width: 512, height: 512))
        XCTAssertGreaterThan(framed.modelScale * tiny.maxExtent, 0.5)
        let closeup = STLMetalCamera(zoom: .greatestFiniteMagnitude).framing(for: unit, viewportSize: CGSize(width: 512, height: 512))
        XCTAssertGreaterThan(closeup.cameraDistance, 1, "The camera must stay outside the bounding sphere")

        let degenerate = STLBounds(min: SIMD3(3, 3, 3), max: SIMD3(3, 3, 3))
        let safeFraming = STLMetalCamera.default.framing(for: degenerate, viewportSize: .zero)
        XCTAssertTrue(safeFraming.modelScale.isFinite && safeFraming.cameraDistance.isFinite)
    }

    func testStructLayoutsMatchMetalExpectations() {
        XCTAssertEqual(MemoryLayout<STLVertex>.stride, STLVertex.byteStride)
        XCTAssertEqual(MemoryLayout<STLMetalUniforms>.stride, 160)
    }

    func testUnavailableMetalAndInvalidInputsExposeClearErrors() async {
        XCTAssertThrowsError(try STLMetalPipeline.make(device: nil)) { error in
            XCTAssertEqual(error as? STLMetalError, .metalUnavailable)
        }

        let unavailableRenderer = STLMetalOffscreenRenderer(pipelineProvider: { throw STLMetalError.metalUnavailable })
        let cube = makeBoxMesh(min: SIMD3(-1, -1, -1), max: SIMD3(1, 1, 1))
        do {
            _ = try await unavailableRenderer.renderPNG(mesh: cube, width: 64, height: 64, appearance: .light, camera: .default)
            XCTFail("Expected .metalUnavailable")
        } catch let error as STLMetalError {
            XCTAssertEqual(error, .metalUnavailable)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        do {
            _ = try await STLMetalThumbnail.render(mesh: cube, pixelSize: CGSize(width: CGFloat.greatestFiniteMagnitude, height: 10))
            XCTFail("An unrepresentable texture dimension should be rejected")
        } catch let error as STLMetalError {
            XCTAssertEqual(error, .invalidSize(width: 0, height: 0))
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        do {
            _ = try await unavailableRenderer.renderPNG(mesh: cube, width: 0, height: 512, appearance: .light, camera: .default)
            XCTFail("Expected .invalidSize")
        } catch let error as STLMetalError {
            XCTAssertEqual(error, .invalidSize(width: 0, height: 512))
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    // MARK: - Real offscreen Metal rendering tests (gracefully skip if no GPU)

    func testOffscreenThumbnailRendersLit512PNGOnLightAndDarkBackgrounds() async throws {
        try XCTSkipIf(MTLCreateSystemDefaultDevice() == nil, "Metal GPU unavailable on this host")
        let cube = makeBoxMesh(min: SIMD3(-1, -1, -1), max: SIMD3(1, 1, 1))

        let lightPNG = try await STLMetalThumbnail.render(mesh: cube, appearance: .light)
        let darkPNG = try await STLMetalThumbnail.render(mesh: cube, appearance: .dark)
        XCTAssertNotEqual(lightPNG, darkPNG)

        let lightImg = try decodePNG(lightPNG)
        XCTAssertEqual(lightImg.width, 512)
        XCTAssertEqual(lightImg.height, 512)
        let lightStats = analyzeImage(lightImg)
        XCTAssertGreaterThan(lightStats.cornerLuminance, 225)
        XCTAssertGreaterThan(lightStats.foregroundPixelCount, 20_000)
        XCTAssertGreaterThan(lightStats.distinctForegroundLumas, 10)

        let darkImg = try decodePNG(darkPNG)
        XCTAssertEqual(darkImg.width, 512)
        XCTAssertEqual(darkImg.height, 512)
        let darkStats = analyzeImage(darkImg)
        XCTAssertLessThan(darkStats.cornerLuminance, 45)
        XCTAssertGreaterThan(darkStats.foregroundPixelCount, 20_000)
        XCTAssertGreaterThan(darkStats.distinctForegroundLumas, 10)
    }

    func testOffscreenThumbnailCameraVariationsAndNonsquareFit() async throws {
        try XCTSkipIf(MTLCreateSystemDefaultDevice() == nil, "Metal GPU unavailable on this host")
        let bar = makeBoxMesh(min: SIMD3(-5, -0.75, -0.75), max: SIMD3(5, 0.75, 0.75))

        let basePNG = try await STLMetalThumbnail.render(mesh: bar, pixelSize: CGSize(width: 256, height: 256), appearance: .light)
        let zoomedPNG = try await STLMetalThumbnail.render(
            mesh: bar,
            pixelSize: CGSize(width: 256, height: 256),
            appearance: .light,
            camera: STLMetalCamera(zoom: 1.9)
        )
        let orbitedPNG = try await STLMetalThumbnail.render(
            mesh: bar,
            pixelSize: CGSize(width: 256, height: 256),
            appearance: .light,
            camera: STLMetalCamera(yaw: 1.8, pitch: -0.45, zoom: 1.0)
        )

        XCTAssertNotEqual(basePNG, orbitedPNG)
        let baseStats = analyzeImage(try decodePNG(basePNG))
        let zoomedStats = analyzeImage(try decodePNG(zoomedPNG))
        XCTAssertGreaterThan(zoomedStats.foregroundPixelCount, baseStats.foregroundPixelCount)

        for size in [CGSize(width: 320, height: 160), CGSize(width: 160, height: 320)] {
            let png = try await STLMetalThumbnail.render(mesh: bar, pixelSize: size, appearance: .dark)
            let img = try decodePNG(png)
            XCTAssertEqual(img.width, Int(size.width))
            XCTAssertEqual(img.height, Int(size.height))
            let stats = analyzeImage(img)
            XCTAssertGreaterThan(stats.foregroundPixelCount, 500)
            XCTAssertFalse(stats.touchesOuterBorder, "Nonsquare mesh should fit cleanly inside \(size) without clipping")
        }
    }

    func testOffscreenZeroNormalsDepthOrderingEmptyMeshAndConcurrentReuse() async throws {
        try XCTSkipIf(MTLCreateSystemDefaultDevice() == nil, "Metal GPU unavailable on this host")

        let empty = STLMesh(format: .binary, vertices: [], bounds: STLBounds(min: .zero, max: .zero))
        do {
            _ = try await STLMetalThumbnail.render(mesh: empty, pixelSize: CGSize(width: 64, height: 64))
            XCTFail("Expected .emptyMesh")
        } catch let error as STLMetalError {
            XCTAssertEqual(error, .emptyMesh)
        }

        // Zeroed normals fall back to screen-space geometric normals and two-sided lighting.
        let zeroNormalCube = makeBoxMesh(min: SIMD3(-1, -1, -1), max: SIMD3(1, 1, 1), zeroNormals: true)
        let zeroStats = await analyzeImage(try decodePNG(try STLMetalThumbnail.render(
            mesh: zeroNormalCube,
            pixelSize: CGSize(width: 128, height: 128),
            appearance: .dark
        )))
        XCTAssertGreaterThan(zeroStats.foregroundPixelCount, 1_000)

        // Depth test: front bright plate must occlude back dark plate regardless of triangle order.
        let bounds = STLBounds(min: SIMD3(-1, -1, -1), max: SIMD3(1, 1, 1))
        let frontQuad = makeQuadTriangles(z: 0.5, halfSize: 0.6, normal: simd_normalize(SIMD3(-0.46, 0.70, 0.55)))
        let backQuad = makeQuadTriangles(z: -0.5, halfSize: 0.9, normal: simd_normalize(SIMD3(0.46, -0.70, 0.55)))
        let straightCamera = STLMetalCamera(yaw: 0, pitch: 0, zoom: 1.0)

        let frontFirst = try await decodePNG(try STLMetalThumbnail.render(
            mesh: STLMesh(format: .binary, vertices: frontQuad + backQuad, bounds: bounds),
            pixelSize: CGSize(width: 128, height: 128),
            appearance: .dark,
            camera: straightCamera
        ))
        let backFirst = try await decodePNG(try STLMetalThumbnail.render(
            mesh: STLMesh(format: .binary, vertices: backQuad + frontQuad, bounds: bounds),
            pixelSize: CGSize(width: 128, height: 128),
            appearance: .dark,
            camera: straightCamera
        ))
        let backOnly = try await decodePNG(try STLMetalThumbnail.render(
            mesh: STLMesh(format: .binary, vertices: backQuad, bounds: bounds),
            pixelSize: CGSize(width: 128, height: 128),
            appearance: .dark,
            camera: straightCamera
        ))
        let centerFrontFirst = centerLuminance(frontFirst)
        let centerBackFirst = centerLuminance(backFirst)
        let centerBackOnly = centerLuminance(backOnly)
        XCTAssertEqual(centerFrontFirst, centerBackFirst, accuracy: 2.0)
        XCTAssertGreaterThan(centerFrontFirst, centerBackOnly + 20.0)

        // Concurrent renders serialize cleanly and reuse offscreen render targets deterministically.
        let cube = makeBoxMesh(min: SIMD3(-1, -1, -1), max: SIMD3(1, 1, 1))
        let results = try await withThrowingTaskGroup(of: Data.self) { group in
            for _ in 0..<4 {
                group.addTask {
                    try await STLMetalThumbnail.render(mesh: cube, pixelSize: CGSize(width: 128, height: 128), appearance: .light)
                }
            }
            var outputs: [Data] = []
            for try await data in group { outputs.append(data) }
            return outputs
        }
        XCTAssertEqual(results.count, 4)
        for data in results.dropFirst() {
            XCTAssertEqual(data, results[0])
        }
    }

    @MainActor
    func testCanvasPresentsTheUnavailableGPUFallback() async {
        var failure: STLMetalError?
        let host = NSHostingView(rootView: STLMetalView(
            mesh: makeBoxMesh(min: SIMD3(-1, -1, -1), max: SIMD3(1, 1, 1)),
            appearance: .dark,
            pipelineProvider: { .failure(.metalUnavailable) },
            onFailure: { failure = $0 }
        ))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 320, height: 240),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.contentView = nil }
        let deadline = ContinuousClock.now + .seconds(2)
        while failure == nil && ContinuousClock.now < deadline {
            host.layoutSubtreeIfNeeded()
            try? await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(failure, .metalUnavailable)
    }

    @MainActor
    func testLiveCanvasViewOnDemandConfigurationBufferReuseAndKeyboard() throws {
        let cube = makeBoxMesh(min: SIMD3(-1, -1, -1), max: SIMD3(1, 1, 1))
        try XCTSkipIf(MTLCreateSystemDefaultDevice() == nil, "Metal GPU unavailable on this host")
        let pipeline = try STLMetalPipeline.shared()
        let view = STLMetalCanvasView(frame: CGRect(x: 0, y: 0, width: 320, height: 240), pipeline: pipeline)
        XCTAssertTrue(view.isPaused)
        XCTAssertTrue(view.enableSetNeedsDisplay)
        XCTAssertEqual(view.colorPixelFormat, .bgra8Unorm)
        XCTAssertEqual(view.depthStencilPixelFormat, .depth32Float)

        view.updateMesh(cube)
        let firstBuffer = try XCTUnwrap(view.vertexBuffer)
        let firstID = ObjectIdentifier(firstBuffer as AnyObject)
        XCTAssertEqual(view.uploadedVertexCount, 36)

        // Updating camera, appearance or re-passing same COW mesh reuses the GPU buffer.
        view.updateAppearance(.dark)
        view.updateCamera(STLMetalCamera(yaw: 1.1, pitch: 0.2, zoom: 1.5))
        view.updateMesh(cube)
        XCTAssertEqual(ObjectIdentifier(try XCTUnwrap(view.vertexBuffer) as AnyObject), firstID)

        // Keyboard orbit, zoom, reset and modifier pass-through.
        var lastReported: STLMetalCamera?
        view.onCameraChange = { lastReported = $0 }
        XCTAssertTrue(view.handleKeyAction(specialKey: .leftArrow, characters: nil, modifiers: []))
        XCTAssertNotNil(lastReported)
        let zoomBefore = view.camera.zoom
        XCTAssertTrue(view.handleKeyAction(specialKey: nil, characters: "+", modifiers: []))
        XCTAssertGreaterThan(view.camera.zoom, zoomBefore)
        XCTAssertTrue(view.handleKeyAction(specialKey: nil, characters: "r", modifiers: []))
        XCTAssertEqual(view.camera, .default)
        XCTAssertFalse(view.handleKeyAction(specialKey: nil, characters: "r", modifiers: [.command]))

        // A slow upload for the next model cannot render the previous mesh, even for one frame.
        let large = STLMesh(format: .binary, vertices: Array(repeating: cube.vertices[0], count: 100_002), bounds: cube.bounds)
        view.updateMesh(large)
        XCTAssertNil(view.vertexBuffer)
        XCTAssertEqual(view.uploadedVertexCount, 0)
        view.updateMesh(cube)
        XCTAssertEqual(view.uploadedVertexCount, 36)
        view.releaseResources()
        XCTAssertNil(view.vertexBuffer)
    }

    // MARK: - Synthetic geometry & PNG pixel helpers

    private struct DecodedImage {
        let width: Int
        let height: Int
        let rgba: [UInt8]
    }

    private struct ImageStats {
        let cornerLuminance: Double
        let foregroundPixelCount: Int
        let distinctForegroundLumas: Int
        let touchesOuterBorder: Bool
    }

    private func aabbCorners(_ b: STLBounds) -> [SIMD3<Float>] {
        [
            SIMD3(b.min.x, b.min.y, b.min.z), SIMD3(b.max.x, b.min.y, b.min.z),
            SIMD3(b.min.x, b.max.y, b.min.z), SIMD3(b.max.x, b.max.y, b.min.z),
            SIMD3(b.min.x, b.min.y, b.max.z), SIMD3(b.max.x, b.min.y, b.max.z),
            SIMD3(b.min.x, b.max.y, b.max.z), SIMD3(b.max.x, b.max.y, b.max.z)
        ]
    }

    private func makeBoxMesh(min lo: SIMD3<Float>, max hi: SIMD3<Float>, zeroNormals: Bool = false) -> STLMesh {
        var verts: [STLVertex] = []
        func face(_ a: SIMD3<Float>, _ b: SIMD3<Float>, _ c: SIMD3<Float>, _ d: SIMD3<Float>, _ n: SIMD3<Float>) {
            let norm = zeroNormals ? .zero : n
            verts.append(contentsOf: [
                STLVertex(position: a, normal: norm), STLVertex(position: b, normal: norm), STLVertex(position: c, normal: norm),
                STLVertex(position: a, normal: norm), STLVertex(position: c, normal: norm), STLVertex(position: d, normal: norm)
            ])
        }
        face(SIMD3(lo.x, lo.y, hi.z), SIMD3(hi.x, lo.y, hi.z), SIMD3(hi.x, hi.y, hi.z), SIMD3(lo.x, hi.y, hi.z), SIMD3(0, 0, 1))
        face(SIMD3(hi.x, lo.y, lo.z), SIMD3(lo.x, lo.y, lo.z), SIMD3(lo.x, hi.y, lo.z), SIMD3(hi.x, hi.y, lo.z), SIMD3(0, 0, -1))
        face(SIMD3(hi.x, lo.y, hi.z), SIMD3(hi.x, lo.y, lo.z), SIMD3(hi.x, hi.y, lo.z), SIMD3(hi.x, hi.y, hi.z), SIMD3(1, 0, 0))
        face(SIMD3(lo.x, lo.y, lo.z), SIMD3(lo.x, lo.y, hi.z), SIMD3(lo.x, hi.y, hi.z), SIMD3(lo.x, hi.y, lo.z), SIMD3(-1, 0, 0))
        face(SIMD3(lo.x, hi.y, hi.z), SIMD3(hi.x, hi.y, hi.z), SIMD3(hi.x, hi.y, lo.z), SIMD3(lo.x, hi.y, lo.z), SIMD3(0, 1, 0))
        face(SIMD3(lo.x, lo.y, lo.z), SIMD3(hi.x, lo.y, lo.z), SIMD3(hi.x, lo.y, hi.z), SIMD3(lo.x, lo.y, hi.z), SIMD3(0, -1, 0))
        return STLMesh(format: .binary, vertices: verts, bounds: STLBounds(min: lo, max: hi))
    }

    private func makeQuadTriangles(z: Float, halfSize s: Float, normal: SIMD3<Float>) -> [STLVertex] {
        let a = SIMD3<Float>(-s, -s, z), b = SIMD3<Float>(s, -s, z), c = SIMD3<Float>(s, s, z), d = SIMD3<Float>(-s, s, z)
        return [
            STLVertex(position: a, normal: normal), STLVertex(position: b, normal: normal), STLVertex(position: c, normal: normal),
            STLVertex(position: a, normal: normal), STLVertex(position: c, normal: normal), STLVertex(position: d, normal: normal)
        ]
    }

    private func decodePNG(_ data: Data) throws -> DecodedImage {
        XCTAssertGreaterThan(data.count, 8)
        XCTAssertEqual(Array(data.prefix(4)), [0x89, 0x50, 0x4E, 0x47])
        let source = try XCTUnwrap(CGImageSourceCreateWithData(data as CFData, nil))
        let cgImage = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
        let w = cgImage.width, h = cgImage.height
        var rgba = [UInt8](repeating: 0, count: w * h * 4)
        let cs = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        let ctx = try XCTUnwrap(CGContext(
            data: &rgba,
            width: w,
            height: h,
            bitsPerComponent: 8,
            bytesPerRow: w * 4,
            space: cs,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: w, height: h))
        return DecodedImage(width: w, height: h, rgba: rgba)
    }

    private func analyzeImage(_ img: DecodedImage) -> ImageStats {
        let bgR = Int(img.rgba[0]), bgG = Int(img.rgba[1]), bgB = Int(img.rgba[2])
        let cornerLuma = 0.2126 * Double(bgR) + 0.7152 * Double(bgG) + 0.0722 * Double(bgB)
        var fgCount = 0
        var lumaBuckets = Set<Int>()
        var borderHit = false
        for y in 0..<img.height {
            for x in 0..<img.width {
                let i = (y * img.width + x) * 4
                let diff = abs(Int(img.rgba[i]) - bgR) + abs(Int(img.rgba[i + 1]) - bgG) + abs(Int(img.rgba[i + 2]) - bgB)
                if diff > 18 {
                    fgCount += 1
                    let luma = Int(0.2126 * Double(img.rgba[i]) + 0.7152 * Double(img.rgba[i + 1]) + 0.0722 * Double(img.rgba[i + 2]))
                    lumaBuckets.insert(luma)
                    if x == 0 || y == 0 || x == img.width - 1 || y == img.height - 1 {
                        borderHit = true
                    }
                }
            }
        }
        return ImageStats(
            cornerLuminance: cornerLuma,
            foregroundPixelCount: fgCount,
            distinctForegroundLumas: lumaBuckets.count,
            touchesOuterBorder: borderHit
        )
    }

    private func centerLuminance(_ img: DecodedImage) -> Double {
        let i = ((img.height / 2) * img.width + (img.width / 2)) * 4
        return 0.2126 * Double(img.rgba[i]) + 0.7152 * Double(img.rgba[i + 1]) + 0.0722 * Double(img.rgba[i + 2])
    }
}
