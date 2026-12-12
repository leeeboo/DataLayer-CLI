import Foundation
@testable import OverlayCore
import XCTest

final class FITParserTests: XCTestCase {
    func testLateStartPreservesInferredHoldWhenTimerEvidenceConflicts() throws {
        for earlierStop in [false, true] {
            let data = lateStartFIT(timerSeconds: earlierStop ? 41 : 55, earlierStop: earlierStop)
            let series = try FITParser().parse(data: data)
            XCTAssertEqual(series.duration, 80)
            XCTAssertEqual(series.activeDuration, 10)
            XCTAssertEqual(series.pausedRanges, [.init(start: 0, duration: 70)])
            let start = try XCTUnwrap(series.activityStartDate)
            for wall in [0.0, 1, 35, 69.999, 70, 70.5, 71, 80] {
                XCTAssertEqual(series.sample(at: wall).elapsed, max(0, wall - 70), accuracy: 1e-6)
                XCTAssertEqual(series.date(atElapsed: wall), start.addingTimeInterval(wall))
            }
            XCTAssertEqual(series.sample(at: 35), series.sample(at: 0))
            XCTAssertEqual(series.wallElapsed(forActiveElapsed: 1), 71)
            XCTAssertEqual(series.sample(at: 70.5).date, start.addingTimeInterval(70.5))
            XCTAssertEqual(series.sample(at: 71).date, start.addingTimeInterval(71))

            let cut = series.trimmed(by: .init(startSeconds: 65, endSeconds: 73))
            XCTAssertEqual(cut.duration, 8)
            XCTAssertEqual(cut.activeDuration, 3)
            XCTAssertEqual(cut.pausedRanges, [.init(start: 0, duration: 5)])
            XCTAssertEqual(cut.date(atElapsed: 6), start.addingTimeInterval(71))

            let resumed = series.trimmed(by: .init(startSeconds: 70, endSeconds: 70.5))
            XCTAssertEqual(resumed.date(atElapsed: 0), start.addingTimeInterval(70))
            XCTAssertEqual(resumed.date(atElapsed: 0.5), start.addingTimeInterval(70.5))
        }
    }

    func testLateStartKeepsSubsequentTimerPauseOnWallClock() throws {
        // A stop exactly at the first active sample can share its timeline point.
        for stop: UInt32 in [71, 73] {
            let data = lateStartFIT(timerSeconds: 55, pause: (stop, stop + 3))
            let series = try FITParser().parse(data: data)
            XCTAssertEqual(series.duration, 80)
            XCTAssertEqual(series.activeDuration, 7)
            XCTAssertEqual(series.pausedRanges, [.init(start: 0, duration: 70), .init(start: Double(stop), duration: 3)])
            XCTAssertEqual(series.sample(at: Double(stop) + 1).elapsed, Double(stop) - 70)
            XCTAssertEqual(series.wallElapsed(forActiveElapsed: 4), 77)
        }
    }

    func testResumeWithoutFurtherActivityDoesNotExtendPastLastSample() throws {
        let data = lateStartFIT(timerSeconds: 55, pause: (70, 80))
        let series = try FITParser().parse(data: data)
        XCTAssertEqual(series.activeDuration, 0)
        XCTAssertEqual(series.duration, 0)
        XCTAssertTrue(series.pausedRanges.isEmpty)
    }

    func testLateStartWithConsistentSummaryRestoresOnlySupportedTime() throws {
        for seconds: UInt32 in [40, 41] {
            let series = try FITParser().parse(data: lateStartFIT(timerSeconds: seconds))
            XCTAssertEqual(series.duration, seconds == 40 ? 40 : 80)
            XCTAssertEqual(series.activeDuration, Double(seconds))
            XCTAssertEqual(series.pausedRanges, seconds == 40 ? [] : [.init(start: 11, duration: 39)])
            XCTAssertEqual(series.sample(at: 1).elapsed, 1)
        }
    }

    func testTerminalPauseEndsAtLastRecordEvenWithDuplicateStop() throws {
        for duplicate in [true, false] {
            var content = Data()
            appendStandardRecordDefinition(localMessageType: 0, to: &content)
            appendEventDefinition(localMessageType: 1, to: &content)
            appendTimerStartEvent(timestamp: 1_000, localMessageType: 1, to: &content)
            if !duplicate {
                appendTimerStopEvent(timestamp: 1_010, localMessageType: 1, to: &content)
                appendTimerStartEvent(timestamp: 1_070, localMessageType: 1, to: &content)
            }
            appendTimerStopEvent(timestamp: duplicate ? 1_011 : 1_072, localMessageType: 1, to: &content)
            let end = duplicate ? 48 : 94
            let active = duplicate ? 11 : 12
            for second in [0, 4, end] {
                appendRecord(TestRecord(timestamp: UInt32(1_000 + second), latitude: 0, longitude: 0,
                    distanceMeters: Double(second == end ? active : second) * 3, speed: 3, heartRate: 150,
                    cadence: 80), localMessageType: 0, to: &content)
            }
            if duplicate { appendTimerStopEvent(timestamp: 1_080, localMessageType: 1, to: &content) }
            let series = try FITParser().parse(data: makeFITFile(content: content))
            XCTAssertEqual(series.duration, Double(end))
            XCTAssertEqual(series.activeDuration, Double(active))
            XCTAssertEqual(series.pausedRanges, duplicate ? [.init(start: 11, duration: 37)]
                : [.init(start: 10, duration: 60), .init(start: 72, duration: 22)])
            XCTAssertEqual(series.sample(at: Double(end) - 1).elapsed, Double(active))
        }
    }

    func testSessionTailAndLapUseTimerTimeAfterAPause() throws {
        for timerMilliseconds: UInt32 in [15_500, .max] {
            var content = Data()
            appendStandardRecordDefinition(localMessageType: 0, to: &content)
            appendEventDefinition(localMessageType: 1, to: &content)
            appendSessionSummaryDefinition(localMessageType: 2, to: &content)
            appendLapSummaryDefinition(localMessageType: 3, to: &content)
            appendTimerStartEvent(timestamp: 1_000, localMessageType: 1, to: &content)
            for (second, meters) in [(0, 0), (5, 15), (75, 45)] {
                appendRecord(TestRecord(timestamp: UInt32(1_000 + second), latitude: 0, longitude: 0,
                    distanceMeters: Double(meters), speed: 3, heartRate: 150, cadence: 80),
                    localMessageType: 0, to: &content)
                if second == 5 {
                    appendTimerStopEvent(timestamp: 1_005, localMessageType: 1, to: &content)
                    appendTimerStartEvent(timestamp: 1_065, localMessageType: 1, to: &content)
                }
            }
            appendLapSummary(timestamp: 1_073, startTime: 1_000, totalElapsedMilliseconds: 73_000,
                totalTimerMilliseconds: 13_000, totalDistanceMeters: 40, totalCalories: 1, localMessageType: 3, to: &content)
            appendSessionSummary(timestamp: 1_075, startTime: 1_000, totalElapsedMilliseconds: 75_500,
                totalTimerMilliseconds: timerMilliseconds, totalDistanceMeters: 46.5, totalCalories: 2,
                localMessageType: 2, to: &content)
            let data = makeFITFile(content: content)
            let series = try FITParser().parse(data: data)
            XCTAssertEqual(series.duration, 75.5, accuracy: 1e-6)
            XCTAssertEqual(series.activeDuration, 15.5, accuracy: 1e-6)
            XCTAssertEqual(series.sample(at: 73).distanceMeters, 40)
            XCTAssertEqual(series.samples.last?.distanceMeters, 46.5)
            XCTAssertEqual(series.samples.last?.date, series.date(atElapsed: 75.5))
        }
    }

