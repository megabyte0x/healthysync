import Foundation
import StoreKit

/// What the plans screen reads from the App Store: the country of the account and the prices.
@MainActor
final class HostedPlanCatalog: ObservableObject {
    /// Apple gives a permit for the website link in the EU, Japan and Brazil only on request,
    /// and it comes with duties: Apple's notice before the link and a report of every sale.
    /// Turn this on only once the permit is granted and both of those are built.
    static let hasWebLinkPermit = false

    @Published private(set) var countryCode: String?
    @Published private(set) var prices: [HostedBillingPlanSlug: String] = [:]
    @Published private(set) var savingPercent: Int?
    private let isFixed: Bool

    init() { isFixed = false }

    /// A catalog with a fixed country, and Apple's US prices unless others are given, for tests
    /// and pictures.
    init(fixedCountryCode: String?, prices: [HostedBillingPlanSlug: String] = [:]) {
        countryCode = fixedCountryCode
        self.prices = prices
        isFixed = true
    }

    var layout: PlansLayout {
        PlansLayout(countryCode: countryCode, hasLinkPermit: Self.hasWebLinkPermit)
    }

    /// The App Store's own price, in the account's currency, or the US price until it loads.
    func price(of plan: HostedBillingPlanSlug) -> String {
        prices[plan] ?? plan.usPrice
    }

    func load() async {
        guard !isFixed else { return }
        countryCode = await Storefront.current?.countryCode
        let identifiers = HostedBillingPlanSlug.allCases.map(\.appleProductID)
        // Without products the screen keeps the US prices; a purchase then names the problem.
        guard let products = try? await Product.products(for: identifiers) else { return }
        assert(products.count <= identifiers.count, "One product at most for each identifier.")
        var amounts: [HostedBillingPlanSlug: Decimal] = [:]
        for plan in HostedBillingPlanSlug.allCases {
            guard let product = products.first(where: { $0.id == plan.appleProductID }) else {
                continue
            }
            prices[plan] = product.displayPrice
            amounts[plan] = product.price
        }
        if let monthly = amounts[.hostedMonthly], let yearly = amounts[.hostedYearly] {
            savingPercent = PlanSaving.percent(monthly: monthly, yearly: yearly)
        }
    }
}

extension HostedBillingPlanSlug {
    var usPrice: String {
        switch self {
        case .hostedMonthly: "$5"
        case .hostedYearly: "$15"
        }
    }
}
