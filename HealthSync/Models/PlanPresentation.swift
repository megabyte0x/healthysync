import Foundation

/// The plan of this iPhone's HealthSync storage, read from the server's billing answer.
///
/// The server decides whether storage needs a plan. While it doesn't ask for one, it answers
/// that access is allowed and that nothing is paid, which is `notNeeded` here.
enum HostedPlanState: Equatable {
    enum Seller: Equatable {
        case apple
        case web
    }

    /// The server hasn't answered yet, or this iPhone has no storage to ask about.
    case unknown
    case notNeeded
    case active(seller: Seller, plan: HostedBillingPlanSlug?, renewsAt: Date?, endsAt: Date?)
    case paymentFailed(seller: Seller)
    case grace(endsAt: Date?)
    case ended
    case none

    init(_ billing: HostedBillingStatusResponse?, now: Date = Date()) {
        guard let billing else {
            self = .unknown
            return
        }
        let seller: Seller = billing.billingProvider == "apple" ? .apple : .web
        let periodEnd = billing.currentPeriodEnd.flatMap(PlanDates.date(from:))
        switch billing.billingStatus {
        case .active:
            let isEnding = billing.cancelAtPeriodEnd
            self = .active(
                seller: seller, plan: billing.planSlug,
                renewsAt: isEnding ? nil : periodEnd, endsAt: isEnding ? periodEnd : nil
            )
        case .pastDue:
            self = .paymentFailed(seller: seller)
        case .grace:
            self = .grace(endsAt: billing.graceEndsAt.flatMap(PlanDates.date(from:)))
        case .cancelled where billing.accessAllowed && billing.cancelAtPeriodEnd
            && (periodEnd ?? .distantPast) > now:
            self = .active(
                seller: seller, plan: billing.planSlug, renewsAt: nil, endsAt: periodEnd
            )
        case .unpaid, .onHold, .paused, .cancelled, .expired:
            if billing.accessAllowed {
                self = .notNeeded
            } else {
                // The notice for current users ends as `expired`, with no plan bought on the web.
                let hadWebPlan = billing.billingProvider == "dodo"
                self = billing.billingStatus == .unpaid || !hadWebPlan ? .none : .ended
            }
        }
    }

    var isOn: Bool {
        switch self {
        case .active, .paymentFailed: true
        case .unknown, .notNeeded, .grace, .ended, .none: false
        }
    }

    /// The seller of a plan that is on.
    var seller: Seller? {
        switch self {
        case .active(let seller, _, _, _), .paymentFailed(let seller): seller
        case .unknown, .notNeeded, .grace, .ended, .none: nil
        }
    }
}

/// The words for a plan on the plan page, in Settings and on the storage page.
struct PlanPresentation: Equatable {
    /// While the server is asked for the first time.
    static let checking = PlanPresentation(
        field: .unset, title: "Checking your plan", detail: "Asking the server.",
        summary: "Checking"
    )

    let field: HealthField
    let title: String
    let detail: String
    /// The short form for a row, for example "On, yearly".
    let summary: String

    init(state: HostedPlanState, now: Date = Date(), calendar: Calendar = .current) {
        switch state {
        case .unknown:
            self.init(
                field: .unset, title: "Your plan couldn’t be checked",
                detail: "Check your connection, then ask again.", summary: "Not checked"
            )
        case .notNeeded:
            self.init(
                field: .unset, title: "No plan yet",
                detail: "HealthSync storage works without one for now.", summary: "Not on"
            )
        case let .active(seller, plan, renewsAt, endsAt):
            self.init(seller: seller, plan: plan, renewsAt: renewsAt, endsAt: endsAt)
        case .paymentFailed:
            self.init(
                field: .plus, title: "Plus is on",
                detail: "The last payment didn’t go through. "
                    + "Update how you pay to keep it.",
                summary: "Payment needed"
            )
        case .grace(let endsAt):
            let title = Self.graceTitle(endsAt: endsAt, now: now, calendar: calendar)
            let until = endsAt.map { " until \(PlanDates.shortDay($0))" } ?? " for now"
            self.init(
                field: .waiting, title: title,
                detail: "HealthSync storage keeps working\(until). "
                    + "After that, new records wait on your iPhone.",
                summary: Self.graceSummary(endsAt: endsAt, now: now, calendar: calendar)
            )
        case .ended:
            self.init(
                field: .stopped, title: "Your plan has ended", detail: Self.lockedDetail,
                summary: "Ended"
            )
        case .none:
            self.init(
                field: .unset, title: "No plan is on", detail: Self.lockedDetail,
                summary: "Not on"
            )
        }
        assert(!summary.isEmpty, "Every plan has a short form.")
    }

    private init(field: HealthField, title: String, detail: String, summary: String) {
        self.field = field
        self.title = title
        self.detail = detail
        self.summary = summary
    }

