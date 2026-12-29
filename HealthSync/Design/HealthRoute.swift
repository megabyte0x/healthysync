import SwiftUI

/// What the stretch of line between two stops shows. Every state has its own shape.
enum RouteStretch: String, CaseIterable, Equatable {
    /// Unbroken, with the pulse from the app icon: records get through.
    case flowing
    /// Moving dots: records are going out now.
    case sending
    /// Beads on the line: records wait here.
    case waiting
    /// A gap with a cross: something stops the records here.
    case broken
    /// Dotted: this part isn't set up yet.
    case unset

    /// What VoiceOver says for the stretch.
    var spokenStatus: String {
        switch self {
        case .flowing: "Line unbroken"
        case .sending: "Sending"
        case .waiting: "Records waiting"
        case .broken: "Line broken here"
        case .unset: "Not set up yet"
        }
    }
}

/// The three stops: what leaves, how often, and where it goes.
struct RouteStop: Equatable {
    enum Position {
        case first
        case middle
        case last
    }

    let position: Position
    let label: String
    let title: String
    var detail: String?
    let isSet: Bool
}

enum RouteMetrics {
    static let columnWidth: CGFloat = 56
    static let lineWidth: CGFloat = 8
    static let markSize: CGFloat = 32
    static let stopHeightMin: CGFloat = 66
    static let stretchHeight: CGFloat = 60
}

struct RouteStopLabel: View {
    @Environment(\.healthField) private var field

    let stop: RouteStop

    var body: some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 1) {
                Text(stop.label)
                    .font(.footnote)
                    .opacity(0.86)
                Text(stop.title)
                    .font(.healthStop)
                if let detail = stop.detail {
                    Text(detail)
                        .font(.footnote)
                        .opacity(0.86)
                }
            }
            .multilineTextAlignment(.leading)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.vertical, 6)
            Spacer(minLength: 8)
            Image(systemName: "chevron.right")
                .font(.footnote.weight(.semibold))
                .opacity(0.7)
                .padding(.trailing, 8)
                .accessibilityHidden(true)
        }
        .padding(.leading, RouteMetrics.columnWidth + 8)
        .frame(minHeight: RouteMetrics.stopHeightMin)
        // The line takes the final height of the row, so it always meets the stretch below.
        .background(alignment: .leading) {
            mark
                .frame(width: RouteMetrics.columnWidth)
                .accessibilityHidden(true)
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }

    private var mark: some View {
        ZStack {
            if stop.isSet {
                VStack(spacing: 0) {
                    (stop.position == .first ? Color.clear : field.line)
                    (stop.position == .last ? Color.clear : field.line)
                }
                .frame(width: RouteMetrics.lineWidth)
            }
            RoundedRectangle(cornerRadius: stop.position == .last ? 11 : RouteMetrics.markSize / 2)
                .fill(field.background)
                .strokeBorder(
                    field.line,
                    style: StrokeStyle(
                        lineWidth: stop.isSet ? RouteMetrics.lineWidth : 4,
                        dash: stop.isSet ? [] : [7, 6]
                    )
                )
                .frame(width: RouteMetrics.markSize, height: RouteMetrics.markSize)
        }
    }
}

/// The line between two stops, with an optional note beside it.
struct RouteStretchView: View {
    @Environment(\.healthField) private var field

    let stretch: RouteStretch
    var note: String?

    var body: some View {
        Text(note ?? "")
            .font(.subheadline.weight(.semibold))
            .fixedSize(horizontal: false, vertical: true)
            .padding(.leading, RouteMetrics.columnWidth + 8)
            .frame(
                maxWidth: .infinity, minHeight: RouteMetrics.stretchHeight, alignment: .leading
            )
            .background(alignment: .leading) {
                line
                    .frame(width: RouteMetrics.columnWidth)
                    .accessibilityHidden(true)
            }
            // Without a note only the thin line would count, which is hard to find by touch.
            .contentShape([.interaction, .accessibility], Rectangle())
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(
                note.map { "\(stretch.spokenStatus). \($0)" } ?? stretch.spokenStatus
            )
    }

    @ViewBuilder
    private var line: some View {
        switch stretch {
        case .flowing:
            PulseLine().stroke(field.line, style: solidStyle)
        case .sending:
            MovingPulseLine(color: field.line)
        case .waiting:
            waitingLine
        case .broken:
            brokenLine
        case .unset:
            StraightLine()
                .stroke(
                    field.line,
                    style: StrokeStyle(lineWidth: 7, lineCap: .round, dash: [0.1, 14])
                )
                .padding(.vertical, 6)
        }
    }

    private var solidStyle: StrokeStyle {
        StrokeStyle(lineWidth: RouteMetrics.lineWidth, lineJoin: .round)
    }

    private var waitingLine: some View {
        ZStack {
            StraightLine().stroke(field.line, style: solidStyle)
            VStack(spacing: 2) {
                ForEach(0..<3, id: \.self) { _ in
                    Circle()
                        .fill(field.background)
                        .strokeBorder(field.line, lineWidth: 5)
                        .frame(width: 20, height: 20)
                }
            }
        }
    }

