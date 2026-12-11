#if canImport(AVFoundation)
import AudioToolbox
import AVFoundation
import CoreMedia
import CoreVideo
@testable import OverlayCore
import XCTest

final class TimelineVideoWriterTests: XCTestCase {
    func testTimelinePreviewKeepsEmptyEditsBlackAfterTrimmingAndRepeatingAClip() throws {
        let source = temporaryMovieURL("timeline-empty-edits")
        defer { Self.removeTemporaryFile(source) }
        try makeTinySourceVideo(at: source, frameCount: 6, framesPerSecond: 8,
                                leadingEmptyFrames: 2) { _ in (255, 255, 255) }
        let clips = [
            TimelineClip(id: "first", assetID: "v", timelineStart: 0, duration: 1),
            TimelineClip(id: "trim", assetID: "v", timelineStart: 1, duration: 0.75, sourceIn: 0.125)
        ]
        let project = TimelineProject(outputWidth: 64, outputHeight: 64, framesPerSecond: 8, distanceUnit: .kilometers,
            assets: [MediaAsset(id: "v", kind: .video, url: source, displayName: "Video", duration: 1)],
            tracks: [TimelineTrack(id: "video", kind: .video, name: "Video", clips: clips)])
        let built = try TimelineVideoCompositionBuilder.make(project: project, videoClips: clips, requiredEnd: 1.75)
        XCTAssertEqual(built.videoRanges.map { $0.start.seconds }, [0.25, 1.125])
        let generator = AVAssetImageGenerator(asset: built.composition)
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        generator.videoComposition = built.videoComposition
        for time in [CMTime.zero, CMTime(value: 1, timescale: 1)] {
            _ = try generator.copyCGImage(at: time, actualTime: nil)
        }
        let reader = try AVAssetReader(asset: built.composition)
        let output = AVAssetReaderVideoCompositionOutput(videoTracks: built.composition.tracks(withMediaType: .video),
            videoSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
        output.videoComposition = built.videoComposition
        reader.add(output)
        XCTAssertTrue(reader.startReading())
        var sampleTimes: [Double] = []
        while let sample = output.copyNextSampleBuffer() {
            let buffer = try XCTUnwrap(CMSampleBufferGetImageBuffer(sample))
            CVPixelBufferLockBaseAddress(buffer, .readOnly)
            defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
            let data = try XCTUnwrap(CVPixelBufferGetBaseAddress(buffer)).assumingMemoryBound(to: UInt8.self)
            let time = CMSampleBufferGetPresentationTimeStamp(sample).seconds
            let hasVideo = (0.25..<1).contains(time) || (1.125..<1.75).contains(time)
            XCTAssertEqual(Int(data[32 * CVPixelBufferGetBytesPerRow(buffer) + 32 * 4]),
                           hasVideo ? 255 : 0, accuracy: 5, "time=\(time)")
            sampleTimes.append(time)
        }
        XCTAssertEqual(reader.status, .completed, "\(String(describing: reader.error))")
        // AVFoundation can represent a black interval with a single held sample.
        for boundary in [0.0, 0.25, 1.0, 1.125] { XCTAssertTrue(sampleTimes.contains(boundary)) }
    }

    func testSingleAssetPreviewPreservesEmptyEditSegmentsWithoutApplyingLUTToBlack() throws {
        let source = temporaryMovieURL("preview-empty-edits")
        defer { Self.removeTemporaryFile(source) }
        try makeTinySourceVideo(at: source, frameCount: 8, framesPerSecond: 8, includeAudio: true) { _ in (0, 0, 255) }
        let sourceAsset = AVURLAsset(url: source)
        let sourceTrack = try XCTUnwrap(sourceAsset.tracks(withMediaType: .video).first)
        defer { withExtendedLifetime(sourceAsset) {} }
        let composition = AVMutableComposition()
        let track = try XCTUnwrap(composition.addMutableTrack(withMediaType: .video,
            preferredTrackID: kCMPersistentTrackID_Invalid))
        let sourceRange = CMTimeRange(start: .zero, duration: CMTime(value: 1, timescale: 4))
        try track.insertTimeRange(sourceRange, of: sourceTrack, at: CMTime(value: 1, timescale: 4))
        try track.insertTimeRange(sourceRange, of: sourceTrack, at: CMTime(value: 3, timescale: 4))
        let sourceAudio = try XCTUnwrap(sourceAsset.tracks(withMediaType: .audio).first)
        let audioTrack = try XCTUnwrap(composition.addMutableTrack(withMediaType: .audio,
            preferredTrackID: kCMPersistentTrackID_Invalid))
        try audioTrack.insertTimeRange(sourceRange, of: sourceAudio, at: CMTime(value: 1, timescale: 1))
        let red = ClipLUT(lut: try CubeLUT(text: "LUT_3D_SIZE 2\n" +
            Array(repeating: "1 0 0", count: 8).joined(separator: "\n"), name: "Red"))
        let videoComposition = TimelineVideoCompositionBuilder.makeSingleAssetVideoComposition(
            asset: composition, trackID: track.trackID,
            timeRange: CMTimeRange(start: .zero, duration: composition.duration),
            transform: .identity, renderSize: CGSize(width: 64, height: 64),
            sourceInfo: nil, settings: nil, lut: red)
        let reader = try AVAssetReader(asset: composition)
        let output = AVAssetReaderVideoCompositionOutput(videoTracks: [track], videoSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
        ])
        output.videoComposition = videoComposition
        reader.add(output)
        XCTAssertTrue(reader.startReading())
        var frameTimes: [Double] = []
        while let sample = output.copyNextSampleBuffer() {
            let buffer = try XCTUnwrap(CMSampleBufferGetImageBuffer(sample))
            CVPixelBufferLockBaseAddress(buffer, .readOnly)
            defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
            let data = try XCTUnwrap(CVPixelBufferGetBaseAddress(buffer)).assumingMemoryBound(to: UInt8.self)
            let offset = 32 * CVPixelBufferGetBytesPerRow(buffer) + 32 * 4
            let time = CMSampleBufferGetPresentationTimeStamp(sample).seconds
            let hasVideo = (0.25..<0.5).contains(time) || (0.75..<1).contains(time)
            XCTAssertEqual(Int(data[offset + 2]), hasVideo ? 255 : 0, accuracy: 5, "time=\(time)")
            XCTAssertLessThan(data[offset], 5)
            XCTAssertLessThan(data[offset + 1], 5)
            XCTAssertEqual(data[offset + 3], 255)
            frameTimes.append(time)
        }
        XCTAssertEqual(reader.status, .completed, "\(String(describing: reader.error))")
        XCTAssertTrue(frameTimes.contains { (0..<0.25).contains($0) })
        XCTAssertTrue(frameTimes.contains { (0.25..<0.5).contains($0) })
        XCTAssertTrue(frameTimes.contains { (0.5..<0.75).contains($0) })
        XCTAssertTrue(frameTimes.contains { (0.75..<1).contains($0) })
        XCTAssertTrue(frameTimes.contains { (1..<1.25).contains($0) })
    }

