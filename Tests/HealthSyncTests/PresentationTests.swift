@testable import HealthSync
import SwiftUI
import XCTest

/// A calendar and moments that don't depend on the machine that runs the tests.
private enum TestClock {
    static let calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }()

    static func date(_ day: Int, hour: Int = 0, minute: Int = 0) -> Date {
        let parts = DateComponents(year: 2026, month: 12, day: day, hour: hour, minute: minute)
        return calendar.date(from: parts)!
    }

    static let now = date(24, hour: 12)
}

final class HomePresentationTests: XCTestCase {
    private func present(_ snapshot: HomeSnapshot) -> HomePresentation {
        HomePresentation(snapshot, now: TestClock.now, calendar: TestClock.calendar)
    }

    func testMissingSetupPartsComeFirstAndInOrder() {
        var snapshot = HomeSnapshot(
            hasHealthAccess: false, isHealthAvailable: false, hasDestination: false
        )
        XCTAssertEqual(present(snapshot).actions, [.checkAccess])

        snapshot.isHealthAvailable = true
        XCTAssertEqual(present(snapshot).actions, [.connectHealth])
        XCTAssertEqual(present(snapshot).firstStretch, .broken)

        snapshot.hasHealthAccess = true
        XCTAssertEqual(present(snapshot).actions, [.chooseDestination])
        XCTAssertEqual(present(snapshot).title, "Nothing leaves this iPhone yet")
        XCTAssertEqual(present(snapshot).secondStretch, .unset)
    }

    func testRunningSyncOffersOnlyStop() {
        var snapshot = HomeSnapshot(isSending: true, errorMessage: "An older problem")
        XCTAssertEqual(present(snapshot).actions, [.stop])
        XCTAssertFalse(present(snapshot).detail.contains("screen"))

        snapshot.keepsScreenOn = true
        XCTAssertTrue(present(snapshot).detail.contains("Your screen is staying on"))
    }

    func testLockedStorageOffersPlansAndOwnServer() {
        let home = present(HomeSnapshot(needsPlan: true, pendingRecordCount: 1_204))
        XCTAssertEqual(home.field, .stopped)
        XCTAssertEqual(home.actions, [.seePlans, .useOwnServer])
        XCTAssertEqual(home.secondNote, "\(1_204.formatted()) records waiting")

        let queued = present(HomeSnapshot(
            needsPlan: true, pendingRecordCount: 10, pendingBatchCount: 1
        ))
        XCTAssertEqual(queued.actions, [.seePlans, .useOwnServer, .clearQueue])
    }

    func testQueueCanAlwaysBeSentOrCleared() {
        var snapshot = HomeSnapshot(pendingRecordCount: 1, pendingBatchCount: 1)
        XCTAssertEqual(present(snapshot).title, "1 record is waiting")
        XCTAssertEqual(present(snapshot).actions, [.sendQueue, .clearQueue])

        snapshot.pendingRecordCount = 250
        snapshot.pendingBatchCount = 3
        XCTAssertEqual(present(snapshot).title, "250 records are waiting")
        XCTAssertEqual(present(snapshot).secondNote, "250 records in 3 batches")

        snapshot.wasStopped = true
        XCTAssertEqual(present(snapshot).title, "You stopped the sync")
        XCTAssertTrue(present(snapshot).actions.contains(.clearQueue))

        snapshot.wasStopped = false
        snapshot.needsInitialImport = true
        XCTAssertEqual(present(snapshot).actions, [.startInitialImport, .clearQueue])
    }

    func testEveryFailureWithAQueueStillOffersToClearIt() {
        let categories: [SyncDiagnosticFailureCategory?] = [
            .network, .authentication, .backend, .healthKit, .unknown, nil
        ]
        for category in categories {
            let home = present(HomeSnapshot(
                pendingRecordCount: 10, pendingBatchCount: 1, errorMessage: "It failed.",
                failureCategory: category
            ))
            XCTAssertTrue(home.actions.contains(.clearQueue), "\(String(describing: category))")
            XCTAssertNotEqual(home.field, .sent)
        }
    }