    private init(
        seller: HostedPlanState.Seller, plan: HostedBillingPlanSlug?, renewsAt: Date?,
        endsAt: Date?
    ) {
        assert(renewsAt == nil || endsAt == nil, "A plan either renews or ends.")
        let place = seller == .apple ? "Bought with Apple." : "Bought on the web."
        let start = plan.map { "\($0.periodName). \(place)" } ?? place
        let period: String
        if let renewsAt {
            period = " Renews \(PlanDates.longDay(renewsAt))."
        } else if let endsAt {
            period = " Ends \(PlanDates.longDay(endsAt)) and won’t renew."
        } else {
            period = ""
        }
        self.init(
            field: .plus, title: "Plus is on", detail: start + period,
            summary: plan.map { "On, \($0.periodName.lowercased())" } ?? "On"
        )
    }

    private static let lockedDetail = "New records wait on this iPhone. "
        + "Agents can’t read your storage until a plan is on."

    /// Whole calendar days until the grace period ends, never less than zero.
    static func graceDays(endsAt: Date, now: Date, calendar: Calendar) -> Int {
        let start = calendar.startOfDay(for: now)
        let end = calendar.startOfDay(for: endsAt)
        let days = calendar.dateComponents([.day], from: start, to: end).day ?? 0
        return max(0, days)
    }

    private static func graceTitle(endsAt: Date?, now: Date, calendar: Calendar) -> String {
        "\(graceSummary(endsAt: endsAt, now: now, calendar: calendar)) to choose a plan"
    }

    private static func graceSummary(endsAt: Date?, now: Date, calendar: Calendar) -> String {
        guard let endsAt else { return "A few days left" }
        let days = graceDays(endsAt: endsAt, now: now, calendar: calendar)
        switch days {
        case 0: return "Last day"
        case 1: return "1 day left"
        default: return "\(days) days left"
        }
    }
}

enum PlanDates {
    /// Reads the server's timestamps, with or without fractions of a second.
    static func date(from text: String) -> Date? {
        let whole = Date.ISO8601FormatStyle()
        if let date = try? whole.parse(text) { return date }
        return try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(text)
    }

    static func shortDay(_ date: Date) -> String {
        date.formatted(.dateTime.month(.abbreviated).day())
    }

    static func longDay(_ date: Date) -> String {
        date.formatted(.dateTime.month(.abbreviated).day().year())
    }
}

extension HostedBillingPlanSlug {
    var periodName: String {
        switch self {
        case .hostedMonthly: "Monthly"
        case .hostedYearly: "Yearly"
        }
    }

    var periodUnit: String {
        switch self {
        case .hostedMonthly: "month"
        case .hostedYearly: "year"
        }
    }
}

/// What the plans screen may offer. Apple's rules for a link to a website that sells the same
/// plan go by the country of the person's App Store account.
enum PlansLayout: Equatable {
    /// The website first, with its price, and Apple's purchase second.
    case webFirst
    /// Apple's purchase first, then a link that opens behind Apple's own notice.
    case appleFirstWithLink
    /// Apple's purchase alone, with no link and no mention of the website.
    case appleOnly

    /// App Store countries that need a permit from Apple for the link: the EU, Japan and Brazil.
    private static let permitCountryCodes: Set<String> = [
        "AUT", "BEL", "BGR", "HRV", "CYP", "CZE", "DNK", "EST", "FIN", "FRA", "DEU", "GRC", "HUN",
        "IRL", "ITA", "LVA", "LTU", "LUX", "MLT", "NLD", "POL", "PRT", "ROU", "SVK", "SVN", "ESP",
        "SWE", "JPN", "BRA"
    ]
    private static let linkCountryCode = "USA"

    /// `countryCode` is the three-letter code from StoreKit, or `nil` while it is unknown. An
    /// unknown country gets the strictest layout.
    init(countryCode: String?, hasLinkPermit: Bool) {
        guard let countryCode else {
            self = .appleOnly
            return
        }
        if countryCode == Self.linkCountryCode {
            self = .webFirst
        } else if hasLinkPermit && Self.permitCountryCodes.contains(countryCode) {
            self = .appleFirstWithLink
        } else {
            self = .appleOnly
        }
    }

    var showsWebLink: Bool { self != .appleOnly }
}

/// How much less a year costs than twelve months, in whole percent, or `nil` when it isn't less.
enum PlanSaving {
    static func percent(monthly: Decimal, yearly: Decimal) -> Int? {
        guard monthly > 0, yearly > 0 else { return nil }
        let share = 1 - yearly / (monthly * 12)
        let percent = Int((NSDecimalNumber(decimal: share).doubleValue * 100).rounded(.down))
        assert(percent < 100, "A plan that costs something never saves everything.")
        return percent > 0 ? percent : nil
    }
}
