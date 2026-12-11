import HealthKit
import XCTest
@testable import HealthSync

// Goal: the Get Daily Health Statistics action must report only whole local days of fresh
// HealthKit totals, and must refuse anything else rather than mislabel it.
// Method: each test drives DailyHealthStatisticsExport.read with an injected clock and an
// injected HealthKit query, so that day boundaries, clock changes and bad statistics are exact.
final class DailyHealthStatisticsTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1795996800) // 2026-11-30 00:00 UTC
    private func sample(start: Date, end: Date) -> HealthQuantitySampleDTO {
        HealthQuantitySampleDTO(uuid: UUID(), type: .stepCount, value: 123.25, unit: .count,
            startAt: start, endAt: end, sourceName: "Apple Health", sourceBundleIdentifier: nil,
            metadata: ["aggregation": "daily_sum"])
    }

    func testFreshReadPreservesFractionalValueAndEmptyCategories() async throws {
        let end = start.addingTimeInterval(86400)
        let at = start.addingTimeInterval(43200.125)
        var clockCalls = 0
        let export = try await DailyHealthStatisticsExport.read(
            metrics: [.steps, .activeEnergy, .steps], start: start, end: end, timezone: "UTC",
            now: { clockCalls += 1; return at.addingTimeInterval(Double(clockCalls - 1)) }
        ) { types, from, to, calendar, dataThrough in
            XCTAssertEqual(types, [.stepCount, .activeEnergy])
            XCTAssertEqual(from, self.start); XCTAssertEqual(to, end)
            XCTAssertEqual(calendar.timeZone.secondsFromGMT(for: from), 0)
            XCTAssertEqual(dataThrough, at)
            return [self.sample(start: from, end: to)]
        }
        XCTAssertEqual(export.capturedAt, at)
        XCTAssertEqual(
            export.timezone, "UTC",
            "Preserve the caller's identifier even when Foundation canonicalizes it to GMT"
        )
        XCTAssertEqual(export.readCompletedAt, at.addingTimeInterval(1))
        XCTAssertEqual(export.metrics.count, 2)
        let steps = export.metrics.first { $0.metric == "step_count" }
        XCTAssertEqual(steps?.samples.first?.value, 123.25)
        XCTAssertEqual(export.metrics.first { $0.metric == "active_energy" }?.samples.count, 0)
        let data = try XCTUnwrap(try export.json().data(using: .utf8))
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(json["format"] as? String, "healthysync.daily-statistics.v1")
        XCTAssertTrue((json["captured_at"] as? String)?.hasSuffix(".125Z") == true)
        XCTAssertEqual(json["data_through"] as? String, json["captured_at"] as? String)
    }

    func testDayBoundariesUseRequestedZoneAcrossClockChanges() async throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "America/New_York"))
        for (month, day, hours) in [(3, 8, 23), (11, 1, 25)] {
            let components = DateComponents(year: 2026, month: month, day: day)
            let from = try XCTUnwrap(calendar.date(from: components))
            let to = try XCTUnwrap(calendar.date(byAdding: .day, value: 1, to: from))
            XCTAssertEqual(to.timeIntervalSince(from), Double(hours * 3600))
            let result = try await DailyHealthStatisticsExport.read(
                metrics: [.steps], start: from, end: to, timezone: calendar.timeZone.identifier,
                now: { to.addingTimeInterval(3600) }
            ) { _, first, last, actualCalendar, dataThrough in
                XCTAssertEqual(actualCalendar.timeZone, calendar.timeZone)
                XCTAssertEqual(dataThrough, to)
                return [self.sample(start: first, end: last)]
            }
            XCTAssertEqual(result.metrics[0].samples[0].endAt, to)
        }
    }

    func testFutureDaysDoNotQueryHealthKit() async throws {
        let now = start.addingTimeInterval(-3600)
        let result = try await DailyHealthStatisticsExport.read(
            metrics: [.steps], start: start, end: start.addingTimeInterval(86400), timezone: "UTC",
            now: { now }
        ) { _, _, _, _, _ in
            XCTFail("A period that hasn't started must not read HealthKit")
            return []
        }
        XCTAssertEqual(result.dataThrough, now)
        XCTAssertTrue(result.metrics[0].samples.isEmpty)
    }

    func testSkippedMidnightAnchorsToAnActualMidnight() async throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "America/Sao_Paulo"))
        let middayComponents = DateComponents(year: 2018, month: 11, day: 4, hour: 12)
        let midday = try XCTUnwrap(calendar.date(from: middayComponents))
        let day = try XCTUnwrap(calendar.dateInterval(of: .day, for: midday))
        XCTAssertEqual(calendar.component(.hour, from: day.start), 1)
        XCTAssertEqual(calendar.component(.hour, from: day.end), 0)
        XCTAssertEqual(
            HealthKitManager.dailyStatisticsAnchor(start: day.start, calendar: calendar), day.end
        )
        XCTAssertEqual(
            HealthKitManager.dailyStatisticsAnchor(start: day.end, calendar: calendar), day.end
        )

        let result = try await DailyHealthStatisticsExport.read(
            metrics: [.steps], start: day.start, end: day.end,
            timezone: calendar.timeZone.identifier, now: { day.end }
        ) { _, _, _, _, _ in
            [self.sample(start: day.start, end: day.end)]
        }
        XCTAssertEqual(result.metrics[0].samples.first?.endAt, day.end)
    }

    func testPartialDayPredicateIncludesMidnightOverlapButExcludesFutureSamples() throws {
        let cutoff = start.addingTimeInterval(43200)
        let end = start.addingTimeInterval(86400)
        let type = try XCTUnwrap(HKQuantityType.quantityType(forIdentifier: .stepCount))
        func steps(from: Date, to: Date) -> HKQuantitySample {
            let quantity = HKQuantity(unit: .count(), doubleValue: 10)
            return HKQuantitySample(type: type, quantity: quantity, start: from, end: to)
        }
        func stepsAround(
            _ date: Date, from startOffset: Double, to endOffset: Double
        ) -> HKQuantitySample {
            steps(
                from: date.addingTimeInterval(startOffset), to: date.addingTimeInterval(endOffset)
            )
        }
        let partialDay = HealthKitManager.dailyStatisticsPredicate(
            start: start, end: end, dataThrough: cutoff
        )
        XCTAssertTrue(partialDay.evaluate(with: stepsAround(start, from: -60, to: 60)))
        XCTAssertFalse(partialDay.evaluate(with: stepsAround(cutoff, from: -60, to: 60)))
        XCTAssertFalse(partialDay.evaluate(with: stepsAround(cutoff, from: 60, to: 120)))

        let fullDay = HealthKitManager.dailyStatisticsPredicate(
            start: start, end: end, dataThrough: end
        )
        XCTAssertTrue(fullDay.evaluate(with: stepsAround(end, from: -60, to: 60)))
    }

    func testInvalidRequestDoesNotReadHealth() async throws {
        for (from, to, zone, metrics) in [
            (start, start, "UTC", [DailyHealthMetric.steps]),
            (start.addingTimeInterval(1), start.addingTimeInterval(86400), "UTC", [.steps]),
            (start, start.addingTimeInterval(86400), "not-a-zone", [.steps]),
            (start, start.addingTimeInterval(86400), "UTC", [])
        ] {
            do {
                _ = try await DailyHealthStatisticsExport.read(
                    metrics: metrics, start: from, end: to, timezone: zone
                ) { _, _, _, _, _ in
                    XCTFail("Invalid request must not read HealthKit")
                    return []
                }
                XCTFail("Expected invalid request")
            } catch is DailyHealthStatisticsError { }
        }
    }

    func testDuplicateOrPartialStatisticsAreNotDeclaredDailyTotals() async throws {
        let end = start.addingTimeInterval(86400)
        let valid = sample(start: start, end: end)
        for samples in [[valid, valid], [sample(start: start, end: end.addingTimeInterval(-1))]] {
            do {
                _ = try await DailyHealthStatisticsExport.read(
                    metrics: [.steps], start: start, end: end, timezone: "UTC", now: { end }
                ) { _, _, _, _, _ in
                    samples
                }
                XCTFail("Expected invalid statistics")
            } catch DailyHealthStatisticsError.unexpectedStatistics { }
        }
    }

    func testReadFailurePropagatesWithoutCachedSuccess() async throws {
        struct ReadDenied: Error { }
        do {
            _ = try await DailyHealthStatisticsExport.read(
                metrics: [.steps], start: start, end: start.addingTimeInterval(86400),
                timezone: "UTC"
            ) { _, _, _, _, _ in throw ReadDenied() }
            XCTFail("Expected the original HealthKit error")
        } catch is ReadDenied { }
    }
}