    func testFileParserKeepsSportUTCAndWallTimeAcrossMultiplePauses() throws {
        var content = Data()
        appendStandardRecordDefinition(localMessageType: 0, to: &content)
        appendEventDefinition(localMessageType: 1, to: &content)
        appendSessionSportDefinition(localMessageType: 2, to: &content)
        appendSessionSport(timestamp: 1_036, startTime: 1_000, sport: 2, localMessageType: 2, to: &content)
        // Activity timestamp and local timestamp are equal. UTC zero must survive.
        content.append(contentsOf: [0x43, 0, 0, 34, 0, 2, 5, 4, 0x86, 253, 4, 0x86, 3])
        appendUInt32(1_036, to: &content)
        appendUInt32(1_036, to: &content)
        appendTimerStartEvent(timestamp: 1_000, localMessageType: 1, to: &content)
        for (second, active) in [(0, 0), (2, 2), (14, 4), (36, 6)] {
            let timestamp = UInt32(1_000 + second)
            appendRecord(TestRecord(timestamp: timestamp, latitude: 0, longitude: 0,
                distanceMeters: Double(active * 3), speed: 3, heartRate: UInt8(100 + active), cadence: 80),
                localMessageType: 0, to: &content)
            if second == 2 || second == 14 {
                appendTimerStopEvent(timestamp: timestamp, localMessageType: 1, to: &content)
                appendTimerStartEvent(timestamp: timestamp + (second == 2 ? 10 : 20), localMessageType: 1, to: &content)
            }
        }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".FIT")
        try makeFITFile(content: content).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let activity = try TelemetryFileParser().parseActivity(url: url)
        XCTAssertEqual(activity.sport, .cycling)
        XCTAssertEqual(activity.timeZoneOffsetSeconds, 0)
        let series = activity.series
        XCTAssertEqual(series.pausedRanges, [.init(start: 2, duration: 10), .init(start: 14, duration: 20)])
        XCTAssertEqual(series.activeDuration, 6)
        XCTAssertEqual(series.duration, 36)
        for (wall, active) in [(36.0, 6.0), (22, 4), (0, 0), (2.001, 2), (12.001, 2.001), (22, 4)] {
            let sample = series.sample(at: wall)
            XCTAssertEqual(sample.elapsed, active, accuracy: 1e-6)
            XCTAssertEqual(try XCTUnwrap(sample.distanceMeters), active * 3, accuracy: 1e-6)
            XCTAssertEqual(sample.cadence, 80)
            XCTAssertNil(sample.powerWatts)
        }
    }

    func testFITCoreRespectsCRCOptionAndNonzeroDataSlice() throws {
        var bytes = makeFITFile(records: [
            TestRecord(timestamp: 1000, latitude: 0, longitude: 0, distanceMeters: 0, speed: 0, heartRate: 0, cadence: 0)
        ])
        bytes[bytes.count - 1] ^= 1
        let slice = (Data([9, 8]) + bytes).dropFirst(2)
        XCTAssertThrowsError(try FITParser().parse(data: slice)) { error in
            guard case FITError.fileCRCMismatch = error else { return XCTFail("Unexpected error: \(error)") }
        }
        let sample = try XCTUnwrap(FITParser(validateCRC: false).parse(data: slice).samples.first)
        XCTAssertEqual(sample.heartRate, 0)
        XCTAssertEqual(sample.distanceMeters, 0)
        XCTAssertNil(sample.temperatureCelsius)
    }

    func testRejectsActivityBeyondDurationLimit() throws {
        let bytes = makeFITFile(records: [
            TestRecord(timestamp: 1_000, latitude: 0, longitude: 0, distanceMeters: 0, speed: 1, heartRate: 100, cadence: 80),
            TestRecord(timestamp: 251_001, latitude: 0, longitude: 0, distanceMeters: 1, speed: 1, heartRate: 100, cadence: 80)
        ])
        XCTAssertThrowsError(try FITParser().parse(data: bytes)) { error in
            guard case FITError.activityDurationLimitExceeded = error else { return XCTFail("Unexpected error: \(error)") }
        }
    }

    func testCompressedTimestampReusesDefinitionWithoutTimestampPayload() throws {
        var content = Data()
        // A compressed record reuses this definition, omitting only field 253's payload.
        content.append(contentsOf: [0x60, 0, 0, 20, 0, 3,
                                   253, 4, 0x86, 3, 1, 2, 5, 4, 0x86,
                                   1, 0, 2, 0])
        for second in 0...2 {
            content.append(second == 1 ? 0x89 : 0)
            if second != 1 { appendUInt32(1_000 + UInt32(second), to: &content) }
            content.append(150 + UInt8(second))
            appendUInt32(UInt32(second * 300), to: &content)
            appendUInt16(UInt16(200 + second), to: &content)
        }

        let series = try FITParser().parse(data: makeFITFile(content: content))
        XCTAssertEqual(series.duration, 2)
        XCTAssertEqual(series.samples.map(\.heartRate), [150, 151, 152])
        XCTAssertEqual(series.samples.map(\.distanceMeters), [0, 3, 6])
    }

    func testParsesDataSliceWithNonzeroStartIndex() throws {
        let file = makeFITFile(records: [
            TestRecord(timestamp: 1_000, latitude: 0, longitude: 0,
                       distanceMeters: 0, speed: 3, heartRate: 150, cadence: 90),
            TestRecord(timestamp: 1_001, latitude: 0, longitude: 0,
                       distanceMeters: 3, speed: 3, heartRate: 151, cadence: 90)
        ])
        var envelope = Data([0xFF, 0xFF])
        envelope.append(file)
        let slice = envelope.dropFirst(2)
        XCTAssertEqual(slice.startIndex, 2)
        XCTAssertEqual(try FITParser().parse(data: slice), try FITParser().parse(data: file))
    }

    func testCompressedTimestampRejectsMalformedTimestampFieldDefinitions() {
        for (size, baseType): (UInt8, UInt8) in [(2, 0x86), (4, 0x84), (8, 0x89)] {
            var content = Data()
            appendStandardRecordDefinition(localMessageType: 0, to: &content)
            appendRecord(TestRecord(timestamp: 1_000, latitude: 0, longitude: 0,
                distanceMeters: 0, speed: 3, heartRate: 150, cadence: 90), localMessageType: 0, to: &content)
            content.append(contentsOf: [0x41, 0, 0, 20, 0, 2, 253, size, baseType, 3, 1, 2])
            content.append(contentsOf: [0xA9, 151])
            XCTAssertThrowsError(try FITParser().parse(data: makeFITFile(content: content))) { error in
                guard case FITError.malformedRecord = error else { return XCTFail("Unexpected error: \(error)") }
            }
        }
    }

    func testDecelerationCorrectionOnlyAppliesToIdentifiedRunningSessions() throws {
        for sports: [UInt8] in [[1], [2], [0], [255], [], [1, 2], [1, 255]] {
            var content = Data([0x41, 0, 0, 18, 0, 2, 2, 4, 0x86, 5, 1, 0])
            for sport in sports {
                content.append(1)
                appendUInt32(1_000, to: &content)
                content.append(sport)
            }
            appendStandardRecordDefinition(localMessageType: 0, to: &content)
            var distance = 0.0
            func speed(_ second: Int) -> Double { max(1, min(5, 5 - Double(second - 29) * 0.5)) }
            for second in 0...60 {
                if second > 0 { distance += speed(second) }
                appendRecord(TestRecord(timestamp: 1_000 + UInt32(second), latitude: 35, longitude: 139,
                                        distanceMeters: distance, speed: speed(second - 3), heartRate: 150, cadence: 90),
                             localMessageType: 0, to: &content)
            }
            let series = try FITParser().parse(data: makeFITFile(content: content))
            XCTAssertEqual(series.sample(at: 34).speedMetersPerSecond, sports == [1] ? 3 : 4)
            XCTAssertEqual(series.sample(at: 34).date, Date(timeIntervalSince1970: 631_066_634))
            XCTAssertEqual(series.sample(at: 29).speedMetersPerSecond, 5)
        }
    }

    func testCompressedTimestampRolloverRejectsOverflowAndInvalidSentinel() throws {
        let cases: [(timestamp: UInt32, offset: UInt8, elapsed: TimeInterval?)] = [
            (1_000, 9, 1),
            (1_000, 1, 25),
            (.max - 2, 30, 1),
            (.max - 1, 1, nil),
            (.max - 2, 31, nil)
        ]
        for testCase in cases {
            var content = Data()
            appendStandardRecordDefinition(localMessageType: 0, to: &content)
            appendRecord(
                TestRecord(timestamp: testCase.timestamp, latitude: 0, longitude: 0,
                           distanceMeters: 0, speed: 3, heartRate: 150, cadence: 0),
                localMessageType: 0, to: &content
            )
            // Local definition 1 carries distance, speed and heart rate, with a header timestamp.
            content.append(contentsOf: [0x41, 0, 0, 20, 0, 3, 5, 4, 0x86, 6, 2, 0x84, 3, 1, 2])
            let recordOffset = 12 + content.count
            content.append(0xA0 | testCase.offset)
            appendUInt32(UInt32((testCase.elapsed ?? 1) * 300), to: &content)
            appendUInt16(3_000, to: &content)
            content.append(151)
            let file = makeFITFile(content: content)
            if let elapsed = testCase.elapsed {
                let series = try FITParser().parse(data: file)
                XCTAssertEqual(series.duration, elapsed, accuracy: 1e-9)
                XCTAssertEqual(series.samples.last?.heartRate, 151)
            } else {
                XCTAssertThrowsError(try FITParser().parse(data: file)) { error in
                    guard case let FITError.malformedRecord(offset) = error else {
                        return XCTFail("Unexpected error: \(error)")
                    }
                    XCTAssertEqual(offset, recordOffset)
                }
            }
        }
    }

    func testParsesStandardRecordMessages() throws {
        let fit = makeFITFile(records: [
            TestRecord(timestamp: 1_000_000, latitude: 35.0, longitude: 139.0, distanceMeters: 1200, speed: 3.0, heartRate: 151, cadence: 84),
            TestRecord(timestamp: 1_000_010, latitude: 35.0002, longitude: 139.0004, distanceMeters: 1235, speed: 3.4, heartRate: 154, cadence: 86)
        ])

        let series = try FITParser().parse(data: fit)
        let start = series.sample(at: 0)
        let end = series.sample(at: 10)

        XCTAssertEqual(series.samples.count, 11)
        XCTAssertEqual(start.elapsed, 0)
        XCTAssertEqual(end.elapsed, 10)
        XCTAssertEqual(start.latitude ?? 0, 35.0, accuracy: 0.00001)
        XCTAssertEqual(start.longitude ?? 0, 139.0, accuracy: 0.00001)
        XCTAssertEqual(start.distanceMeters ?? -1, 0, accuracy: 0.001)
        XCTAssertEqual(end.distanceMeters ?? -1, 35, accuracy: 0.001)
        XCTAssertEqual(end.speedMetersPerSecond ?? -1, 3.4, accuracy: 0.001)
        XCTAssertEqual(end.heartRate, 154)
        XCTAssertEqual(start.cadence, 168)
        XCTAssertEqual(end.cadence, 172)
    }

    func testInterpolatesSamples() throws {
        let fit = makeFITFile(records: [
            TestRecord(timestamp: 1_000_000, latitude: 35.0, longitude: 139.0, distanceMeters: 0, speed: 3.0, heartRate: 150, cadence: 80),
            TestRecord(timestamp: 1_000_010, latitude: 35.001, longitude: 139.002, distanceMeters: 30, speed: 4.0, heartRate: 160, cadence: 90)
        ])

        let sample = try FITParser().parse(data: fit).sample(at: 5)

        XCTAssertEqual(sample.distanceMeters ?? -1, 15, accuracy: 0.001)
        XCTAssertEqual(sample.speedMetersPerSecond ?? -1, 3.5, accuracy: 0.001)
        XCTAssertEqual(sample.heartRate, 160)
        XCTAssertEqual(sample.cadence, 180)
    }

    func testSmoothsOnlyDisplayAltitudeForCorosFiles() throws {
        let fit = makeAltitudeFITFile(
            manufacturer: 294,
            altitudes: [804, 804, 804, 804, 805, 805, 805, 805, 805]
        )

        let series = try FITParser().parse(data: fit)

        XCTAssertEqual(series.samples.first?.altitudeMeters ?? -1, 804, accuracy: 0.001)
        XCTAssertGreaterThan(series.sample(at: 3).altitudeMeters ?? -1, 804)
        XCTAssertLessThan(series.sample(at: 3).altitudeMeters ?? .greatestFiniteMagnitude, 804.5)
        XCTAssertGreaterThan(series.sample(at: 4).altitudeMeters ?? -1, 804.5)
        XCTAssertLessThan(series.sample(at: 4).altitudeMeters ?? .greatestFiniteMagnitude, 805)
        XCTAssertEqual(series.samples.last?.altitudeMeters ?? -1, 805, accuracy: 0.001)
        XCTAssertEqual(series.samples.last?.totalAscentMeters ?? -1, 1, accuracy: 0.001)

        let rebuilt = TelemetrySeries(samples: series.samples)
        XCTAssertEqual(rebuilt.sample(at: 3).altitudeMeters ?? -1, series.sample(at: 3).altitudeMeters ?? -2, accuracy: 0.001)
        XCTAssertEqual(rebuilt.samples.last?.totalAscentMeters ?? -1, 1, accuracy: 0.001)
    }

    func testDoesNotSmoothDisplayAltitudeForOtherManufacturers() throws {
        let fit = makeAltitudeFITFile(
            manufacturer: 1,
            altitudes: [804, 804, 804, 804, 805, 805, 805, 805, 805]
        )

        let series = try FITParser().parse(data: fit)

        XCTAssertEqual(series.sample(at: 3).altitudeMeters ?? -1, 804, accuracy: 0.001)
        XCTAssertEqual(series.sample(at: 4).altitudeMeters ?? -1, 805, accuracy: 0.001)
        XCTAssertEqual(series.samples.last?.totalAscentMeters ?? -1, 1, accuracy: 0.001)
    }

    func testDoesNotSmoothHigherPrecisionCorosAltitude() throws {
        let fit = makeAltitudeFITFile(
            manufacturer: 294,
            altitudes: [804.0, 804.2, 804.4, 804.6, 804.8, 805.0]
        )

        let series = try FITParser().parse(data: fit)

        XCTAssertEqual(series.sample(at: 1).altitudeMeters ?? -1, 804.2, accuracy: 0.001)
        XCTAssertEqual(series.sample(at: 2).altitudeMeters ?? -1, 804.4, accuracy: 0.001)
        XCTAssertEqual(series.sample(at: 4).altitudeMeters ?? -1, 804.8, accuracy: 0.001)
    }

    func testUsesTimerStartEventBeforeFirstRecordToAvoidStartupDelay() throws {
        var content = Data()
        appendEventDefinition(localMessageType: 1, to: &content)
        appendStandardRecordDefinition(localMessageType: 0, to: &content)
        appendTimerStartEvent(timestamp: 1_000_000, localMessageType: 1, to: &content)
        appendRecord(
            TestRecord(timestamp: 1_000_008, latitude: 35.0, longitude: 139.0, distanceMeters: 1200, speed: 3.0, heartRate: 151, cadence: 84),
            localMessageType: 0,
            to: &content
        )
        appendRecord(
            TestRecord(timestamp: 1_000_010, latitude: 35.0002, longitude: 139.0004, distanceMeters: 1206, speed: 3.4, heartRate: 154, cadence: 86),
            localMessageType: 0,
            to: &content
        )

        let series = try FITParser().parse(data: makeFITFile(content: content))
        let start = series.sample(at: 0)
        let halfway = series.sample(at: 4)
        let firstRecordTime = series.sample(at: 8)

        XCTAssertEqual(series.samples.first?.elapsed, 0)
        XCTAssertEqual(start.speedMetersPerSecond ?? -1, 3.0, accuracy: 0.001)
        XCTAssertEqual(start.distanceMeters ?? -1, 0, accuracy: 0.001)
        XCTAssertEqual(start.cadence, 0)
        XCTAssertEqual(halfway.cadence, 84)
        XCTAssertEqual(firstRecordTime.heartRate, 151)
        XCTAssertEqual(firstRecordTime.cadence, 168)
    }

    func testFirstLapResidualNeverShiftsTheActivityTimerAxis() throws {
        let cases: [(wholeSeconds: UInt32, timerMilliseconds: UInt32)] = [
            (212, 211_710),
            (849, 848_380)
        ]

        for testCase in cases {
            var content = Data()
            appendEventDefinition(localMessageType: 1, to: &content)
            appendStandardRecordDefinition(localMessageType: 0, to: &content)
            appendLapSummaryDefinition(localMessageType: 2, to: &content)
            appendTimerStartEvent(timestamp: 1_000, localMessageType: 1, to: &content)
            appendRecord(
                TestRecord(timestamp: 1_000, latitude: 35, longitude: 139, distanceMeters: 0, speed: 3, heartRate: 150, cadence: 80),
                localMessageType: 0,
                to: &content
            )
            appendRecord(
                TestRecord(timestamp: 1_000 + testCase.wholeSeconds, latitude: 35.01, longitude: 139.01, distanceMeters: 1_000, speed: 3, heartRate: 160, cadence: 85),
                localMessageType: 0,
                to: &content
            )
            appendLapSummary(
                timestamp: 1_000 + testCase.wholeSeconds,
                startTime: 1_000,
                totalElapsedMilliseconds: testCase.wholeSeconds * 1_000,
                totalTimerMilliseconds: testCase.timerMilliseconds,
                totalDistanceMeters: 1_000,
                totalCalories: 1,
                localMessageType: 2,
                to: &content
            )

            let series = try FITParser().parse(data: makeFITFile(content: content))

            XCTAssertEqual(series.duration, TimeInterval(testCase.wholeSeconds), accuracy: 0.001)
            XCTAssertEqual(series.samples.last?.elapsed ?? -1, TimeInterval(testCase.wholeSeconds), accuracy: 0.001)
            XCTAssertEqual(series.sample(at: TimeInterval(testCase.wholeSeconds)).elapsed, TimeInterval(testCase.wholeSeconds), accuracy: 0.001)
        }
    }

    func testRejectsInvalidLapResidual() throws {
        var content = Data()
        appendEventDefinition(localMessageType: 1, to: &content)
        appendStandardRecordDefinition(localMessageType: 0, to: &content)
        appendLapSummaryDefinition(localMessageType: 2, to: &content)
        appendTimerStartEvent(timestamp: 1_000, localMessageType: 1, to: &content)
        appendRecord(TestRecord(timestamp: 1_001, latitude: 35, longitude: 139, distanceMeters: 10, speed: 3, heartRate: 150, cadence: 80), localMessageType: 0, to: &content)
        appendEvent(timestamp: 1_001, eventType: 8, localMessageType: 1, to: &content)
        appendLapSummary(timestamp: 1_001, startTime: 1_000, totalElapsedMilliseconds: 1_500, totalTimerMilliseconds: 1_500, totalDistanceMeters: 10, totalCalories: 1, localMessageType: 2, to: &content)
        let series = try FITParser().parse(data: makeFITFile(content: content))
        XCTAssertEqual(series.duration, 1, accuracy: 0.001)
        XCTAssertEqual(series.activeDuration, 1, accuracy: 0.001)
    }

    func testLapResidualDoesNotShiftTimerAxisAcrossPause() throws {
        var content = Data()
        appendEventDefinition(localMessageType: 1, to: &content)
        appendStandardRecordDefinition(localMessageType: 0, to: &content)
        appendLapSummaryDefinition(localMessageType: 2, to: &content)
        appendTimerStartEvent(timestamp: 1_000, localMessageType: 1, to: &content)
        appendRecord(TestRecord(timestamp: 1_001, latitude: 35, longitude: 139, distanceMeters: 10, speed: 3, heartRate: 150, cadence: 80), localMessageType: 0, to: &content)
        appendTimerStopEvent(timestamp: 1_001, localMessageType: 1, to: &content)
        appendLapSummary(timestamp: 1_001, startTime: 1_000, totalElapsedMilliseconds: 1_000, totalTimerMilliseconds: 500, totalDistanceMeters: 10, totalCalories: 1, localMessageType: 2, to: &content)

        let series = try FITParser().parse(data: makeFITFile(content: content))

        XCTAssertEqual(series.samples.last?.elapsed ?? -1, 1, accuracy: 0.001)
    }

    func testTimerPausesExtendWallClockAxisAndHoldValues() throws {
        var content = Data()
        appendEventDefinition(localMessageType: 1, to: &content)
        appendStandardRecordDefinition(localMessageType: 0, to: &content)
        appendTimerStartEvent(timestamp: 1_000, localMessageType: 1, to: &content)
        appendRecord(
            TestRecord(timestamp: 1_000, latitude: 35.0, longitude: 139.0, distanceMeters: 0, speed: 3.0, heartRate: 151, cadence: 84),
            localMessageType: 0,
            to: &content
        )
        appendRecord(
            TestRecord(timestamp: 1_010, latitude: 35.0002, longitude: 139.0004, distanceMeters: 30, speed: 3.0, heartRate: 152, cadence: 85),
            localMessageType: 0,
            to: &content
        )
        appendTimerStopEvent(timestamp: 1_010, localMessageType: 1, to: &content)
        appendTimerStartEvent(timestamp: 1_020, localMessageType: 1, to: &content)
        appendRecord(
            TestRecord(timestamp: 1_025, latitude: 35.0003, longitude: 139.0005, distanceMeters: 45, speed: 3.0, heartRate: 153, cadence: 86),
            localMessageType: 0,
            to: &content
        )

        let series = try FITParser().parse(data: makeFITFile(content: content))

        // The public axis is wall-clock time: the 10-second pause stays on the timeline so a
        // continuously recorded video keeps its sync after the resume.
        XCTAssertEqual(series.duration, 25, accuracy: 0.001)
        XCTAssertEqual(series.activeDuration, 15, accuracy: 0.001)
        XCTAssertEqual(series.pausedRanges.count, 1)
        XCTAssertEqual(series.pausedRanges.first?.start ?? -1, 10, accuracy: 0.001)
        XCTAssertEqual(series.pausedRanges.first?.duration ?? -1, 10, accuracy: 0.001)

        // Inside the pause every value holds the last pre-pause sample.
        XCTAssertEqual(series.sample(at: 15).heartRate, 152)
        XCTAssertEqual(series.sample(at: 15).distanceMeters ?? -1, 30, accuracy: 0.5)

        // After the resume the data continues and dates stay on the real clock.
        XCTAssertEqual(series.sample(at: 25).heartRate, 153)
        XCTAssertEqual(series.date(atElapsed: 25)?.timeIntervalSince1970 ?? -1, 631_066_625, accuracy: 0.001)
    }

    func testDerivesPaceImmediatelyFromStartupDistanceBeforeFirstRecord() throws {
        var content = Data()
        appendEventDefinition(localMessageType: 1, to: &content)
        appendStandardRecordDefinition(localMessageType: 0, to: &content)
        appendTimerStartEvent(timestamp: 1_000_000, localMessageType: 1, to: &content)
        appendRecord(
            TestRecord(timestamp: 1_000_008, latitude: 35.0, longitude: 139.0, distanceMeters: 40, speed: 0, heartRate: 151, cadence: 84),
            localMessageType: 0,
            to: &content
        )
        appendRecord(
            TestRecord(timestamp: 1_000_010, latitude: 35.0002, longitude: 139.0004, distanceMeters: 50, speed: 0, heartRate: 154, cadence: 86),
            localMessageType: 0,
            to: &content
        )

        let series = try FITParser().parse(data: makeFITFile(content: content))

        XCTAssertEqual(series.sample(at: 1).distanceMeters ?? -1, 5, accuracy: 0.001)
        XCTAssertGreaterThan(series.sample(at: 1).speedMetersPerSecond ?? -1, 0.3)
        XCTAssertEqual(series.sample(at: 4).distanceMeters ?? -1, 20, accuracy: 0.001)
        XCTAssertGreaterThan(series.sample(at: 4).speedMetersPerSecond ?? -1, series.sample(at: 1).speedMetersPerSecond ?? 0)
        XCTAssertEqual(series.sample(at: 8).speedMetersPerSecond ?? -1, 5, accuracy: 0.001)
    }

    func testUsesSessionStartTimeWhenTimerStartEventIsMissing() throws {
        var content = Data()
        appendSessionDefinition(localMessageType: 2, to: &content)
        appendStandardRecordDefinition(localMessageType: 0, to: &content)
        appendSession(timestamp: 1_000_030, startTime: 1_000_000, localMessageType: 2, to: &content)
        appendRecord(
            TestRecord(timestamp: 1_000_006, latitude: 35.0, longitude: 139.0, distanceMeters: 800, speed: 3.2, heartRate: 149, cadence: 82),
            localMessageType: 0,
            to: &content
        )

        let series = try FITParser().parse(data: makeFITFile(content: content))

        XCTAssertEqual(series.samples.first?.elapsed, 0)
        XCTAssertEqual(series.sample(at: 0).speedMetersPerSecond ?? -1, 3.2, accuracy: 0.001)
        XCTAssertEqual(series.sample(at: 6).heartRate, 149)
    }

    func testParsesFractionalCadenceAsFractionalRPMBeforeConvertingToSPM() throws {
        var content = Data()
        appendFractionalCadenceRecordDefinition(localMessageType: 0, to: &content)
        appendFractionalCadenceRecord(timestamp: 1_000_000, cadence: 80, fractionalCadenceRaw: 64, localMessageType: 0, to: &content)

        let sample = try FITParser().parse(data: makeFITFile(content: content)).sample(at: 0)

        XCTAssertEqual(sample.cadence, 161)
    }

    func testParsesPowerAndStepLengthRecordFields() throws {
        var content = Data()
        appendExtendedRecordDefinition(localMessageType: 0, to: &content)
        appendExtendedRecord(
            TestRecord(
                timestamp: 1_000_000,
                latitude: 35.0,
                longitude: 139.0,
                distanceMeters: 0,
                speed: 3.0,
                heartRate: 150,
                cadence: 80,
                powerWatts: 286,
                stepLengthRaw: 12_340
            ),
            localMessageType: 0,
            to: &content
        )

        let sample = try FITParser().parse(data: makeFITFile(content: content)).sample(at: 0)

        XCTAssertEqual(sample.powerWatts, 286)
        XCTAssertEqual(sample.stepLengthMeters ?? -1, 1.234, accuracy: 0.001)
    }

    func testParsesStrydRunningDynamicsAndDeveloperFields() throws {
        var content = Data()
        appendStrydFieldDescriptionDefinition(localMessageType: 1, to: &content)
        appendStrydFieldDescription(
            developerDataIndex: 0,
            fieldDefinitionNumber: 8,
            fitBaseTypeID: 0x84,
            fieldName: "Form Power",
            units: "Watts",
            localMessageType: 1,
            to: &content
        )
        appendStrydFieldDescription(
            developerDataIndex: 0,
            fieldDefinitionNumber: 9,
            fitBaseTypeID: 0x88,
            fieldName: "Leg Spring Stiffness",
            units: "KN/m",
            localMessageType: 1,
            to: &content
        )
        appendStrydFieldDescription(
            developerDataIndex: 0,
            fieldDefinitionNumber: 11,
            fitBaseTypeID: 0x84,
            fieldName: "Air Power",
            units: "Watts",
            localMessageType: 1,
            to: &content
        )
        appendStrydRecordDefinition(localMessageType: 0, to: &content)
        appendStrydRecord(
            timestamp: 1_000_000,
            verticalOscillationRaw: 580,
            stanceTimeRaw: 2_510,
            formPower: 47,
            legSpringStiffness: 11.25,
            airPower: 8,
            localMessageType: 0,
            to: &content
        )

        let sample = try FITParser().parse(data: makeFITFile(content: content)).sample(at: 0)

        XCTAssertEqual(sample.verticalOscillationCentimeters ?? -1, 5.8, accuracy: 0.001)
        XCTAssertEqual(sample.groundContactTimeMilliseconds ?? -1, 251, accuracy: 0.001)
        XCTAssertEqual(sample.formPowerWatts, 47)
        XCTAssertEqual(sample.legSpringStiffnessKilonewtonsPerMeter ?? -1, 11.25, accuracy: 0.001)
        XCTAssertEqual(sample.airPowerWatts, 8)
    }

    func testParsesGarminNativeRunningDynamicsRecordFields() throws {
        var content = Data()
        appendGarminRunningDynamicsRecordDefinition(localMessageType: 0, to: &content)
        appendGarminRunningDynamicsRecord(
            timestamp: 1_000_000,
            stanceTimePercentRaw: 3_125,
            verticalRatioRaw: 812,
            stanceTimeBalanceRaw: 5_020,
            respirationRateRaw: 1_875,
            stepSpeedLossPercentRaw: 264,
            localMessageType: 0,
            to: &content
        )

        let sample = try FITParser().parse(data: makeFITFile(content: content)).sample(at: 0)

        XCTAssertEqual(sample.groundContactTimePercent ?? -1, 31.25, accuracy: 0.001)
        XCTAssertEqual(sample.verticalRatioPercent ?? -1, 8.12, accuracy: 0.001)
        XCTAssertEqual(sample.groundContactTimeBalancePercent ?? -1, 50.2, accuracy: 0.001)
        XCTAssertEqual(sample.respirationRateBreathsPerMinute ?? -1, 18.75, accuracy: 0.001)
        XCTAssertEqual(sample.stepSpeedLossPercent ?? -1, 2.64, accuracy: 0.001)
    }

    func testInterpolatesCurrentCaloriesFromLapTotals() throws {
        var content = Data()
        appendStandardRecordDefinition(localMessageType: 0, to: &content)
        appendLapDefinition(localMessageType: 1, to: &content)
        appendRecord(
            TestRecord(timestamp: 1_000_000, latitude: 35.0, longitude: 139.0, distanceMeters: 0, speed: 3.0, heartRate: 150, cadence: 80),
            localMessageType: 0,
            to: &content
        )
        appendRecord(
            TestRecord(timestamp: 1_000_005, latitude: 35.00005, longitude: 139.00005, distanceMeters: 15, speed: 3.0, heartRate: 151, cadence: 81),
            localMessageType: 0,
            to: &content
        )
        appendRecord(
            TestRecord(timestamp: 1_000_010, latitude: 35.0001, longitude: 139.0001, distanceMeters: 30, speed: 3.0, heartRate: 151, cadence: 81),
            localMessageType: 0,
            to: &content
        )
        appendLap(timestamp: 1_000_005, totalCalories: 50, localMessageType: 1, to: &content)
        appendLap(timestamp: 1_000_010, totalCalories: 70, localMessageType: 1, to: &content)

        let series = try FITParser().parse(data: makeFITFile(content: content))

        XCTAssertEqual(series.sample(at: 0).totalCalories ?? -1, 0, accuracy: 0.001)
        XCTAssertEqual(series.sample(at: 2).totalCalories ?? -1, 20, accuracy: 0.001)
        XCTAssertEqual(series.sample(at: 7).totalCalories ?? -1, 78, accuracy: 0.001)
        XCTAssertEqual(series.sample(at: 10).totalCalories ?? -1, 120, accuracy: 0.001)
    }

    func testInterpolatesGarminLapCaloriesWhenLapTimestampIsActivityStart() throws {
        var content = Data()
        appendStandardRecordDefinition(localMessageType: 0, to: &content)
        appendLapTimingDefinition(localMessageType: 1, to: &content)
        appendRecord(
            TestRecord(timestamp: 1_000_000, latitude: 35.0, longitude: 139.0, distanceMeters: 0, speed: 3.0, heartRate: 150, cadence: 80),
            localMessageType: 0,
            to: &content
        )
        appendRecord(
            TestRecord(timestamp: 1_000_005, latitude: 35.00005, longitude: 139.00005, distanceMeters: 15, speed: 3.0, heartRate: 151, cadence: 81),
            localMessageType: 0,
            to: &content
        )
        appendRecord(
            TestRecord(timestamp: 1_000_010, latitude: 35.0001, longitude: 139.0001, distanceMeters: 30, speed: 3.0, heartRate: 151, cadence: 81),
            localMessageType: 0,
            to: &content
        )
        appendLapWithTiming(
            timestamp: 1_000_000,
            startTime: 1_000_000,
            totalElapsedMilliseconds: 5_000,
            totalCalories: 40,
            localMessageType: 1,
            to: &content
        )
        appendLapWithTiming(
            timestamp: 1_000_000,
            startTime: 1_000_005,
            totalElapsedMilliseconds: 5_000,
            totalCalories: 60,
            localMessageType: 1,
            to: &content
        )

        let series = try FITParser().parse(data: makeFITFile(content: content))

        XCTAssertEqual(series.sample(at: 5).totalCalories ?? -1, 40, accuracy: 0.001)
        XCTAssertEqual(series.sample(at: 10).totalCalories ?? -1, 100, accuracy: 0.001)
    }

    func testUsesSessionTotalsWhenTrailingRecordsAreIncomplete() throws {
        var content = Data()
        appendStandardRecordDefinition(localMessageType: 0, to: &content)
        appendDistanceOnlyRecordDefinition(localMessageType: 1, to: &content)
        appendSessionSummaryDefinition(localMessageType: 2, to: &content)
        appendRecord(
            TestRecord(timestamp: 1_000_000, latitude: 35.0, longitude: 139.0, distanceMeters: 0, speed: 3.0, heartRate: 150, cadence: 80),
            localMessageType: 0,
            to: &content
        )
        appendRecord(
            TestRecord(timestamp: 1_000_183, latitude: 35.001, longitude: 139.001, distanceMeters: 997.5, speed: 3.0, heartRate: 176, cadence: 88),
            localMessageType: 0,
            to: &content
        )
        appendDistanceOnlyRecord(timestamp: 1_000_184, distanceMeters: 1_002, localMessageType: 1, to: &content)
        appendDistanceOnlyRecord(timestamp: 1_000_185, distanceMeters: 1_008, localMessageType: 1, to: &content)
        appendDistanceOnlyRecord(timestamp: 1_000_186, distanceMeters: 1_013, localMessageType: 1, to: &content)
        appendDistanceOnlyRecord(timestamp: 1_000_187, distanceMeters: 1_016.67, localMessageType: 1, to: &content)
        appendSessionSummary(
            timestamp: 1_000_187,
            startTime: 1_000_000,
            totalElapsedMilliseconds: 187_070,
            totalTimerMilliseconds: 187_070,
            totalDistanceMeters: 1_016.67,
            totalCalories: 44,
            localMessageType: 2,
            to: &content
        )

        let series = try FITParser().parse(data: makeFITFile(content: content))

        XCTAssertEqual(series.duration, 187.07, accuracy: 0.001)
        XCTAssertEqual(series.sample(at: 187.07).distanceMeters ?? -1, 1_016.67, accuracy: 0.01)
        XCTAssertEqual(series.sample(at: 187.07).heartRate, 176)
    }

    func testFinalSampleSpeedIgnoresImplausibleSessionTailSpike() throws {
        // 会话总距离比末条记录多 2m、时长只多 0.01s：不应产生 200 m/s 的末帧速度
        var content = Data()
        appendStandardRecordDefinition(localMessageType: 0, to: &content)
        appendSessionSummaryDefinition(localMessageType: 2, to: &content)
        appendRecord(
            TestRecord(timestamp: 1_000_000, latitude: 35.0, longitude: 139.0, distanceMeters: 0, speed: 4.5, heartRate: 150, cadence: 80),
            localMessageType: 0,
            to: &content
        )
        appendRecord(
            TestRecord(timestamp: 1_000_185, latitude: 35.001, longitude: 139.001, distanceMeters: 1_008, speed: 4.5, heartRate: 176, cadence: 88),
            localMessageType: 0,
            to: &content
        )
        appendRecord(
            TestRecord(timestamp: 1_000_186, latitude: 35.0011, longitude: 139.0011, distanceMeters: 1_012, speed: 4.5, heartRate: 176, cadence: 88),
            localMessageType: 0,
            to: &content
        )
        appendSessionSummary(
            timestamp: 1_000_186,
            startTime: 1_000_000,
            totalElapsedMilliseconds: 186_010,
            totalTimerMilliseconds: 186_010,
            totalDistanceMeters: 1_014,
            totalCalories: 44,
            localMessageType: 2,
            to: &content
        )

        let series = try FITParser().parse(data: makeFITFile(content: content))

        XCTAssertEqual(series.duration, 186.01, accuracy: 0.001)
        XCTAssertEqual(series.sample(at: 186.01).distanceMeters ?? -1, 1_014, accuracy: 0.01)
        XCTAssertLessThanOrEqual(series.sample(at: 186.01).speedMetersPerSecond ?? 999, 12)
    }

    func testLapAnchorAtStandstillMergesIntoRecordWithoutSpeedSpike() throws {
        // 实测缺陷（2026-07-19 间歇课）：运动员站在起跑线（速度 0、距离冻结）时
        // 热身分段结束，分段累计比记录距离多 0.61m。锚点若作为新样本插入会与
        // 既有记录样本挤出亚秒段，0.61m ÷ 0.05s ≈ 12 m/s 被距离补速写进速度通道，
        // 站立瞬间闪出 1:22/km。锚点必须并入同时刻的记录样本。
        var content = Data()
        appendStandardRecordDefinition(localMessageType: 0, to: &content)
        appendLapSummaryDefinition(localMessageType: 1, to: &content)
        appendSessionSummaryDefinition(localMessageType: 2, to: &content)
        // 0-20s 匀速奔跑到 100m，20-30s 站立（速度 0、距离冻结）
        for second in 0...30 {
            let running = second <= 20
            appendRecord(
                TestRecord(
                    timestamp: 1_000_000 + UInt32(second),
                    latitude: 35.0 + Double(min(second, 20)) * 0.0001,
                    longitude: 139.0 + Double(min(second, 20)) * 0.0001,
                    distanceMeters: Double(min(second, 20)) * 5.0,
                    speed: running ? 5.0 : 0.0,
                    heartRate: 150,
                    cadence: running ? 90 : 0
                ),
                localMessageType: 0,
                to: &content
            )
        }
        // 热身分段在站立中途结束，计时是分数秒（25.05s），锚点时刻因此落在
        // 整秒记录样本旁 0.05s 处；分段累计 100.61m 比记录多 0.61m
        appendLapSummary(
            timestamp: 1_000_025,
            startTime: 1_000_000,
            totalElapsedMilliseconds: 25_050,
            totalTimerMilliseconds: 25_050,
            totalDistanceMeters: 100.61,
            totalCalories: 20,
            localMessageType: 1,
            to: &content
        )
        appendSessionSummary(
            timestamp: 1_000_030,
            startTime: 1_000_000,
            totalElapsedMilliseconds: 30_000,
            totalTimerMilliseconds: 30_000,
            totalDistanceMeters: 100.61,
            totalCalories: 20,
            localMessageType: 2,
            to: &content
        )
        let series = try FITParser().parse(data: makeFITFile(content: content))

        // 锚点效果保留：分段累计距离在锚点时刻生效
        XCTAssertEqual(series.sample(at: 26).distanceMeters ?? -1, 100.61, accuracy: 0.01)
        // 不允许亚秒挤压样本对，也不允许任何站立时刻出现奔跑级速度
        var previousElapsed: TimeInterval?
        for sample in series.samples where sample.elapsed > 21 {
            if let previousElapsed {
                XCTAssertGreaterThanOrEqual(
                    sample.elapsed - previousElapsed,
                    0.5,
                    "t=\(sample.elapsed) 与前一样本间隔过短，锚点未并入记录样本"
                )
            }
            previousElapsed = sample.elapsed
            XCTAssertEqual(
                sample.speedMetersPerSecond ?? 0,
                0,
                "站立段 t=\(sample.elapsed) 的圈距离校准不得生成任何速度"
            )
        }
    }

    func testSkipsLapAnchorBeyondSessionTotalDistance() throws {
        // 分段累计和（410m）超过会话总距离（405m）时，该锚点不能凭空抬高距离
        var content = Data()
        appendStandardRecordDefinition(localMessageType: 0, to: &content)
        appendLapSummaryDefinition(localMessageType: 1, to: &content)
        appendSessionSummaryDefinition(localMessageType: 2, to: &content)
        appendRecord(
            TestRecord(timestamp: 1_000_000, latitude: 35.0, longitude: 139.0, distanceMeters: 0, speed: 4.0, heartRate: 150, cadence: 80),
            localMessageType: 0,
            to: &content
        )
        appendRecord(
            TestRecord(timestamp: 1_000_100, latitude: 35.001, longitude: 139.001, distanceMeters: 400, speed: 4.0, heartRate: 160, cadence: 84),
            localMessageType: 0,
            to: &content
        )
        appendRecord(
            TestRecord(timestamp: 1_000_101, latitude: 35.0011, longitude: 139.0011, distanceMeters: 404, speed: 4.0, heartRate: 160, cadence: 84),
            localMessageType: 0,
            to: &content
        )
        appendLapSummary(
            timestamp: 1_000_101,
            startTime: 1_000_000,
            totalElapsedMilliseconds: 101_000,
            totalTimerMilliseconds: 101_000,
            totalDistanceMeters: 410,
            totalCalories: 20,
            localMessageType: 1,
            to: &content
        )
        appendSessionSummary(
            timestamp: 1_000_101,
            startTime: 1_000_000,
            totalElapsedMilliseconds: 101_500,
            totalTimerMilliseconds: 101_500,
            totalDistanceMeters: 405,
            totalCalories: 20,
            localMessageType: 2,
            to: &content
        )

        let series = try FITParser().parse(data: makeFITFile(content: content))

        XCTAssertEqual(series.sample(at: 101).distanceMeters ?? -1, 404, accuracy: 0.01)
        XCTAssertEqual(series.sample(at: 101.5).distanceMeters ?? -1, 405, accuracy: 0.01)
        XCTAssertLessThanOrEqual(series.sample(at: 101.5).speedMetersPerSecond ?? 999, 12)
    }

    func testUsesLapDistanceSummaryAsSplitAnchorWhenRecordDistanceIsContinuous() throws {
        var content = Data()
        appendStandardRecordDefinition(localMessageType: 0, to: &content)
        appendLapSummaryDefinition(localMessageType: 1, to: &content)
        appendRecord(
            TestRecord(timestamp: 1_000_000, latitude: 35.0, longitude: 139.0, distanceMeters: 0, speed: 3.0, heartRate: 150, cadence: 80),
            localMessageType: 0,
            to: &content
        )
        appendRecord(
            TestRecord(timestamp: 1_000_182, latitude: 35.001, longitude: 139.001, distanceMeters: 993, speed: 4.5, heartRate: 176, cadence: 88),
            localMessageType: 0,
            to: &content
        )
        appendRecord(
            TestRecord(timestamp: 1_000_183, latitude: 35.0011, longitude: 139.0011, distanceMeters: 997.5, speed: 4.5, heartRate: 176, cadence: 88),
            localMessageType: 0,
            to: &content
        )
        appendRecord(
            TestRecord(timestamp: 1_000_184, latitude: 35.0012, longitude: 139.0012, distanceMeters: 1_002, speed: 4.5, heartRate: 176, cadence: 88),
            localMessageType: 0,
            to: &content
        )
        appendLapSummary(
            timestamp: 1_000_183,
            startTime: 1_000_000,
            totalElapsedMilliseconds: 182_680,
            totalTimerMilliseconds: 182_680,
            totalDistanceMeters: 1_000,
            totalCalories: 42,
            localMessageType: 1,
            to: &content
        )

        let series = try FITParser().parse(data: makeFITFile(content: content))

        XCTAssertEqual(series.sample(at: 182.68).distanceMeters ?? -1, 1_000, accuracy: 0.01)
        XCTAssertGreaterThanOrEqual(series.sample(at: 183).distanceMeters ?? -1, 1_000)
    }

    func testParsesStandardCompressedSpeedDistanceRecords() throws {
        var content = Data()
        appendCompressedSpeedDistanceRecordDefinition(localMessageType: 0, to: &content)
        appendCompressedSpeedDistanceRecord(
            timestamp: 1_000_000,
            speedMetersPerSecond: 3.25,
            accumulatedDistanceMeters: 0,
            localMessageType: 0,
            to: &content
        )
        appendCompressedSpeedDistanceRecord(
            timestamp: 1_000_002,
            speedMetersPerSecond: 3.5,
            accumulatedDistanceMeters: 4,
            localMessageType: 0,
            to: &content
        )

        let series = try FITParser().parse(data: makeFITFile(content: content))

        XCTAssertEqual(series.sample(at: 0).speedMetersPerSecond ?? -1, 3.25, accuracy: 0.001)
        XCTAssertEqual(series.sample(at: 2).speedMetersPerSecond ?? -1, 3.5, accuracy: 0.001)
        XCTAssertEqual(series.sample(at: 2).distanceMeters ?? -1, 4, accuracy: 0.001)
    }

    func testSkipsDeveloperFieldValuesInRecordMessages() throws {
        var content = Data()
        appendDeveloperRecordDefinition(localMessageType: 0, to: &content)
        appendRecordWithDeveloperByte(
            TestRecord(timestamp: 1_000_000, latitude: 35.0, longitude: 139.0, distanceMeters: 0, speed: 3.0, heartRate: 150, cadence: 80),
            localMessageType: 0,
            developerValue: 45,
            to: &content
        )
        appendRecordWithDeveloperByte(
            TestRecord(timestamp: 1_000_002, latitude: 35.0001, longitude: 139.0001, distanceMeters: 6, speed: 3.2, heartRate: 151, cadence: 81),
            localMessageType: 0,
            developerValue: 46,
            to: &content
        )

        let series = try FITParser().parse(data: makeFITFile(content: content))

        XCTAssertEqual(series.samples.count, 3)
        XCTAssertEqual(series.sample(at: 2).distanceMeters ?? -1, 6, accuracy: 0.001)
        XCTAssertEqual(series.sample(at: 2).heartRate, 151)
    }

    func testParsesSessionSport() throws {
        var content = Data()
        appendSessionSportDefinition(localMessageType: 2, to: &content)
        appendStandardRecordDefinition(localMessageType: 0, to: &content)
        appendSessionSport(timestamp: 1_000_030, startTime: 1_000_000, sport: 1, localMessageType: 2, to: &content)
        appendRecord(
            TestRecord(timestamp: 1_000_000, latitude: 35.0, longitude: 139.0, distanceMeters: 0, speed: 3.0, heartRate: 150, cadence: 80),
            localMessageType: 0,
            to: &content
        )
        appendRecord(
            TestRecord(timestamp: 1_000_010, latitude: 35.0, longitude: 139.0, distanceMeters: 30, speed: 3.0, heartRate: 151, cadence: 81),
            localMessageType: 0,
            to: &content
        )

        let parsed = try FITParser().parseActivity(data: makeFITFile(content: content))

        XCTAssertEqual(parsed.sport, .running)
    }

    func testSportCodeMapping() {
        XCTAssertEqual(TelemetrySport(fitSportCode: 1), .running)
        XCTAssertEqual(TelemetrySport(fitSportCode: 2), .cycling)
        XCTAssertEqual(TelemetrySport(fitSportCode: 5), .swimming)
        XCTAssertEqual(TelemetrySport(fitSportCode: 11), .walking)
        XCTAssertEqual(TelemetrySport(fitSportCode: 17), .hiking)
        XCTAssertEqual(TelemetrySport(fitSportCode: 0), .generic)
        XCTAssertEqual(TelemetrySport(fitSportCode: 99), .generic)
    }

    func testCyclingCadenceRemainsRPM() throws {
        var content = Data()
        appendSessionSportDefinition(localMessageType: 2, to: &content)
        appendStandardRecordDefinition(localMessageType: 0, to: &content)
        appendSessionSport(timestamp: 1_000_030, startTime: 1_000_000, sport: 2, localMessageType: 2, to: &content)
        appendRecord(
            TestRecord(timestamp: 1_000_000, latitude: 35, longitude: 139, distanceMeters: 0, speed: 8, heartRate: 130, cadence: 90),
            localMessageType: 0,
            to: &content
        )

        let parsed = try FITParser().parseActivity(data: makeFITFile(content: content))

        XCTAssertEqual(parsed.sport, .cycling)
        XCTAssertEqual(parsed.series.samples[0].cadence, 90)
    }

    func testAllowsZeroOptionalHeaderCRC() throws {
        var content = Data()
        appendStandardRecordDefinition(localMessageType: 0, to: &content)
        appendRecord(
            TestRecord(timestamp: 1_000_000, latitude: 35, longitude: 139, distanceMeters: 0, speed: 3, heartRate: 150, cadence: 80),
            localMessageType: 0,
            to: &content
        )

        let series = try FITParser().parse(data: makeFITFileWithZeroHeaderCRC(content: content))

        XCTAssertEqual(series.samples[0].heartRate, 150)
    }

    func testRejectsOversizedInputBeforeParsing() {
        let data = Data(count: FITParser.maximumFileSizeBytes + 1)

        XCTAssertThrowsError(try FITParser().parse(data: data)) { error in
            guard case FITError.fileTooLarge = error else {
                return XCTFail("Unexpected error: \(error)")
            }
        }
    }

    func testRejectsOutOfRangeFloatingIntegersWithoutTrapping() {
        var content = Data()
        appendFloatingIntegerRecordDefinition(localMessageType: 0, to: &content)
        appendFloatingIntegerRecord(
            timestamp: .greatestFiniteMagnitude,
            heartRate: .greatestFiniteMagnitude,
            localMessageType: 0,
            to: &content
        )

        XCTAssertThrowsError(try FITParser().parse(data: makeFITFile(content: content))) { error in
            guard case FITError.noRecordMessages = error else {
                return XCTFail("Unexpected error: \(error)")
            }
        }
    }

    func testIgnoresNonFiniteAndReservedFieldsButKeepsZeroPower() throws {
        // timestamp, HR, altitude (float64), power (uint64), temperature
        // (uint64z), stride (uint64) and a packed speed/distance byte array.
        var content = Data([0x40, 0, 0, 20, 0, 7, 253, 4, 0x86, 3, 1, 2,
                            2, 8, 0x89, 7, 8, 0x8F, 13, 8, 0x90, 85, 8, 0x8F, 8, 3, 0x0D, 0])
        appendUInt32(1_000, to: &content)
        content.append(150)
        appendFloat64(.infinity, to: &content)
        content.append(Data(repeating: 0, count: 16))
        content.append(Data(repeating: 0xFF, count: 11))
        let sample = try XCTUnwrap(FITParser().parse(data: makeFITFile(content: content)).samples.first)
        XCTAssertEqual(sample.heartRate, 150)
        XCTAssertEqual(sample.powerWatts, 0)
        XCTAssertNil(sample.temperatureCelsius)
        XCTAssertNil(sample.altitudeMeters)
        XCTAssertNil(sample.stepLengthMeters)
        XCTAssertNil(sample.speedMetersPerSecond)
        XCTAssertNil(sample.distanceMeters)
    }

    func testDeveloperFieldUsesFITScaleThenOffsetFormula() throws {
        // field_description with developer index, field number, base type, name, scale and offset.
        var content = Data([0x41, 0, 0, 206, 0, 6, 0, 1, 2, 1, 1, 2, 2, 1, 2, 3, 16, 7, 6, 1, 2, 7, 1, 1,
                            1, 0, 8, 0x84])
        appendPaddedString("Form Power", byteCount: 16, to: &content)
        content.append(contentsOf: [2, 10])
        appendStrydRecordDefinition(localMessageType: 0, to: &content)
        appendStrydRecord(timestamp: 1_000, verticalOscillationRaw: 580, stanceTimeRaw: 2_510,
            formPower: 100, legSpringStiffness: 11.25, airPower: 8, localMessageType: 0, to: &content)
        let sample = try XCTUnwrap(FITParser().parse(data: makeFITFile(content: content)).samples.first)
        XCTAssertEqual(sample.formPowerWatts, 40)
    }

    func testTimerStopsPairWithResumeAndIgnoreStopAtLastRecord() throws {
        for stop: UInt8 in [1, 4, 8, 9] {
            var content = Data()
            appendEventDefinition(localMessageType: 1, to: &content)
            appendStandardRecordDefinition(localMessageType: 0, to: &content)
            appendTimerStartEvent(timestamp: 1_000, localMessageType: 1, to: &content)
            appendEvent(timestamp: 1_060, eventType: stop, localMessageType: 1, to: &content)
            appendTimerStartEvent(timestamp: 1_090, localMessageType: 1, to: &content)
            appendTimerStopEvent(timestamp: 1_120, localMessageType: 1, to: &content)
            for (second, active) in [(0, 0), (60, 60), (120, 90)] {
                appendRecord(TestRecord(timestamp: UInt32(1_000 + second), latitude: 0, longitude: 0,
                    distanceMeters: Double(active * 3), speed: 3, heartRate: 150, cadence: 80),
                    localMessageType: 0, to: &content)
            }
            let series = try FITParser().parse(data: makeFITFile(content: content))
            XCTAssertEqual(series.pausedRanges, [.init(start: 60, duration: 30)])
            XCTAssertEqual(series.activeDuration, 90)
            XCTAssertEqual(series.duration, 120)
        }
    }

    func testRejectsCRCByDefault() throws {
        var fit = makeFITFile(records: [
            TestRecord(timestamp: 1_000_000, latitude: 35.0, longitude: 139.0, distanceMeters: 0, speed: 3.0, heartRate: 150, cadence: 80)
        ])
        fit[fit.count - 1] ^= 0xFF

        XCTAssertThrowsError(try FITParser().parse(data: fit)) { error in
            guard case FITError.fileCRCMismatch = error else {
                return XCTFail("Expected file CRC mismatch, got \(error)")
            }
        }
    }
}

