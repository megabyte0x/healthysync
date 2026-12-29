import SwiftUI

/// One screen of the design: a colored field with the headline, and the plain page under it.
struct HealthPage<Header: View, Content: View, Footer: View>: View {
    /// The field color continues this far above the headline, so that pulling the page down
    /// never uncovers another color.
    private static var overscroll: CGFloat { 1_200 }

    var field = HealthField.paper
    @ViewBuilder let header: Header
    @ViewBuilder let content: Content
    @ViewBuilder let footer: Footer

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                VStack(alignment: .leading, spacing: 0) { header }
                    .foregroundStyle(field.ink)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background {
                        field.background.padding(.top, -Self.overscroll)
                    }
                    .environment(\.healthField, field)
                VStack(alignment: .leading, spacing: 0) { content }
                    .foregroundStyle(HealthPalette.ink)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.bottom, 24)
                    .environment(\.healthField, .paper)
            }
        }
        .scrollDismissesKeyboard(.interactively)
        .background(HealthPalette.paper)
        .safeAreaInset(edge: .top, spacing: 0) {
            // The status bar keeps the color of the field while the page scrolls under it.
            Color.clear
                .frame(height: 0)
                .background(field.background, ignoresSafeAreaEdges: .top)
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            // Without this check an `EmptyView` footer takes the whole height of the screen, and
            // the page then scrolls on to an empty one.
            if Footer.self != EmptyView.self {
                footer.environment(\.healthField, .paper)
            }
        }
        .toolbarBackground(field.background, for: .navigationBar)
        .toolbarColorScheme(field == .plus ? .dark : nil, for: .navigationBar)
        .navigationBarTitleDisplayMode(.inline)
        .tint(field.ink)
    }
}

extension HealthPage where Footer == EmptyView {
    init(
        field: HealthField = .paper,
        @ViewBuilder header: () -> Header, @ViewBuilder content: () -> Content
    ) {
        self.init(field: field, header: header, content: content, footer: { EmptyView() })
    }
}

extension View {
    /// Names a screen for the back button and VoiceOver. The headline on the page already shows
    /// the name, so the bar itself stays empty.
    func healthScreenTitle(_ title: String) -> some View {
        navigationTitle(title)
            .toolbar {
                ToolbarItem(placement: .principal) { Text("").accessibilityHidden(true) }
            }
    }
}

extension View {
    /// An icon in a column of fixed width stops growing at the largest ordinary text size. The
    /// text beside it says the same and keeps growing, and needs the room.
    func healthColumnIcon() -> some View {
        dynamicTypeSize(...DynamicTypeSize.xxxLarge)
    }
}

/// The buttons that stay at the bottom of a screen.
struct HealthFooter<Content: View>: View {
    var field = HealthField.paper
    @ViewBuilder let content: Content

    var body: some View {
        VStack(spacing: 8) { content }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
            .frame(maxWidth: .infinity)
            .background(field.background, ignoresSafeAreaEdges: .bottom)
            .overlay(alignment: .top) {
                if field == .paper {
                    HealthPalette.hairline.frame(height: 1)
                }
            }
            .environment(\.healthField, field)
    }
}

/// The headline of a screen and the sentence that explains it.
struct HealthHeadline: View {
    let title: String
    var detail: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(.healthTitle)
                .accessibilityAddTraits(.isHeader)
            if let detail {
                Text(detail)
                    .font(.callout)
                    .opacity(0.9)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 20)
        .padding(.top, 8)
        .padding(.bottom, 18)
    }
}

/// A titled part of the plain page.
struct HealthSection<Content: View>: View {
    var title: String?
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let title {
                Text(title)
                    .font(.healthSection)
                    .accessibilityAddTraits(.isHeader)
            }
            content
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 20)
        .padding(.top, 20)
        .padding(.bottom, 4)
    }
}

/// A short message inside a page. The icon says what kind it is, so color is never the only sign.
struct HealthNotice: View {
    enum Kind: Equatable {
        case plain
        case good
        case caution
        case failure
    }

    let kind: Kind
    let message: String
    var icon: String?

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Image(systemName: icon ?? defaultIcon)
                .accessibilityLabel(iconLabel)
            Text(message)
                .fixedSize(horizontal: false, vertical: true)
        }
        .font(.subheadline)
        .foregroundStyle(kind == .plain || kind == .good
            ? HealthPalette.ink : HealthPalette.fieldInk)
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(background)
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .accessibilityElement(children: .combine)
    }

    private var defaultIcon: String {
        switch kind {
        case .plain: "info.circle"
        case .good: "checkmark.circle.fill"
        case .caution: "clock.fill"
        case .failure: "exclamationmark.triangle.fill"
        }
    }

    private var iconLabel: String {
        switch kind {
        case .plain: "Note"
        case .good: "Done"
        case .caution: "Waiting"
        case .failure: "Problem"
        }
    }

    private var background: Color {
        switch kind {
        case .plain: HealthPalette.fill
        case .good: HealthPalette.selection
        case .caution: HealthField.waiting.background
        case .failure: HealthField.stopped.background
        }
    }
}

extension HealthNotice {
    init(feedback: HealthActionFeedback) {
        let kind: Kind = switch feedback.kind {
        case .success: .good
        case .info: .plain
        case .error: .failure
        }
        self.init(kind: kind, message: feedback.message)
    }
}

/// A list of short points, each with the same icon.
struct HealthPoints: View {
    @Environment(\.healthField) private var field

    let points: [String]
    var icon = "checkmark"

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            ForEach(points, id: \.self) { point in
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Image(systemName: icon)
                        .font(.callout.weight(.semibold))
                        .healthColumnIcon()
                        .foregroundStyle(field == .paper ? HealthPalette.good : field.line)
                        .frame(width: 24)
                        .accessibilityHidden(true)
                    Text(point)
                        .font(.callout)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }
}

struct HealthFinePrint: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.footnote)
            .foregroundStyle(HealthPalette.dim)
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// Progress of the first import or of older history.
struct HealthProgress: View {
    @Environment(\.healthField) private var field

    let title: String
    /// From 0 to 1, or `nil` while the length of the work is unknown.
    let fraction: Double?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(title)
                Spacer()
                if let fraction {
                    Text(fraction, format: .percent.precision(.fractionLength(0))
                        .rounded(rule: .down))
                        .monospacedDigit()
                } else {
                    ProgressView()
                        .controlSize(.small)
                        .tint(field.ink)
                }
            }
            .font(.callout.weight(.semibold))
            if let fraction {
                GeometryReader { geometry in
                    Capsule().fill(field.line.opacity(0.26))
                    Capsule().fill(field.line)
                        .frame(width: geometry.size.width * min(1, max(0, fraction)))
                }
                .frame(height: 14)
            }
        }
        .padding(.horizontal, 20)
        .padding(.bottom, 18)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.updatesFrequently)
    }
}
