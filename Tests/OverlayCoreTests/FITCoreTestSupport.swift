import CRTOCore
import Foundation
#if SWIFT_PACKAGE
@testable import OverlayCore
#endif

/// Exercise the same FITCore corrections as file imports on synthetic samples.
/// Shared by the XCTest suite and the Web editor's native reference generator.
enum FITCoreTestSupport {
    static func correctingRunningDecelerations(in samples: [TelemetrySample]) throws -> [TelemetrySample] {
        let input = samples.enumerated().map { index, sample in
            var value = RTOCoreSampleV1()
            value.telemetry.elapsed_seconds = sample.elapsed
            if let speed = sample.speedMetersPerSecond {
                value.telemetry.valid_fields |= UInt64(RTO_VALID_SPEED_MPS.rawValue)
                value.telemetry.speed_mps = speed
            }
            if let distance = sample.distanceMeters {
                value.telemetry.valid_fields |= UInt64(RTO_VALID_DISTANCE_M.rawValue)
                value.telemetry.distance_m = distance
            }
            if let date = sample.date {
                value.telemetry.valid_fields |= UInt64(RTO_VALID_TIMESTAMP_UNIX_SECONDS.rawValue)
                value.telemetry.timestamp_unix_seconds = date.timeIntervalSince1970
            }
            if sample.hasSyntheticDistance {
                value.flags |= UInt32(RTO_SAMPLE_SYNTHETIC_DISTANCE.rawValue)
            }
            if index > 0, sample.trackSegmentIndex != samples[index - 1].trackSegmentIndex {
                value.flags |= UInt32(RTO_SAMPLE_RECORDING_GAP.rawValue)
            }
            return value
        }
        guard let result = rto_series_correct_running_decelerations_v1(input, input.count, nil) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        defer { rto_session_release_v1(result) }
        return try copyValues(result, onto: samples) { sample, value in
            sample.speedMetersPerSecond = value.telemetry.valid_fields & UInt64(RTO_VALID_SPEED_MPS.rawValue) != 0
                ? value.telemetry.speed_mps : nil
        }
    }

    static func smoothingAltitude(in series: TelemetrySeries) throws -> TelemetrySeries {
        let samples = series.samples
        var segment: Int64 = 0
        let input = samples.enumerated().map { index, sample in
            var value = RTOCoreSampleV1()
            value.telemetry.elapsed_seconds = sample.elapsed
            if let altitude = sample.sourceAltitudeMeters ?? sample.altitudeMeters {
                value.telemetry.valid_fields |= UInt64(RTO_VALID_ALTITUDE_M.rawValue)
                value.telemetry.altitude_m = altitude
            }
            if index > 0 {
                let prior = samples[index - 1]
                let wallDelta = series.wallElapsed(forActiveElapsed: sample.elapsed)
                    - series.wallElapsed(forActiveElapsed: prior.elapsed)
                if prior.trackSegmentIndex != sample.trackSegmentIndex || wallDelta > sample.elapsed - prior.elapsed + 1e-6 {
                    segment += 1
                }
            }
            value.flags = UInt32(RTO_SAMPLE_ALTITUDE_SEGMENT.rawValue)
            value.altitude_segment = segment
            return value
        }
        guard let source = rto_series_create_v1(input, input.count, nil, 0, false, nil) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        defer { rto_session_release_v1(source) }
        guard let result = rto_series_smooth_altitude_v1(source, nil) else { throw CocoaError(.fileReadCorruptFile) }
        defer { rto_session_release_v1(result) }
        let smoothed = try copyValues(result, onto: samples) { sample, value in
            if value.flags & UInt32(RTO_SAMPLE_SOURCE_ALTITUDE.rawValue) != 0 {
                sample.sourceAltitudeMeters = value.source_altitude_m
                sample.altitudeMeters = value.telemetry.altitude_m
            }
        }
        return TelemetrySeries(normalizedSamples: smoothed, pausedRanges: series.pausedRanges)
    }

    private static func copyValues(
        _ handle: OpaquePointer, onto samples: [TelemetrySample],
        update: (inout TelemetrySample, RTOCoreSampleV1) -> Void
    ) throws -> [TelemetrySample] {
        // The native value constructor can insert samples across sparse input.
        // Read the original timestamps directly to preserve missing fields.
        let count = rto_series_sample_count_v1(handle)
        var cursor = 0
        var output = samples
        for index in output.indices {
            var value = RTOCoreSampleV1()
            repeat {
                guard cursor < count, rto_series_copy_sample_v1(handle, cursor, &value) else {
                    throw CocoaError(.fileReadCorruptFile)
                }
                cursor += 1
            } while value.telemetry.elapsed_seconds < samples[index].elapsed
            guard value.telemetry.elapsed_seconds == samples[index].elapsed else { throw CocoaError(.fileReadCorruptFile) }
            update(&output[index], value)
        }
        return output
    }
}