    func testFailedFirstSyncSaysWhyAndOffersTheFirstSyncAgain() {
        var snapshot = HomeSnapshot(
            needsInitialImport: true, errorMessage: "It failed.", failureCategory: .backend
        )
        XCTAssertEqual(present(snapshot).detail, "It failed.")
        XCTAssertEqual(present(snapshot).actions, [.startInitialImport])
        XCTAssertTrue(present(snapshot).explainsFailure)

        snapshot.failureCategory = .authentication
        snapshot.storageMode = .customBackend
        XCTAssertEqual(present(snapshot).actions, [.updateToken, .startInitialImport])

        snapshot.needsPlan = true
        XCTAssertEqual(present(snapshot.hosted).actions, [.seePlans, .useOwnServer])
    }

    func testSetupStatesLeaveAProblemToTheNoticeBelow() {
        let home = present(HomeSnapshot(hasHealthAccess: false, errorMessage: "It failed."))
        XCTAssertEqual(home.actions, [.connectHealth])
        XCTAssertFalse(home.explainsFailure)
    }

    func testRejectedTokenLeadsToTheRightPlace() {
        var snapshot = HomeSnapshot(
            storageMode: .customBackend, errorMessage: "Rejected.",
            failureCategory: .authentication, lastAttemptAt: TestClock.date(24, hour: 9)
        )
        XCTAssertEqual(present(snapshot).title, "Your server turned the upload away")
        XCTAssertEqual(present(snapshot).actions, [.updateToken, .tryAgain])
        XCTAssertTrue(present(snapshot).detail.contains("today"))

        snapshot.storageMode = .hostedHealthSync
        XCTAssertEqual(present(snapshot).actions, [.openDestination, .tryAgain])
    }

    func testFinishedStateSaysWhatWasSentAndWhen() {
        var snapshot = HomeSnapshot(
            lastSuccessAt: TestClock.date(23, hour: 9), lastSentTitle: "312 records sent"
        )
        let home = present(snapshot)
        XCTAssertEqual(home.title, "Everything is sent")
        XCTAssertTrue(home.detail.hasPrefix("312 records sent at "))
        XCTAssertTrue(home.detail.hasSuffix(" yesterday."))

        snapshot.foundNothing = true
        XCTAssertEqual(present(snapshot).title, "Nothing new to send")

        XCTAssertEqual(present(HomeSnapshot()).title, "Ready to send")
    }
}

extension HomeSnapshot {
    fileprivate var hosted: HomeSnapshot {
        var snapshot = self
        snapshot.storageMode = .hostedHealthSync
        return snapshot
    }
}

final class ActivityFeedTests: XCTestCase {
    private func upload(received: Int, deleted: Int = 0) -> String {
        let batch = SyncBatch(
            payload: .empty(
                deviceID: "device",
                dateRange: SyncDateRange(start: .distantPast, end: .distantPast), timezone: "UTC"
            ),
            destination: "https://api.example.com"
        )
        let result = UploadResult(
            ok: true, received: received, duplicates: 0, deleted: deleted,
            workspaceID: "wk_sample", exportID: "export"
        )
        return SyncLogMessages.uploaded(batch, result: result)
    }

    private func entry(
        _ message: String, level: SyncLogLevel = .success, at date: Date
    ) -> SyncLogEntry {
        SyncLogEntry(createdAt: date, level: level, message: message)
    }

    func testUploadedCountReadsBackEveryMessageThatHoldsOne() {
        XCTAssertEqual(
            SyncLogMessages.uploadedRecordCount(in: upload(received: 100, deleted: 4)), 104
        )
        XCTAssertEqual(SyncLogMessages.uploadedRecordCount(in: upload(received: 0)), 0)
        XCTAssertNil(SyncLogMessages.uploadedRecordCount(in: upload(received: -1)))
        XCTAssertNil(SyncLogMessages.uploadedRecordCount(in: upload(received: .max, deleted: 1)))
        XCTAssertNil(SyncLogMessages.uploadedRecordCount(in: "Uploaded batch x."))
        XCTAssertNil(
            SyncLogMessages.uploadedRecordCount(in: HealthSyncUserMessages.noNewSamplesFound)
        )
    }

