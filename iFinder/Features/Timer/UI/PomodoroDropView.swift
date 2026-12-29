import SwiftUI

/// One short, non-repeating drop from the underside of the existing notch panel.
struct PomodoroDropView: View {
    let cue: PomodoroCue
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage("iFinder.motionDetail") private var motion = "balanced"

    var body: some View {
        Group {
            if reduceMotion || motion == "minimal" {
                drop(at: 1)
            } else {
                KeyframeAnimator(initialValue: CGFloat.zero, repeating: false) { progress in
                    drop(at: progress)
                } keyframes: { _ in
                    LinearKeyframe(1, duration: motion == "playful" ? 0.82 : 0.63)
                }
            }
        }
        .frame(height: TimerNotchGeometry.cueHeight)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(cue.title)
        .onAppear { AccessibilityNotification.Announcement(cue.title).post() }
    }

    private func drop(at progress: CGFloat) -> some View {
        let fall = min(1, progress / 0.5)
        let spread = min(1, max(0, (progress - 0.38) / 0.48))
        let spring = motion == "playful" ? sin(spread * .pi * 1.75) * (1 - spread) * 0.15 : 0
        let center = fall * fall * 26
        let width = 23 + (spread * (2 - spread) - spring) * 209
        let tint: Color = cue.isBreak ? .mint : .orange
        return ZStack(alignment: .top) {
            if fall < 1 {
                DropNeck(amount: fall)
                    .fill(.black)
                    .frame(width: 58, height: center + 3)
            }
            Capsule()
                .fill(.black)
                .overlay {
                    Capsule().strokeBorder(tint.opacity(0.38 * spread), lineWidth: 1)
                }
                .frame(width: width, height: 23 + spread * 16)
                .overlay {
                    HStack(spacing: 8) {
                        Image(systemName: cue.isBreak ? "cup.and.saucer.fill" : "flame.fill")
                            .foregroundStyle(tint)
                        Text(verbatim: cue.title)
                            .foregroundStyle(.white)
                            .lineLimit(1)
                            .minimumScaleFactor(0.75)
                    }
                    .font(.system(size: 14, weight: .semibold, design: .rounded))
                    .padding(.horizontal, 10)
                    .opacity(max(0, (spread - 0.6) / 0.4))
                }
                .offset(y: center - (23 + spread * 16) / 2)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }

    private struct DropNeck: Shape {
        let amount: CGFloat

        func path(in rect: CGRect) -> Path {
            let middle = rect.midX
            let neck = 10 * (1 - amount)
            var path = Path()
            path.move(to: CGPoint(x: 0, y: -1))
            path.addCurve(
                to: CGPoint(x: middle - neck, y: rect.height),
                control1: CGPoint(x: middle - neck, y: -1),
                control2: CGPoint(x: middle - neck, y: rect.midY))
            path.addLine(to: CGPoint(x: middle + neck, y: rect.height))
            path.addCurve(
                to: CGPoint(x: rect.width, y: -1),
                control1: CGPoint(x: middle + neck, y: rect.midY),
                control2: CGPoint(x: middle + neck, y: -1))
            path.closeSubpath()
            return path
        }
    }
}
