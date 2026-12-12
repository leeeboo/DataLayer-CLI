import CRTOCore
import Foundation

/// Materialize the existing value model once, without retaining pointers in a
/// project, handing them to render threads or normalizing the series twice.
enum FITCoreReader {
    static func parse(_ data: Data, validateCRC: Bool) throws -> ParsedActivity {
        var options = RTOCoreParseOptionsV1(
            validate_crc: validateCRC,
            maximum_file_size_bytes: FITParser.maximumFileSizeBytes,
            maximum_message_count: 250_000
        )
        var error = RTOCoreDetailedErrorV1()
        let handle = data.withUnsafeBytes { bytes in
            rto_core_parse_bytes_v1(bytes.bindMemory(to: UInt8.self).baseAddress, bytes.count, &options, &error)
        }
        guard let handle else { throw parseError(error) }
        defer { rto_session_release_v1(handle) }

        var sport: UInt8 = 0
        var offset: Int32 = 0
        let hasSport = rto_series_sport_v1(handle, &sport)
        let hasOffset = rto_session_file_utc_offset_v1(handle, &offset)
        let pauses = try pausedRanges(handle)

        let count = rto_series_sample_count_v1(handle)
        guard count > 0 else { throw FITError.noRecordMessages }
        var samples = [TelemetrySample]()
        samples.reserveCapacity(count)
        var value = RTOCoreSampleV1()
        for index in 0..<count {
            guard rto_series_copy_sample_v1(handle, index, &value) else {
                throw CocoaError(.fileReadCorruptFile)
            }
            samples.append(sample(value))
        }
        return ParsedActivity(
            series: TelemetrySeries(normalizedSamples: samples, pausedRanges: pauses),
            sport: hasSport ? TelemetrySport(fitSportCode: Int(sport)) : nil,
            timeZoneOffsetSeconds: hasOffset ? Int(offset) : nil
        )
    }

    private static func pausedRanges(_ handle: OpaquePointer) throws -> [TelemetryPausedRange] {
        var pauseShift = 0.0
        let pauses = try (0..<rto_series_pause_count_v1(handle)).map { index in
            var activeStart = 0.0, duration = 0.0
            guard rto_series_copy_pause_v1(handle, index, &activeStart, &duration) else {
                throw CocoaError(.fileReadCorruptFile)
            }
            let start = activeStart + pauseShift
            pauseShift += duration
            return TelemetryPausedRange(start: start, duration: duration)
        }

        let heldTime = rto_session_wall_duration_v1(handle) - rto_series_duration_v1(handle)
        guard abs(heldTime - pauseShift) > 1e-6 else { return pauses }

        // Late or contradictory timer events can leave a hold outside the timer
        // list. FITCore's profile timeline includes both inferred and explicit
        // hold boundaries even without altitude. Read it only for these files.
        let count = rto_session_altitude_point_count_v1(handle)
        var points = [RTOAltitudePointV1](repeating: .init(), count: count)
        var copied = 0
        guard rto_session_copy_altitude_points_v1(handle, &points, count, &copied, nil), copied == count else {
            throw CocoaError(.fileReadCorruptFile)
        }
        var holds = [TelemetryPausedRange]()
        for (start, end) in zip(points, points.dropFirst()) {
            // A timer boundary can coincide with the next sample. In that
            // case only the excess over the active interval was held.
            let active = end.active_elapsed_seconds - start.active_elapsed_seconds
            let duration = end.wall_elapsed_seconds - start.wall_elapsed_seconds - active
            if active >= 0, duration > 1e-6 {
                holds.append(.init(start: start.wall_elapsed_seconds, duration: duration))
            }
        }
        // Replace the entire list together so subsequent pauses stay on the
        // wall clock. Never invent a pause from a duration discrepancy alone.
        let total = holds.reduce(0) { $0 + $1.duration }
        return abs(total - heldTime) <= 1e-6 ? holds : pauses
    }

