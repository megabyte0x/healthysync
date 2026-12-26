import SwiftUI
import UIKit

/// The fixed colors of the design. Each has a light and a dark value, so a view never asks which
/// appearance is active.
enum HealthPalette {
    static let paper = color(light: 0xFFFFFF, dark: 0x0B181D)
    static let ink = color(light: 0x0A2E38, dark: 0xE9F4EF)
    static let dim = color(light: 0x4B666E, dark: 0x9DB4B5)
    static let hairline = color(light: 0xDBE5E1, dark: 0x21363C)
    static let fill = color(light: 0xEFF5F1, dark: 0x14272D)
    static let button = color(light: 0x0D5468, dark: 0x8CE3A4)
    static let buttonText = color(light: 0xFFFFFF, dark: 0x06222B)
    static let selection = color(light: 0xD9F3DF, dark: 0x17433F)
    static let fieldInk = color(light: 0x072B35, dark: 0xF0FAF3)
    static let switchOn = color(light: 0x0D6E5A, dark: 0x3FAE72)
    static let bad = color(light: 0xC2331A, dark: 0xFF9C82)
    static let good = color(light: 0x0D6E4A, dark: 0x8CE3A4)
    static let caution = color(light: 0x8A5A00, dark: 0xFFD061)
    static let mint = Color(red: 0x8C / 255, green: 0xE3 / 255, blue: 0xA4 / 255)

    /// Builds a color from two 24-bit RGB values, one for each appearance.
    static func color(light: UInt32, dark: UInt32) -> Color {
        assert(light <= 0xFFFFFF, "A light color is a 24-bit RGB value.")
        assert(dark <= 0xFFFFFF, "A dark color is a 24-bit RGB value.")
        return Color(uiColor: UIColor { traits in
            uiColor(traits.userInterfaceStyle == .dark ? dark : light)
        })
    }

    private static func uiColor(_ rgb: UInt32) -> UIColor {
        UIColor(
            red: CGFloat((rgb >> 16) & 0xFF) / 255,
            green: CGFloat((rgb >> 8) & 0xFF) / 255,
            blue: CGFloat(rgb & 0xFF) / 255,
            alpha: 1
        )
    }
}

/// The flat color behind the top of a screen. The color carries the status, together with the
/// headline and the shape of the line, so that the status is never shown by color alone.
enum HealthField: String, CaseIterable, Equatable {
    /// No status: the plain page.
    case paper
    /// Everything works: green.
    case sent
    /// Records wait on this iPhone: yellow.
    case waiting
    /// Something needs the person: coral.
    case stopped
    /// This part isn't set up yet: gray.
    case unset
    /// HealthSync Plus: petrol.
    case plus

    var background: Color {
        switch self {
        case .paper: HealthPalette.paper
        case .sent: HealthPalette.color(light: 0xB9EBC4, dark: 0x0C4859)
        case .waiting: HealthPalette.color(light: 0xFFDD7D, dark: 0x4B3A08)
        case .stopped: HealthPalette.color(light: 0xFFBAA6, dark: 0x5C2114)
        case .unset: HealthPalette.color(light: 0xDFE7E3, dark: 0x1B2E34)
        case .plus: HealthPalette.color(light: 0x0D5468, dark: 0x0F5267)
        }
    }

    /// The color of the line and of the main button on this field.
    var line: Color {
        switch self {
        case .paper, .sent: HealthPalette.button
        case .waiting: HealthPalette.color(light: 0x0D5468, dark: 0xFFD061)
        case .stopped: HealthPalette.color(light: 0x0D5468, dark: 0xFF9C82)
        case .unset: HealthPalette.color(light: 0x5B7A80, dark: 0x8BA3A6)
        case .plus: HealthPalette.mint
        }
    }

    var ink: Color {
        switch self {
        case .paper: HealthPalette.ink
        case .sent, .waiting, .stopped, .unset: HealthPalette.fieldInk
        case .plus: .white
        }
    }

    var buttonBackground: Color {
        switch self {
        case .paper, .unset: HealthPalette.button
        case .sent, .waiting, .stopped, .plus: line
        }
    }

    var buttonText: Color {
        switch self {
        case .paper, .unset: HealthPalette.buttonText
        case .sent, .waiting, .stopped, .plus: background
        }
    }
}

private struct HealthFieldKey: EnvironmentKey {
    static let defaultValue = HealthField.paper
}

extension EnvironmentValues {
    /// The field that the surrounding view sits on. Buttons and lines take their color from it.
    var healthField: HealthField {
        get { self[HealthFieldKey.self] }
        set { self[HealthFieldKey.self] = newValue }
    }
}

extension Font {
    private static let headlineName = "RethinkSans-Bold"

    /// Headlines use the bundled Rethink Sans Bold. Every size scales with Dynamic Type.
    static let healthTitle = Font.custom(headlineName, size: 34, relativeTo: .largeTitle)
    static let healthPrice = Font.custom(headlineName, size: 30, relativeTo: .title)
    static let healthSection = Font.custom(headlineName, size: 20, relativeTo: .title3)
    static let healthStop = Font.custom(headlineName, size: 19, relativeTo: .headline)
}