// The record clock predates the first start. Only the consistent summaries
// support reconstructing activity before that event.
private func lateStartFIT(
    timerSeconds: UInt32, earlierStop: Bool = false, pause: (stop: UInt32, resume: UInt32)? = nil
) -> Data {
    let gap = timerSeconds != 40
    let end: UInt32 = gap ? 80 : 40
    let start: UInt32 = gap ? 1_070 : 1_020
    var content = Data()
    appendStandardRecordDefinition(localMessageType: 0, to: &content)
    appendEventDefinition(localMessageType: 1, to: &content)
    if earlierStop { appendTimerStopEvent(timestamp: 1_005, localMessageType: 1, to: &content) }
    appendTimerStartEvent(timestamp: start, localMessageType: 1, to: &content)
    if let pause {
        appendTimerStopEvent(timestamp: 1_000 + pause.stop, localMessageType: 1, to: &content)
        appendTimerStartEvent(timestamp: 1_000 + pause.resume, localMessageType: 1, to: &content)
    }
    for second in 0...end {
        if gap && second > 10 && second < 50 { continue }
        let elapsed = gap && second >= 50 ? second - 39 : second
        appendRecord(TestRecord(timestamp: 1_000 + second, latitude: 0, longitude: 0,
            distanceMeters: Double(elapsed) * 3, speed: 3, heartRate: 150, cadence: 80),
            localMessageType: 0, to: &content)
    }
    appendSessionSummaryDefinition(localMessageType: 2, to: &content)
    let distance = earlierStop || timerSeconds == 55 ? nil : Double(timerSeconds) * 3
    appendSessionSummary(timestamp: 1_100 + end, startTime: start, totalElapsedMilliseconds: end * 1_000,
        totalTimerMilliseconds: timerSeconds * 1_000, totalDistanceMeters: distance,
        totalCalories: 20, localMessageType: 2, to: &content)
    return makeFITFile(content: content)
}

