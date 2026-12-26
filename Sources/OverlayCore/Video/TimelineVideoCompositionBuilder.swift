#if canImport(AVFoundation)
import AVFoundation
import Foundation

private struct TimelineColorParameters {
    var sourceInfo: VideoColorInfo?
    var settings: VideoColorSettings?
    var lut: ClipLUT?
}

/// Keep the same audio track across cuts, even when the next camera has a
/// different sample rate or codec. AVFoundation's compatibility hint can return
/// nil for an edit it can decode, splitting the sound across alternate tracks.
/// Parallel audio recorded in one clip still needs a separate track per input.
struct TimelineAudioTracks {
    private var tracks: [Int: AVMutableCompositionTrack] = [:]

    mutating func insert(
        _ range: CMTimeRange, of source: AVAssetTrack, index: Int,
        at start: CMTime, into composition: AVMutableComposition
    ) throws {
        if let existing = tracks[index], CMTimeRangeGetEnd(existing.timeRange) <= start {
            do {
                try existing.insertTimeRange(range, of: source, at: start)
                return
            } catch {
                // Retry on a separate track if the formats really cannot share one.
            }
        }
        guard let track = composition.addMutableTrack(
            withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid
        ) else {
            throw OverlayVideoError.writerFailed("Could not create timeline audio composition track.")
        }
        do {
            try track.insertTimeRange(range, of: source, at: start)
            tracks[index] = track
        } catch {
            composition.removeTrack(track)
            throw error
        }
    }
}

