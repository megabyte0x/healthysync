import SwiftUI

/// The button of the design. Its color follows the field it sits on.
struct HealthButtonStyle: ButtonStyle {
    enum Kind {
        case primary
        case outline
        case text
        case destructive
    }

    private static let heightMin: CGFloat = 54
    private static let textHeightMin: CGFloat = 46
    private static let cornerRadius: CGFloat = 17

    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.healthField) private var field

    var kind = Kind.primary

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(kind == .text ? .callout.weight(.semibold) : .body.weight(.semibold))
            .underline(kind == .text)
            .multilineTextAlignment(.center)
            .foregroundStyle(foreground)
            .padding(.horizontal, 18)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, minHeight: heightMin)
            .background { background }
            .contentShape(RoundedRectangle(cornerRadius: Self.cornerRadius, style: .continuous))
            .opacity(configuration.isPressed ? 0.75 : (isEnabled || kind == .primary ? 1 : 0.6))
    }

    private var heightMin: CGFloat {
        kind == .text ? Self.textHeightMin : Self.heightMin
    }

    private var foreground: Color {
        switch kind {
        // A button that is off often says what to do first, so its words stay easy to read.
        case .primary: isEnabled ? field.buttonText : field.ink.opacity(0.85)
        case .outline, .text: field.ink
        case .destructive: HealthPalette.bad
        }
    }

    @ViewBuilder
    private var background: some View {
        let shape = RoundedRectangle(cornerRadius: Self.cornerRadius, style: .continuous)
        switch kind {
        case .primary: shape.fill(isEnabled ? field.buttonBackground : field.ink.opacity(0.14))
        case .outline, .destructive: shape.strokeBorder(foreground, lineWidth: 2)
        case .text: Color.clear
        }
    }
}

extension ButtonStyle where Self == HealthButtonStyle {
    static var health: HealthButtonStyle { HealthButtonStyle() }

    static func health(_ kind: HealthButtonStyle.Kind) -> HealthButtonStyle {
        HealthButtonStyle(kind: kind)
    }
}

/// A label that shows a spinner in place of its title while its work runs.
struct HealthBusyLabel: View {
    let title: String
    let busyTitle: String
    let isBusy: Bool

    var body: some View {
        HStack(spacing: 8) {
            if isBusy {
                ProgressView()
                    .controlSize(.small)
                    .accessibilityHidden(true)
            }
            Text(isBusy ? busyTitle : title)
        }
    }
}

/// Rows that belong together, on one rounded surface with hairlines between them.
struct HealthRowGroup<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        VStack(spacing: 0) { content }
            .background(HealthPalette.fill)
            .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
            .environment(\.healthField, .paper)
    }
}

struct HealthRowDivider: View {
    var body: some View {
        Rectangle()
            .fill(HealthPalette.hairline)
            .frame(height: 1)
            .padding(.leading, 16)
            .accessibilityHidden(true)
    }
}

/// The content of one row: an icon, a title with a detail under it, and a value.
struct HealthRow: View {
    private static let heightMin: CGFloat = 56

    @Environment(\.dynamicTypeSize) private var typeSize

    let title: String
    var detail: String?
    var value: String?
    var icon: String?
    var accessory: String? = "chevron.right"
    var isDestructive = false