private struct TestRecord {
    var timestamp: UInt32
    var latitude: Double
    var longitude: Double
    var distanceMeters: Double
    var speed: Double
    var heartRate: UInt8
    var cadence: UInt8
    var powerWatts: UInt16? = nil
    var stepLengthRaw: UInt16? = nil
}

private func makeFITFile(records: [TestRecord]) -> Data {
    var content = Data()
    appendStandardRecordDefinition(localMessageType: 0, to: &content)

    for record in records {
        appendRecord(record, localMessageType: 0, to: &content)
    }

    return makeFITFile(content: content)
}

private func makeAltitudeFITFile(manufacturer: Int, altitudes: [Double]) -> Data {
    var content = Data()
    appendFileIDDefinition(localMessageType: 1, to: &content)
    appendFileID(manufacturer: manufacturer, localMessageType: 1, to: &content)
    appendAltitudeRecordDefinition(localMessageType: 0, to: &content)
    for (index, altitude) in altitudes.enumerated() {
        appendAltitudeRecord(
            timestamp: 1_000_000 + UInt32(index),
            altitudeMeters: altitude,
            localMessageType: 0,
            to: &content
        )
    }
    return makeFITFile(content: content)
}

private func makeFITFile(content: Data) -> Data {
    var file = Data()
    file.append(12)
    file.append(0x10)
    appendUInt16(0, to: &file)
    appendUInt32(UInt32(content.count), to: &file)
    file.append(contentsOf: [UInt8(ascii: "."), UInt8(ascii: "F"), UInt8(ascii: "I"), UInt8(ascii: "T")])
    file.append(content)
    appendUInt16(FITCRC.compute(file), to: &file)
    return file
}