/// Assembles an `AVMutableComposition` from a timeline's resolved visible video segments: every
/// segment's video and audio land at its timeline position, and uncovered ranges stay empty so
/// playback and sample reading produce black frames and silence there.
///
/// Shared by `TimelineVideoWriter` (export) and the studio preview player so both read the same
/// clip geometry the same way.
public enum TimelineVideoCompositionBuilder {
    public static func make(
        project: TimelineProject,
        videoClips: [TimelineClip],
        requiredEnd: TimeInterval,
        renderSize requestedRenderSize: CGSize? = nil,
        framesPerSecond requestedFramesPerSecond: Double? = nil
    ) throws -> (
        composition: AVMutableComposition,
        videoRanges: [CMTimeRange],
        videoComposition: AVMutableVideoComposition
    ) {
        let composition = AVMutableComposition()
        var audioTracks = TimelineAudioTracks()
        let timescale = FrameRateCanonicalizer.timelineTimescale
        var videoRanges: [CMTimeRange] = []
        var videoInstructions: [AVMutableVideoCompositionInstruction] = []
        var colorByInstruction: [ObjectIdentifier: TimelineColorParameters] = [:]
        let renderSize = sanitizedRenderSize(
            requestedRenderSize ?? CGSize(width: project.outputWidth, height: project.outputHeight)
        )
        let framesPerSecond = sanitizedFramesPerSecond(
            requestedFramesPerSecond ?? project.framesPerSecond
        )

        for clip in videoClips {
            guard let videoAsset = project.asset(id: clip.assetID), videoAsset.kind == .video else {
                throw OverlayVideoError.invalidConfiguration("Timeline video clip references a missing video asset.")
            }
            let sourceAsset = AVURLAsset(url: videoAsset.url)
            guard let sourceVideoTrack = sourceAsset.tracks(withMediaType: .video).first else {
                throw OverlayVideoError.unreadableVideo("No video track found in \(videoAsset.url.path).")
            }
            // Resolved visible clips are serial, not simultaneous. Reuse a compatible
            // composition track so AVFoundation does not initialize one decoder pipeline
            // per edit when the reader prepares the first frame of a long timeline.
            guard let compositionVideoTrack = composition.mutableTrack(compatibleWith: sourceVideoTrack)
                ?? composition.addMutableTrack(
                    withMediaType: .video,
                    preferredTrackID: kCMPersistentTrackID_Invalid
                ) else {
                throw OverlayVideoError.writerFailed("Could not create timeline video composition track.")
            }

            let requestedSourceDuration = CMTime(seconds: clip.duration, preferredTimescale: timescale)
            let sourceRange = try availableVideoSourceRange(
                for: clip,
                videoTrack: sourceVideoTrack,
                preferredTimescale: timescale
            )

            let destinationStart = CMTime(seconds: clip.timelineStart, preferredTimescale: timescale)
            try compositionVideoTrack.insertTimeRange(
                sourceRange,
                of: sourceVideoTrack,
                at: destinationStart
            )
            let transform = aspectFitTransform(
                naturalSize: sourceVideoTrack.naturalSize,
                preferredTransform: sourceVideoTrack.preferredTransform,
                videoTransform: clip.videoTransform,
                renderSize: renderSize
            )
            let color = TimelineColorParameters(
                sourceInfo: videoAsset.colorInfo
                    ?? sourceVideoTrack.formatDescriptions.first
                        .flatMap { VideoColorInfo.read(from: $0 as! CMFormatDescription) },
                settings: clip.colorSettings,
                lut: clip.lut
            )
            // Keep the source edit list and audio timing intact. Empty edits are black gaps
            // in the instructions, even when they occur inside a trimmed timeline clip.
            for range in videoSampleRanges(in: sourceVideoTrack, intersecting: sourceRange) {
                let start = CMTimeAdd(destinationStart, CMTimeSubtract(range.start, sourceRange.start))
                let destination = CMTimeRange(start: start, duration: range.duration)
                videoRanges.append(destination)
                let layer = AVMutableVideoCompositionLayerInstruction(assetTrack: compositionVideoTrack)
                layer.setTransform(transform, at: start)
                let instruction = AVMutableVideoCompositionInstruction()
                instruction.timeRange = destination
                instruction.layerInstructions = [layer]
                instruction.backgroundColor = CGColor(gray: 0, alpha: 1)
                videoInstructions.append(instruction)
                colorByInstruction[ObjectIdentifier(instruction)] = color
            }

            for (index, sourceAudioTrack) in sourceAsset.tracks(withMediaType: .audio).enumerated() {
                let audioStart = CMTimeAdd(
                    sourceAudioTrack.timeRange.start,
                    CMTime(seconds: clip.sourceIn, preferredTimescale: timescale)
                )
                let audioEnd = CMTimeAdd(audioStart, requestedSourceDuration)
                let availableAudioEnd = CMTimeRangeGetEnd(sourceAudioTrack.timeRange)
                let audioDuration = minTime(requestedSourceDuration, CMTimeSubtract(availableAudioEnd, audioStart))
                guard audioStart >= sourceAudioTrack.timeRange.start,
                      audioEnd > sourceAudioTrack.timeRange.start,
                      audioDuration > .zero else {
                    continue
                }
                try audioTracks.insert(
                    CMTimeRange(start: audioStart, duration: audioDuration),
                    of: sourceAudioTrack, index: index, at: destinationStart, into: composition
                )
            }
        }

        let requiredEndTime = CMTime(seconds: requiredEnd, preferredTimescale: timescale)
        if composition.duration < requiredEndTime {
            composition.insertEmptyTimeRange(
                CMTimeRange(
                    start: composition.duration,
                    duration: CMTimeSubtract(requiredEndTime, composition.duration)
                )
            )
        }


        let videoComposition = AVMutableVideoComposition()
        videoComposition.renderSize = renderSize
        videoComposition.frameDuration = FrameRateCanonicalizer.frameDuration(
            for: framesPerSecond,
            preferredTimescale: 60_000
        )
        videoComposition.instructions = instructionsFillingGaps(
            videoInstructions,
            requiredEnd: requiredEndTime
        )

        if !videoClips.isEmpty {
            videoComposition.customVideoCompositorClass = LUTVideoCompositor.self
            videoComposition.instructions = videoComposition.instructions.compactMap { instruction in
                guard let instruction = instruction as? AVMutableVideoCompositionInstruction else { return nil }
                let layer = instruction.layerInstructions.first
                var transform = CGAffineTransform.identity
                layer?.getTransformRamp(for: instruction.timeRange.start, start: &transform, end: nil, timeRange: nil)
                let color = colorByInstruction[ObjectIdentifier(instruction)]
                return LUTVideoInstruction(
                    timeRange: instruction.timeRange,
                    trackID: layer?.trackID,
                    transform: transform,
                    sourceInfo: color?.sourceInfo,
                    colorSettings: color?.settings,
                    lut: color?.lut
                )
            }
        }
        return (composition, videoRanges, videoComposition)
    }