    func testMultiOverlayWriterRejectsEncoderFrameRateOverflowBeforeExport() {
        let output = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mov")
        defer { try? FileManager.default.removeItem(at: output) }
        let asset = MediaAsset(id: "fit", kind: .activity, url: URL(fileURLWithPath: "/unused.fit"),
                               displayName: "Activity", duration: 1)
        let project = TimelineProject(outputWidth: 2, outputHeight: 2, framesPerSecond: 30,
            distanceUnit: .kilometers, assets: [asset], tracks: (0...1).map { index in
                TimelineTrack(id: "track\(index)", kind: .overlay, name: "Overlay", clips: [
                    TimelineClip(id: "clip\(index)", assetID: asset.id, timelineStart: 0, duration: 1)
                ])
            })
        let writer = TimelineVideoWriter(outputURL: output, project: project,
            telemetrySeriesByAssetID: [asset.id: TelemetrySeries(samples: [.init(elapsed: 0)])],
            config: TimelineVideoWriterConfig(width: 2, height: 2, framesPerSecond: Double(Int.max),
                duration: Double.leastNormalMagnitude, codec: .proRes4444))
        XCTAssertThrowsError(try writer.write()) { error in
            guard case OverlayVideoError.invalidConfiguration = error else { return XCTFail("Unexpected error: \(error)") }
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: output.path))
    }

    func testLUTPreviewAndEncodedExportRespectClipBoundariesAndBlackGaps() async throws {
        let source = temporaryMovieURL("lut-source")
        let output = temporaryMovieURL("lut-output")
        defer { Self.removeTemporaryFile(source); Self.removeTemporaryFile(output) }
        try makeTinySourceVideo(at: source, width: 64, height: 32) { _ in (0, 0, 255) }
        let red = ClipLUT(lut: try CubeLUT(text: "LUT_3D_SIZE 2\n" + Array(repeating: "1 0 0", count: 8).joined(separator: "\n"), name: "Red"))
        let project = TimelineProject(outputWidth: 64, outputHeight: 64, framesPerSecond: 2, distanceUnit: .kilometers,
            assets: [MediaAsset(id: "video", kind: .video, url: source, displayName: "source", duration: 1),
                     MediaAsset(id: "activity", kind: .activity, url: URL(fileURLWithPath: "/tmp/lut-test.fit"), displayName: "Activity", duration: 2)],
            tracks: [TimelineTrack(id: "v", kind: .video, name: "V", clips: [
                TimelineClip(id: "red", assetID: "video", timelineStart: 0, duration: 0.5, lut: red),
                TimelineClip(id: "original", assetID: "video", timelineStart: 0.5, duration: 0.5),
                TimelineClip(id: "bypass", assetID: "video", timelineStart: 1.5, duration: 0.5, lut: ClipLUT(lut: red.lut, intensity: 0))
            ]), TimelineTrack(id: "o", kind: .overlay, name: "O", clips: [
                TimelineClip(id: "overlay", assetID: "activity", timelineStart: 0, duration: 2, layout: OverlayLayout(elements: []))
            ])])
        let clips = try project.validatedVideoClipsForExport(timelineStart: 0, duration: 2)
        let built = try TimelineVideoCompositionBuilder.make(project: project, videoClips: clips, requiredEnd: 2)
        let reader = try AVAssetReader(asset: built.composition)
        let preview = AVAssetReaderVideoCompositionOutput(videoTracks: built.composition.tracks(withMediaType: .video),
            videoSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
        preview.videoComposition = built.videoComposition
        reader.add(preview)
        XCTAssertTrue(reader.startReading())
        var previewPixels = [(Double, Double, Double)]()
        while let sample = preview.copyNextSampleBuffer() {
            let buffer = try XCTUnwrap(CMSampleBufferGetImageBuffer(sample))
            CVPixelBufferLockBaseAddress(buffer, .readOnly)
            let bytes = try XCTUnwrap(CVPixelBufferGetBaseAddress(buffer)).assumingMemoryBound(to: UInt8.self)
            let offset = 32 * CVPixelBufferGetBytesPerRow(buffer) + 32 * 4
            previewPixels.append((Double(bytes[offset + 2]), Double(bytes[offset + 1]), Double(bytes[offset])))
            // Letterbox stays black even when the LUT turns every source pixel red.
            XCTAssertLessThan(bytes[2], 10)
            CVPixelBufferUnlockBaseAddress(buffer, .readOnly)
        }
        XCTAssertEqual(reader.status, .completed, "\(String(describing: reader.error))")
        XCTAssertEqual(previewPixels.count, 4)
        var videoOnlyProject = project
        videoOnlyProject.tracks.removeAll { $0.kind == .overlay }
        videoOnlyProject.assets.removeAll { $0.kind == .activity }
        XCTAssertEqual(videoOnlyProject.firstExportValidationIssue(mode: .overlay, timelineStart: 0, duration: 2, availableTelemetryAssetIDs: []), .missingOverlayClip)
        let writer = TimelineVideoWriter(outputURL: output, project: videoOnlyProject, telemetrySeriesByAssetID: [:],
            config: TimelineVideoWriterConfig(width: 64, height: 64, framesPerSecond: 2, duration: 2, averageBitRate: 400_000, codec: .h264))
        try writer.write()
        for index in 0..<4 {
            let exported = try await frameRGB(from: output, at: Double(index) / 2, x: 32, y: 32)
            let expected: (Double, Double, Double) = index == 0 ? (255, 0, 0) : index == 2 ? (0, 0, 0) : (0, 0, 255)
            XCTAssertEqual(exported.red, expected.0, accuracy: 32)
            XCTAssertEqual(exported.green, expected.1, accuracy: 32)
            XCTAssertEqual(exported.blue, expected.2, accuracy: 32)
            if previewPixels.indices.contains(index) {
                XCTAssertEqual(previewPixels[index].0, exported.red, accuracy: 32)
                XCTAssertEqual(previewPixels[index].1, exported.green, accuracy: 32)
                XCTAssertEqual(previewPixels[index].2, exported.blue, accuracy: 32)
            }
        }
        let border = try await frameRGB(from: output, at: 0, x: 0, y: 0)
        XCTAssertLessThan(border.red, 10)
    }

    func testOverlayTimeIndexPreservesTrackOrderOverlapsBoundariesAndExportOffset() {
        let project = TimelineProject(
            outputWidth: 64,
            outputHeight: 64,
            framesPerSecond: 30,
            distanceUnit: .kilometers,
            tracks: [
                TimelineTrack(id: "bottom", kind: .overlay, name: "O1", clips: [
                    TimelineClip(id: "bottom-base", assetID: "base", timelineStart: 10, duration: 4),
                    TimelineClip(id: "bottom-last", assetID: "last", timelineStart: 11, duration: 2),
                    TimelineClip(id: "bottom-disabled", assetID: "disabled", timelineStart: 10, duration: 4, isEnabled: false)
                ]),
                TimelineTrack(id: "disabled-track", kind: .overlay, name: "O2", isEnabled: false, clips: [
                    TimelineClip(id: "hidden", assetID: "hidden", timelineStart: 10, duration: 4)
                ]),
                TimelineTrack(id: "top", kind: .overlay, name: "O3", clips: [
                    TimelineClip(id: "top", assetID: "top", timelineStart: 10.5, duration: 2)
                ])
            ]
        )
        let index = TimelineOverlayTimeIndex(project: project)

        XCTAssertEqual(index.activeClipIDs(atTimelineTime: 10), ["bottom-base"])
        XCTAssertEqual(index.activeClipIDs(atTimelineTime: 10.5), ["bottom-base", "top"])
        XCTAssertEqual(index.activeClipIDs(atTimelineTime: 11), ["bottom-last", "top"])
        XCTAssertEqual(index.activeClipIDs(atTimelineTime: 12.5), ["bottom-last"])
        XCTAssertEqual(index.activeClipIDs(atTimelineTime: 13), ["bottom-base"])
        XCTAssertEqual(index.activeClipIDs(atTimelineTime: 14), [])

        // Export can start at a nonzero timeline position; a backward query also resets safely.
        XCTAssertEqual(index.activeClipIDs(atTimelineTime: 10), ["bottom-base"])
    }

    func testOverlayTimeIndexOnlyProcessesTimelineEdgesWhileFramesAdvance() {
        let project = TimelineProject(
            outputWidth: 64,
            outputHeight: 64,
            framesPerSecond: 30,
            distanceUnit: .kilometers,
            tracks: [
                TimelineTrack(id: "overlay", kind: .overlay, name: "O1", clips: [
                    TimelineClip(id: "base", assetID: "base", timelineStart: 10, duration: 4),
                    TimelineClip(id: "winner", assetID: "winner", timelineStart: 11, duration: 2),
                    TimelineClip(id: "disabled", assetID: "disabled", timelineStart: 10, duration: 4, isEnabled: false)
                ]),
                TimelineTrack(id: "top", kind: .overlay, name: "O2", clips: [
                    TimelineClip(id: "top", assetID: "top", timelineStart: 10.5, duration: 2)
                ])
            ]
        )
        let index = TimelineOverlayTimeIndex(project: project)

        for frame in 0..<400 {
            _ = index.activeClipIDs(atTimelineTime: 10 + Double(frame) / 100)
        }

        // 400 frame lookups cross five enabled clip edges; no clip list is rescanned per frame.
        XCTAssertEqual(index.processedEventCount, 5)
    }

    func testSingleSourceTimelineOutputMatchesCompositedWriter() async throws {
        let sourceURL = temporaryMovieURL("timeline-source")
        let compositedURL = temporaryMovieURL("timeline-composited-output")
        let timelineURL = temporaryMovieURL("timeline-output")
        defer {
            Self.removeTemporaryFile(sourceURL)
            Self.removeTemporaryFile(compositedURL)
            Self.removeTemporaryFile(timelineURL)
        }

        try makeTinySourceVideo(at: sourceURL) { _ in (0, 0, 0) }

        var element = OverlayElement.defaultElement(kind: .pace)
        element.frame = OverlayComponentFrame(x: 0.25, y: 0.4, scale: 1.6)
        element.customization.showsPanel = false
        element.customization.valueColor = OverlayColor(red: 1, green: 1, blue: 1)
        element.customization.labelColor = OverlayColor(red: 1, green: 1, blue: 1)
        let layout = OverlayLayout(elements: [element])
        let series = TelemetrySeries(samples: [
            TelemetrySample(elapsed: 0, distanceMeters: 0, speedMetersPerSecond: 3),
            TelemetrySample(elapsed: 1, distanceMeters: 3, speedMetersPerSecond: 3)
        ])

        let compositedWriter = CompositedVideoWriter(
            outputURL: compositedURL,
            sourceVideoURL: sourceURL,
            series: series,
            config: CompositedVideoWriterConfig(
                width: 128,
                height: 128,
                framesPerSecond: 2,
                duration: 0.5,
                averageBitRate: 400_000,
                codec: .h264,
                overlayLayout: layout
            )
        )
        let project = TimelineProject.migratingSingleSource(
            outputWidth: 128,
            outputHeight: 128,
            framesPerSecond: 2,
            distanceUnit: .kilometers,
            videoAsset: MediaAsset(
                id: "video",
                kind: .video,
                url: sourceURL,
                displayName: sourceURL.lastPathComponent,
                duration: 1,
                width: 64,
                height: 64,
                framesPerSecond: 2
            ),
            activityAsset: MediaAsset(
                id: "activity",
                kind: .activity,
                url: URL(fileURLWithPath: "/tmp/activity.fit"),
                displayName: "activity.fit",
                duration: 1
            ),
            sync: .identity,
            layout: layout
        )
        let timelineWriter = TimelineVideoWriter(
            outputURL: timelineURL,
            project: project,
            telemetrySeriesByAssetID: ["activity": series],
            config: TimelineVideoWriterConfig(
                width: 128,
                height: 128,
                framesPerSecond: 2,
                duration: 0.5,
                averageBitRate: 400_000,
                codec: .h264
            )
        )

        do {
            try compositedWriter.write()
            try timelineWriter.write()
        } catch let error as OverlayVideoError where error.isUnavailableTimelineTestEncoder {
            throw XCTSkip("Timeline video test encoder is unavailable on this Mac: \(error.description)")
        }

        let compositedLuma = try await firstFrameLuma(from: compositedURL)
        let timelineLuma = try await firstFrameLuma(from: timelineURL)
        XCTAssertEqual(timelineLuma.max, compositedLuma.max, accuracy: 4)
        XCTAssertEqual(timelineLuma.mean, compositedLuma.mean, accuracy: 2)
    }

    func testTimelineWriterRejectsMissingTelemetrySeries() {
        let project = TimelineProject.migratingSingleSource(
            outputWidth: 64,
            outputHeight: 64,
            framesPerSecond: 2,
            distanceUnit: .kilometers,
            videoAsset: MediaAsset(
                id: "video",
                kind: .video,
                url: temporaryMovieURL("missing-series-video"),
                displayName: "video.mov",
                duration: 1
            ),
            activityAsset: MediaAsset(
                id: "activity",
                kind: .activity,
                url: URL(fileURLWithPath: "/tmp/activity.fit"),
                displayName: "activity.fit",
                duration: 1
            ),
            sync: .identity,
            layout: .default
        )
        let writer = TimelineVideoWriter(
            outputURL: temporaryMovieURL("missing-series-output"),
            project: project,
            telemetrySeriesByAssetID: [:],
            config: TimelineVideoWriterConfig(width: 64, height: 64, framesPerSecond: 2, duration: 1, codec: .h264)
        )

        XCTAssertThrowsError(try writer.write()) { error in
            guard case OverlayVideoError.invalidConfiguration = error else {
                return XCTFail("Expected invalidConfiguration, got \(error)")
            }
        }
    }

    func testTimelineWriterRendersBlackCanvasAndOverlayWithoutVideo() async throws {
        let outputURL = temporaryMovieURL("timeline-no-video-output")
        defer { Self.removeTemporaryFile(outputURL) }

        var element = OverlayElement.defaultElement(kind: .pace)
        element.frame = OverlayComponentFrame(x: 0.25, y: 0.4, scale: 1.6)
        element.customization.showsPanel = false
        element.customization.valueColor = OverlayColor(red: 1, green: 1, blue: 1)
        element.customization.labelColor = OverlayColor(red: 1, green: 1, blue: 1)
        let series = TelemetrySeries(samples: [
            TelemetrySample(elapsed: 0, distanceMeters: 0, speedMetersPerSecond: 3),
            TelemetrySample(elapsed: 1, distanceMeters: 3, speedMetersPerSecond: 3)
        ])
        let activity = MediaAsset(
            id: "activity",
            kind: .activity,
            url: URL(fileURLWithPath: "/tmp/activity.fit"),
            displayName: "activity.fit",
            duration: 1
        )
        let project = TimelineProject(
            outputWidth: 128,
            outputHeight: 128,
            framesPerSecond: 2,
            distanceUnit: .kilometers,
            assets: [activity],
            tracks: [
                TimelineTrack(id: "overlay", kind: .overlay, name: "O1", clips: [
                    TimelineClip(
                        id: "activity-clip",
                        assetID: activity.id,
                        timelineStart: 1,
                        duration: 1,
                        layout: OverlayLayout(elements: [element])
                    )
                ])
            ]
        )
        let writer = TimelineVideoWriter(
            outputURL: outputURL,
            project: project,
            telemetrySeriesByAssetID: [activity.id: series],
            config: TimelineVideoWriterConfig(
                width: 128,
                height: 128,
                framesPerSecond: 2,
                duration: 2,
                averageBitRate: 400_000,
                codec: .h264
            )
        )

        do {
            try writer.write()
        } catch let error as OverlayVideoError where error.isUnavailableTimelineTestEncoder {
            throw XCTSkip("Timeline black-canvas test encoder is unavailable on this Mac: \(error.description)")
        }

        let emptyFrame = try await frameLuma(from: outputURL, at: 0.25)
        let overlayFrame = try await frameLuma(from: outputURL, at: 1.25)
        XCTAssertLessThan(emptyFrame.max, 20)
        XCTAssertGreaterThan(overlayFrame.max, 120)
        XCTAssertLessThan(overlayFrame.mean, 80)
    }

    func testTimelineWriterIgnoresOutOfRangeOverlayResourceFailures() throws {
        let outputURL = temporaryMovieURL("timeline-out-of-range-overlay-output")
        defer { Self.removeTemporaryFile(outputURL) }

        let validActivity = MediaAsset(
            id: "valid-activity",
            kind: .activity,
            url: URL(fileURLWithPath: "/tmp/valid-activity.fit"),
            displayName: "valid-activity.fit",
            duration: 1
        )
        let noTelemetryActivity = MediaAsset(
            id: "no-telemetry-activity",
            kind: .activity,
            url: URL(fileURLWithPath: "/tmp/no-telemetry-activity.fit"),
            displayName: "no-telemetry-activity.fit",
            duration: 1
        )
        let project = TimelineProject(
            outputWidth: 64,
            outputHeight: 64,
            framesPerSecond: 2,
            distanceUnit: .kilometers,
            assets: [validActivity, noTelemetryActivity],
            tracks: [
                TimelineTrack(id: "overlay", kind: .overlay, name: "O1", clips: [
                    TimelineClip(id: "missing-asset-before", assetID: "missing-asset", timelineStart: 0, duration: 1),
                    TimelineClip(id: "valid", assetID: validActivity.id, timelineStart: 1, duration: 1),
                    TimelineClip(id: "missing-telemetry-after", assetID: noTelemetryActivity.id, timelineStart: 2, duration: 1)
                ])
            ]
        )
        let writer = TimelineVideoWriter(
            outputURL: outputURL,
            project: project,
            telemetrySeriesByAssetID: [validActivity.id: syntheticSeries(duration: 1)],
            config: TimelineVideoWriterConfig(
                width: 64,
                height: 64,
                framesPerSecond: 2,
                timelineStart: 1,
                duration: 1,
                averageBitRate: 400_000,
                codec: .h264
            )
        )

        do {
            try writer.write()
        } catch let error as OverlayVideoError where error.isUnavailableTimelineTestEncoder {
            throw XCTSkip("Timeline out-of-range overlay test encoder is unavailable on this Mac: \(error.description)")
        }

        XCTAssertTrue(FileManager.default.fileExists(atPath: outputURL.path))
        XCTAssertGreaterThan(try outputFileSize(outputURL), 0)
    }

    func testTimelineWriterTreatsContainerTailBeyondVideoTrackAsBlackGap() async throws {
        let sourceURL = temporaryMovieURL("timeline-short-video-track-source")
        let outputURL = temporaryMovieURL("timeline-short-video-track-output")
        defer {
            Self.removeTemporaryFile(sourceURL)
            Self.removeTemporaryFile(outputURL)
        }

        try makeTinySourceVideo(at: sourceURL) { _ in (220, 20, 20) }
        let containerDuration = 1.02
        let activity = MediaAsset(
            id: "activity",
            kind: .activity,
            url: URL(fileURLWithPath: "/tmp/activity.fit"),
            displayName: "activity.fit",
            duration: 1.52
        )
        let project = TimelineProject(
            outputWidth: 64,
            outputHeight: 64,
            framesPerSecond: 2,
            distanceUnit: .kilometers,
            assets: [
                MediaAsset(
                    id: "video",
                    kind: .video,
                    url: sourceURL,
                    displayName: sourceURL.lastPathComponent,
                    duration: containerDuration,
                    width: 64,
                    height: 64,
                    framesPerSecond: 2
                ),
                activity
            ],
            tracks: [
                TimelineTrack(id: "video", kind: .video, name: "V1", clips: [
                    TimelineClip(
                        id: "video-clip",
                        assetID: "video",
                        timelineStart: 0.5,
                        duration: containerDuration
                    )
                ]),
                TimelineTrack(id: "overlay", kind: .overlay, name: "O1", clips: [
                    TimelineClip(
                        id: "overlay-clip",
                        assetID: activity.id,
                        timelineStart: 0,
                        duration: 1.52,
                        layout: OverlayLayout(elements: [])
                    )
                ])
            ]
        )
        var diagnostics: [VideoExportDiagnosticEvent] = []
        let writer = TimelineVideoWriter(
            outputURL: outputURL,
            project: project,
            telemetrySeriesByAssetID: [activity.id: syntheticSeries(duration: 1.52)],
            config: TimelineVideoWriterConfig(
                width: 64,
                height: 64,
                framesPerSecond: 2,
                duration: 1.52,
                averageBitRate: 400_000,
                codec: .h264,
                diagnosticsHandler: { diagnostics.append($0) }
            )
        )

        do {
            try writer.write()
        } catch let error as OverlayVideoError where error.isUnavailableTimelineTestEncoder {
            throw XCTSkip("Timeline source-tail test encoder is unavailable on this Mac: \(error.description)")
        }

        XCTAssertEqual(diagnostics.last?.stage, .exportCompleted)
        let videoInspectionBegin = try XCTUnwrap(diagnostics.first {
            $0.preparationStep == .inspectVideoSource && $0.phase == .begin
        })
        XCTAssertEqual(videoInspectionBegin.sourceIndex, 1)
        XCTAssertEqual(videoInspectionBegin.sourceCount, 1)
        XCTAssertEqual(videoInspectionBegin.timelineStartSeconds, 0.5)
        XCTAssertEqual(videoInspectionBegin.timelineDurationSeconds, containerDuration)
        let videoInspectionEnd = try XCTUnwrap(diagnostics.first {
            $0.preparationStep == .inspectVideoSource && $0.phase == .end
        })
        XCTAssertEqual(videoInspectionEnd.sourceVideoTrackCount, 1)
        XCTAssertGreaterThan(videoInspectionEnd.sourceFileSizeBytes ?? 0, 0)
        XCTAssertTrue(diagnostics.contains {
            $0.preparationStep == .inspectAudioSource
                && $0.phase == .end
                && $0.sourceAudioTrackCount == 0
        })
        XCTAssertTrue(FileManager.default.fileExists(atPath: outputURL.path))
        XCTAssertGreaterThan(try outputFileSize(outputURL), 0)
        let tailFrame = try await frameLuma(from: outputURL, at: 1.51)
        XCTAssertLessThan(tailFrame.max, 20)
    }

    func testTimelineWriterKeepsSparseVideoAtTimelinePosition() async throws {
        let sourceURL = temporaryMovieURL("timeline-sparse-source")
        let outputURL = temporaryMovieURL("timeline-sparse-output")
        defer {
            Self.removeTemporaryFile(sourceURL)
            Self.removeTemporaryFile(outputURL)
        }

        try makeTinySourceVideo(at: sourceURL, includeAudio: true, audioSampleByte: 64) { _ in (220, 20, 20) }
        let series = TelemetrySeries(samples: [
            TelemetrySample(elapsed: 0, distanceMeters: 0),
            TelemetrySample(elapsed: 3, distanceMeters: 9)
        ])
        let project = TimelineProject(
            outputWidth: 64,
            outputHeight: 64,
            framesPerSecond: 2,
            distanceUnit: .kilometers,
            assets: [
                MediaAsset(
                    id: "video",
                    kind: .video,
                    url: sourceURL,
                    displayName: sourceURL.lastPathComponent,
                    duration: 1,
                    width: 64,
                    height: 64,
                    framesPerSecond: 2
                ),
                MediaAsset(
                    id: "activity",
                    kind: .activity,
                    url: URL(fileURLWithPath: "/tmp/activity.fit"),
                    displayName: "activity.fit",
                    duration: 3
                )
            ],
            tracks: [
                TimelineTrack(id: "video-track", kind: .video, name: "V1", clips: [
                    TimelineClip(id: "video-clip", assetID: "video", timelineStart: 1, duration: 1)
                ]),
                TimelineTrack(id: "overlay-track", kind: .overlay, name: "O1", clips: [
                    TimelineClip(
                        id: "overlay-clip",
                        assetID: "activity",
                        timelineStart: 0,
                        duration: 3,
                        layout: OverlayLayout(elements: [])
                    )
                ])
            ]
        )
        let writer = TimelineVideoWriter(
            outputURL: outputURL,
            project: project,
            telemetrySeriesByAssetID: ["activity": series],
            config: TimelineVideoWriterConfig(
                width: 64,
                height: 64,
                framesPerSecond: 2,
                timelineStart: 0.5,
                duration: 2,
                averageBitRate: 400_000,
                codec: .h264
            )
        )

        do {
            try writer.write()
        } catch let error as OverlayVideoError where error.isUnavailableTimelineTestEncoder {
            throw XCTSkip("Timeline sparse-video test encoder is unavailable on this Mac: \(error.description)")
        }

        let beforeVideo = try await frameMeanRGB(from: outputURL, at: 0.25)
        let duringVideo = try await frameMeanRGB(from: outputURL, at: 0.75)
        let afterVideo = try await frameMeanRGB(from: outputURL, at: 1.75)
        XCTAssertLessThan(max(beforeVideo.red, beforeVideo.green, beforeVideo.blue), 20)
        XCTAssertGreaterThan(duringVideo.red, duringVideo.blue + 80)
        XCTAssertLessThan(max(afterVideo.red, afterVideo.green, afterVideo.blue), 20)
        let beforeAudio = try await audioMeanAbsoluteAmplitude(from: outputURL, at: 0.25)
        let duringAudio = try await audioMeanAbsoluteAmplitude(from: outputURL, at: 0.75)
        let afterAudio = try await audioMeanAbsoluteAmplitude(from: outputURL, at: 1.75)
        XCTAssertLessThan(beforeAudio, 100)
        XCTAssertGreaterThan(duringAudio, 1_000)
        XCTAssertLessThan(afterAudio, 100)
    }

    func testTimelineWriterLazilyMapsTrimmedSparseClipAndAudioAtExportOffset() async throws {
        let sourceURL = temporaryMovieURL("timeline-lazy-trimmed-sparse-source")
        let outputURL = temporaryMovieURL("timeline-lazy-trimmed-sparse-output")
        defer {
            Self.removeTemporaryFile(sourceURL)
            Self.removeTemporaryFile(outputURL)
        }

        try makeTinySourceVideo(
            at: sourceURL,
            frameCount: 6,
            framesPerSecond: 2,
            includeAudio: true,
            audioSampleByte: 64
        ) { frameIndex in
            switch frameIndex {
            case 0, 1: (220, 20, 20)
            case 2, 3: (20, 220, 20)
            default: (20, 40, 220)
            }
        }
        let series = TelemetrySeries(samples: [
            TelemetrySample(elapsed: 0, distanceMeters: 0),
            TelemetrySample(elapsed: 4, distanceMeters: 12)
        ])
        let project = TimelineProject(
            outputWidth: 64,
            outputHeight: 64,
            framesPerSecond: 2,
            distanceUnit: .kilometers,
            assets: [
                MediaAsset(
                    id: "video",
                    kind: .video,
                    url: sourceURL,
                    displayName: sourceURL.lastPathComponent,
                    duration: 3,
                    width: 64,
                    height: 64,
                    framesPerSecond: 2
                ),
                MediaAsset(
                    id: "activity",
                    kind: .activity,
                    url: URL(fileURLWithPath: "/tmp/activity.fit"),
                    displayName: "activity.fit",
                    duration: 4
                )
            ],
            tracks: [
                TimelineTrack(id: "video-track", kind: .video, name: "V1", clips: [
                    TimelineClip(
                        id: "trimmed-video-clip",
                        assetID: "video",
                        timelineStart: 2,
                        duration: 1,
                        sourceIn: 1
                    )
                ]),
                TimelineTrack(id: "overlay-track", kind: .overlay, name: "O1", clips: [
                    TimelineClip(
                        id: "overlay-clip",
                        assetID: "activity",
                        timelineStart: 0,
                        duration: 4,
                        layout: OverlayLayout(elements: [])
                    )
                ])
            ]
        )
        let writer = TimelineVideoWriter(
            outputURL: outputURL,
            project: project,
            telemetrySeriesByAssetID: ["activity": series],
            config: TimelineVideoWriterConfig(
                width: 64,
                height: 64,
                framesPerSecond: 2,
                timelineStart: 1,
                duration: 3,
                averageBitRate: 400_000,
                codec: .h264
            )
        )

        do {
            try writer.write()
        } catch let error as OverlayVideoError where error.isUnavailableTimelineTestEncoder {
            throw XCTSkip("Timeline lazy trimmed-sparse test encoder is unavailable on this Mac: \(error.description)")
        }

        let beforeVideo = try await frameMeanRGB(from: outputURL, at: 0.25)
        let trimmedVideo = try await frameMeanRGB(from: outputURL, at: 1.25)
        let afterVideo = try await frameMeanRGB(from: outputURL, at: 2.25)
        XCTAssertLessThan(max(beforeVideo.red, beforeVideo.green, beforeVideo.blue), 20)
        XCTAssertGreaterThan(trimmedVideo.green, trimmedVideo.red + 80)
        XCTAssertGreaterThan(trimmedVideo.green, trimmedVideo.blue + 80)
        XCTAssertLessThan(max(afterVideo.red, afterVideo.green, afterVideo.blue), 20)

        let beforeAudio = try await audioMeanAbsoluteAmplitude(from: outputURL, at: 0.25)
        let trimmedAudio = try await audioMeanAbsoluteAmplitude(from: outputURL, at: 1.25)
        let afterAudio = try await audioMeanAbsoluteAmplitude(from: outputURL, at: 2.25)
        XCTAssertLessThan(beforeAudio, 100)
        XCTAssertGreaterThan(trimmedAudio, 1_000)
        XCTAssertLessThan(afterAudio, 100)
    }

    func testTransparentTimelineExportKeepsIntervalsWithoutActiveOverlayTransparent() async throws {
        let outputURL = temporaryMovieURL("timeline-transparent-gap-output")
        defer { Self.removeTemporaryFile(outputURL) }

        var element = OverlayElement.defaultElement(kind: .pace)
        element.frame = OverlayComponentFrame(x: 0.25, y: 0.4, scale: 1.6)
        element.customization.showsPanel = false
        let series = TelemetrySeries(samples: [
            TelemetrySample(elapsed: 0, distanceMeters: 0, speedMetersPerSecond: 3),
            TelemetrySample(elapsed: 1, distanceMeters: 3, speedMetersPerSecond: 3)
        ])
        let activity = MediaAsset(
            id: "activity",
            kind: .activity,
            url: URL(fileURLWithPath: "/tmp/activity.fit"),
            displayName: "activity.fit",
            duration: 1
        )
        let project = TimelineProject(
            outputWidth: 128,
            outputHeight: 128,
            framesPerSecond: 2,
            distanceUnit: .kilometers,
            assets: [activity],
            tracks: [
                TimelineTrack(id: "overlay", kind: .overlay, name: "O1", clips: [
                    TimelineClip(
                        id: "activity-clip",
                        assetID: activity.id,
                        timelineStart: 1,
                        duration: 1,
                        layout: OverlayLayout(elements: [element])
                    )
                ])
            ]
        )
        let writer = TimelineVideoWriter(
            outputURL: outputURL,
            project: project,
            telemetrySeriesByAssetID: [activity.id: series],
            config: TimelineVideoWriterConfig(
                width: 128,
                height: 128,
                framesPerSecond: 2,
                duration: 2,
                averageBitRate: 400_000,
                codec: .proRes4444
            )
        )

        do {
            try writer.write()
        } catch let error as OverlayVideoError where error.isUnavailableTimelineTestEncoder {
            throw XCTSkip("Timeline transparent-gap test encoder is unavailable on this Mac: \(error.description)")
        }

        let emptyAlpha = try await frameMaximumAlpha(from: outputURL, at: 0.25)
        let overlayAlpha = try await frameMaximumAlpha(from: outputURL, at: 1.25)
        XCTAssertLessThanOrEqual(emptyAlpha, 8)
        XCTAssertGreaterThan(overlayAlpha, 80)

        guard OverlayHardwareProfile.current.canUseHardwareEncoder(for: .hevcAlpha) else { return }
        let hevcOutputURL = temporaryMovieURL("timeline-hevc-alpha-gap-output")
        defer { Self.removeTemporaryFile(hevcOutputURL) }
        let hevcWriter = TimelineVideoWriter(
            outputURL: hevcOutputURL,
            project: project,
            telemetrySeriesByAssetID: [activity.id: series],
            config: TimelineVideoWriterConfig(
                width: 128,
                height: 128,
                framesPerSecond: 2,
                duration: 2,
                averageBitRate: 400_000,
                codec: .hevcAlpha
            )
        )
        do {
            try hevcWriter.write()
        } catch let error as OverlayVideoError where error.isUnavailableTimelineTestEncoder {
            return
        }

        let hevcEmptyAlpha = try await frameMaximumAlpha(from: hevcOutputURL, at: 0.25)
        let hevcOverlayAlpha = try await frameMaximumAlpha(from: hevcOutputURL, at: 1.25)
        XCTAssertLessThanOrEqual(hevcEmptyAlpha, 8)
        XCTAssertGreaterThan(hevcOverlayAlpha, 80)
    }

    func testTimelineWriterRendersTransparentOverlayMode() throws {
        guard OverlayHardwareProfile.current.canUseHardwareEncoder(for: .hevcAlpha) else {
            throw XCTSkip("HEVC alpha hardware encoder is unavailable on this Mac.")
        }

        let outputURL = temporaryMovieURL("timeline-transparent-output")
        defer { Self.removeTemporaryFile(outputURL) }

        let series = TelemetrySeries(samples: [
            TelemetrySample(elapsed: 0, distanceMeters: 0),
            TelemetrySample(elapsed: 1, distanceMeters: 3)
        ])
        let project = TimelineProject.migratingSingleSource(
            outputWidth: 64,
            outputHeight: 64,
            framesPerSecond: 2,
            distanceUnit: .kilometers,
            videoAsset: nil,
            activityAsset: MediaAsset(
                id: "activity",
                kind: .activity,
                url: URL(fileURLWithPath: "/tmp/activity.fit"),
                displayName: "activity.fit",
                duration: 1
            ),
            sync: .identity,
            layout: OverlayLayout(elements: [])
        )
        let writer = TimelineVideoWriter(
            outputURL: outputURL,
            project: project,
            telemetrySeriesByAssetID: ["activity": series],
            config: TimelineVideoWriterConfig(
                width: 64,
                height: 64,
                framesPerSecond: 2,
                duration: 0.5,
                averageBitRate: 200_000,
                codec: .hevcAlpha
            )
        )

        do {
            try writer.write()
        } catch let error as OverlayVideoError where error.isUnavailableTimelineTestEncoder {
            throw XCTSkip("Timeline transparent test encoder is unavailable on this Mac: \(error.description)")
        }

        XCTAssertTrue(FileManager.default.fileExists(atPath: outputURL.path))
    }

    func testTimelineWriterRendersMultipleTransparentOverlayClips() throws {
        let outputURL = temporaryMovieURL("timeline-multi-transparent-output")
        defer { Self.removeTemporaryFile(outputURL) }

        let firstSeries = TelemetrySeries(samples: [
            TelemetrySample(elapsed: 0, distanceMeters: 0),
            TelemetrySample(elapsed: 1, distanceMeters: 3)
        ])
        let secondSeries = TelemetrySeries(samples: [
            TelemetrySample(elapsed: 0, distanceMeters: 10),
            TelemetrySample(elapsed: 1, distanceMeters: 13)
        ])
        let project = TimelineProject(
            outputWidth: 64,
            outputHeight: 64,
            framesPerSecond: 2,
            distanceUnit: .kilometers,
            assets: [
                MediaAsset(
                    id: "activity-a",
                    kind: .activity,
                    url: URL(fileURLWithPath: "/tmp/activity-a.fit"),
                    displayName: "activity-a.fit",
                    duration: 1
                ),
                MediaAsset(
                    id: "activity-b",
                    kind: .activity,
                    url: URL(fileURLWithPath: "/tmp/activity-b.fit"),
                    displayName: "activity-b.fit",
                    duration: 1
                )
            ],
            tracks: [
                TimelineTrack(
                    id: "overlay-a",
                    kind: .overlay,
                    name: "O1",
                    clips: [
                        TimelineClip(
                            id: "clip-a",
                            assetID: "activity-a",
                            timelineStart: 0,
                            duration: 1,
                            layout: OverlayLayout(elements: [])
                        )
                    ]
                ),
                TimelineTrack(
                    id: "overlay-b",
                    kind: .overlay,
                    name: "O2",
                    clips: [
                        TimelineClip(
                            id: "clip-b",
                            assetID: "activity-b",
                            timelineStart: 0,
                            duration: 1,
                            layout: OverlayLayout(elements: [])
                        )
                    ]
                )
            ]
        )
        var diagnostics: [VideoExportDiagnosticEvent] = []
        let writer = TimelineVideoWriter(
            outputURL: outputURL,
            project: project,
            telemetrySeriesByAssetID: [
                "activity-a": firstSeries,
                "activity-b": secondSeries
            ],
            config: TimelineVideoWriterConfig(
                width: 64,
                height: 64,
                framesPerSecond: 2,
                duration: 0.5,
                averageBitRate: 200_000,
                codec: .proRes4444,
                diagnosticsHandler: { diagnostics.append($0) }
            )
        )

        do {
            try writer.write()
        } catch let error as OverlayVideoError where error.isUnavailableTimelineTestEncoder {
            throw XCTSkip("Timeline multi-overlay test encoder is unavailable on this Mac: \(error.description)")
        }

        XCTAssertTrue(FileManager.default.fileExists(atPath: outputURL.path))
        XCTAssertTrue(diagnostics.contains { $0.stage == .prepareWriter && $0.phase == .begin })
        XCTAssertTrue(diagnostics.contains { $0.stage == .awaitReady && $0.phase == .begin })
        XCTAssertTrue(diagnostics.contains { $0.stage == .appendFrame && $0.phase == .begin })
        XCTAssertTrue(diagnostics.contains { $0.stage == .finishInput && $0.phase == .end })
        XCTAssertTrue(diagnostics.contains { $0.stage == .finishWriter && $0.phase == .end })
        XCTAssertTrue(diagnostics.contains { $0.stage == .installOutput && $0.phase == .end })
        XCTAssertEqual(diagnostics.last?.stage, .exportCompleted)
    }

    func testTimelineWriterRendersMultipleOverlayClipsOntoCompositedVideo() async throws {
        let sourceURL = temporaryMovieURL("timeline-multi-composited-source")
        let outputURL = temporaryMovieURL("timeline-multi-composited-output")
        defer {
            Self.removeTemporaryFile(sourceURL)
            Self.removeTemporaryFile(outputURL)
        }

        try makeTinySourceVideo(at: sourceURL) { _ in (0, 0, 0) }

        var element = OverlayElement.defaultElement(kind: .pace)
        element.frame = OverlayComponentFrame(x: 0.25, y: 0.4, scale: 1.6)
        element.customization.showsPanel = false
        element.customization.valueColor = OverlayColor(red: 1, green: 1, blue: 1)
        element.customization.labelColor = OverlayColor(red: 1, green: 1, blue: 1)
        let visibleLayout = OverlayLayout(elements: [element])

        let firstSeries = TelemetrySeries(samples: [
            TelemetrySample(elapsed: 0, distanceMeters: 0, speedMetersPerSecond: 3),
            TelemetrySample(elapsed: 1, distanceMeters: 3, speedMetersPerSecond: 3)
        ])
        let secondSeries = TelemetrySeries(samples: [
            TelemetrySample(elapsed: 0, distanceMeters: 10, speedMetersPerSecond: 4),
            TelemetrySample(elapsed: 1, distanceMeters: 14, speedMetersPerSecond: 4)
        ])
        let project = TimelineProject(
            outputWidth: 128,
            outputHeight: 128,
            framesPerSecond: 2,
            distanceUnit: .kilometers,
            assets: [
                MediaAsset(
                    id: "video",
                    kind: .video,
                    url: sourceURL,
                    displayName: sourceURL.lastPathComponent,
                    duration: 1,
                    width: 64,
                    height: 64,
                    framesPerSecond: 2
                ),
                MediaAsset(
                    id: "activity-a",
                    kind: .activity,
                    url: URL(fileURLWithPath: "/tmp/activity-a.fit"),
                    displayName: "activity-a.fit",
                    duration: 1
                ),
                MediaAsset(
                    id: "activity-b",
                    kind: .activity,
                    url: URL(fileURLWithPath: "/tmp/activity-b.fit"),
                    displayName: "activity-b.fit",
                    duration: 1
                )
            ],
            tracks: [
                TimelineTrack(
                    id: "video-track",
                    kind: .video,
                    name: "V1",
                    clips: [TimelineClip(id: "video-clip", assetID: "video", timelineStart: 0, duration: 1)]
                ),
                TimelineTrack(
                    id: "overlay-a",
                    kind: .overlay,
                    name: "O1",
                    clips: [
                        TimelineClip(
                            id: "clip-a",
                            assetID: "activity-a",
                            timelineStart: 0,
                            duration: 1,
                            layout: OverlayLayout(elements: [])
                        )
                    ]
                ),
                TimelineTrack(
                    id: "overlay-b",
                    kind: .overlay,
                    name: "O2",
                    clips: [
                        TimelineClip(
                            id: "clip-b",
                            assetID: "activity-b",
                            timelineStart: 0,
                            duration: 1,
                            layout: visibleLayout
                        )
                    ]
                )
            ]
        )
        let writer = TimelineVideoWriter(
            outputURL: outputURL,
            project: project,
            telemetrySeriesByAssetID: [
                "activity-a": firstSeries,
                "activity-b": secondSeries
            ],
            config: TimelineVideoWriterConfig(
                width: 128,
                height: 128,
                framesPerSecond: 2,
                duration: 0.5,
                averageBitRate: 400_000,
                codec: .h264
            )
        )

        do {
            try writer.write()
        } catch let error as OverlayVideoError where error.isUnavailableTimelineTestEncoder {
            throw XCTSkip("Timeline multi-composited test encoder is unavailable on this Mac: \(error.description)")
        }

        let luma = try await firstFrameLuma(from: outputURL)
        XCTAssertGreaterThan(luma.max, 120)
    }

    func testTimelineWriterUsesLastOverlappingClipWithinOneOverlayTrack() async throws {
        let sourceURL = temporaryMovieURL("timeline-overlap-source")
        let outputURL = temporaryMovieURL("timeline-overlap-output")
        defer {
            Self.removeTemporaryFile(sourceURL)
            Self.removeTemporaryFile(outputURL)
        }

        try makeTinySourceVideo(at: sourceURL) { _ in (0, 0, 0) }

        var element = OverlayElement.defaultElement(kind: .pace)
        element.frame = OverlayComponentFrame(x: 0.25, y: 0.4, scale: 1.6)
        element.customization.showsPanel = false
        element.customization.valueColor = OverlayColor(red: 1, green: 1, blue: 1)
        element.customization.labelColor = OverlayColor(red: 1, green: 1, blue: 1)
        let visibleLayout = OverlayLayout(elements: [element])

        let firstSeries = TelemetrySeries(samples: [
            TelemetrySample(elapsed: 0, distanceMeters: 0, speedMetersPerSecond: 3),
            TelemetrySample(elapsed: 1, distanceMeters: 3, speedMetersPerSecond: 3)
        ])
        let secondSeries = TelemetrySeries(samples: [
            TelemetrySample(elapsed: 0, distanceMeters: 10, speedMetersPerSecond: 4),
            TelemetrySample(elapsed: 1, distanceMeters: 14, speedMetersPerSecond: 4)
        ])
        let project = TimelineProject(
            outputWidth: 128,
            outputHeight: 128,
            framesPerSecond: 2,
            distanceUnit: .kilometers,
            assets: [
                MediaAsset(
                    id: "video",
                    kind: .video,
                    url: sourceURL,
                    displayName: sourceURL.lastPathComponent,
                    duration: 1,
                    width: 64,
                    height: 64,
                    framesPerSecond: 2
                ),
                MediaAsset(
                    id: "activity-visible",
                    kind: .activity,
                    url: URL(fileURLWithPath: "/tmp/activity-visible.fit"),
                    displayName: "activity-visible.fit",
                    duration: 1
                ),
                MediaAsset(
                    id: "activity-empty",
                    kind: .activity,
                    url: URL(fileURLWithPath: "/tmp/activity-empty.fit"),
                    displayName: "activity-empty.fit",
                    duration: 1
                )
            ],
            tracks: [
                TimelineTrack(
                    id: "video-track",
                    kind: .video,
                    name: "V1",
                    clips: [TimelineClip(id: "video-clip", assetID: "video", timelineStart: 0, duration: 1)]
                ),
                TimelineTrack(
                    id: "overlay-track",
                    kind: .overlay,
                    name: "O1",
                    clips: [
                        TimelineClip(
                            id: "visible-first",
                            assetID: "activity-visible",
                            timelineStart: 0,
                            duration: 1,
                            layout: visibleLayout
                        ),
                        TimelineClip(
                            id: "empty-last",
                            assetID: "activity-empty",
                            timelineStart: 0,
                            duration: 1,
                            layout: OverlayLayout(elements: [])
                        )
                    ]
                )
            ]
        )
        let writer = TimelineVideoWriter(
            outputURL: outputURL,
            project: project,
            telemetrySeriesByAssetID: [
                "activity-visible": firstSeries,
                "activity-empty": secondSeries
            ],
            config: TimelineVideoWriterConfig(
                width: 128,
                height: 128,
                framesPerSecond: 2,
                duration: 0.5,
                averageBitRate: 400_000,
                codec: .h264
            )
        )

        do {
            try writer.write()
        } catch let error as OverlayVideoError where error.isUnavailableTimelineTestEncoder {
            throw XCTSkip("Timeline overlapping-overlay test encoder is unavailable on this Mac: \(error.description)")
        }

        let luma = try await firstFrameLuma(from: outputURL)
        XCTAssertLessThan(luma.max, 20)
    }

    func testTimelineCompositionReusesTracksForManySequentialSources() throws {
        let sourceCount = 35
        let sourceURLs = (0..<sourceCount).map {
            temporaryMovieURL("timeline-compatible-source-\($0)")
        }
        defer { sourceURLs.forEach(Self.removeTemporaryFile) }
        try makeTinySourceVideo(at: sourceURLs[0], frameCount: 2, includeAudio: true)
        for sourceURL in sourceURLs.dropFirst() {
            try FileManager.default.copyItem(at: sourceURLs[0], to: sourceURL)
        }

        let assets = (0..<sourceCount).map { index in
            MediaAsset(
                id: "video-\(index)",
                kind: .video,
                url: sourceURLs[index],
                displayName: "video-\(index).mov",
                duration: 1,
                width: 64,
                height: 64,
                framesPerSecond: 2
            )
        }
        let clips = (0..<sourceCount).map { index in
            TimelineClip(
                id: "clip-\(index)",
                assetID: "video-\(index)",
                timelineStart: Double(index),
                duration: 1
            )
        }
        let project = TimelineProject(
            outputWidth: 64,
            outputHeight: 64,
            framesPerSecond: 2,
            distanceUnit: .kilometers,
            assets: assets,
            tracks: [TimelineTrack(id: "video-track", kind: .video, name: "V1", clips: clips)]
        )

        let built = try TimelineVideoCompositionBuilder.make(
            project: project,
            videoClips: clips,
            requiredEnd: Double(sourceCount)
        )

        XCTAssertEqual(built.composition.tracks(withMediaType: .video).count, 1)
        XCTAssertEqual(built.videoRanges.count, sourceCount)
        XCTAssertEqual(built.videoComposition.instructions.count, sourceCount)
    }

    func testTimelineWriterReadsThirtyFiveCompatibleSourcesWithEmptyOverlay() throws {
        let sourceCount = 35
        let sourceURLs = (0..<sourceCount).map { temporaryMovieURL("timeline-many-compatible-\($0)") }
        let outputURL = temporaryMovieURL("timeline-many-compatible-output")
        defer {
            sourceURLs.forEach(Self.removeTemporaryFile)
            Self.removeTemporaryFile(outputURL)
        }

        try makeTinySourceVideo(at: sourceURLs[0], frameCount: 2, includeAudio: true)
        for sourceURL in sourceURLs.dropFirst() {
            try FileManager.default.copyItem(at: sourceURLs[0], to: sourceURL)
        }

        let assets = (0..<sourceCount).map { index in
            MediaAsset(id: "video-\(index)", kind: .video, url: sourceURLs[index], displayName: "video-\(index).mov", duration: 1, width: 64, height: 64, framesPerSecond: 2)
        } + [
            MediaAsset(id: "activity", kind: .activity, url: URL(fileURLWithPath: "/tmp/activity.fit"), displayName: "activity.fit", duration: Double(sourceCount))
        ]
        let clips = (0..<sourceCount).map { index in
            TimelineClip(id: "clip-\(index)", assetID: "video-\(index)", timelineStart: Double(index), duration: 1)
        }
        let project = TimelineProject(
            outputWidth: 64,
            outputHeight: 64,
            framesPerSecond: 2,
            distanceUnit: .kilometers,
            assets: assets,
            tracks: [
                TimelineTrack(id: "video", kind: .video, name: "V1", clips: clips),
                TimelineTrack(id: "overlay", kind: .overlay, name: "O1", clips: [
                    TimelineClip(id: "empty-overlay", assetID: "activity", timelineStart: 0, duration: Double(sourceCount), layout: OverlayLayout(elements: []))
                ])
            ]
        )
        var diagnostics: [VideoExportDiagnosticEvent] = []
        let writer = TimelineVideoWriter(
            outputURL: outputURL,
            project: project,
            telemetrySeriesByAssetID: ["activity": syntheticSeries(duration: Double(sourceCount))],
            config: TimelineVideoWriterConfig(width: 64, height: 64, framesPerSecond: 2, duration: Double(sourceCount), averageBitRate: 200_000, codec: .h264, diagnosticsHandler: { diagnostics.append($0) })
        )

        do {
            try writer.write()
        } catch let error as OverlayVideoError where error.isUnavailableTimelineTestEncoder {
            throw XCTSkip("Timeline many-compatible-sources encoder is unavailable on this Mac: \(error.description)")
        }

        XCTAssertTrue(diagnostics.contains { $0.stage == .exportCompleted && $0.phase == .end })
        XCTAssertGreaterThan(try outputFileSize(outputURL), 0)
    }

    func testTimelineWriterExportsActualIncompatibleVideoTrackGroups() async throws {
        let h264URL = temporaryMovieURL("timeline-incompatible-h264")
        let hevcURL = temporaryMovieURL("timeline-incompatible-hevc")
        let portraitURL = temporaryMovieURL("timeline-incompatible-portrait")
        let outputURL = temporaryMovieURL("timeline-incompatible-output")
        defer {
            [h264URL, hevcURL, portraitURL, outputURL].forEach(Self.removeTemporaryFile)
        }

        do {
            try makeTinySourceVideo(at: h264URL, codec: .h264) { _ in (220, 20, 20) }
            try makeTinySourceVideo(at: hevcURL, width: 96, height: 64, codec: .hevc) { _ in (20, 220, 20) }
            try makeTinySourceVideo(at: portraitURL, width: 64, height: 96, codec: .h264, preferredTransform: CGAffineTransform(rotationAngle: .pi / 2)) { _ in (20, 40, 220) }
        } catch let error as OverlayVideoError where error.isUnavailableTimelineTestEncoder {
            throw XCTSkip("Mixed-format timeline source encoder is unavailable on this Mac: \(error.description)")
        }

        let clips = [
            TimelineClip(id: "h264", assetID: "h264", timelineStart: 0, duration: 1),
            TimelineClip(id: "hevc", assetID: "hevc", timelineStart: 1, duration: 1),
            TimelineClip(id: "portrait", assetID: "portrait", timelineStart: 2, duration: 1)
        ]
        let project = TimelineProject(
            outputWidth: 64,
            outputHeight: 64,
            framesPerSecond: 2,
            distanceUnit: .kilometers,
            assets: [
                MediaAsset(id: "h264", kind: .video, url: h264URL, displayName: "h264.mov", duration: 1, width: 64, height: 64, framesPerSecond: 2),
                MediaAsset(id: "hevc", kind: .video, url: hevcURL, displayName: "hevc.mov", duration: 1, width: 96, height: 64, framesPerSecond: 2),
                MediaAsset(id: "portrait", kind: .video, url: portraitURL, displayName: "portrait.mov", duration: 1, width: 64, height: 96, framesPerSecond: 2),
                MediaAsset(id: "activity", kind: .activity, url: URL(fileURLWithPath: "/tmp/activity.fit"), displayName: "activity.fit", duration: 3)
            ],
            tracks: [
                TimelineTrack(id: "video", kind: .video, name: "V1", clips: clips),
                TimelineTrack(id: "overlay", kind: .overlay, name: "O1", clips: [
                    TimelineClip(id: "empty-overlay", assetID: "activity", timelineStart: 0, duration: 3, layout: OverlayLayout(elements: []))
                ])
            ]
        )
        let built = try TimelineVideoCompositionBuilder.make(project: project, videoClips: clips, requiredEnd: 3)
        let actualTrackCount = built.composition.tracks(withMediaType: .video).count
        XCTAssertGreaterThan(actualTrackCount, 1, "The mixed H.264/HEVC fixture must exercise multiple incompatible composition tracks.")
        XCTAssertEqual(built.videoRanges.count, clips.count)

        var diagnostics: [VideoExportDiagnosticEvent] = []
        let writer = TimelineVideoWriter(
            outputURL: outputURL,
            project: project,
            telemetrySeriesByAssetID: ["activity": syntheticSeries(duration: 3)],
            config: TimelineVideoWriterConfig(width: 64, height: 64, framesPerSecond: 2, duration: 3, averageBitRate: 200_000, codec: .h264, diagnosticsHandler: { diagnostics.append($0) })
        )
        do {
            try writer.write()
        } catch let error as OverlayVideoError where error.isUnavailableTimelineTestEncoder {
            throw XCTSkip("Mixed-format timeline output encoder is unavailable on this Mac: \(error.description)")
        }

        XCTAssertTrue(diagnostics.contains { $0.stage == .exportCompleted && $0.phase == .end })
        XCTAssertGreaterThan(try outputFileSize(outputURL), 0)
        let firstFrame = try await frameMeanRGB(from: outputURL, at: 0.25)
        let middleFrame = try await frameMeanRGB(from: outputURL, at: 1.25)
        let finalFrame = try await frameMeanRGB(from: outputURL, at: 2.25)
        XCTAssertGreaterThan(firstFrame.red, firstFrame.blue + 80)
        XCTAssertGreaterThan(middleFrame.green, middleFrame.red + 80)
        XCTAssertGreaterThan(finalFrame.blue, 80)
    }

    func testTimelineWriterExportsNineteenEnabledOverlaysAcrossThreeActivityGroups() throws {
        let sourceURL = temporaryMovieURL("timeline-many-overlays-source")
        let outputURL = temporaryMovieURL("timeline-many-overlays-output")
        defer {
            Self.removeTemporaryFile(sourceURL)
            Self.removeTemporaryFile(outputURL)
        }
        let overlayCount = 19
        try makeTinySourceVideo(at: sourceURL, frameCount: overlayCount * 2) { _ in (30, 60, 120) }

        let activityAssets = (0..<3).map { index in
            MediaAsset(id: "activity-\(index)", kind: .activity, url: URL(fileURLWithPath: "/tmp/activity-\(index).fit"), displayName: "activity-\(index).fit", duration: Double(overlayCount))
        }
        let overlayTracks = (0..<3).map { trackIndex in
            TimelineTrack(
                id: "overlay-\(trackIndex)",
                kind: .overlay,
                name: "O\(trackIndex + 1)",
                clips: (0..<overlayCount).compactMap { index in
                    guard index % 3 == trackIndex else { return nil }
                    return TimelineClip(id: "overlay-clip-\(index)", assetID: "activity-\(trackIndex)", timelineStart: Double(index), duration: 1, layout: OverlayLayout(elements: []))
                }
            )
        }
        let project = TimelineProject(
            outputWidth: 64,
            outputHeight: 64,
            framesPerSecond: 2,
            distanceUnit: .kilometers,
            assets: [MediaAsset(id: "video", kind: .video, url: sourceURL, displayName: "video.mov", duration: Double(overlayCount), width: 64, height: 64, framesPerSecond: 2)] + activityAssets,
            tracks: [TimelineTrack(id: "video", kind: .video, name: "V1", clips: [TimelineClip(id: "video-clip", assetID: "video", timelineStart: 0, duration: Double(overlayCount))])] + overlayTracks
        )
        let series = syntheticSeries(duration: Double(overlayCount))
        var diagnostics: [VideoExportDiagnosticEvent] = []
        let writer = TimelineVideoWriter(
            outputURL: outputURL,
            project: project,
            telemetrySeriesByAssetID: Dictionary(uniqueKeysWithValues: activityAssets.map { ($0.id, series) }),
            config: TimelineVideoWriterConfig(width: 64, height: 64, framesPerSecond: 2, duration: Double(overlayCount), averageBitRate: 200_000, codec: .h264, diagnosticsHandler: { diagnostics.append($0) })
        )

        do {
            try writer.write()
        } catch let error as OverlayVideoError where error.isUnavailableTimelineTestEncoder {
            throw XCTSkip("Timeline many-overlays encoder is unavailable on this Mac: \(error.description)")
        }

        XCTAssertEqual(overlayTracks.flatMap(\.clips).count, overlayCount)
        XCTAssertTrue(diagnostics.contains { $0.stage == .exportCompleted && $0.phase == .end })
        XCTAssertGreaterThan(try outputFileSize(outputURL), 0)
    }

    func testTimelineWriterRendersSequentialVideoClipsIntoCompositedOutput() async throws {
        let firstSourceURL = temporaryMovieURL("timeline-first-video-source")
        let secondSourceURL = temporaryMovieURL("timeline-second-video-source")
        let outputURL = temporaryMovieURL("timeline-sequential-video-output")
        defer {
            Self.removeTemporaryFile(firstSourceURL)
            Self.removeTemporaryFile(secondSourceURL)
            Self.removeTemporaryFile(outputURL)
        }

        try makeTinySourceVideo(at: firstSourceURL, frameCount: 2, includeAudio: true) { _ in (220, 20, 20) }
        try makeTinySourceVideo(at: secondSourceURL, frameCount: 2, includeAudio: true) { _ in (20, 40, 220) }

        let series = TelemetrySeries(samples: [
            TelemetrySample(elapsed: 0, distanceMeters: 0),
            TelemetrySample(elapsed: 2, distanceMeters: 6)
        ])
        let project = TimelineProject(
            outputWidth: 64,
            outputHeight: 64,
            framesPerSecond: 2,
            distanceUnit: .kilometers,
            assets: [
                MediaAsset(
                    id: "video-a",
                    kind: .video,
                    url: firstSourceURL,
                    displayName: firstSourceURL.lastPathComponent,
                    duration: 1,
                    width: 64,
                    height: 64,
                    framesPerSecond: 2
                ),
                MediaAsset(
                    id: "video-b",
                    kind: .video,
                    url: secondSourceURL,
                    displayName: secondSourceURL.lastPathComponent,
                    duration: 1,
                    width: 64,
                    height: 64,
                    framesPerSecond: 2
                ),
                MediaAsset(
                    id: "activity",
                    kind: .activity,
                    url: URL(fileURLWithPath: "/tmp/activity.fit"),
                    displayName: "activity.fit",
                    duration: 2
                )
            ],
            tracks: [
                TimelineTrack(
                    id: "video-track",
                    kind: .video,
                    name: "V1",
                    clips: [
                        TimelineClip(id: "video-a-clip", assetID: "video-a", timelineStart: 0, duration: 1),
                        TimelineClip(id: "video-b-clip", assetID: "video-b", timelineStart: 1, duration: 1)
                    ]
                ),
                TimelineTrack(
                    id: "overlay-track",
                    kind: .overlay,
                    name: "O1",
                    clips: [
                        TimelineClip(
                            id: "overlay-clip",
                            assetID: "activity",
                            timelineStart: 0,
                            duration: 2,
                            layout: OverlayLayout(elements: [])
                        )
                    ]
                )
            ]
        )
        let writer = TimelineVideoWriter(
            outputURL: outputURL,
            project: project,
            telemetrySeriesByAssetID: ["activity": series],
            config: TimelineVideoWriterConfig(
                width: 64,
                height: 64,
                framesPerSecond: 2,
                duration: 2,
                averageBitRate: 400_000,
                codec: .h264
            )
        )

        do {
            try writer.write()
        } catch let error as OverlayVideoError where error.isUnavailableTimelineTestEncoder {
            throw XCTSkip("Timeline sequential-video test encoder is unavailable on this Mac: \(error.description)")
        }

        let firstFrame = try await frameMeanRGB(from: outputURL, at: 0.25)
        let secondFrame = try await frameMeanRGB(from: outputURL, at: 1.25)
        XCTAssertGreaterThan(firstFrame.red, firstFrame.blue + 80)
        XCTAssertGreaterThan(secondFrame.blue, secondFrame.red + 80)
        let audioTracks = try await AVURLAsset(url: outputURL).loadTracks(withMediaType: .audio)
        XCTAssertFalse(audioTracks.isEmpty)
    }

    func testTimelineWriterRendersSequentialClipsWithChangingVideoFormats() async throws {
        let firstSourceURL = temporaryMovieURL("timeline-format-h264-source")
        let secondSourceURL = temporaryMovieURL("timeline-format-hevc-source")
        let thirdSourceURL = temporaryMovieURL("timeline-format-h264-return-source")
        let outputURL = temporaryMovieURL("timeline-format-change-output")
        defer {
            Self.removeTemporaryFile(firstSourceURL)
            Self.removeTemporaryFile(secondSourceURL)
            Self.removeTemporaryFile(thirdSourceURL)
            Self.removeTemporaryFile(outputURL)
        }

        do {
            try makeTinySourceVideo(
                at: firstSourceURL,
                frameCount: 2,
                framesPerSecond: 2,
                width: 64,
                height: 64,
                codec: .h264,
                includeAudio: true
            ) { _ in (220, 20, 20) }
            try makeTinySourceVideo(
                at: secondSourceURL,
                frameCount: 3,
                framesPerSecond: 3,
                width: 96,
                height: 64,
                codec: .hevc,
                includeAudio: true
            ) { _ in (20, 220, 20) }
            try makeTinySourceVideo(
                at: thirdSourceURL,
                frameCount: 2,
                framesPerSecond: 2,
                width: 64,
                height: 96,
                codec: .h264,
                includeAudio: true
            ) { _ in (20, 40, 220) }
        } catch let error as OverlayVideoError where error.isUnavailableTimelineTestEncoder {
            throw XCTSkip("Mixed-format timeline source encoder is unavailable on this Mac: \(error.description)")
        }

        let series = TelemetrySeries(samples: [
            TelemetrySample(elapsed: 0, distanceMeters: 0),
            TelemetrySample(elapsed: 3, distanceMeters: 9)
        ])
        let project = TimelineProject(
            outputWidth: 64,
            outputHeight: 64,
            framesPerSecond: 2,
            distanceUnit: .kilometers,
            assets: [
                MediaAsset(id: "video-a", kind: .video, url: firstSourceURL, displayName: "a.mov", duration: 1, width: 64, height: 64, framesPerSecond: 2),
                MediaAsset(id: "video-b", kind: .video, url: secondSourceURL, displayName: "b.mov", duration: 1, width: 96, height: 64, framesPerSecond: 3),
                MediaAsset(id: "video-c", kind: .video, url: thirdSourceURL, displayName: "c.mov", duration: 1, width: 64, height: 96, framesPerSecond: 2),
                MediaAsset(id: "activity", kind: .activity, url: URL(fileURLWithPath: "/tmp/activity.fit"), displayName: "activity.fit", duration: 3)
            ],
            tracks: [
                TimelineTrack(id: "video-track", kind: .video, name: "V1", clips: [
                    TimelineClip(id: "clip-a", assetID: "video-a", timelineStart: 0, duration: 1),
                    TimelineClip(id: "clip-b", assetID: "video-b", timelineStart: 1, duration: 1),
                    TimelineClip(id: "clip-c", assetID: "video-c", timelineStart: 2, duration: 1)
                ]),
                TimelineTrack(id: "overlay-track", kind: .overlay, name: "O1", clips: [
                    TimelineClip(id: "overlay", assetID: "activity", timelineStart: 0, duration: 3, layout: OverlayLayout(elements: []))
                ])
            ]
        )
        let writer = TimelineVideoWriter(
            outputURL: outputURL,
            project: project,
            telemetrySeriesByAssetID: ["activity": series],
            config: TimelineVideoWriterConfig(
                width: 64,
                height: 64,
                framesPerSecond: 2,
                duration: 3,
                averageBitRate: 400_000,
                codec: .h264
            )
        )

        do {
            try writer.write()
        } catch let error as OverlayVideoError where error.isUnavailableTimelineTestEncoder {
            throw XCTSkip("Mixed-format timeline output encoder is unavailable on this Mac: \(error.description)")
        }

        let firstFrame = try await frameMeanRGB(from: outputURL, at: 0.25)
        let secondFrame = try await frameMeanRGB(from: outputURL, at: 1.25)
        let thirdFrame = try await frameMeanRGB(from: outputURL, at: 2.25)
        XCTAssertGreaterThan(firstFrame.red, firstFrame.blue + 80)
        XCTAssertGreaterThan(secondFrame.green, secondFrame.red + 80)
        XCTAssertGreaterThan(thirdFrame.blue, thirdFrame.red + 80)
        let audioTracks = try await AVURLAsset(url: outputURL).loadTracks(withMediaType: .audio)
        XCTAssertFalse(audioTracks.isEmpty)
    }

    func testTimelineWriterUsesUpperVideoTrackAndReturnsToLowerTrack() async throws {
        let bottomSourceURL = temporaryMovieURL("timeline-bottom-video")
        let topSourceURL = temporaryMovieURL("timeline-top-video")
        let outputURL = temporaryMovieURL("timeline-stacked-video-output")
        defer {
            Self.removeTemporaryFile(bottomSourceURL)
            Self.removeTemporaryFile(topSourceURL)
            Self.removeTemporaryFile(outputURL)
        }

        try makeTinySourceVideo(
            at: bottomSourceURL,
            frameCount: 4,
            includeAudio: true,
            audioSampleByte: 32
        ) { _ in (220, 20, 20) }
        try makeTinySourceVideo(
            at: topSourceURL,
            frameCount: 2,
            includeAudio: true,
            audioSampleByte: 96
        ) { _ in (20, 40, 220) }

        let series = TelemetrySeries(samples: [
            TelemetrySample(elapsed: 0, distanceMeters: 0),
            TelemetrySample(elapsed: 2, distanceMeters: 6)
        ])
        let project = TimelineProject(
            outputWidth: 64,
            outputHeight: 64,
            framesPerSecond: 2,
            distanceUnit: .kilometers,
            assets: [
                MediaAsset(
                    id: "bottom-video",
                    kind: .video,
                    url: bottomSourceURL,
                    displayName: bottomSourceURL.lastPathComponent,
                    duration: 2,
                    width: 64,
                    height: 64,
                    framesPerSecond: 2
                ),
                MediaAsset(
                    id: "top-video",
                    kind: .video,
                    url: topSourceURL,
                    displayName: topSourceURL.lastPathComponent,
                    duration: 1,
                    width: 64,
                    height: 64,
                    framesPerSecond: 2
                ),
                MediaAsset(
                    id: "activity",
                    kind: .activity,
                    url: URL(fileURLWithPath: "/tmp/activity.fit"),
                    displayName: "activity.fit",
                    duration: 2
                )
            ],
            tracks: [
                TimelineTrack(id: "v1", kind: .video, name: "V1", clips: [
                    TimelineClip(id: "bottom-clip", assetID: "bottom-video", timelineStart: 0, duration: 2)
                ]),
                TimelineTrack(id: "v2", kind: .video, name: "V2", clips: [
                    TimelineClip(id: "top-clip", assetID: "top-video", timelineStart: 0.5, duration: 1)
                ]),
                TimelineTrack(id: "o1", kind: .overlay, name: "O1", clips: [
                    TimelineClip(
                        id: "overlay-clip",
                        assetID: "activity",
                        timelineStart: 0,
                        duration: 2,
                        layout: OverlayLayout(elements: [])
                    )
                ])
            ]
        )
        let writer = TimelineVideoWriter(
            outputURL: outputURL,
            project: project,
            telemetrySeriesByAssetID: ["activity": series],
            config: TimelineVideoWriterConfig(
                width: 64,
                height: 64,
                framesPerSecond: 2,
                duration: 2,
                averageBitRate: 400_000,
                codec: .h264
            )
        )

        do {
            try writer.write()
        } catch let error as OverlayVideoError where error.isUnavailableTimelineTestEncoder {
            throw XCTSkip("Timeline stacked-video test encoder is unavailable on this Mac: \(error.description)")
        }

        let beforeCover = try await frameMeanRGB(from: outputURL, at: 0.25)
        let duringCover = try await frameMeanRGB(from: outputURL, at: 0.75)
        let afterCover = try await frameMeanRGB(from: outputURL, at: 1.75)
        XCTAssertGreaterThan(beforeCover.red, beforeCover.blue + 80)
        XCTAssertGreaterThan(duringCover.blue, duringCover.red + 80)
        XCTAssertGreaterThan(afterCover.red, afterCover.blue + 80)
        let audioTracks = try await AVURLAsset(url: outputURL).loadTracks(withMediaType: .audio)
        XCTAssertFalse(audioTracks.isEmpty)
    }

    func testTimelineWriterSkipsTracklessVideoDuringPreparationAndContinues() async throws {
        let tracklessSourceURL = temporaryMovieURL("timeline-trackless-source")
        let validSourceURL = temporaryMovieURL("timeline-valid-after-trackless-source")
        let outputURL = temporaryMovieURL("timeline-trackless-source-output")
        defer {
            Self.removeTemporaryFile(tracklessSourceURL)
            Self.removeTemporaryFile(validSourceURL)
            Self.removeTemporaryFile(outputURL)
        }

        try Data("not-a-video".utf8).write(to: tracklessSourceURL)
        try makeTinySourceVideo(at: validSourceURL, frameCount: 4) { _ in (20, 220, 20) }

        let series = TelemetrySeries(samples: [
            TelemetrySample(elapsed: 0, distanceMeters: 0),
            TelemetrySample(elapsed: 2, distanceMeters: 6)
        ])
        let project = TimelineProject(
            outputWidth: 64,
            outputHeight: 64,
            framesPerSecond: 2,
            distanceUnit: .kilometers,
            assets: [
                MediaAsset(
                    id: "trackless-video",
                    kind: .video,
                    url: tracklessSourceURL,
                    displayName: "trackless.mov",
                    duration: 1,
                    width: 64,
                    height: 64,
                    framesPerSecond: 2
                ),
                MediaAsset(
                    id: "valid-video",
                    kind: .video,
                    url: validSourceURL,
                    displayName: "valid.mov",
                    duration: 2,
                    width: 64,
                    height: 64,
                    framesPerSecond: 2
                ),
                MediaAsset(
                    id: "activity",
                    kind: .activity,
                    url: URL(fileURLWithPath: "/tmp/activity.fit"),
                    displayName: "activity.fit",
                    duration: 2
                )
            ],
            tracks: [
                TimelineTrack(id: "bottom-video-track", kind: .video, name: "V1", clips: [
                    TimelineClip(id: "valid-clip", assetID: "valid-video", timelineStart: 0, duration: 2)
                ]),
                TimelineTrack(id: "top-video-track", kind: .video, name: "V2", clips: [
                    TimelineClip(id: "trackless-clip", assetID: "trackless-video", timelineStart: 0, duration: 1)
                ]),
                TimelineTrack(id: "overlay-track", kind: .overlay, name: "O1", clips: [
                    TimelineClip(
                        id: "overlay",
                        assetID: "activity",
                        timelineStart: 0,
                        duration: 2,
                        layout: OverlayLayout(elements: [])
                    )
                ])
            ]
        )
        let writer = TimelineVideoWriter(
            outputURL: outputURL,
            project: project,
            telemetrySeriesByAssetID: ["activity": series],
            config: TimelineVideoWriterConfig(
                width: 64,
                height: 64,
                framesPerSecond: 2,
                duration: 2,
                averageBitRate: 400_000,
                codec: .h264
            )
        )

        let result: VideoExportResult
        do {
            result = try writer.write()
        } catch let error as OverlayVideoError where error.isUnavailableTimelineTestEncoder {
            throw XCTSkip("Timeline preparation fallback test encoder is unavailable on this Mac: \(error.description)")
        }

        XCTAssertEqual(result.warnings, [VideoExportWarning(
            kind: .videoSegmentSkipped,
            clipID: "trackless-clip",
            sourceDisplayName: "trackless.mov",
            timelineStart: 0,
            duration: 1
        )])
        let firstFrame = try await frameMeanRGB(from: outputURL, at: 0.25)
        let secondFrame = try await frameMeanRGB(from: outputURL, at: 1.25)
        XCTAssertLessThan(firstFrame.red, 20)
        XCTAssertLessThan(firstFrame.green, 20)
        XCTAssertLessThan(firstFrame.blue, 20)
        XCTAssertGreaterThan(secondFrame.green, secondFrame.red + 80)
        XCTAssertGreaterThan(secondFrame.green, secondFrame.blue + 80)
    }

    func testTimelineWriterAppliesEachClipsOrientationTransform() async throws {
        let landscapeURL = temporaryMovieURL("timeline-landscape-source")
        let portraitURL = temporaryMovieURL("timeline-portrait-source")
        let outputURL = temporaryMovieURL("timeline-mixed-orientation-output")
        defer {
            Self.removeTemporaryFile(landscapeURL)
            Self.removeTemporaryFile(portraitURL)
            Self.removeTemporaryFile(outputURL)
        }

        try makeTinySourceVideo(
            at: landscapeURL,
            width: 96,
            height: 48,
            frameColor: { _ in (220, 20, 20) }
        )
        try makeTinySourceVideo(
            at: portraitURL,
            width: 96,
            height: 48,
            preferredTransform: CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: 48, ty: 0),
            frameColor: { _ in (20, 220, 20) }
        )

        let activity = MediaAsset(
            id: "activity",
            kind: .activity,
            url: URL(fileURLWithPath: "/tmp/mixed-orientation.fit"),
            displayName: "mixed-orientation.fit",
            duration: 2
        )
        let project = TimelineProject(
            outputWidth: 96,
            outputHeight: 96,
            framesPerSecond: 2,
            distanceUnit: .kilometers,
            assets: [
                MediaAsset(
                    id: "landscape",
                    kind: .video,
                    url: landscapeURL,
                    displayName: landscapeURL.lastPathComponent,
                    duration: 1,
                    width: 96,
                    height: 48,
                    framesPerSecond: 2
                ),
                MediaAsset(
                    id: "portrait",
                    kind: .video,
                    url: portraitURL,
                    displayName: portraitURL.lastPathComponent,
                    duration: 1,
                    width: 48,
                    height: 96,
                    framesPerSecond: 2
                ),
                activity
            ],
            tracks: [
                TimelineTrack(id: "video", kind: .video, name: "V1", clips: [
                    TimelineClip(id: "landscape-clip", assetID: "landscape", timelineStart: 0, duration: 1),
                    TimelineClip(id: "portrait-clip", assetID: "portrait", timelineStart: 1, duration: 1)
                ]),
                TimelineTrack(id: "overlay", kind: .overlay, name: "O1", clips: [
                    TimelineClip(
                        id: "overlay-clip",
                        assetID: activity.id,
                        timelineStart: 0,
                        duration: 2,
                        layout: OverlayLayout(elements: [])
                    )
                ])
            ]
        )
        let writer = TimelineVideoWriter(
            outputURL: outputURL,
            project: project,
            telemetrySeriesByAssetID: [activity.id: TelemetrySeries(samples: [
                TelemetrySample(elapsed: 0, distanceMeters: 0),
                TelemetrySample(elapsed: 2, distanceMeters: 10)
            ])],
            config: TimelineVideoWriterConfig(
                width: 96,
                height: 96,
                framesPerSecond: 2,
                duration: 2,
                averageBitRate: 400_000,
                codec: .h264
            )
        )

        do {
            try writer.write()
        } catch let error as OverlayVideoError where error.isUnavailableTimelineTestEncoder {
            throw XCTSkip("Timeline mixed-orientation test encoder is unavailable on this Mac: \(error.description)")
        }

        let landscapeCenter = try await frameRGB(from: outputURL, at: 0.25, x: 48, y: 48)
        let landscapeTop = try await frameRGB(from: outputURL, at: 0.25, x: 48, y: 8)
        let landscapeLeft = try await frameRGB(from: outputURL, at: 0.25, x: 8, y: 48)
        XCTAssertGreaterThan(landscapeCenter.red, landscapeCenter.green + 100)
        XCTAssertGreaterThan(landscapeLeft.red, landscapeLeft.green + 100)
        XCTAssertLessThan(max(landscapeTop.red, landscapeTop.green, landscapeTop.blue), 35)

        let portraitCenter = try await frameRGB(from: outputURL, at: 1.25, x: 48, y: 48)
        let portraitTop = try await frameRGB(from: outputURL, at: 1.25, x: 48, y: 8)
        let portraitLeft = try await frameRGB(from: outputURL, at: 1.25, x: 8, y: 48)
        XCTAssertGreaterThan(portraitCenter.green, portraitCenter.red + 100)
        XCTAssertGreaterThan(portraitTop.green, portraitTop.red + 100)
        XCTAssertLessThan(max(portraitLeft.red, portraitLeft.green, portraitLeft.blue), 35)
    }

    private func temporaryMovieURL(_ name: String) -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("\(name)-\(UUID().uuidString)")
            .appendingPathExtension("mov")
    }

    private static func removeTemporaryFile(_ url: URL) {
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        try? FileManager.default.removeItem(at: url)
    }

    private func syntheticSeries(duration: Double) -> TelemetrySeries {
        TelemetrySeries(samples: [
            TelemetrySample(elapsed: 0, distanceMeters: 0, speedMetersPerSecond: 3),
            TelemetrySample(elapsed: duration, distanceMeters: duration * 3, speedMetersPerSecond: 3)
        ])
    }

    private func outputFileSize(_ url: URL) throws -> UInt64 {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        return try XCTUnwrap(attributes[.size] as? UInt64)
    }

    private func makeTinySourceVideo(
        at url: URL,
        frameCount: Int = 2,
        framesPerSecond: Int32 = 2,
        width: Int = 64,
        height: Int = 64,
        codec: AVVideoCodecType = .h264,
        preferredTransform: CGAffineTransform = .identity,
        includeAudio: Bool = false,
        audioSampleByte: UInt8 = 0,
        leadingEmptyFrames: Int = 0,
        frameColor: (Int) -> (red: UInt8, green: UInt8, blue: UInt8) = { index in
            (UInt8(80 + index * 40), 120, 160)
        }
    ) throws {
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        defer { if writer.status == .writing { writer.cancelWriting() } }
        let input = AVAssetWriterInput(
            mediaType: .video,
            outputSettings: [
                AVVideoCodecKey: codec,
                AVVideoWidthKey: width,
                AVVideoHeightKey: height
            ]
        )
        input.expectsMediaDataInRealTime = false
        input.transform = preferredTransform

        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: input,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: width,
                kCVPixelBufferHeightKey as String: height,
                kCVPixelBufferIOSurfacePropertiesKey as String: [:]
            ]
        )

        guard writer.canAdd(input) else {
            throw OverlayVideoError.unsupportedEncoder("Could not create tiny source video input.")
        }
        writer.add(input)

        let sampleRate = 44_100.0
        let totalDuration = Double(frameCount) / Double(framesPerSecond)
        var audioInput: AVAssetWriterInput?
        if includeAudio {
            let newInput = AVAssetWriterInput(
                mediaType: .audio,
                outputSettings: [
                    AVFormatIDKey: kAudioFormatLinearPCM,
                    AVSampleRateKey: sampleRate,
                    AVNumberOfChannelsKey: 1,
                    AVLinearPCMBitDepthKey: 16,
                    AVLinearPCMIsFloatKey: false,
                    AVLinearPCMIsBigEndianKey: false,
                    AVLinearPCMIsNonInterleaved: false
                ]
            )
            newInput.expectsMediaDataInRealTime = false
            guard writer.canAdd(newInput) else {
                throw OverlayVideoError.unsupportedEncoder("Could not create tiny source audio input.")
            }
            writer.add(newInput)
            audioInput = newInput
        }

        guard writer.startWriting() else {
            throw OverlayVideoError.cannotStartWriter(writer.error?.localizedDescription ?? "Could not start tiny source writer.")
        }
        writer.startSession(atSourceTime: .zero)

        // Finish the tiny PCM track before video buffering can wait for missing audio.
        if let audioInput {
            let sampleBuffer = try makeAudioSampleBuffer(
                durationSeconds: totalDuration,
                sampleRate: sampleRate,
                fillByte: audioSampleByte
            )
            let deadline = ProcessInfo.processInfo.systemUptime + 10
            while !audioInput.isReadyForMoreMediaData {
                guard writer.status == .writing, ProcessInfo.processInfo.systemUptime < deadline else {
                    throw OverlayVideoError.writerFailed(writer.error?.localizedDescription ?? "Tiny source audio input stalled.")
                }
                Thread.sleep(forTimeInterval: 0.001)
            }
            guard audioInput.append(sampleBuffer) else {
                throw OverlayVideoError.writerFailed(writer.error?.localizedDescription ?? "Could not append tiny source audio.")
            }
            audioInput.markAsFinished()
        }

        for frameIndex in 0..<frameCount {
            let deadline = ProcessInfo.processInfo.systemUptime + 10
            while !input.isReadyForMoreMediaData {
                guard writer.status == .writing, ProcessInfo.processInfo.systemUptime < deadline else {
                    throw OverlayVideoError.writerFailed(writer.error?.localizedDescription
                        ?? "Tiny source video stalled at frame \(frameIndex)/\(frameCount), writer status \(writer.status.rawValue).")
                }
                Thread.sleep(forTimeInterval: 0.001)
            }
            let color = frameColor(frameIndex)
            let buffer = try makePixelBuffer(
                width: width,
                height: height,
                red: color.red,
                green: color.green,
                blue: color.blue
            )
            let time = CMTime(value: CMTimeValue(frameIndex + leadingEmptyFrames), timescale: framesPerSecond)
            guard adaptor.append(buffer, withPresentationTime: time) else {
                throw OverlayVideoError.writerFailed(writer.error?.localizedDescription ?? "Could not append tiny source frame.")
            }
        }
        input.markAsFinished()

        let semaphore = DispatchSemaphore(value: 0)
        writer.finishWriting { semaphore.signal() }
        guard semaphore.wait(timeout: .now() + 10) == .success else {
            throw OverlayVideoError.writerFailed(writer.error?.localizedDescription ?? "Tiny source writer did not finish within 10 seconds.")
        }

        guard writer.status == .completed else {
            throw OverlayVideoError.writerFailed(writer.error?.localizedDescription ?? "Tiny source writer failed.")
        }
    }

    private func makeAudioSampleBuffer(
        durationSeconds: Double,
        sampleRate: Double,
        fillByte: UInt8
    ) throws -> CMSampleBuffer {
        let sampleCount = Int(sampleRate * durationSeconds)
        let bytesPerSample = 2
        let dataSize = sampleCount * bytesPerSample

        var asbd = AudioStreamBasicDescription(
            mSampleRate: sampleRate,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
            mBytesPerPacket: UInt32(bytesPerSample),
            mFramesPerPacket: 1,
            mBytesPerFrame: UInt32(bytesPerSample),
            mChannelsPerFrame: 1,
            mBitsPerChannel: 16,
            mReserved: 0
        )
        var formatDescription: CMAudioFormatDescription?
        guard CMAudioFormatDescriptionCreate(
            allocator: kCFAllocatorDefault,
            asbd: &asbd,
            layoutSize: 0,
            layout: nil,
            magicCookieSize: 0,
            magicCookie: nil,
            extensions: nil,
            formatDescriptionOut: &formatDescription
        ) == noErr, let formatDescription else {
            throw OverlayVideoError.writerFailed("Could not create tiny source audio format description.")
        }

        var blockBuffer: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: dataSize,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: dataSize,
            flags: kCMBlockBufferAssureMemoryNowFlag,
            blockBufferOut: &blockBuffer
        ) == noErr, let blockBuffer else {
            throw OverlayVideoError.writerFailed("Could not allocate tiny source audio block buffer.")
        }
        guard CMBlockBufferFillDataBytes(
            with: Int8(bitPattern: fillByte),
            blockBuffer: blockBuffer,
            offsetIntoDestination: 0,
            dataLength: dataSize
        ) == noErr else {
            throw OverlayVideoError.writerFailed("Could not zero-fill tiny source audio block buffer.")
        }

        var sampleBuffer: CMSampleBuffer?
        guard CMAudioSampleBufferCreateReadyWithPacketDescriptions(
            allocator: kCFAllocatorDefault,
            dataBuffer: blockBuffer,
            formatDescription: formatDescription,
            sampleCount: sampleCount,
            presentationTimeStamp: .zero,
            packetDescriptions: nil,
            sampleBufferOut: &sampleBuffer
        ) == noErr, let sampleBuffer else {
            throw OverlayVideoError.writerFailed("Could not create tiny source audio sample buffer.")
        }
        return sampleBuffer
    }

    private func makePixelBuffer(
        width: Int = 64,
        height: Int = 64,
        red: UInt8,
        green: UInt8,
        blue: UInt8
    ) throws -> CVPixelBuffer {
        var pixelBuffer: CVPixelBuffer?
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault,
            width,
            height,
            kCVPixelFormatType_32BGRA,
            [kCVPixelBufferIOSurfacePropertiesKey as String: [:]] as CFDictionary,
            &pixelBuffer
        )
        guard status == kCVReturnSuccess, let pixelBuffer else {
            throw OverlayVideoError.cannotCreatePixelBuffer
        }

        CVPixelBufferLockBaseAddress(pixelBuffer, [])
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, []) }
        guard let baseAddress = CVPixelBufferGetBaseAddress(pixelBuffer) else {
            throw OverlayVideoError.cannotCreatePixelBuffer
        }
        let bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)
        let bytes = baseAddress.assumingMemoryBound(to: UInt8.self)
        for y in 0..<height {
            for x in 0..<width {
                let offset = y * bytesPerRow + x * 4
                bytes[offset] = blue
                bytes[offset + 1] = green
                bytes[offset + 2] = red
                bytes[offset + 3] = 255
            }
        }
        return pixelBuffer
    }

    private func firstFrameLuma(from url: URL) async throws -> (max: Double, mean: Double) {
        try await frameLuma(from: url, at: 0)
    }

    private func frameLuma(
        from url: URL,
        at seconds: TimeInterval
    ) async throws -> (max: Double, mean: Double) {
        let asset = AVURLAsset(url: url)
        let tracks = try await asset.loadTracks(withMediaType: .video)
        let reader = try AVAssetReader(asset: asset)
        reader.timeRange = CMTimeRange(
            start: CMTime(seconds: seconds, preferredTimescale: 600),
            duration: CMTime(seconds: 0.25, preferredTimescale: 600)
        )
        let output = AVAssetReaderTrackOutput(
            track: try XCTUnwrap(tracks.first),
            outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
        )
        reader.add(output)
        XCTAssertTrue(reader.startReading())
        let sampleBuffer = try XCTUnwrap(output.copyNextSampleBuffer())
        let pixelBuffer = try XCTUnwrap(CMSampleBufferGetImageBuffer(sampleBuffer))

        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }
        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        let bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)
        let bytes = try XCTUnwrap(CVPixelBufferGetBaseAddress(pixelBuffer))
            .assumingMemoryBound(to: UInt8.self)

        var maxLuma = 0.0
        var sumLuma = 0.0
        for y in 0..<height {
            let rowStart = y * bytesPerRow
            for x in 0..<width {
                let offset = rowStart + x * 4
                let blue = Double(bytes[offset])
                let green = Double(bytes[offset + 1])
                let red = Double(bytes[offset + 2])
                let luma = 0.299 * red + 0.587 * green + 0.114 * blue
                maxLuma = max(maxLuma, luma)
                sumLuma += luma
            }
        }
        return (maxLuma, sumLuma / Double(width * height))
    }

    private func frameMaximumAlpha(from url: URL, at seconds: TimeInterval) async throws -> UInt8 {
        let asset = AVURLAsset(url: url)
        let tracks = try await asset.loadTracks(withMediaType: .video)
        let reader = try AVAssetReader(asset: asset)
        reader.timeRange = CMTimeRange(
            start: CMTime(seconds: seconds, preferredTimescale: 600),
            duration: CMTime(seconds: 0.25, preferredTimescale: 600)
        )
        let output = AVAssetReaderTrackOutput(
            track: try XCTUnwrap(tracks.first),
            outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
        )
        reader.add(output)
        XCTAssertTrue(reader.startReading())
        let sampleBuffer = try XCTUnwrap(output.copyNextSampleBuffer())
        let pixelBuffer = try XCTUnwrap(CMSampleBufferGetImageBuffer(sampleBuffer))

        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }
        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        let bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)
        let bytes = try XCTUnwrap(CVPixelBufferGetBaseAddress(pixelBuffer))
            .assumingMemoryBound(to: UInt8.self)

        var maximum: UInt8 = 0
        for y in 0..<height {
            let rowStart = y * bytesPerRow
            for x in 0..<width {
                maximum = max(maximum, bytes[rowStart + x * 4 + 3])
            }
        }
        return maximum
    }

    private func frameRGB(
        from url: URL,
        at seconds: TimeInterval,
        x: Int,
        y: Int
    ) async throws -> (red: Double, green: Double, blue: Double) {
        let asset = AVURLAsset(url: url)
        let tracks = try await asset.loadTracks(withMediaType: .video)
        let reader = try AVAssetReader(asset: asset)
        reader.timeRange = CMTimeRange(
            start: CMTime(seconds: seconds, preferredTimescale: 600),
            duration: CMTime(seconds: 0.25, preferredTimescale: 600)
        )
        let output = AVAssetReaderTrackOutput(
            track: try XCTUnwrap(tracks.first),
            outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
        )
        reader.add(output)
        XCTAssertTrue(reader.startReading())
        let sampleBuffer = try XCTUnwrap(output.copyNextSampleBuffer())
        let pixelBuffer = try XCTUnwrap(CMSampleBufferGetImageBuffer(sampleBuffer))

        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }
        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        XCTAssertTrue((0..<width).contains(x))
        XCTAssertTrue((0..<height).contains(y))
        let bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)
        let bytes = try XCTUnwrap(CVPixelBufferGetBaseAddress(pixelBuffer))
            .assumingMemoryBound(to: UInt8.self)
        let offset = y * bytesPerRow + x * 4
        return (
            red: Double(bytes[offset + 2]),
            green: Double(bytes[offset + 1]),
            blue: Double(bytes[offset])
        )
    }

    private func audioMeanAbsoluteAmplitude(from url: URL, at seconds: TimeInterval) async throws -> Double {
        let asset = AVURLAsset(url: url)
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        guard let track = tracks.first else { return 0 }
        let reader = try AVAssetReader(asset: asset)
        reader.timeRange = CMTimeRange(
            start: CMTime(seconds: seconds, preferredTimescale: 44_100),
            duration: CMTime(seconds: 0.25, preferredTimescale: 44_100)
        )
        let output = AVAssetReaderTrackOutput(
            track: track,
            outputSettings: [
                AVFormatIDKey: kAudioFormatLinearPCM,
                AVLinearPCMBitDepthKey: 16,
                AVLinearPCMIsFloatKey: false,
                AVLinearPCMIsBigEndianKey: false,
                AVLinearPCMIsNonInterleaved: false
            ]
        )
        reader.add(output)
        XCTAssertTrue(reader.startReading())

        var sampleTotal = 0.0
        var sampleCount = 0
        while let sampleBuffer = output.copyNextSampleBuffer(),
              let blockBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) {
            let byteCount = CMBlockBufferGetDataLength(blockBuffer)
            var bytes = [UInt8](repeating: 0, count: byteCount)
            let copyStatus = bytes.withUnsafeMutableBytes { rawBuffer in
                CMBlockBufferCopyDataBytes(
                    blockBuffer,
                    atOffset: 0,
                    dataLength: byteCount,
                    destination: rawBuffer.baseAddress!
                )
            }
            XCTAssertEqual(copyStatus, noErr)
            for index in stride(from: 0, to: byteCount - 1, by: 2) {
                let bits = UInt16(bytes[index]) | UInt16(bytes[index + 1]) << 8
                sampleTotal += abs(Double(Int16(bitPattern: bits)))
                sampleCount += 1
            }
        }
        return sampleCount > 0 ? sampleTotal / Double(sampleCount) : 0
    }

    private func frameMeanRGB(from url: URL, at seconds: TimeInterval) async throws -> (red: Double, green: Double, blue: Double) {
        let asset = AVURLAsset(url: url)
        let tracks = try await asset.loadTracks(withMediaType: .video)
        let reader = try AVAssetReader(asset: asset)
        reader.timeRange = CMTimeRange(
            start: CMTime(seconds: seconds, preferredTimescale: 600),
            duration: CMTime(seconds: 0.25, preferredTimescale: 600)
        )
        let output = AVAssetReaderTrackOutput(
            track: try XCTUnwrap(tracks.first),
            outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
        )
        reader.add(output)
        XCTAssertTrue(reader.startReading())
        let sampleBuffer = try XCTUnwrap(output.copyNextSampleBuffer())
        let pixelBuffer = try XCTUnwrap(CMSampleBufferGetImageBuffer(sampleBuffer))

        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }
        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        let bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)
        let bytes = try XCTUnwrap(CVPixelBufferGetBaseAddress(pixelBuffer))
            .assumingMemoryBound(to: UInt8.self)

        var red = 0.0
        var green = 0.0
        var blue = 0.0
        for y in 0..<height {
            let rowStart = y * bytesPerRow
            for x in 0..<width {
                let offset = rowStart + x * 4
                blue += Double(bytes[offset])
                green += Double(bytes[offset + 1])
                red += Double(bytes[offset + 2])
            }
        }
        let pixelCount = Double(width * height)
        return (red / pixelCount, green / pixelCount, blue / pixelCount)
    }
}

private extension OverlayVideoError {
    var isUnavailableTimelineTestEncoder: Bool {
        switch self {
        case .unsupportedEncoder, .cannotStartWriter:
            return true
        case let .writerFailed(message, _):
            return message.localizedCaseInsensitiveContains("encoder") || message.contains("-12903")
        case .unreadableVideo,
             .cannotCreatePixelBuffer,
             .cannotCreateBitmapContext,
             .invalidConfiguration,
             .cancelled:
            return false
        }
    }
}

#endif