private func makeFITFileWithZeroHeaderCRC(content: Data) -> Data {
    var file = Data()
    file.append(14)
    file.append(0x10)
    appendUInt16(0, to: &file)
    appendUInt32(UInt32(content.count), to: &file)
    file.append(contentsOf: [UInt8(ascii: "."), UInt8(ascii: "F"), UInt8(ascii: "I"), UInt8(ascii: "T")])
    appendUInt16(0, to: &file)
    file.append(content)
    appendUInt16(FITCRC.compute(file), to: &file)
    return file
}

private func appendFloatingIntegerRecordDefinition(localMessageType: UInt8, to content: inout Data) {
    content.append(0x40 | localMessageType)
    content.append(0x00)
    content.append(0x00)
    appendUInt16(20, to: &content)
    content.append(2)
    content.append(contentsOf: [253, 8, 0x89])
    content.append(contentsOf: [3, 8, 0x89])
}

private func appendFloatingIntegerRecord(
    timestamp: Double,
    heartRate: Double,
    localMessageType: UInt8,
    to content: inout Data
) {
    content.append(localMessageType)
    appendFloat64(timestamp, to: &content)
    appendFloat64(heartRate, to: &content)
}

private func appendStandardRecordDefinition(localMessageType: UInt8, to content: inout Data) {
    content.append(0x40 | localMessageType)
    content.append(0x00)
    content.append(0x00)
    appendUInt16(20, to: &content)
    content.append(7)
    content.append(contentsOf: [253, 4, 0x86])
    content.append(contentsOf: [0, 4, 0x85])
    content.append(contentsOf: [1, 4, 0x85])
    content.append(contentsOf: [5, 4, 0x86])
    content.append(contentsOf: [6, 2, 0x84])
    content.append(contentsOf: [3, 1, 0x02])
    content.append(contentsOf: [4, 1, 0x02])
}

