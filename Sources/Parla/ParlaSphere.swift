import SwiftUI

/// Parla's voice sphere (website/assets/parla-sphere.js, the flat non-`shaded` version): the icon's pills on the
/// equator of a ball turning about its vertical axis, 30° apart, drawn back to front with a gap cut around each.
/// Geometry is the same as Witty's ParlaSphere.swift; this copy adds the JS's level response.
enum ParlaSphereGeometry {
    struct Pill: Equatable { let x, rx, ry: Double }
    /// Drawing space is 690 units square, centred on the origin; the gap is 7 units wide.
    static let side = 690.0, gap = 7.0

    /// ParlaSphere.pill(): fitted so the pills at 0°, 30° and 60° are 1, .83 and .62 of the centre one.
    static func pill(longitude: Double) -> Pill {
        let scale = 1 - 0.59 * pow(1 - cos(longitude), 0.62)
        let rim = max(0, min(1, (.pi / 2 - abs(longitude)) / 0.42))
        return Pill(x: 235 * sin(longitude), rx: 62 * scale * rim, ry: 268 * scale * (0.6 + 0.4 * rim))
    }

    /// Visible pills at `angle` (0 is the icon pose), farthest first. `minimumRadius` drops slivers at the rim.
    /// `levels` (centre, middle pair, outer pair) stretch each pill's height by up to 20%, interpolated by longitude.
    static func pills(angle: Double, levels: [Double] = [0, 0, 0], minimumRadius: Double = 0) -> [Pill] {
        let spacing = Double.pi / 6
        return (0..<12).compactMap { index -> (pill: Pill, depth: Double)? in
            var longitude = (angle + Double(index) * spacing + .pi).truncatingRemainder(dividingBy: 2 * .pi)
            if longitude < 0 { longitude += 2 * .pi }
            longitude -= .pi
            guard abs(longitude) < .pi / 2 else { return nil }
            let base = pill(longitude: longitude)
            guard base.rx >= minimumRadius else { return nil }
            let d = min(2, abs(longitude) / spacing)
            let level = d < 1 ? levels[0] + (levels[1] - levels[0]) * d : levels[1] + (levels[2] - levels[1]) * (d - 1)
            return (Pill(x: base.x, rx: base.rx, ry: base.ry * (1 + 0.2 * level)), abs(longitude))
        }
        .sorted { $0.depth > $1.depth }.map(\.pill)
    }
}

/// The JS's #tick: the centre level answers the voice first and the two pairs follow in a short ripple; the spin
/// drifts when quiet and speeds up while speaking (faster on the way up, a coast on the way down).
struct ParlaSphereMotion {
    var levels = [0.0, 0.0, 0.0]
    var speed = 0.12 // rad/s
    var angle = 0.0  // 0 is the icon pose

    /// Normalised 0…1 level from a recorder RMS, scaled like the old HUD waveform's bars (×8).
    static func level(rms: Float) -> Double { rms.isFinite ? Double(max(0, min(1, rms * 8))) : 0 }

    mutating func step(dt: Double, target: Double) {
        guard dt > 0 else { return }
        for i in levels.indices {
            let goal = i == 0 ? target : levels[i - 1]
            let tau = i > 0 ? 0.065 : (goal > levels[i] ? 0.052 : 0.21)
            levels[i] += (goal - levels[i]) * (1 - exp(-dt / tau))
        }
        let goal = 0.12 + 1.5 * levels[0]
        speed += (goal - speed) * (1 - exp(-dt / (goal > speed ? 0.25 : 0.8)))
        angle += dt * speed
    }
}

/// Holds the motion and the latest level; the timeline reads it each frame, so pushing a level costs no SwiftUI update.
// ponytail: main-thread only by contract, like HUD, which is not actor-isolated.
final class ParlaSphereModel: @unchecked Sendable {
    var level = 0.0
    fileprivate var motion = ParlaSphereMotion()
    fileprivate var last: Date?
}

/// Pills on a transparent square; each gap is cut out, so it shows whatever is behind (the HUD's background).
/// TimelineView stops when the view leaves the hierarchy (callers detach it when not dictating), and is paused for
/// Reduce Motion, which keeps the static icon pose like the JS.
@MainActor struct ParlaSphereView: View {
    var size: CGFloat = 34
    var color: Color = .white
    /// Pass one to push levels (the HUD); otherwise the view keeps its own, so a parent redraw doesn't restart it.
    var external: ParlaSphereModel?
    @State private var own = ParlaSphereModel()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private var model: ParlaSphereModel { external ?? own }

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30, paused: reduceMotion)) { timeline in
            let (angle, levels) = advance(to: timeline.date)
            Canvas { context, canvas in
                let unit = canvas.width / ParlaSphereGeometry.side
                let mid = CGPoint(x: canvas.width / 2, y: canvas.height / 2)
                func ellipse(_ pill: ParlaSphereGeometry.Pill, grow: Double) -> Path {
                    let rx = (pill.rx + grow) * unit, ry = (pill.ry + grow) * unit
                    return Path(ellipseIn: CGRect(x: mid.x + pill.x * unit - rx, y: mid.y - ry, width: 2 * rx, height: 2 * ry))
                }
                for pill in ParlaSphereGeometry.pills(angle: angle, levels: levels, minimumRadius: 0.3 / unit) {
                    context.blendMode = .destinationOut
                    context.fill(ellipse(pill, grow: ParlaSphereGeometry.gap), with: .color(.black))
                    context.blendMode = .normal
                    context.fill(ellipse(pill, grow: 0), with: .color(color))
                }
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }

    private func advance(to date: Date) -> (Double, [Double]) {
        if reduceMotion { model.last = nil; return (0, [0, 0, 0]) }
        let dt = model.last.map { min(0.08, date.timeIntervalSince($0)) } ?? 0
        model.last = date
        model.motion.step(dt: dt, target: model.level)
        return (model.motion.angle, model.motion.levels)
    }
}
