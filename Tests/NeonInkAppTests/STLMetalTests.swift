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
        XCTAssertEqual(camera.yaw, STLMetalCamera.defaultYaw - .pi, accuracy: 1e-4)
        XCTAssertEqual(camera.pitch, STLMetalCamera.pitchLimit, accuracy: 1e-5)

        // Either bad axis leaves the whole camera alone.
        let steady = camera
        camera.orbit(deltaYaw: .nan, deltaPitch: -0.1)
        XCTAssertEqual(camera, steady)
        camera.orbit(deltaYaw: 0.1, deltaPitch: -.infinity)
        XCTAssertEqual(camera, steady)

        camera.orbit(deltaYaw: 0, deltaPitch: -10.0)
        XCTAssertEqual(camera.pitch, -STLMetalCamera.pitchLimit, accuracy: 1e-5)

        camera.zoom(by: 100.0)
        XCTAssertEqual(camera.zoom, STLMetalCamera.maxZoom, accuracy: 1e-5)
        camera.zoom(by: 0.001)
        XCTAssertEqual(camera.zoom, STLMetalCamera.minZoom, accuracy: 1e-5)
        // Start between the limits, where clamping can't hide an accepted factor.
        camera.zoom = 2
        for factor: Float in [-2, 0, .nan] {
            camera.zoom(by: factor)
            XCTAssertEqual(camera.zoom, 2, "Accepted a zoom factor of \(factor)")
        }

        camera.reset()
        XCTAssertEqual(camera, STLMetalCamera.default)
    }

    func testCameraFramingFitsNonsquareMeshesAndViewportsInMetalNDC() {
        let boxes: [STLBounds] = [
            STLBounds(min: SIMD3(-0.01, -1, -0.01), max: SIMD3(0.01, 1, 0.01)),
            STLBounds(min: SIMD3(-1, -1, -1), max: SIMD3(1, 1, 1)),
            STLBounds(min: SIMD3(-50, -4, -2), max: SIMD3(50, 4, 2)),
            STLBounds(min: SIMD3(-3, -60, -3), max: SIMD3(3, 60, 3)),
            STLBounds(min: SIMD3(0, 0, 0), max: SIMD3(40, 20, 0)),
            STLBounds(min: SIMD3(50_000, -30_000, 12_000), max: SIMD3(50_002, -29_998, 12_002)),
            STLBounds(min: SIMD3(0, 0, 0), max: SIMD3(0.0005, 0.0004, 0.0003))
        ]
        let viewports = [STLMetalThumbnail.previewSize, CGSize(width: 512, height: 512), CGSize(width: 900, height: 300), CGSize(width: 300, height: 900)]
        let cameras = [
            STLMetalThumbnail.previewCamera,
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

        let oversized = STLMetalThumbnail.maxPixelSize + 1
        let invalid: [(CGSize, STLMetalError)] = [
            (CGSize(width: CGFloat.greatestFiniteMagnitude, height: 10), .invalidSize(width: Int.max, height: 10)),
            (CGSize(width: CGFloat.nan, height: 64), .invalidSize(width: 0, height: 64)),
            (CGSize(width: -CGFloat.infinity, height: 64), .invalidSize(width: Int.min, height: 64)),
            (CGSize(width: 0, height: 512), .invalidSize(width: 0, height: 512)),
            (CGSize(width: oversized, height: 64), .invalidSize(width: oversized, height: 64)),
            (CGSize(width: 64, height: oversized), .invalidSize(width: 64, height: oversized))
        ]
        for (size, expected) in invalid {
            do {
                _ = try await STLMetalThumbnail.render(mesh: cube, pixelSize: size)
                XCTFail("Invalid dimensions accepted for \(size)")
            } catch {
                XCTAssertEqual(error as? STLMetalError, expected)
            }
        }

        XCTAssertEqual(STLMetalPipeline.colorPixelFormat, .bgra8Unorm_srgb)
        let translucent = STLMetalAppearance.custom(background: SIMD4(0.8, 0.4, 0.2, 0.5), isDark: true)
        XCTAssertEqual(translucent.backgroundRGBA, SIMD4(0.8, 0.4, 0.2, 0.5))
        XCTAssertEqual(translucent.clearColor.red, 0.13286832, accuracy: 1e-5)
        XCTAssertEqual(translucent.clearColor.green, 0.03310477, accuracy: 1e-5)
        XCTAssertEqual(translucent.clearColor.blue, 0.01002283, accuracy: 1e-5)
        XCTAssertEqual(translucent.clearColor.alpha, 0.5, accuracy: 1e-5)

        let transparent = STLMetalAppearance.custom(background: SIMD4(1.0, 0.5, 0.25, 0.0), isDark: false)
        XCTAssertEqual(transparent.clearColor.red, 0.0, accuracy: 1e-5)
        XCTAssertEqual(transparent.clearColor.green, 0.0, accuracy: 1e-5)
        XCTAssertEqual(transparent.clearColor.blue, 0.0, accuracy: 1e-5)
        XCTAssertEqual(transparent.clearColor.alpha, 0.0, accuracy: 1e-5)
    }

    func testOffscreenQueueCancelsPromptlyAndEnforcesLimit() async throws {
        let cube = makeBoxMesh(min: SIMD3(-1, -1, -1), max: SIMD3(1, 1, 1))

        // Prompt cancellation: cancelling a queued request throws immediately while the active render is still running.
        let cancelGate = RenderGate()
        let cancellableRenderer = STLMetalOffscreenRenderer(
            pipelineProvider: { throw STLMetalError.metalUnavailable },
            maxQueuedRenders: 2,
            maxQueuedBytes: 3 * cube.vertexBufferByteCount,
            beforeRender: { await cancelGate.enterAndWait() }
        )
        func render(_ mesh: STLMesh, completion: XCTestExpectation? = nil) -> Task<Data, Error> {
            let task = Task {
                defer { completion?.fulfill() }
                return try await cancellableRenderer.renderPNG(mesh: mesh, width: 64, height: 64, appearance: .light, camera: .default)
            }
            addTeardownBlock {
                task.cancel()
                await cancelGate.release()
                _ = await task.result
            }
            return task
        }
        func requireRejection(_ mesh: STLMesh, _ message: String, line: UInt = #line) async throws {
            let finished = XCTestExpectation(description: message)
            let probe = render(mesh, completion: finished)
            try await Self.requireSignal(finished, line: line)
            do {
                _ = try await probe.value
                XCTFail(message, line: line)
            } catch let error as STLMetalError {
                XCTAssertEqual(error, .queueFull, line: line)
            }
        }

        let activeTask = render(cube)
        try await Self.requireSignal(cancelGate.entered)
        let cancelledTask = render(cube)
        try await waitUntilQueuedCount(1, on: cancellableRenderer)

        // One cube waits, leaving bytes for two more. Later the bytes allow a third, so only the count can refuse it.
        let larger = STLMesh(format: .binary, vertices: cube.vertices + cube.vertices + cube.vertices, bounds: cube.bounds)
        try await requireRejection(larger, "The queue admitted more vertex bytes than its budget")
        let trailingTask = render(cube)
        try await waitUntilQueuedCount(2, on: cancellableRenderer)
        try await requireRejection(cube, "The full queue accepted another render")
        cancelledTask.cancel()
        try await waitUntilQueuedCount(1, on: cancellableRenderer)
        do {
            _ = try await cancelledTask.value
            XCTFail("Expected CancellationError before the active render finished")
        } catch is CancellationError {}

        let remainingQueued = await cancellableRenderer.queuedRenderCount
        XCTAssertEqual(remainingQueued, 1)

        await cancelGate.release()
        for task in [activeTask, trailingTask] {
            do {
                _ = try await task.value
                XCTFail("Expected .metalUnavailable")
            } catch let error as STLMetalError {
                XCTAssertEqual(error, .metalUnavailable)
            }
        }
        let drainedQueued = await cancellableRenderer.queuedRenderCount
        let retainedAfterCancel = await cancellableRenderer.hasRetainedTargets
        XCTAssertEqual(drainedQueued, 0)
        XCTAssertFalse(retainedAfterCancel)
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
        // The orbit turns the long bar towards the viewer, so it covers less of the picture.
        let orbitedStats = analyzeImage(try decodePNG(orbitedPNG))
        XCTAssertGreaterThan(orbitedStats.foregroundPixelCount, 1_500)
        XCTAssertLessThan(Double(orbitedStats.foregroundPixelCount), 0.85 * Double(baseStats.foregroundPixelCount))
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

    func testOffscreenZeroNormalsDepthOrderingEmptyMeshAndConcurrentOutput() async throws {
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
        let litCube = makeBoxMesh(min: SIMD3(-1, -1, -1), max: SIMD3(1, 1, 1))
        let side = 128
        let size = CGSize(width: side, height: side)
        let unlit = try await decodePNG(STLMetalThumbnail.render(mesh: zeroNormalCube, pixelSize: size, appearance: .dark, camera: .default))
        let lit = try await decodePNG(STLMetalThumbnail.render(mesh: litCube, pixelSize: size, appearance: .dark, camera: .default))
        XCTAssertGreaterThan(analyzeImage(unlit).foregroundPixelCount, 1_000)
        let framing = STLMetalCamera.default.framing(for: litCube.bounds, viewportSize: size)
        // The three faces towards the default camera, each at its center.
        let faces: [Double] = [SIMD3<Float>(1, 0, 0), SIMD3(0, 1, 0), SIMD3(0, 0, 1)].map { center in
            let clip = framing.viewProjectionMatrix * SIMD4((center - framing.modelCenter) * framing.modelScale, 1)
            let x = Int((clip.x / clip.w + 1) / 2 * Float(side))
            let y = Int((1 - clip.y / clip.w) / 2 * Float(side))
            let expected = luminance(lit, x: x, y: y)
            XCTAssertEqual(luminance(unlit, x: x, y: y), expected, accuracy: 4, "The face at \(center) lost its direction")
            return expected
        }
        XCTAssertGreaterThan(try XCTUnwrap(faces.max()) - XCTUnwrap(faces.min()), 20, "The faces need different light to tell them apart")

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

        // Concurrent renders serialize cleanly and produce the same bytes.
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

    func testOffscreenCustomAppearanceDistinctQueueAndIdleRelease() async throws {
        try XCTSkipIf(MTLCreateSystemDefaultDevice() == nil, "Metal GPU unavailable on this host")
        let pipeline = try STLMetalPipeline.shared()
        let renderer = STLMetalOffscreenRenderer()
        let cube = makeBoxMesh(min: SIMD3(-1, -1, -1), max: SIMD3(1, 1, 1))

        let translucent = STLMetalAppearance.custom(background: SIMD4(0.8, 0.3, 0.2, 0.5), isDark: true)
        let translucentPNG = try await renderer.renderPNG(mesh: cube, width: 160, height: 120, appearance: translucent, camera: .default)
        let usesDistinctQueue = await renderer.usesDistinctCommandQueue(from: pipeline)
        let retainsTargetsWhenIdle = await renderer.hasRetainedTargets
        XCTAssertTrue(usesDistinctQueue)
        XCTAssertFalse(retainsTargetsWhenIdle)

        let translucentImg = try decodePNG(translucentPNG)
        XCTAssertEqual(translucentImg.width, 160)
        XCTAssertEqual(translucentImg.height, 120)
        let corner = cornerPixel(translucentImg)
        XCTAssertEqual(Double(corner.r), 102, accuracy: 4)
        XCTAssertEqual(Double(corner.g), 38, accuracy: 4)
        XCTAssertEqual(Double(corner.b), 26, accuracy: 4)
        XCTAssertEqual(Double(corner.a), 128, accuracy: 4)
        XCTAssertEqual(centerPixel(translucentImg).a, 255)
        let translucentStats = analyzeImage(translucentImg)
        XCTAssertGreaterThan(translucentStats.foregroundPixelCount, 500)
        XCTAssertGreaterThan(translucentStats.distinctForegroundLumas, 8)

        let opaqueCustom = STLMetalAppearance.custom(background: SIMD4(0.15, 0.25, 0.35, 1.0), isDark: true)
        let opaqueImg = try await decodePNG(try renderer.renderPNG(mesh: cube, width: 128, height: 128, appearance: opaqueCustom, camera: .default))
        let opaqueCorner = cornerPixel(opaqueImg)
        XCTAssertEqual(Double(opaqueCorner.r), 38, accuracy: 4)
        XCTAssertEqual(Double(opaqueCorner.g), 64, accuracy: 4)
        XCTAssertEqual(Double(opaqueCorner.b), 89, accuracy: 4)
        XCTAssertEqual(opaqueCorner.a, 255)
        let stillRetainsTargets = await renderer.hasRetainedTargets
        XCTAssertFalse(stillRetainsTargets)
    }

    func testOffscreenConcurrentMixedSizesAppearancesAndErrorHandoff() async throws {
        try XCTSkipIf(MTLCreateSystemDefaultDevice() == nil, "Metal GPU unavailable on this host")
        let cube = makeBoxMesh(min: SIMD3(-1, -1, -1), max: SIMD3(1, 1, 1))
        let renderer = STLMetalOffscreenRenderer()

        struct RenderCase: Sendable {
            let id: Int
            let width: Int
            let height: Int
            let appearance: STLMetalAppearance
            let expectedCorner: (r: Double, g: Double, b: Double, a: Double)
        }

        let cases: [RenderCase] = [
            RenderCase(id: 0, width: 128, height: 128, appearance: .light, expectedCorner: (244, 245, 247, 255)),
            RenderCase(id: 1, width: 240, height: 120, appearance: .dark, expectedCorner: (27, 29, 34, 255)),
            RenderCase(
                id: 2,
                width: 120,
                height: 240,
                appearance: .custom(background: SIMD4(0.2, 0.6, 0.8, 1.0), isDark: false),
                expectedCorner: (51, 153, 204, 255)
            ),
            RenderCase(
                id: 3,
                width: 160,
                height: 160,
                appearance: .custom(background: SIMD4(0.8, 0.3, 0.2, 0.5), isDark: true),
                expectedCorner: (102, 38, 26, 128)
            )
        ]

        let rendered: [(Int, Data)] = try await withThrowingTaskGroup(of: (Int, Data).self) { group in
            for item in cases {
                group.addTask {
                    let png = try await renderer.renderPNG(
                        mesh: cube,
                        width: item.width,
                        height: item.height,
                        appearance: item.appearance,
                        camera: .default
                    )
                    return (item.id, png)
                }
            }
            var pairs: [(Int, Data)] = []
            for try await pair in group { pairs.append(pair) }
            return pairs
        }

        XCTAssertEqual(rendered.count, cases.count)
        let byID = Dictionary(uniqueKeysWithValues: rendered)
        for item in cases {
            let png = try XCTUnwrap(byID[item.id])
            let img = try decodePNG(png)
            XCTAssertEqual(img.width, item.width)
            XCTAssertEqual(img.height, item.height)
            let corner = cornerPixel(img)
            XCTAssertEqual(Double(corner.r), item.expectedCorner.r, accuracy: 4)
            XCTAssertEqual(Double(corner.g), item.expectedCorner.g, accuracy: 4)
            XCTAssertEqual(Double(corner.b), item.expectedCorner.b, accuracy: 4)
            XCTAssertEqual(Double(corner.a), item.expectedCorner.a, accuracy: 4)
        }
        let retainedAfterBatch = await renderer.hasRetainedTargets
        XCTAssertFalse(retainedAfterBatch)

        // Error and cancellation under contention: empty mesh and cancelled waiter must not stall later renders.
        let gate = RenderGate()
        let contendedRenderer = STLMetalOffscreenRenderer(beforeRender: { await gate.enterAndWait() })
        let empty = STLMesh(format: .binary, vertices: [], bounds: STLBounds(min: .zero, max: .zero))

        let firstTask = Task {
            try await contendedRenderer.renderPNG(mesh: cube, width: 128, height: 128, appearance: .light, camera: .default)
        }
        addTeardownBlock { await gate.release() }
        try await Self.requireSignal(gate.entered)

        let cancelledTask = Task {
            try await contendedRenderer.renderPNG(mesh: cube, width: 128, height: 128, appearance: .dark, camera: .default)
        }
        try await waitUntilQueuedCount(1, on: contendedRenderer)

        let failingTask = Task {
            try await contendedRenderer.renderPNG(mesh: empty, width: 128, height: 128, appearance: .light, camera: .default)
        }
        try await waitUntilQueuedCount(2, on: contendedRenderer)

        let recoveryTask = Task {
            try await contendedRenderer.renderPNG(mesh: cube, width: 128, height: 128, appearance: .light, camera: .default)
        }
        try await waitUntilQueuedCount(3, on: contendedRenderer)

        cancelledTask.cancel()
        try await waitUntilQueuedCount(2, on: contendedRenderer)
        do {
            _ = try await cancelledTask.value
            XCTFail("Expected queued GPU render to cancel promptly")
        } catch is CancellationError {}
        let queuedAfterCancel = await contendedRenderer.queuedRenderCount
        XCTAssertEqual(queuedAfterCancel, 2)

        await gate.release()
        let firstPNG = try await firstTask.value
        do {
            _ = try await failingTask.value
            XCTFail("Expected .emptyMesh under contention")
        } catch let error as STLMetalError {
            XCTAssertEqual(error, .emptyMesh)
        }
        let recoveryPNG = try await recoveryTask.value
        XCTAssertEqual(firstPNG, recoveryPNG)

        let finalQueued = await contendedRenderer.queuedRenderCount
        let finalRetained = await contendedRenderer.hasRetainedTargets
        XCTAssertEqual(finalQueued, 0)
        XCTAssertFalse(finalRetained)
    }

    @MainActor
    func testLiveCanvasInputMappingMath() throws {
        XCTAssertNil(STLMetalCanvasView.dragOrbitDelta(from: CGPoint(x: 10, y: 10), to: CGPoint(x: 10, y: 10), viewportSize: CGSize(width: 300, height: 300)))
        XCTAssertNil(STLMetalCanvasView.dragOrbitDelta(from: .zero, to: CGPoint(x: CGFloat.nan, y: 1), viewportSize: CGSize(width: 300, height: 300)))

        let clampedDrag = try XCTUnwrap(STLMetalCanvasView.dragOrbitDelta(
            from: CGPoint(x: 0, y: 0), to: CGPoint(x: 12, y: -6), viewportSize: CGSize(width: 40, height: 40)
        ))
        let clampedRadPerPt = Float((Double.pi * 1.4) / 120.0)
        XCTAssertEqual(clampedDrag.deltaYaw, -12 * clampedRadPerPt, accuracy: 1e-5)
        XCTAssertEqual(clampedDrag.deltaPitch, 6 * clampedRadPerPt, accuracy: 1e-5)

        let scaledDrag = try XCTUnwrap(STLMetalCanvasView.dragOrbitDelta(
            from: CGPoint(x: 10, y: 20), to: CGPoint(x: 30, y: 30), viewportSize: CGSize(width: 600, height: 240)
        ))
        let scaledRadPerPt = Float((Double.pi * 1.4) / 240.0)
        XCTAssertEqual(scaledDrag.deltaYaw, -20 * scaledRadPerPt, accuracy: 1e-5)
        XCTAssertEqual(scaledDrag.deltaPitch, -10 * scaledRadPerPt, accuracy: 1e-5)

        // Scroll bubbling filters: horizontal, momentum, and non-finite deltas yield nil.
        XCTAssertNil(STLMetalCanvasView.scrollZoomFactor(deltaX: 12, deltaY: 0, hasPreciseDeltas: true, isMomentum: false))
        XCTAssertNil(STLMetalCanvasView.scrollZoomFactor(deltaX: 15, deltaY: 4, hasPreciseDeltas: true, isMomentum: false))
        XCTAssertNil(STLMetalCanvasView.scrollZoomFactor(deltaX: 0, deltaY: 10, hasPreciseDeltas: true, isMomentum: true))
        XCTAssertNil(STLMetalCanvasView.scrollZoomFactor(deltaX: 0, deltaY: .nan, hasPreciseDeltas: false, isMomentum: false))

        // Precise vs line multipliers, direction inversion, and ±2 exponent clamp.
        let precise = try XCTUnwrap(STLMetalCanvasView.scrollZoomFactor(deltaX: 0, deltaY: 10, hasPreciseDeltas: true, isMomentum: false))
        let line = try XCTUnwrap(STLMetalCanvasView.scrollZoomFactor(deltaX: 0, deltaY: 10, hasPreciseDeltas: false, isMomentum: false))
        XCTAssertEqual(precise, Float(exp(0.08)), accuracy: 1e-5)
        XCTAssertEqual(line, Float(exp(0.8)), accuracy: 1e-5)

        let invertedIn = try XCTUnwrap(STLMetalCanvasView.scrollZoomFactor(
            deltaX: 0, deltaY: -10, hasPreciseDeltas: true, isMomentum: false, isDirectionInverted: true
        ))
        let invertedOut = try XCTUnwrap(STLMetalCanvasView.scrollZoomFactor(
            deltaX: 0, deltaY: 10, hasPreciseDeltas: true, isMomentum: false, isDirectionInverted: true
        ))
        XCTAssertEqual(invertedIn, Float(exp(0.08)), accuracy: 1e-5)
        XCTAssertEqual(invertedOut, Float(exp(-0.08)), accuracy: 1e-5)

        XCTAssertEqual(
            try XCTUnwrap(STLMetalCanvasView.scrollZoomFactor(deltaX: 0, deltaY: 10_000, hasPreciseDeltas: false, isMomentum: false)),
            Float(exp(2.0)), accuracy: 1e-4
        )
        XCTAssertEqual(
            try XCTUnwrap(STLMetalCanvasView.scrollZoomFactor(deltaX: 0, deltaY: -10_000, hasPreciseDeltas: false, isMomentum: false)),
            Float(exp(-2.0)), accuracy: 1e-5
        )

        // Magnify zoom mapping and ±2 clamp.
        XCTAssertNil(STLMetalCanvasView.magnifyZoomFactor(magnification: 0))
        XCTAssertNil(STLMetalCanvasView.magnifyZoomFactor(magnification: .infinity))
        XCTAssertEqual(try XCTUnwrap(STLMetalCanvasView.magnifyZoomFactor(magnification: 0.5)), Float(exp(0.5)), accuracy: 1e-5)
        XCTAssertEqual(try XCTUnwrap(STLMetalCanvasView.magnifyZoomFactor(magnification: 9.0)), Float(exp(2.0)), accuracy: 1e-4)
        XCTAssertEqual(try XCTUnwrap(STLMetalCanvasView.magnifyZoomFactor(magnification: -9.0)), Float(exp(-2.0)), accuracy: 1e-5)
    }

    @MainActor
    func testCanvasPresentsTheUnavailableGPUFallback() async throws {
        let unavailable = try await presentedFailure(.metalUnavailable)
        let other = try await presentedFailure(.failed("Synthetic failure"))
        XCTAssertNotEqual(unavailable, other, "The message must describe its failure.")
    }

    /// The picture of a failed view, once its message is drawn.
    @MainActor
    private func presentedFailure(_ error: STLMetalError, line: UInt = #line) async throws -> [UInt8] {
        var failure: STLMetalError?
        let host = NSHostingView(rootView: STLMetalView(
            mesh: makeBoxMesh(min: SIMD3(-1, -1, -1), max: SIMD3(1, 1, 1)),
            appearance: .dark,
            pipelineProvider: { .failure(error) },
            onFailure: { failure = $0 }
        ))
        let window = NSWindow(contentRect: NSRect(x: -4000, y: -4000, width: 320, height: 240),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderBack(nil)
        defer {
            window.orderOut(nil)
            window.contentView = nil
        }
        var image = DecodedImage(width: 0, height: 0, rgba: [])
        var ink = 0
        let deadline = ContinuousClock.now + .seconds(5)
        while ink < 100, ContinuousClock.now < deadline {
            host.layoutSubtreeIfNeeded()
            // Skip the progress message shown first.
            if failure != nil {
                let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                host.cacheDisplay(in: host.bounds, to: bitmap)
                image = try decodePNG(XCTUnwrap(bitmap.representation(using: .png, properties: [:])))
                // Light text on the dark background.
                ink = (0..<image.width * image.height).count { luminance(image, x: $0 % image.width, y: $0 / image.width) > 130 }
            }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(failure, error, line: line)
        XCTAssertGreaterThanOrEqual(ink, 100, "The view shows no message.", line: line)
        return image.rgba
    }

    @MainActor
    func testLiveCanvasViewOnDemandConfigurationBufferReuseAndKeyboard() throws {
        let cube = makeBoxMesh(min: SIMD3(-1, -1, -1), max: SIMD3(1, 1, 1))
        try XCTSkipIf(MTLCreateSystemDefaultDevice() == nil, "Metal GPU unavailable on this host")
        let pipeline = try STLMetalPipeline.shared()
        let view = STLMetalCanvasView(frame: CGRect(x: 0, y: 0, width: 320, height: 240), pipeline: pipeline)
        XCTAssertTrue(view.isPaused)
        XCTAssertTrue(view.enableSetNeedsDisplay)
        XCTAssertFalse(view.presentsWithTransaction)
        XCTAssertEqual(view.colorPixelFormat, .bgra8Unorm_srgb)
        XCTAssertEqual(view.depthStencilPixelFormat, .depth32Float)
        XCTAssertEqual(view.colorspace?.name, CGColorSpace.sRGB)

        // Focus ring and VoiceOver accessibility controls.
        XCTAssertTrue(view.acceptsFirstResponder)
        XCTAssertEqual(view.focusRingMaskBounds, view.bounds.insetBy(dx: 2, dy: 2))
        XCTAssertTrue(view.isAccessibilityElement())
        let defaultValue = "100% zoom, yaw 37°, pitch 24°"
        XCTAssertEqual(view.accessibilityValue() as? String, defaultValue)

        let actions = try XCTUnwrap(view.accessibilityCustomActions())
        XCTAssertEqual(
            actions.map(\.name),
            ["Rotate left", "Rotate right", "Rotate up", "Rotate down", "Zoom in", "Zoom out", "Reset view"]
        )
        XCTAssertTrue(view.accessibilityPerformIncrement())
        XCTAssertEqual(view.accessibilityValue() as? String, "118% zoom, yaw 37°, pitch 24°")
        XCTAssertGreaterThan(view.camera.zoom, STLMetalCamera.defaultZoom)
        XCTAssertTrue(view.accessibilityPerformDecrement())
        XCTAssertEqual(view.camera.zoom, STLMetalCamera.defaultZoom, accuracy: 1e-5)

        let rotateLeft = try XCTUnwrap(actions.first { $0.name == "Rotate left" })
        let resetView = try XCTUnwrap(actions.first { $0.name == "Reset view" })
        XCTAssertTrue(rotateLeft.handler?() ?? false)
        XCTAssertNotEqual(view.camera.yaw, STLMetalCamera.defaultYaw)
        XCTAssertEqual(view.accessibilityValue() as? String, "100% zoom, yaw 47°, pitch 24°")
        XCTAssertTrue(resetView.handler?() ?? false)
        XCTAssertEqual(view.camera, .default)
        XCTAssertEqual(view.accessibilityValue() as? String, defaultValue)

        view.updateMesh(cube)
        let firstBuffer = try XCTUnwrap(view.vertexBuffer)
        let firstID = ObjectIdentifier(firstBuffer as AnyObject)
        XCTAssertEqual(view.uploadedVertexCount, 36)
        XCTAssertEqual(view.uploadState, .ready)

        // Updating camera, appearance or re-passing same COW mesh reuses the GPU buffer.
        view.updateAppearance(.dark)
        view.updateCamera(STLMetalCamera(yaw: 1.1, pitch: 0.2, zoom: 1.5))
        view.updateMesh(cube)
        XCTAssertEqual(ObjectIdentifier(try XCTUnwrap(view.vertexBuffer) as AnyObject), firstID)

        // Keyboard orbit, zoom, reset and modifier pass-through.
        var lastReported: STLMetalCamera?
        view.onCameraChange = { lastReported = $0 }
        XCTAssertTrue(view.handleKeyAction(specialKey: .leftArrow, characters: nil, modifiers: []))
        XCTAssertEqual(lastReported, view.camera)
        XCTAssertEqual(view.accessibilityValue() as? String, "150% zoom, yaw 73°, pitch 11°")
        XCTAssertTrue(view.handleKeyAction(specialKey: .upArrow, characters: nil, modifiers: []))
        XCTAssertEqual(view.accessibilityValue() as? String, "150% zoom, yaw 73°, pitch 1°")
        let zoomBefore = view.camera.zoom
        XCTAssertTrue(view.handleKeyAction(specialKey: nil, characters: "+", modifiers: []))
        XCTAssertGreaterThan(view.camera.zoom, zoomBefore)
        XCTAssertTrue(view.handleKeyAction(specialKey: nil, characters: "r", modifiers: []))
        XCTAssertEqual(view.camera, .default)
        XCTAssertEqual(view.accessibilityValue() as? String, defaultValue)
        XCTAssertFalse(view.handleKeyAction(specialKey: nil, characters: "r", modifiers: [.command]))

        // Scroll bubbling for horizontal, momentum, and clamped zoom limits.
        XCTAssertFalse(view.handleScrollZoom(deltaX: 12, deltaY: 0, hasPreciseDeltas: true, isMomentum: false))
        XCTAssertFalse(view.handleScrollZoom(deltaX: 12, deltaY: 4, hasPreciseDeltas: true, isMomentum: false))
        XCTAssertFalse(view.handleScrollZoom(deltaX: 0, deltaY: 12, hasPreciseDeltas: true, isMomentum: true))
        XCTAssertTrue(view.handleScrollZoom(deltaX: 0, deltaY: 12, hasPreciseDeltas: true, isMomentum: false))
        XCTAssertGreaterThan(view.camera.zoom, STLMetalCamera.defaultZoom)

        view.updateCamera(STLMetalCamera(zoom: STLMetalCamera.maxZoom))
        XCTAssertFalse(view.handleScrollZoom(deltaX: 0, deltaY: 10, hasPreciseDeltas: false, isMomentum: false))
        XCTAssertTrue(view.handleScrollZoom(deltaX: 0, deltaY: -10, hasPreciseDeltas: false, isMomentum: false))

        view.updateCamera(STLMetalCamera(zoom: STLMetalCamera.minZoom))
        XCTAssertFalse(view.handleScrollZoom(deltaX: 0, deltaY: -10, hasPreciseDeltas: false, isMomentum: false))
        XCTAssertTrue(view.handleScrollZoom(deltaX: 0, deltaY: 10, hasPreciseDeltas: false, isMomentum: false))

        view.releaseResources()
        XCTAssertNil(view.vertexBuffer)
    }

    @MainActor
    func testOrbitAnnouncesFinalOrientationOnceOnMouseUp() throws {
        try XCTSkipIf(MTLCreateSystemDefaultDevice() == nil, "Metal GPU unavailable on this host")
        var announced: [String?] = []
        let view = try STLMetalCanvasView(
            frame: CGRect(x: 0, y: 0, width: 320, height: 240),
            pipeline: STLMetalPipeline.shared(),
            postAccessibilityValueChanged: { announced.append($0.accessibilityValue() as? String) }
        )
        func mouse(_ type: NSEvent.EventType, x: CGFloat, y: CGFloat, clicks: Int = 1) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(
                with: type, location: CGPoint(x: x, y: y), modifierFlags: [], timestamp: 0,
                windowNumber: 0, context: nil, eventNumber: 0, clickCount: clicks, pressure: 1
            ))
        }

        let down = try mouse(.leftMouseDown, x: 50, y: 50)
        let origin = try mouse(.leftMouseDragged, x: 50, y: 50)
        let destination = try mouse(.leftMouseDragged, x: 80, y: 70)
        let releaseAtOrigin = try mouse(.leftMouseUp, x: 50, y: 50)
        let up = try mouse(.leftMouseUp, x: 80, y: 70)
        view.mouseDown(with: down)
        view.mouseDragged(with: try mouse(.leftMouseDragged, x: 60, y: 65))
        view.mouseDragged(with: destination)
        XCTAssertTrue(announced.isEmpty)
        let finalValue = try XCTUnwrap(view.accessibilityValue() as? String)
        XCTAssertNotEqual(view.camera, .default)
        view.mouseUp(with: up)
        XCTAssertEqual(announced, [finalValue])

        // A click, a stationary drag and a return to the starting angle stay silent.
        view.mouseUp(with: up)
        view.mouseDown(with: down)
        view.mouseUp(with: releaseAtOrigin)
        view.mouseDown(with: down)
        view.mouseDragged(with: origin)
        view.mouseUp(with: releaseAtOrigin)
        view.mouseDown(with: down)
        view.mouseDragged(with: destination)
        view.mouseDragged(with: origin)
        view.mouseUp(with: releaseAtOrigin)
        XCTAssertEqual(view.accessibilityValue() as? String, finalValue)
        XCTAssertEqual(announced, [finalValue])

        // Reset still announces immediately, without a duplicate on release.
        view.mouseDown(with: try mouse(.leftMouseDown, x: 80, y: 70, clicks: 2))
        XCTAssertEqual(view.camera, .default)
        XCTAssertEqual(announced, [finalValue, view.accessibilityValue() as? String])
        view.mouseUp(with: up)
        XCTAssertEqual(announced.count, 2)

        // The new zoom and orientation were already announced by the accessible action.
        view.mouseDown(with: down)
        view.mouseDragged(with: destination)
        XCTAssertTrue(view.accessibilityPerformIncrement())
        XCTAssertEqual(announced.count, 3)
        view.mouseUp(with: up)
        XCTAssertEqual(announced.count, 3)
    }

    @MainActor
    func testLiveCanvasAsyncUploadLifecycleAndStaleUploadDiscard() async throws {
        try XCTSkipIf(MTLCreateSystemDefaultDevice() == nil, "Metal GPU unavailable on this host")
        let pipeline = try STLMetalPipeline.shared()
        let cube = makeBoxMesh(min: SIMD3(-1, -1, -1), max: SIMD3(1, 1, 1))
        let large = STLMesh(format: .binary, vertices: Array(repeating: cube.vertices[0], count: 100_002), bounds: cube.bounds)

        // Positive case: real async upload transitions uploading -> ready and publishes the large buffer.
        let view = STLMetalCanvasView(frame: CGRect(x: 0, y: 0, width: 320, height: 240), pipeline: pipeline)
        var transitions: [STLMetalCanvasView.UploadState] = []
        view.onUploadStateChange = { transitions.append($0) }

        view.updateMesh(large)
        XCTAssertEqual(view.uploadState, .uploading)
        XCTAssertEqual(view.accessibilityValue() as? String, "Loading 3D model")
        XCTAssertNil(view.vertexBuffer)
        XCTAssertEqual(view.uploadedVertexCount, 0)

        let uploadTask = try XCTUnwrap(view.uploadTask)
        await uploadTask.value
        XCTAssertEqual(view.uploadState, .ready)
        XCTAssertEqual(view.uploadedVertexCount, 100_002)
        XCTAssertNotNil(view.vertexBuffer)
        XCTAssertEqual(transitions, [.uploading, .ready])
        view.releaseResources()

        // Stale upload returning a buffer after switching to cube must not overwrite cube.
        let successGate = RenderGate()
        addTeardownBlock { await successGate.release() }
        let successView = STLMetalCanvasView(frame: CGRect(x: 0, y: 0, width: 320, height: 240), pipeline: pipeline) { pipeline, mesh in
            await successGate.enterAndWait()
            return try pipeline.makeVertexBuffer(for: mesh).buffer
        }
        successView.updateMesh(large)
        let staleSuccessTask = try XCTUnwrap(successView.uploadTask)
        try await Self.requireSignal(successGate.entered)
        XCTAssertEqual(successView.uploadState, .uploading)
        XCTAssertNil(successView.vertexBuffer)

        successView.updateMesh(cube)
        let cubeBufferID = ObjectIdentifier(try XCTUnwrap(successView.vertexBuffer) as AnyObject)
        XCTAssertEqual(successView.uploadState, .ready)
        XCTAssertEqual(successView.uploadedVertexCount, 36)

        await successGate.release()
        await staleSuccessTask.value
        XCTAssertEqual(successView.uploadState, .ready)
        XCTAssertEqual(successView.uploadedVertexCount, 36)
        XCTAssertEqual(ObjectIdentifier(try XCTUnwrap(successView.vertexBuffer) as AnyObject), cubeBufferID)
        successView.releaseResources()

        // Stale upload failing with a non-cancellation error after switching to cube must not clobber cube.
        let errorGate = RenderGate()
        addTeardownBlock { await errorGate.release() }
        let errorView = STLMetalCanvasView(frame: CGRect(x: 0, y: 0, width: 320, height: 240), pipeline: pipeline) { _, _ in
            await errorGate.enterAndWait()
            throw STLMetalError.failed("stale upload failed")
        }
        errorView.updateMesh(large)
        let staleErrorTask = try XCTUnwrap(errorView.uploadTask)
        try await Self.requireSignal(errorGate.entered)

        errorView.updateMesh(cube)
        let errorViewCubeID = ObjectIdentifier(try XCTUnwrap(errorView.vertexBuffer) as AnyObject)
        await errorGate.release()
        await staleErrorTask.value
        XCTAssertEqual(errorView.uploadState, .ready)
        XCTAssertEqual(errorView.uploadedVertexCount, 36)
        XCTAssertEqual(ObjectIdentifier(try XCTUnwrap(errorView.vertexBuffer) as AnyObject), errorViewCubeID)
        errorView.releaseResources()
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

    func testDecodeOpaqueRedPixel() throws {
        let png = try XCTUnwrap(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGP4z8AAAAMBAQDJ/pLvAAAAAElFTkSuQmCC"))
        XCTAssertEqual(try decodePNG(png).rgba, [255, 0, 0, 255])
    }

    private func decodePNG(_ data: Data) throws -> DecodedImage {
        XCTAssertGreaterThan(data.count, 8)
        XCTAssertEqual(Array(data.prefix(4)), [0x89, 0x50, 0x4E, 0x47])
        let source = try XCTUnwrap(CGImageSourceCreateWithData(data as CFData, nil))
        let cgImage = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
        let w = cgImage.width, h = cgImage.height
        var rgba = [UInt8](repeating: 0, count: w * h * 4)
        let cs = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        try rgba.withUnsafeMutableBytes { bytes in
            let ctx = try XCTUnwrap(CGContext(
                data: bytes.baseAddress,
                width: w,
                height: h,
                bitsPerComponent: 8,
                bytesPerRow: w * 4,
                space: cs,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ))
            ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: w, height: h))
        }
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
        luminance(img, x: img.width / 2, y: img.height / 2)
    }

    private func luminance(_ img: DecodedImage, x: Int, y: Int) -> Double {
        let i = (y * img.width + x) * 4
        return 0.2126 * Double(img.rgba[i]) + 0.7152 * Double(img.rgba[i + 1]) + 0.0722 * Double(img.rgba[i + 2])
    }

    private func cornerPixel(_ img: DecodedImage) -> (r: UInt8, g: UInt8, b: UInt8, a: UInt8) {
        (img.rgba[0], img.rgba[1], img.rgba[2], img.rgba[3])
    }

    private func centerPixel(_ img: DecodedImage) -> (r: UInt8, g: UInt8, b: UInt8, a: UInt8) {
        let i = ((img.height / 2) * img.width + (img.width / 2)) * 4
        return (img.rgba[i], img.rgba[i + 1], img.rgba[i + 2], img.rgba[i + 3])
    }

    private func waitUntilQueuedCount(_ expected: Int, on renderer: STLMetalOffscreenRenderer) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while await renderer.queuedRenderCount != expected {
            if ContinuousClock.now >= deadline {
                XCTFail("Timed out waiting for \(expected) queued offscreen renders")
                throw CancellationError()
            }
            try await Task.sleep(for: .milliseconds(2))
        }
    }

    private static func requireSignal(_ signal: XCTestExpectation, line: UInt = #line) async throws {
        guard await XCTWaiter.fulfillment(of: [signal], timeout: 5) == .completed else {
            XCTFail("Timed out: \(signal.expectationDescription)", line: line)
            throw CancellationError()
        }
    }

    private actor RenderGate {
        nonisolated let entered = XCTestExpectation(description: "Expected render or upload gate entry")
        private var started = false
        private var released = false
        private var releaseWaiters: [CheckedContinuation<Void, Never>] = []

        func enterAndWait() async {
            if !started {
                started = true
                entered.fulfill()
            }
            if !released {
                await withCheckedContinuation { releaseWaiters.append($0) }
            }
        }

        func release() {
            released = true
            for waiter in releaseWaiters { waiter.resume() }
            releaseWaiters.removeAll()
        }
    }
}