private func appendFileIDDefinition(localMessageType: UInt8, to content: inout Data) {
    content.append(0x40 | localMessageType)
    content.append(0x00)
    content.append(0x00)
    appendUInt16(0, to: &content)
    content.append(1)
    content.append(contentsOf: [1, 2, 0x84])
}

private func appendAltitudeRecordDefinition(localMessageType: UInt8, to content: inout Data) {
    content.append(0x40 | localMessageType)
    content.append(0x00)
    content.append(0x00)
    appendUInt16(20, to: &content)
    content.append(2)
    content.append(contentsOf: [253, 4, 0x86])
    content.append(contentsOf: [2, 2, 0x84])
}

private func appendFileID(manufacturer: Int, localMessageType: UInt8, to content: inout Data) {
    content.append(localMessageType)
    appendUInt16(UInt16(manufacturer), to: &content)
}

private func appendAltitudeRecord(
    timestamp: UInt32,
    altitudeMeters: Double,
    localMessageType: UInt8,
    to content: inout Data
) {
    content.append(localMessageType)
    appendUInt32(timestamp, to: &content)
    appendUInt16(UInt16(((altitudeMeters + 500) * 5).rounded()), to: &content)
}

private func appendDeveloperRecordDefinition(localMessageType: UInt8, to content: inout Data) {
    content.append(0x60 | localMessageType)
    content.append(0x00)
    content.append(0x00)
    appendUInt16(20, to: &content)
    content.append(7)
    content.append(contentsOf: [253, 4, 0x86])
    content.append(contentsOf: [0, 4, 0x85])
    content.append(contentsOf: [1, 4, 0x85])
    content.append(contentsOf: [5, 4, 0x86])
    content.append(contentsOf: [6, 2, 0x84])
    content.append(contentsOf: [3, 1, 0x02])
    content.append(contentsOf: [4, 1, 0x02])
    content.append(1)
    content.append(contentsOf: [0, 1, 0])
}