    func testOneRunBecomesOneLineWithItsReason() {
        let start = TestClock.date(24, hour: 9)
        let run = SyncDiagnosticEntry(
            occurredAt: start, finishedAt: start.addingTimeInterval(900), kind: .sync,
            source: .healthKitObserver, appState: .background, outcome: .completed
        )
        // The entries of one run join even when they are further apart than loose ones may be.
        let logs = [
            entry(upload(received: 12), at: start.addingTimeInterval(800)),
            entry(upload(received: 100), at: start.addingTimeInterval(60)),
            entry(upload(received: 7), at: start.addingTimeInterval(-3_600))
        ]
        let feed = ActivityFeed(logs: logs, runs: [run])
        XCTAssertEqual(feed.items.map(\.title), ["112 records sent", "7 records sent"])
        XCTAssertEqual(feed.items.first?.detail, "iOS woke the app after new Apple Health data")
        XCTAssertNil(feed.items.last?.detail)
    }

    func testLooseEntriesJoinOnlyNearEachOtherAndOfOneKind() {
        let start = TestClock.date(24, hour: 9)
        let logs = [
            entry(upload(received: 1), at: start),
            entry(upload(received: 2), at: start.addingTimeInterval(-60)),
            entry("It failed.", level: .error, at: start.addingTimeInterval(-90)),
            entry("It failed.", level: .error, at: start.addingTimeInterval(-120)),
            entry(upload(received: 4), at: start.addingTimeInterval(-3_600))
        ]
        let feed = ActivityFeed(logs: logs, runs: [])
        XCTAssertEqual(
            feed.items.map(\.title), ["3 records sent", "It failed. (2 times)", "4 records sent"]
        )
    }

    func testOldestLineOfACutListSaysItIsPartial() {
        let logs = [entry(upload(received: 100), at: TestClock.now)]
        let feed = ActivityFeed(logs: logs, runs: [], isComplete: false)
        XCTAssertEqual(feed.items.map(\.title), ["More than 100 records sent"])
    }

    func testDayCountsOnlyTodayAndPlacesItsMarks() {
        let logs = [
            entry("It failed.", level: .error, at: TestClock.date(24, hour: 6)),
            entry(upload(received: 30), at: TestClock.date(24, hour: 3)),
            entry(upload(received: 500), at: TestClock.date(23, hour: 23))
        ]
        let day = ActivityDay(
            logs: logs, items: ActivityFeed(logs: logs, runs: []).items, isComplete: true,
            now: TestClock.now, calendar: TestClock.calendar
        )
        XCTAssertEqual(day.title, "30 records so far today")
        XCTAssertEqual(day.marks.map(\.position), [0.5, 0.25])
        XCTAssertEqual(day.marks.map(\.isFailure), [true, false])
        XCTAssertTrue(day.spokenSummary.contains("1 that went through, 1 that didn’t"))
    }

    func testSectionsNameTodayAndYesterday() {
        let logs = [
            entry(upload(received: 1), at: TestClock.date(24, hour: 6)),
            entry(upload(received: 2), at: TestClock.date(23, hour: 6)),
            entry(upload(received: 3), at: TestClock.date(20, hour: 6))
        ]
        let sections = ActivitySection.sections(
            of: ActivityFeed(logs: logs, runs: []).items, now: TestClock.now,
            calendar: TestClock.calendar
        )
        XCTAssertEqual(sections.count, 3)
        XCTAssertEqual(sections.prefix(2).map(\.title), ["Today", "Yesterday"])
        XCTAssertTrue(sections.allSatisfy { $0.items.count == 1 })
    }
}

final class HostedPlanTests: XCTestCase {
    private func billing(
        _ status: HostedBillingStatusValue, allowed: Bool, provider: String? = nil,
        plan: HostedBillingPlanSlug? = nil, graceEndsAt: String? = nil, periodEnd: String? = nil,
        isEnding: Bool = false
    ) -> HostedBillingStatusResponse {
        HostedBillingStatusResponse(
            workspaceID: "wk_sample", enforcementMode: "disabled", accessAllowed: allowed,
            billingStatus: status, billingProvider: provider, planSlug: plan,
            graceEndsAt: graceEndsAt, currentPeriodEnd: periodEnd, cancelAtPeriodEnd: isEnding,
            hasCustomerPortal: false, plans: []
        )
    }

    private func present(_ state: HostedPlanState) -> PlanPresentation {
        PlanPresentation(state: state, now: TestClock.now, calendar: TestClock.calendar)
    }