    private var brokenLine: some View {
        VStack(spacing: 0) {
            field.line.frame(width: RouteMetrics.lineWidth, height: 9)
            Spacer(minLength: 0)
            CrossMark()
                .stroke(HealthPalette.bad, style: StrokeStyle(lineWidth: 6, lineCap: .round))
                .frame(width: 16, height: 16)
            Spacer(minLength: 0)
            field.line.frame(width: RouteMetrics.lineWidth, height: 9)
        }
    }
}

private struct StraightLine: Shape {
    func path(in rect: CGRect) -> Path {
        Path { path in
            path.move(to: CGPoint(x: rect.midX, y: rect.minY))
            path.addLine(to: CGPoint(x: rect.midX, y: rect.maxY))
        }
    }
}

private struct CrossMark: Shape {
    func path(in rect: CGRect) -> Path {
        Path { path in
            path.move(to: CGPoint(x: rect.minX, y: rect.minY))
            path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
            path.move(to: CGPoint(x: rect.maxX, y: rect.minY))
            path.addLine(to: CGPoint(x: rect.minX, y: rect.maxY))
        }
    }
}

/// The straight line with one heartbeat in its middle.
struct PulseLine: Shape {
    /// The heartbeat, as offsets from the middle of the stretch.
    private static let beat: [CGPoint] = [
        CGPoint(x: 0, y: -16), CGPoint(x: -15, y: -9), CGPoint(x: 17, y: 4),
        CGPoint(x: -8, y: 12), CGPoint(x: 0, y: 17)
    ]

    func path(in rect: CGRect) -> Path {
        Path { path in
            path.move(to: CGPoint(x: rect.midX, y: rect.minY))
            for point in Self.beat {
                path.addLine(to: CGPoint(x: rect.midX + point.x, y: rect.midY + point.y))
            }
            path.addLine(to: CGPoint(x: rect.midX, y: rect.maxY))
        }
    }
}

/// The heartbeat line with dots that run along it. The dots stand still under Reduce Motion.
private struct MovingPulseLine: View {
    private static let dotSpacing: CGFloat = 18

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isMoving = false

    let color: Color

    var body: some View {
        ZStack {
            PulseLine()
                .stroke(
                    color.opacity(0.3),
                    style: StrokeStyle(lineWidth: RouteMetrics.lineWidth, lineJoin: .round)
                )
            PulseLine()
                .stroke(
                    color,
                    style: StrokeStyle(
                        lineWidth: 11, lineCap: .round, lineJoin: .round,
                        dash: [0.1, Self.dotSpacing],
                        dashPhase: isMoving ? -(Self.dotSpacing + 0.1) : 0
                    )
                )
        }
        .onAppear {
            guard !reduceMotion else { return }
            withAnimation(.linear(duration: 0.6).repeatForever(autoreverses: false)) {
                isMoving = true
            }
        }
    }
}

/// The three small stops at the top of the setup screens.
struct SetupProgress: View {
    enum Step: Int, CaseIterable {
        case whatLeaves
        case howOften
        case whereItGoes

        var title: String {
            switch self {
            case .whatLeaves: "What leaves"
            case .howOften: "How often"
            case .whereItGoes: "Where it goes"
            }
        }
    }

    @Environment(\.healthField) private var field

    let current: Step
    let done: Set<Step>

    var body: some View {
        HStack(alignment: .top, spacing: 0) {
            ForEach(Step.allCases, id: \.self) { step in
                VStack(spacing: 6) {
                    mark(step)
                    Text(step.title)
                        .font(.footnote.weight(.semibold))
                        .multilineTextAlignment(.center)
                }
                .opacity(step == current || done.contains(step) ? 1 : 0.75)
                .frame(maxWidth: .infinity)
            }
        }
        .padding(.horizontal, 12)
        .padding(.bottom, 12)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(spokenProgress)
    }

    private func mark(_ step: Step) -> some View {
        let shape = RoundedRectangle(cornerRadius: step == .whereItGoes ? 7 : 11)
        return ZStack {
            HStack(spacing: 0) {
                connector(before: step)
                connector(before: Step(rawValue: step.rawValue + 1))
            }
            if step == current {
                shape.fill(field.line).frame(width: 22, height: 22)
                shape.stroke(field.line, lineWidth: 2).frame(width: 30, height: 30)
            } else {
                shape
                    .fill(field.background)
                    .strokeBorder(field.line, style: StrokeStyle(
                        lineWidth: done.contains(step) ? 6 : 3,
                        dash: done.contains(step) ? [] : [5, 4]
                    ))
                    .frame(width: 22, height: 22)
            }
        }
        .frame(height: 32)
    }

    /// Half of the line between `step` and the stop before it, or nothing at either end.
    @ViewBuilder
    private func connector(before step: Step?) -> some View {
        if let step, step.rawValue > 0 {
            Rectangle().fill(field.line.opacity(0.45)).frame(height: 6)
        } else {
            Color.clear.frame(height: 6)
        }
    }

    private var spokenProgress: String {
        let finished = Step.allCases.filter(done.contains).map(\.title)
        let start = "Setup, now: \(current.title)."
        guard !finished.isEmpty else { return start }
        return start + " Done: \(finished.joined(separator: ", "))."
    }
}