private func appendCompressedSpeedDistanceRecordDefinition(localMessageType: UInt8, to content: inout Data) {
    content.append(0x40 | localMessageType)
    content.append(0x00)
    content.append(0x00)
    appendUInt16(20, to: &content)
    content.append(2)
    content.append(contentsOf: [253, 4, 0x86])
    content.append(contentsOf: [8, 3, 0x0D])
}

private func appendDistanceOnlyRecordDefinition(localMessageType: UInt8, to content: inout Data) {
    content.append(0x40 | localMessageType)
    content.append(0x00)
    content.append(0x00)
    appendUInt16(20, to: &content)
    content.append(2)
    content.append(contentsOf: [253, 4, 0x86])
    content.append(contentsOf: [5, 4, 0x86])
}

private func appendExtendedRecordDefinition(localMessageType: UInt8, to content: inout Data) {
    content.append(0x40 | localMessageType)
    content.append(0x00)
    content.append(0x00)
    appendUInt16(20, to: &content)
    content.append(9)
    content.append(contentsOf: [253, 4, 0x86])
    content.append(contentsOf: [0, 4, 0x85])
    content.append(contentsOf: [1, 4, 0x85])
    content.append(contentsOf: [5, 4, 0x86])
    content.append(contentsOf: [6, 2, 0x84])
    content.append(contentsOf: [3, 1, 0x02])
    content.append(contentsOf: [4, 1, 0x02])
    content.append(contentsOf: [7, 2, 0x84])
    content.append(contentsOf: [85, 2, 0x84])
}

private func appendStrydFieldDescriptionDefinition(localMessageType: UInt8, to content: inout Data) {
    content.append(0x40 | localMessageType)
    content.append(0x00)
    content.append(0x00)
    appendUInt16(206, to: &content)
    content.append(5)
    content.append(contentsOf: [0, 1, 0x02])
    content.append(contentsOf: [1, 1, 0x02])
    content.append(contentsOf: [2, 1, 0x02])
    content.append(contentsOf: [3, 32, 0x07])
    content.append(contentsOf: [8, 16, 0x07])
}

private func appendStrydRecordDefinition(localMessageType: UInt8, to content: inout Data) {
    content.append(0x60 | localMessageType)
    content.append(0x00)
    content.append(0x00)
    appendUInt16(20, to: &content)
    content.append(3)
    content.append(contentsOf: [253, 4, 0x86])
    content.append(contentsOf: [39, 2, 0x84])
    content.append(contentsOf: [41, 2, 0x84])
    content.append(3)
    content.append(contentsOf: [8, 2, 0])
    content.append(contentsOf: [9, 4, 0])
    content.append(contentsOf: [11, 2, 0])
}

private func appendGarminRunningDynamicsRecordDefinition(localMessageType: UInt8, to content: inout Data) {
    content.append(0x40 | localMessageType)
    content.append(0x00)
    content.append(0x00)
    appendUInt16(20, to: &content)
    content.append(6)
    content.append(contentsOf: [253, 4, 0x86])
    content.append(contentsOf: [40, 2, 0x84])
    content.append(contentsOf: [83, 2, 0x84])
    content.append(contentsOf: [84, 2, 0x84])
    content.append(contentsOf: [108, 2, 0x84])
    content.append(contentsOf: [147, 2, 0x84])
}

private func appendLapDefinition(localMessageType: UInt8, to content: inout Data) {
    content.append(0x40 | localMessageType)
    content.append(0x00)
    content.append(0x00)
    appendUInt16(19, to: &content)
    content.append(2)
    content.append(contentsOf: [253, 4, 0x86])
    content.append(contentsOf: [11, 2, 0x84])
}

private func appendLapTimingDefinition(localMessageType: UInt8, to content: inout Data) {
    content.append(0x40 | localMessageType)
    content.append(0x00)
    content.append(0x00)
    appendUInt16(19, to: &content)
    content.append(4)
    content.append(contentsOf: [253, 4, 0x86])
    content.append(contentsOf: [2, 4, 0x86])
    content.append(contentsOf: [7, 4, 0x86])
    content.append(contentsOf: [11, 2, 0x84])
}

private func appendLapSummaryDefinition(localMessageType: UInt8, to content: inout Data) {
    content.append(0x40 | localMessageType)
    content.append(0x00)
    content.append(0x00)
    appendUInt16(19, to: &content)
    content.append(6)
    content.append(contentsOf: [253, 4, 0x86])
    content.append(contentsOf: [2, 4, 0x86])
    content.append(contentsOf: [7, 4, 0x86])
    content.append(contentsOf: [8, 4, 0x86])
    content.append(contentsOf: [9, 4, 0x86])
    content.append(contentsOf: [11, 2, 0x84])
}

private func appendEventDefinition(localMessageType: UInt8, to content: inout Data) {
    content.append(0x40 | localMessageType)
    content.append(0x00)
    content.append(0x00)
    appendUInt16(21, to: &content)
    content.append(3)
    content.append(contentsOf: [253, 4, 0x86])
    content.append(contentsOf: [0, 1, 0x00])
    content.append(contentsOf: [1, 1, 0x00])
}

private func appendSessionDefinition(localMessageType: UInt8, to content: inout Data) {
    content.append(0x40 | localMessageType)
    content.append(0x00)
    content.append(0x00)
    appendUInt16(18, to: &content)
    content.append(2)
    content.append(contentsOf: [253, 4, 0x86])
    content.append(contentsOf: [2, 4, 0x86])
}

private func appendSessionSummaryDefinition(localMessageType: UInt8, to content: inout Data) {
    content.append(0x40 | localMessageType)
    content.append(0x00)
    content.append(0x00)
    appendUInt16(18, to: &content)
    content.append(6)
    content.append(contentsOf: [253, 4, 0x86])
    content.append(contentsOf: [2, 4, 0x86])
    content.append(contentsOf: [7, 4, 0x86])
    content.append(contentsOf: [8, 4, 0x86])
    content.append(contentsOf: [9, 4, 0x86])
    content.append(contentsOf: [11, 2, 0x84])
}