    func testStorageWithoutAPaidPlanDependsOnTheServersAnswer() {
        XCTAssertEqual(HostedPlanState(nil), .unknown)
        XCTAssertEqual(HostedPlanState(billing(.unpaid, allowed: true)), .notNeeded)
        XCTAssertEqual(HostedPlanState(billing(.unpaid, allowed: false)), HostedPlanState.none)
        XCTAssertEqual(
            HostedPlanState(billing(.expired, allowed: false, provider: "dodo")), .ended
        )
        let noticeOver = billing(
            .expired, allowed: false, provider: "none", graceEndsAt: "2026-12-20T00:00:00Z"
        )
        XCTAssertEqual(HostedPlanState(noticeOver), HostedPlanState.none)
        XCTAssertFalse(HostedPlanState(billing(.unpaid, allowed: true)).isOn)
    }

    func testActivePlanNamesItsSellerAndRenewal() {
        let state = HostedPlanState(billing(
            .active, allowed: true, provider: "apple", plan: .hostedYearly,
            periodEnd: "2027-12-24T00:00:00.000Z"
        ))
        XCTAssertTrue(state.isOn)
        XCTAssertEqual(state.seller, .apple)
        let plan = present(state)
        XCTAssertEqual(plan.summary, "On, yearly")
        XCTAssertTrue(plan.detail.hasPrefix("Yearly. Bought with Apple. Renews "))
    }

    func testCancelledPlanSaysWhenItEnds() {
        let cancelled = billing(
            .cancelled, allowed: true, provider: "dodo", plan: .hostedMonthly,
            periodEnd: "2027-01-24T00:00:00Z", isEnding: true
        )
        let state = HostedPlanState(cancelled, now: TestClock.now)
        XCTAssertEqual(state.seller, .web)
        XCTAssertTrue(present(state).detail.contains("won’t renew"))

        // Storage can stay open after the paid time, and the plan still isn't on then.
        let later = TestClock.now.addingTimeInterval(60 * 86_400)
        XCTAssertEqual(HostedPlanState(cancelled, now: later), .notNeeded)
    }

    @MainActor
    func testRestoreCountsOnlyAPlanThatIsOn() {
        let appState = AppState(keychain: MemoryKeychain())
        XCTAssertFalse(
            appState.reportRestore(status: billing(.unpaid, allowed: true), failure: nil)
        )
        XCTAssertEqual(appState.billingFeedback, .noApplePurchase)

        XCTAssertFalse(
            appState.reportRestore(status: billing(.unpaid, allowed: true), failure: "Refused.")
        )
        XCTAssertEqual(appState.billingFeedback, .failure("Refused."))

        let active = billing(.active, allowed: true, provider: "apple", plan: .hostedYearly)
        XCTAssertTrue(appState.reportRestore(status: active, failure: "Refused."))
        XCTAssertEqual(appState.billingFeedback?.kind, .success)
    }

    func testRefusalForAMissingPlanKeepsItsOwnMessage() {
        XCTAssertEqual(
            SyncDiagnosticFailureCategory.payment.userMessage,
            APIClientError.paymentRequired.userMessage
        )
    }

    func testGraceCountsCalendarDays() {
        func summary(_ day: Int) -> String {
            present(.grace(endsAt: TestClock.date(day, hour: 1))).summary
        }
        XCTAssertEqual(summary(31), "7 days left")
        XCTAssertEqual(summary(25), "1 day left")
        XCTAssertEqual(summary(24), "Last day")
        XCTAssertEqual(present(.grace(endsAt: nil)).summary, "A few days left")

        // Current users get 14 days from the launch.
        let launchNotice = TestClock.now.addingTimeInterval(14 * 86_400)
        XCTAssertEqual(
            present(.grace(endsAt: launchNotice)).title, "14 days left to choose a plan"
        )
    }

    func testOnlyTheUSStoreShowsTheWebsiteWithoutAPermit() {
        XCTAssertEqual(PlansLayout(countryCode: "USA", hasLinkPermit: false), .webFirst)
        for country in ["DEU", "JPN", "BRA", "IND", "GBR"] {
            XCTAssertEqual(PlansLayout(countryCode: country, hasLinkPermit: false), .appleOnly)
        }
        XCTAssertEqual(PlansLayout(countryCode: nil, hasLinkPermit: true), .appleOnly)
        XCTAssertEqual(PlansLayout(countryCode: "DEU", hasLinkPermit: true), .appleFirstWithLink)
        XCTAssertEqual(PlansLayout(countryCode: "IND", hasLinkPermit: true), .appleOnly)
    }