    private static func sample(_ source: RTOCoreSampleV1) -> TelemetrySample {
        let v = source.telemetry
        func field<Flag: RawRepresentable, Value>(_ flag: Flag, _ value: Value) -> Value?
            where Flag.RawValue: FixedWidthInteger {
            v.valid_fields & UInt64(flag.rawValue) != 0 ? value : nil
        }

        let timestamp = field(RTO_VALID_TIMESTAMP_UNIX_SECONDS, v.timestamp_unix_seconds)
        let cadence = field(RTO_VALID_CADENCE_SPM, v.cadence_spm) ?? field(RTO_VALID_CADENCE_RPM, v.cadence_spm)
        var result = TelemetrySample(
            elapsed: v.elapsed_seconds,
            date: timestamp.map { Date(timeIntervalSince1970: $0) },
            latitude: field(RTO_VALID_LATITUDE, v.latitude),
            longitude: field(RTO_VALID_LONGITUDE, v.longitude),
            altitudeMeters: field(RTO_VALID_ALTITUDE_M, v.altitude_m),
            totalAscentMeters: field(RTO_VALID_TOTAL_ASCENT_M, v.total_ascent_m),
            heartRate: field(RTO_VALID_HEART_RATE_BPM, Int(v.heart_rate_bpm)),
            cadence: cadence.map { Int($0) },
            distanceMeters: field(RTO_VALID_DISTANCE_M, v.distance_m),
            speedMetersPerSecond: field(RTO_VALID_SPEED_MPS, v.speed_mps),
            powerWatts: field(RTO_VALID_POWER_WATTS, Int(v.power_watts)),
            verticalOscillationCentimeters: field(RTO_VALID_VERTICAL_OSCILLATION_CM, v.vertical_oscillation_cm),
            groundContactTimeMilliseconds: field(RTO_VALID_GROUND_CONTACT_TIME_MS, v.ground_contact_time_ms),
            groundContactTimePercent: field(RTO_VALID_GROUND_CONTACT_TIME_PERCENT, v.ground_contact_time_percent),
            groundContactTimeBalancePercent: field(RTO_VALID_GROUND_CONTACT_TIME_BALANCE_PERCENT, v.ground_contact_time_balance_percent),
            verticalRatioPercent: field(RTO_VALID_VERTICAL_RATIO_PERCENT, v.vertical_ratio_percent),
            respirationRateBreathsPerMinute: field(RTO_VALID_RESPIRATION_RATE_BREATHS_PER_MINUTE, v.respiration_rate_breaths_per_minute),
            stepSpeedLossPercent: field(RTO_VALID_STEP_SPEED_LOSS_PERCENT, v.step_speed_loss_percent),
            formPowerWatts: field(RTO_VALID_FORM_POWER_WATTS, Int(v.form_power_watts)),
            airPowerWatts: field(RTO_VALID_AIR_POWER_WATTS, Int(v.air_power_watts)),
            legSpringStiffnessKilonewtonsPerMeter: field(RTO_VALID_LEG_SPRING_STIFFNESS_KN_PER_M, v.leg_spring_stiffness_kn_per_m),
            totalCalories: field(RTO_VALID_TOTAL_CALORIES, v.total_calories),
            stepLengthMeters: field(RTO_VALID_STEP_LENGTH_M, v.step_length_m),
            temperatureCelsius: field(RTO_VALID_TEMPERATURE_CELSIUS, Int(v.temperature_celsius))
        )
        result.hasSyntheticDistance = source.flags & UInt32(RTO_SAMPLE_SYNTHETIC_DISTANCE.rawValue) != 0
        if source.flags & UInt32(RTO_SAMPLE_SOURCE_ALTITUDE.rawValue) != 0 {
            result.sourceAltitudeMeters = source.source_altitude_m
        }
        return result
    }

    /// The C API reports structural offsets and counts, never activity data.
    private static func parseError(_ detail: RTOCoreDetailedErrorV1) -> Error {
        switch detail.fit_error_kind {
        case 1: return FITError.fileTooSmall
        case 2: return FITError.fileTooLarge(maximumBytes: detail.expected, actualBytes: detail.actual)
        case 4: return FITError.unsupportedHeaderSize(detail.actual)
        case 5: return FITError.invalidSignature
        case 6: return FITError.truncatedFile(expected: detail.expected, actual: detail.actual)
        case 7: return FITError.headerCRCMismatch(expected: UInt16(clamping: detail.expected),
                                                 actual: UInt16(clamping: detail.actual))
        case 8: return FITError.fileCRCMismatch(expected: UInt16(clamping: detail.expected),
                                               actual: UInt16(clamping: detail.actual))
        case 9: return FITError.malformedRecord(offset: detail.offset)
        case 10: return FITError.missingDefinition(localMessageType: UInt8(clamping: detail.actual))
        case 11: return FITError.recordLimitExceeded(limit: detail.expected)
        case 12: return FITError.activityDurationLimitExceeded(maximumSeconds: detail.expected)
        case 13: return FITError.noRecordMessages
        default: return CocoaError(.fileReadUnknown)
        }
    }
}