    var body: some View {
        HStack(spacing: 12) {
            if let icon {
                Image(systemName: icon)
                    .font(.body)
                    .healthColumnIcon()
                    .foregroundStyle(isDestructive ? HealthPalette.bad : HealthPalette.dim)
                    .frame(width: 26)
                    .accessibilityHidden(true)
            }
            // A value beside a title leaves no room for either at the accessibility sizes.
            if typeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: 4) {
                    titles
                    valueText
                }
            } else {
                titles
                Spacer(minLength: 8)
                valueText
            }
            if let accessory {
                if typeSize.isAccessibilitySize { Spacer(minLength: 0) }
                Image(systemName: accessory)
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(HealthPalette.dim)
                    .accessibilityHidden(true)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, minHeight: Self.heightMin, alignment: .leading)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }

    private var titles: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(.callout.weight(.semibold))
                .foregroundStyle(isDestructive ? HealthPalette.bad : HealthPalette.ink)
            if let detail {
                Text(detail)
                    .font(.subheadline)
                    .foregroundStyle(HealthPalette.dim)
            }
        }
        .multilineTextAlignment(.leading)
        .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder
    private var valueText: some View {
        if let value {
            Text(value)
                .font(.subheadline)
                .foregroundStyle(HealthPalette.dim)
                .multilineTextAlignment(typeSize.isAccessibilitySize ? .leading : .trailing)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// A row that works like a radio button.
struct HealthChoiceRow: View {
    let title: String
    var detail: String?
    var value: String?
    let isSelected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 0) {
                HealthRadioMark(isSelected: isSelected)
                    .padding(.leading, 16)
                HealthRow(title: title, detail: detail, value: value, accessory: nil)
            }
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

struct HealthRadioMark: View {
    @Environment(\.healthField) private var field

    let isSelected: Bool

    var body: some View {
        Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
            .font(.title3)
            .foregroundStyle(color)
            .accessibilityHidden(true)
    }

    private var color: Color {
        if field == .plus { return isSelected ? field.line : field.ink }
        return isSelected ? HealthPalette.switchOn : HealthPalette.dim
    }
}

struct HealthToggleRow: View {
    let title: String
    var detail: String?
    @Binding var isOn: Bool

    var body: some View {
        Toggle(isOn: $isOn) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(HealthPalette.ink)
                if let detail {
                    Text(detail)
                        .font(.subheadline)
                        .foregroundStyle(HealthPalette.dim)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
        }
        .tint(HealthPalette.switchOn)
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .frame(minHeight: 56)
    }
}

/// A labeled text field.
struct HealthInput<Field: View>: View {
    let title: String
    @ViewBuilder let field: Field

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(.subheadline.weight(.semibold))
                .accessibilityHidden(true)
            field
                .font(.callout)
                .accessibilityLabel(title)
                .padding(.horizontal, 14)
                .padding(.vertical, 12)
                .frame(minHeight: 52)
                .overlay {
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .strokeBorder(HealthPalette.hairline, lineWidth: 2)
                }
        }
        .foregroundStyle(HealthPalette.ink)
    }
}

/// A value to copy, with a button that confirms the copy in place.
struct HealthCopyBlock: View {
    private static let confirmationSeconds = 2

    let title: String
    let value: String
    /// What the block shows in place of a secret value.
    var maskedValue: String?

    @State private var copyCount = 0
    @State private var isConfirming = false

    var body: some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.subheadline)
                    .foregroundStyle(HealthPalette.dim)
                Text(maskedValue ?? value)
                    .font(.footnote.monospaced())
                    .foregroundStyle(HealthPalette.ink)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityLabel(maskedValue == nil ? value : "Hidden")
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Button(isConfirming ? "Copied" : "Copy") {
                UIPasteboard.general.string = value
                copyCount += 1
            }
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(HealthPalette.ink)
            .frame(minWidth: 74, minHeight: 44)
            .background(HealthPalette.paper)
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .accessibilityLabel(isConfirming ? "\(title) copied" : "Copy \(title.lowercased())")
        }
        .padding(.leading, 16)
        .padding(.trailing, 8)
        .padding(.vertical, 12)
        .background(HealthPalette.fill)
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .task(id: copyCount) {
            guard copyCount > 0 else { return }
            isConfirming = true
            // A newer copy cancels this wait and shows its own confirmation.
            guard (try? await Task.sleep(for: .seconds(Self.confirmationSeconds))) != nil else {
                return
            }
            isConfirming = false
        }
    }
}