    /// Creates a source-time-preserving custom composition for preview and high-precision frame extraction.
    public static func makeSingleAssetVideoComposition(
        asset: AVAsset,
        trackID: CMPersistentTrackID,
        timeRange: CMTimeRange,
        transform: CGAffineTransform,
        renderSize: CGSize,
        sourceInfo: VideoColorInfo?,
        settings: VideoColorSettings?,
        lut: ClipLUT?
    ) -> AVMutableVideoComposition {
        let videoComposition = AVMutableVideoComposition()
        videoComposition.renderSize = renderSize
        let track = asset.tracks(withMediaType: .video).first(where: { $0.trackID == trackID })
        let trackRate = track?.nominalFrameRate
        let frameRate = trackRate.flatMap { $0 > 0 ? Double($0) : nil } ?? 30
        videoComposition.frameDuration = FrameRateCanonicalizer.frameDuration(
            for: frameRate,
            preferredTimescale: 60_000
        )
        let colorInfo = sourceInfo ?? track?.formatDescriptions.first
            .flatMap { VideoColorInfo.read(from: $0 as! CMFormatDescription) }
        func instruction(_ range: CMTimeRange, sourceTrackID: CMPersistentTrackID?) -> LUTVideoInstruction {
            LUTVideoInstruction(timeRange: range, trackID: sourceTrackID, transform: transform,
                sourceInfo: colorInfo, colorSettings: settings, lut: lut)
        }

        // Edit lists can contain empty video segments even when the track's timeRange covers
        // the entire asset. Requiring that track in an empty segment gives the compositor no
        // source frame, failing playback with unreadableVideo and image generation with -11832.
        var instructions: [LUTVideoInstruction] = []
        var cursor = timeRange.start
        let end = CMTimeRangeGetEnd(timeRange)
        for range in videoSampleRanges(in: track, intersecting: timeRange) {
            if range.start > cursor {
                instructions.append(instruction(CMTimeRange(start: cursor,
                    duration: CMTimeSubtract(range.start, cursor)), sourceTrackID: nil))
            }
            instructions.append(instruction(range, sourceTrackID: trackID))
            cursor = CMTimeRangeGetEnd(range)
        }
        if cursor < end {
            instructions.append(instruction(CMTimeRange(start: cursor,
                duration: CMTimeSubtract(end, cursor)), sourceTrackID: nil))
        }
        videoComposition.instructions = instructions
        videoComposition.customVideoCompositorClass = LUTVideoCompositor.self
        return videoComposition
    }

    private static func videoSampleRanges(in track: AVAssetTrack?, intersecting timeRange: CMTimeRange) -> [CMTimeRange] {
        let segments = track?.segments ?? []
        let ranges = segments.isEmpty ? [track?.timeRange ?? timeRange]
            : segments.filter { !$0.isEmpty }.map { $0.timeMapping.target }
        return ranges.map { CMTimeRangeGetIntersection($0, otherRange: timeRange) }
            .filter { $0.isValid && $0.duration > .zero }
            .sorted { $0.start < $1.start }
    }

    /// A container's duration can legitimately extend past its video track (for example when
    /// audio or edit-list metadata has a slightly longer tail). Timeline clips use the container
    /// duration, so clamp only the media range to the actual video track and leave the remainder
    /// as the timeline's normal black gap.
    static func availableVideoSourceRange(
        for clip: TimelineClip,
        videoTrack: AVAssetTrack,
        preferredTimescale: CMTimeScale
    ) throws -> CMTimeRange {
        let trackStart = videoTrack.timeRange.start
        let trackEnd = CMTimeRangeGetEnd(videoTrack.timeRange)
        let sourceStart = CMTimeAdd(
            trackStart,
            CMTime(seconds: clip.sourceIn, preferredTimescale: preferredTimescale)
        )
        let requestedDuration = CMTime(seconds: clip.duration, preferredTimescale: preferredTimescale)
        let availableDuration = CMTimeSubtract(trackEnd, sourceStart)
        guard CMTimeCompare(sourceStart, trackStart) >= 0,
              CMTimeCompare(sourceStart, trackEnd) < 0,
              CMTimeCompare(requestedDuration, .zero) > 0,
              CMTimeCompare(availableDuration, .zero) > 0 else {
            throw OverlayVideoError.invalidConfiguration("Timeline video clip extends past its source video duration.")
        }
        return CMTimeRange(
            start: sourceStart,
            duration: minTime(requestedDuration, availableDuration)
        )
    }