    func testSavingIsRoundedDownAndNeverNegative() {
        XCTAssertEqual(PlanSaving.percent(monthly: 5, yearly: 15), 75)
        XCTAssertEqual(PlanSaving.percent(monthly: 3, yearly: 25), 30)
        XCTAssertNil(PlanSaving.percent(monthly: 1, yearly: 12))
        XCTAssertNil(PlanSaving.percent(monthly: 1, yearly: 20))
        XCTAssertNil(PlanSaving.percent(monthly: 0, yearly: 20))
    }
}

final class HealthPaletteTests: XCTestCase {
    /// WCAG AA for text, and for shapes such as the line.
    private static let textContrastMin = 4.5
    private static let shapeContrastMin = 3.0

    func testEveryTextAndLineStandsOutInLightAndDark() {
        for style in [UIUserInterfaceStyle.light, .dark] {
            for field in HealthField.allCases {
                let text = contrast(field.ink, field.background, style)
                XCTAssertGreaterThanOrEqual(text, Self.textContrastMin, "\(field) \(style)")
                let button = contrast(field.buttonText, field.buttonBackground, style)
                XCTAssertGreaterThanOrEqual(button, Self.textContrastMin, "\(field) \(style)")
                let line = contrast(field.line, field.background, style)
                XCTAssertGreaterThanOrEqual(line, Self.shapeContrastMin, "\(field) \(style)")
            }
            let surfaces = [HealthPalette.paper, HealthPalette.fill, HealthPalette.selection]
            for surface in surfaces {
                for text in [HealthPalette.ink, HealthPalette.dim, HealthPalette.bad] {
                    XCTAssertGreaterThanOrEqual(
                        contrast(text, surface, style), Self.textContrastMin
                    )
                }
            }
        }
    }

    private func contrast(_ one: Color, _ other: Color, _ style: UIUserInterfaceStyle) -> Double {
        let levels = [luminance(one, style), luminance(other, style)].sorted()
        return (levels[1] + 0.05) / (levels[0] + 0.05)
    }

    /// The relative luminance that WCAG defines.
    private func luminance(_ color: Color, _ style: UIUserInterfaceStyle) -> Double {
        let traits = UITraitCollection(userInterfaceStyle: style)
        var red: CGFloat = 0, green: CGFloat = 0, blue: CGFloat = 0
        UIColor(color).resolvedColor(with: traits).getRed(
            &red, green: &green, blue: &blue, alpha: nil
        )
        let parts = [red, green, blue].map { part -> Double in
            let value = Double(part)
            return value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * parts[0] + 0.7152 * parts[1] + 0.0722 * parts[2]
    }
}

final class OlderHistoryRangeTests: XCTestCase {
    private func range(
        _ choice: OlderHistoryChoice, first: Date = .distantPast, last: Date = .distantPast
    ) -> SyncDateRange? {
        OlderHistoryRange.range(
            choice: choice, firstDay: first, lastDay: last, now: TestClock.now,
            calendar: TestClock.calendar
        )
    }

    func testRangesStartAtMidnightAndNeverEndAfterNow() {
        XCTAssertEqual(range(.last30Days)?.start, TestClock.date(-6))
        XCTAssertEqual(range(.last30Days)?.end, TestClock.now)
        XCTAssertEqual(range(.thisYear)?.end, TestClock.now)

        let today = TestClock.date(24, hour: 8)
        XCTAssertEqual(range(.ownDates, first: today, last: today)?.end, TestClock.now)
    }

    func testOwnDatesCoverTheWholeLastDayAndRefuseTheWrongOrder() {
        let first = TestClock.date(10, hour: 15)
        let last = TestClock.date(12, hour: 3)
        let dates = range(.ownDates, first: first, last: last)
        XCTAssertEqual(dates?.start, TestClock.date(10))
        XCTAssertEqual(dates?.end, TestClock.date(13))
        XCTAssertNil(range(.ownDates, first: last, last: TestClock.date(10)))
    }
}

@MainActor
final class AppNavigatorTests: XCTestCase {
    func testScreensOpenOnTheStackThatThePersonIsIn() {
        let navigator = AppNavigator(tab: .settings)
        navigator.push(.plans, isSettingUp: false)
        XCTAssertEqual(navigator.settingsPath, [.plans])

        navigator.planTurnedOn(isSettingUp: false)
        XCTAssertEqual(navigator.settingsPath, [.plan])

        navigator.tab = .activity
        navigator.push(.howOften, isSettingUp: false)
        XCTAssertEqual(navigator.tab, .home)
        XCTAssertEqual(navigator.homePath, [.howOften])
    }