private func appendFractionalCadenceRecordDefinition(localMessageType: UInt8, to content: inout Data) {
    content.append(0x40 | localMessageType)
    content.append(0x00)
    content.append(0x00)
    appendUInt16(20, to: &content)
    content.append(3)
    content.append(contentsOf: [253, 4, 0x86])
    content.append(contentsOf: [4, 1, 0x02])
    content.append(contentsOf: [53, 1, 0x02])
}

private func appendTimerStartEvent(timestamp: UInt32, localMessageType: UInt8, to content: inout Data) {
    content.append(localMessageType)
    appendUInt32(timestamp, to: &content)
    content.append(0)
    content.append(0)
}

private func appendTimerStopEvent(timestamp: UInt32, localMessageType: UInt8, to content: inout Data) {
    content.append(localMessageType)
    appendUInt32(timestamp, to: &content)
    content.append(0)
    content.append(4)
}

private func appendEvent(timestamp: UInt32, eventType: UInt8, localMessageType: UInt8, to content: inout Data) {
    content.append(localMessageType)
    appendUInt32(timestamp, to: &content)
    content.append(0)
    content.append(eventType)
}

private func appendSession(timestamp: UInt32, startTime: UInt32, localMessageType: UInt8, to content: inout Data) {
    content.append(localMessageType)
    appendUInt32(timestamp, to: &content)
    appendUInt32(startTime, to: &content)
}

private func appendSessionSportDefinition(localMessageType: UInt8, to content: inout Data) {
    content.append(0x40 | localMessageType)
    content.append(0x00)
    content.append(0x00)
    appendUInt16(18, to: &content)
    content.append(3)
    content.append(contentsOf: [253, 4, 0x86])
    content.append(contentsOf: [2, 4, 0x86])
    content.append(contentsOf: [5, 1, 0x00])
}

private func appendSessionSport(timestamp: UInt32, startTime: UInt32, sport: UInt8, localMessageType: UInt8, to content: inout Data) {
    content.append(localMessageType)
    appendUInt32(timestamp, to: &content)
    appendUInt32(startTime, to: &content)
    content.append(sport)
}

private func appendFractionalCadenceRecord(
    timestamp: UInt32,
    cadence: UInt8,
    fractionalCadenceRaw: UInt8,
    localMessageType: UInt8,
    to content: inout Data
) {
    content.append(localMessageType)
    appendUInt32(timestamp, to: &content)
    content.append(cadence)
    content.append(fractionalCadenceRaw)
}

private func appendRecord(_ record: TestRecord, localMessageType: UInt8, to content: inout Data) {
    content.append(localMessageType)
    appendUInt32(record.timestamp, to: &content)
    appendInt32(semicircles(record.latitude), to: &content)
    appendInt32(semicircles(record.longitude), to: &content)
    appendUInt32(UInt32((record.distanceMeters * 100).rounded()), to: &content)
    appendUInt16(UInt16((record.speed * 1000).rounded()), to: &content)
    content.append(record.heartRate)
    content.append(record.cadence)
}

private func appendDistanceOnlyRecord(
    timestamp: UInt32,
    distanceMeters: Double,
    localMessageType: UInt8,
    to content: inout Data
) {
    content.append(localMessageType)
    appendUInt32(timestamp, to: &content)
    appendUInt32(UInt32((distanceMeters * 100).rounded()), to: &content)
}

private func appendExtendedRecord(_ record: TestRecord, localMessageType: UInt8, to content: inout Data) {
    appendRecord(record, localMessageType: localMessageType, to: &content)
    appendUInt16(record.powerWatts ?? 0xFFFF, to: &content)
    appendUInt16(record.stepLengthRaw ?? 0xFFFF, to: &content)
}

private func appendStrydFieldDescription(
    developerDataIndex: UInt8,
    fieldDefinitionNumber: UInt8,
    fitBaseTypeID: UInt8,
    fieldName: String,
    units: String,
    localMessageType: UInt8,
    to content: inout Data
) {
    content.append(localMessageType)
    content.append(developerDataIndex)
    content.append(fieldDefinitionNumber)
    content.append(fitBaseTypeID)
    appendPaddedString(fieldName, byteCount: 32, to: &content)
    appendPaddedString(units, byteCount: 16, to: &content)
}

private func appendStrydRecord(
    timestamp: UInt32,
    verticalOscillationRaw: UInt16,
    stanceTimeRaw: UInt16,
    formPower: UInt16,
    legSpringStiffness: Float,
    airPower: UInt16,
    localMessageType: UInt8,
    to content: inout Data
) {
    content.append(localMessageType)
    appendUInt32(timestamp, to: &content)
    appendUInt16(verticalOscillationRaw, to: &content)
    appendUInt16(stanceTimeRaw, to: &content)
    appendUInt16(formPower, to: &content)
    appendFloat32(legSpringStiffness, to: &content)
    appendUInt16(airPower, to: &content)
}

private func appendGarminRunningDynamicsRecord(
    timestamp: UInt32,
    stanceTimePercentRaw: UInt16,
    verticalRatioRaw: UInt16,
    stanceTimeBalanceRaw: UInt16,
    respirationRateRaw: UInt16,
    stepSpeedLossPercentRaw: UInt16,
    localMessageType: UInt8,
    to content: inout Data
) {
    content.append(localMessageType)
    appendUInt32(timestamp, to: &content)
    appendUInt16(stanceTimePercentRaw, to: &content)
    appendUInt16(verticalRatioRaw, to: &content)
    appendUInt16(stanceTimeBalanceRaw, to: &content)
    appendUInt16(respirationRateRaw, to: &content)
    appendUInt16(stepSpeedLossPercentRaw, to: &content)
}

private func appendLap(timestamp: UInt32, totalCalories: UInt16, localMessageType: UInt8, to content: inout Data) {
    content.append(localMessageType)
    appendUInt32(timestamp, to: &content)
    appendUInt16(totalCalories, to: &content)
}

private func appendLapWithTiming(
    timestamp: UInt32,
    startTime: UInt32,
    totalElapsedMilliseconds: UInt32,
    totalCalories: UInt16,
    localMessageType: UInt8,
    to content: inout Data
) {
    content.append(localMessageType)
    appendUInt32(timestamp, to: &content)
    appendUInt32(startTime, to: &content)
    appendUInt32(totalElapsedMilliseconds, to: &content)
    appendUInt16(totalCalories, to: &content)
}

private func appendLapSummary(
    timestamp: UInt32,
    startTime: UInt32,
    totalElapsedMilliseconds: UInt32,
    totalTimerMilliseconds: UInt32,
    totalDistanceMeters: Double,
    totalCalories: UInt16,
    localMessageType: UInt8,
    to content: inout Data
) {
    content.append(localMessageType)
    appendUInt32(timestamp, to: &content)
    appendUInt32(startTime, to: &content)
    appendUInt32(totalElapsedMilliseconds, to: &content)
    appendUInt32(totalTimerMilliseconds, to: &content)
    appendUInt32(UInt32((totalDistanceMeters * 100).rounded()), to: &content)
    appendUInt16(totalCalories, to: &content)
}

private func appendSessionSummary(
    timestamp: UInt32,
    startTime: UInt32,
    totalElapsedMilliseconds: UInt32,
    totalTimerMilliseconds: UInt32,
    totalDistanceMeters: Double?,
    totalCalories: UInt16,
    localMessageType: UInt8,
    to content: inout Data
) {
    content.append(localMessageType)
    appendUInt32(timestamp, to: &content)
    appendUInt32(startTime, to: &content)
    appendUInt32(totalElapsedMilliseconds, to: &content)
    appendUInt32(totalTimerMilliseconds, to: &content)
    appendUInt32(totalDistanceMeters.map { UInt32(($0 * 100).rounded()) } ?? .max, to: &content)
    appendUInt16(totalCalories, to: &content)
}

private func appendRecordWithDeveloperByte(
    _ record: TestRecord,
    localMessageType: UInt8,
    developerValue: UInt8,
    to content: inout Data
) {
    appendRecord(record, localMessageType: localMessageType, to: &content)
    content.append(developerValue)
}

private func appendCompressedSpeedDistanceRecord(
    timestamp: UInt32,
    speedMetersPerSecond: Double,
    accumulatedDistanceMeters: Double,
    localMessageType: UInt8,
    to content: inout Data
) {
    content.append(localMessageType)
    appendUInt32(timestamp, to: &content)
    content.append(contentsOf: compressedSpeedDistance(
        speedMetersPerSecond: speedMetersPerSecond,
        accumulatedDistanceMeters: accumulatedDistanceMeters
    ))
}

private func compressedSpeedDistance(speedMetersPerSecond: Double, accumulatedDistanceMeters: Double) -> [UInt8] {
    let speedRaw = UInt32((speedMetersPerSecond * 100).rounded()) & 0x0FFF
    let distanceRaw = (UInt32((accumulatedDistanceMeters * 16).rounded()) & 0x0FFF) << 12
    let raw = speedRaw | distanceRaw
    return [
        UInt8(raw & 0xFF),
        UInt8((raw >> 8) & 0xFF),
        UInt8((raw >> 16) & 0xFF)
    ]
}

private func semicircles(_ degrees: Double) -> Int32 {
    Int32((degrees / 180 * 2_147_483_648).rounded())
}

private func appendUInt16(_ value: UInt16, to data: inout Data) {
    data.append(UInt8(value & 0xFF))
    data.append(UInt8((value >> 8) & 0xFF))
}

private func appendUInt32(_ value: UInt32, to data: inout Data) {
    data.append(UInt8(value & 0xFF))
    data.append(UInt8((value >> 8) & 0xFF))
    data.append(UInt8((value >> 16) & 0xFF))
    data.append(UInt8((value >> 24) & 0xFF))
}

private func appendInt32(_ value: Int32, to data: inout Data) {
    appendUInt32(UInt32(bitPattern: value), to: &data)
}

private func appendFloat32(_ value: Float, to data: inout Data) {
    appendUInt32(value.bitPattern, to: &data)
}

private func appendFloat64(_ value: Double, to data: inout Data) {
    let bits = value.bitPattern
    appendUInt32(UInt32(bits & 0xFFFF_FFFF), to: &data)
    appendUInt32(UInt32(bits >> 32), to: &data)
}

private func appendPaddedString(_ value: String, byteCount: Int, to data: inout Data) {
    let bytes = Array(value.utf8.prefix(max(0, byteCount - 1)))
    data.append(contentsOf: bytes)
    data.append(contentsOf: repeatElement(UInt8(0), count: max(0, byteCount - bytes.count)))
}