    public static func aspectFitTransform(
        naturalSize: CGSize,
        preferredTransform: CGAffineTransform,
        videoTransform: VideoTransform = .identity,
        renderSize: CGSize
    ) -> CGAffineTransform {
        let sourceTransform = videoTransform.sourceTransform(naturalSize: naturalSize, preferredTransform: preferredTransform)
        let transformedRect = CGRect(origin: .zero, size: naturalSize).applying(sourceTransform)
        // Fit the recorded source once. A manual rotation keeps that scale and the canvas fixed,
        // so pixels outside the canvas are cropped exactly as in JianYing's 90-degree action.
        let originalRect = CGRect(origin: .zero, size: naturalSize).applying(preferredTransform)
        let displaySize = CGSize(width: abs(originalRect.width), height: abs(originalRect.height))
        let scale = min(
            renderSize.width / max(1, displaySize.width),
            renderSize.height / max(1, displaySize.height)
        )
        let x = -transformedRect.minX * scale + (renderSize.width - abs(transformedRect.width) * scale) / 2
            + CGFloat(videoTransform.positionX) * renderSize.width / 2
        let y = -transformedRect.minY * scale + (renderSize.height - abs(transformedRect.height) * scale) / 2
            + CGFloat(videoTransform.positionY) * renderSize.height / 2
        return sourceTransform
            .concatenating(CGAffineTransform(scaleX: scale, y: scale))
            .concatenating(CGAffineTransform(translationX: x, y: y))
    }

    private static func instructionsFillingGaps(
        _ videoInstructions: [AVMutableVideoCompositionInstruction],
        requiredEnd: CMTime
    ) -> [AVVideoCompositionInstructionProtocol] {
        let sorted = videoInstructions.sorted { $0.timeRange.start < $1.timeRange.start }
        var result: [AVVideoCompositionInstructionProtocol] = []
        var cursor = CMTime.zero
        for instruction in sorted {
            if instruction.timeRange.start > cursor {
                result.append(blackInstruction(
                    start: cursor,
                    duration: CMTimeSubtract(instruction.timeRange.start, cursor)
                ))
            }
            result.append(instruction)
            cursor = maxTime(cursor, CMTimeRangeGetEnd(instruction.timeRange))
        }
        if requiredEnd > cursor {
            result.append(blackInstruction(start: cursor, duration: CMTimeSubtract(requiredEnd, cursor)))
        }
        return result
    }

    private static func blackInstruction(start: CMTime, duration: CMTime) -> AVMutableVideoCompositionInstruction {
        let instruction = AVMutableVideoCompositionInstruction()
        instruction.timeRange = CMTimeRange(start: start, duration: duration)
        instruction.layerInstructions = []
        instruction.backgroundColor = CGColor(gray: 0, alpha: 1)
        return instruction
    }

    private static func sanitizedRenderSize(_ size: CGSize) -> CGSize {
        guard size.width.isFinite, size.height.isFinite, size.width > 0, size.height > 0 else {
            return CGSize(width: 1_920, height: 1_080)
        }
        return size
    }

    private static func sanitizedFramesPerSecond(_ value: Double) -> Double {
        let finiteValue = value.isFinite && value > 0 ? value : 30
        return FrameRateCanonicalizer.canonicalize(finiteValue)
    }

    private static func minTime(_ lhs: CMTime, _ rhs: CMTime) -> CMTime {
        CMTimeCompare(lhs, rhs) <= 0 ? lhs : rhs
    }

    private static func maxTime(_ lhs: CMTime, _ rhs: CMTime) -> CMTime {
        CMTimeCompare(lhs, rhs) >= 0 ? lhs : rhs
    }
}

#endif
