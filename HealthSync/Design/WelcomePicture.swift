import SwiftUI

/// The heart from the app icon, whose pulse runs out of it and down into a storage box.
/// The picture is drawn on a 390 by 330 canvas and scaled to the width it gets.
struct WelcomePicture: View {
    private static let canvasSize = CGSize(width: 390, height: 330)

    @Environment(\.healthField) private var field

    var body: some View {
        Canvas { context, size in
            let scale = size.width / Self.canvasSize.width
            context.scaleBy(x: scale, y: scale)
            draw(in: context)
        }
        .aspectRatio(Self.canvasSize, contentMode: .fit)
        .accessibilityElement()
        .accessibilityAddTraits(.isImage)
        .accessibilityLabel(
            "A heart with a pulse line that runs out of it and down into a storage box"
        )
    }

    private func draw(in context: GraphicsContext) {
        let line = GraphicsContext.Shading.color(field.line)
        let background = GraphicsContext.Shading.color(field.background)
        let thick = StrokeStyle(lineWidth: 15, lineJoin: .round)
        context.fill(Self.heart, with: line)
        context.stroke(Self.pulse, with: background, style: thick)
        // The pulse changes color where it leaves the heart.
        context.fill(Self.crossing, with: line)
        context.stroke(Self.way, with: line, style: thick)
        context.fill(
            Path(roundedRect: CGRect(x: 286, y: 252, width: 80, height: 58), cornerRadius: 15),
            with: line
        )
        context.stroke(
            Self.boxDetail, with: background, style: StrokeStyle(lineWidth: 8, lineCap: .round)
        )
    }

    private static let heart: Path = {
        let path = Path { path in
            path.move(to: CGPoint(x: 512, y: 873))
            curve(&path, 485, 840, 120, 539, 128, 366)
            curve(&path, 134, 241, 245, 175, 363, 201)
            curve(&path, 430, 216, 485, 263, 512, 323)
            curve(&path, 539, 263, 594, 216, 661, 201)
            curve(&path, 779, 175, 890, 241, 896, 366)
            curve(&path, 904, 539, 539, 840, 512, 873)
            path.closeSubpath()
        }
        return path.applying(CGAffineTransform(translationX: 4, y: -8).scaledBy(x: 0.29, y: 0.29))
    }()

    private static let pulse = Path { path in
        path.move(to: CGPoint(x: 30, y: 151))
        path.addLine(to: CGPoint(x: 102, y: 151))
        path.addLine(to: CGPoint(x: 121, y: 98))
        path.addQuadCurve(to: CGPoint(x: 133, y: 98), control: CGPoint(x: 127, y: 86))
        path.addLine(to: CGPoint(x: 154, y: 196))
        path.addQuadCurve(to: CGPoint(x: 167, y: 196), control: CGPoint(x: 160, y: 212))
        path.addLine(to: CGPoint(x: 185, y: 151))
        path.addLine(to: CGPoint(x: 250, y: 151))
    }

    private static let crossing = Path { path in
        path.move(to: CGPoint(x: 247, y: 143.5))
        path.addLine(to: CGPoint(x: 237, y: 158.5))
        path.addLine(to: CGPoint(x: 262, y: 158.5))
        path.addLine(to: CGPoint(x: 262, y: 143.5))
        path.closeSubpath()
    }

    private static let way = Path { path in
        path.move(to: CGPoint(x: 260, y: 151))
        path.addLine(to: CGPoint(x: 296, y: 151))
        path.addQuadCurve(to: CGPoint(x: 326, y: 181), control: CGPoint(x: 326, y: 151))
        path.addLine(to: CGPoint(x: 326, y: 262))
    }

    private static let boxDetail = Path { path in
        path.move(to: CGPoint(x: 303, y: 281))
        path.addLine(to: CGPoint(x: 329, y: 281))
        path.move(to: CGPoint(x: 349, y: 281))
        path.addLine(to: CGPoint(x: 349.1, y: 281))
    }

    /// Adds one cubic curve from the six numbers of an SVG `C` command.
    private static func curve(
        _ path: inout Path, _ x1: CGFloat, _ y1: CGFloat, _ x2: CGFloat, _ y2: CGFloat,
        _ x: CGFloat, _ y: CGFloat
    ) {
        path.addCurve(
            to: CGPoint(x: x, y: y),
            control1: CGPoint(x: x1, y: y1), control2: CGPoint(x: x2, y: y2)
        )
    }
}
