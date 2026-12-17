import SwiftUI

/// A sideways car that bobs gently up and down while driving.
struct DrivingCar: View {
    let moving: Bool

    var body: some View {
        TimelineView(.animation(paused: !moving)) { context in
            let t = context.date.timeIntervalSinceReferenceDate
            Image(systemName: Symbol.carSide)
                .offset(y: moving ? CGFloat(sin(t * 2 * .pi * 1.6)) * 1.6 : 0)
        }
    }
}

/// A little person walking: legs and arms swing, the body rises a touch with each step.
struct WalkingFigure: View {
    let moving: Bool

    var body: some View {
        TimelineView(.animation(paused: !moving)) { context in
            let t = context.date.timeIntervalSinceReferenceDate
            let phase = moving ? sin(t * 2 * .pi * 1.3) : 0.35
            Canvas { g, size in
                let s = min(size.width, size.height)
                let cx = size.width / 2
                let line = s * 0.11
                let head = CGPoint(x: cx + s * 0.05, y: s * 0.13)
                let shoulder = CGPoint(x: cx + s * 0.03, y: s * 0.31)
                let hip = CGPoint(x: cx - s * 0.01, y: s * 0.56)
                let swing = 0.5 * phase

                func step(_ from: CGPoint, _ length: Double, _ angle: Double) -> CGPoint {
                    // angle from straight down, positive = forward (to the right)
                    CGPoint(x: from.x + sin(angle) * length, y: from.y + cos(angle) * length)
                }
                func leg(_ a: Double) -> Path {
                    var p = Path()
                    let knee = step(hip, s * 0.22, a)
                    // The leg behind bends at the knee.
                    let shin = a < 0 ? a - 0.6 * (-a) : a * 0.4
                    p.move(to: hip); p.addLine(to: knee); p.addLine(to: step(knee, s * 0.22, shin))
                    return p
                }
                func arm(_ a: Double) -> Path {
                    var p = Path()
                    let elbow = step(shoulder, s * 0.15, a)
                    p.move(to: shoulder); p.addLine(to: elbow); p.addLine(to: step(elbow, s * 0.14, a + 0.5))
                    return p
                }
                let style = StrokeStyle(lineWidth: line, lineCap: .round, lineJoin: .round)
                var torso = Path()
                torso.move(to: shoulder); torso.addLine(to: hip)
                g.stroke(leg(-swing), with: .foreground, style: style)
                g.stroke(arm(swing * 0.9), with: .foreground, style: style)
                g.stroke(torso, with: .foreground, style: style)
                g.stroke(leg(swing), with: .foreground, style: style)
                g.stroke(arm(-swing * 0.9), with: .foreground, style: style)
                let r = s * 0.11
                g.fill(Path(ellipseIn: CGRect(x: head.x - r, y: head.y - r, width: r * 2, height: r * 2)), with: .foreground)
            }
            .offset(y: moving ? -CGFloat(abs(phase)) * 1.2 : 0)
        }
        .frame(width: 22, height: 22)
    }
}

/// A traffic light: a dark housing with red, amber and green lamps.
/// `lit` picks the bright lamp (0 red, 1 amber, 2 green); nil lights all three.
struct TrafficLightIcon: View {
    var lit: Int? = nil
    var housing: Color = .primary

    var body: some View {
        GeometryReader { g in
            let h = g.size.height
            let w = h * 0.46
            let lamp = w * 0.62
            ZStack {
                RoundedRectangle(cornerRadius: w * 0.38, style: .continuous).fill(housing)
                VStack(spacing: (h - lamp * 3) / 4) {
                    ForEach(0..<3) { i in
                        Circle()
                            .fill([Color.red, Color.orange, Color.green][i])
                            .opacity(lit == nil || lit == i ? 1 : 0.25)
                            .frame(width: lamp, height: lamp)
                    }
                }
            }
            .frame(width: w, height: h)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}