    func testOnlyAPurchaseLinkCarriesAPurchase() throws {
        func purchase(_ text: String) -> WebPurchase? {
            URL(string: text).flatMap(WebPurchase.init(url:))
        }
        let link = "com.megabyte0x.healthsync://plus?purchase=sample-code_1"
        XCTAssertEqual(purchase(link)?.code, "sample-code_1")
        // Browsers may change the case of a scheme and of a host.
        XCTAssertEqual(
            purchase("com.megabyte0x.HealthSync://Plus?purchase=sample")?.code, "sample"
        )
        let longest = String(repeating: "a", count: 256)
        let base = "com.megabyte0x.healthsync://plus"
        XCTAssertNotNil(purchase("\(base)?purchase=\(longest)"))
        for refused in [
            "https://healthysync.app/plus?purchase=sample", "healthsync://plus?purchase=sample",
            "com.megabyte0x.healthsync://reset?purchase=sample", base, "\(base)?purchase=",
            "\(base)?code=sample", "\(base)?purchase=one&purchase=two",
            "\(base)?purchase=a%20b", "\(base)?purchase=%C3%A9", "\(base)?purchase=\(longest)a"
        ] {
            XCTAssertNil(purchase(refused), refused)
        }
    }

    func testPurchaseLinkOpensOverWhatWasOpen() throws {
        let url = try XCTUnwrap(URL(string: "com.megabyte0x.healthsync://plus?purchase=sample"))
        let purchase = try XCTUnwrap(WebPurchase(url: url))
        let navigator = AppNavigator(tab: .activity)
        navigator.push(.howOften, isSettingUp: false)
        navigator.openWebPurchase(purchase, isSettingUp: false)
        XCTAssertEqual(navigator.tab, .settings)
        XCTAssertEqual(navigator.settingsPath, [.webPurchase(purchase)])
        navigator.planTurnedOn(isSettingUp: false)
        XCTAssertEqual(navigator.settingsPath, [.plan])

        navigator.push(.plans, isSettingUp: true)
        navigator.openWebPurchase(purchase, isSettingUp: true)
        XCTAssertEqual(navigator.setupPath, [.destination, .webPurchase(purchase)])
        navigator.planTurnedOn(isSettingUp: true)
        XCTAssertEqual(navigator.setupPath, [.destination, .whatLeaves])
    }

    func testSetupGoesOnAfterAPlanAndEndsOnHome() {
        let navigator = AppNavigator(tab: .settings)
        navigator.push(.destination, isSettingUp: true)
        navigator.push(.plans, isSettingUp: true)
        navigator.planTurnedOn(isSettingUp: true)
        XCTAssertEqual(navigator.setupPath, [.destination, .whatLeaves])

        navigator.finishSetup()
        XCTAssertEqual(navigator.setupPath, [])
        XCTAssertEqual(navigator.tab, .home)
    }

    func testUnsavedSelectionIsKeptApartFromWhatLeaves() {
        let appState = AppState(keychain: MemoryKeychain())
        appState.show(AppStateFixture())
        let approved = appState.approvedHealthTypes
        XCTAssertFalse(appState.hasUnsavedHealthSelection)

        appState.set(type: .bloodGlucose, enabled: true)
        XCTAssertTrue(appState.hasUnsavedHealthSelection)
        XCTAssertEqual(appState.approvedHealthTypes, approved)
    }

    func testAskingForAccessAgainNeverSavesUnsavedEdits() async {
        let appState = AppState(keychain: MemoryKeychain())
        appState.show(AppStateFixture())
        appState.settings.selectedTypes = []
        await appState.askForHealthAccess()
        XCTAssertEqual(appState.settings.selectedTypes, appState.approvedHealthTypes)
        XCTAssertFalse(appState.approvedHealthTypes.isEmpty)
    }
}
