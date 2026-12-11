import XCTest
@testable import Parla

final class ParlaSphereTests: XCTestCase {
    /// First frame of website/assets/parla-sphere-2d.svg, back to front (the rim pill at x -235 has rx 0 and is dropped).
    func testIconPoseMatchesTheSVGFirstFrame() {
        let expected: [(x: Double, rx: Double, ry: Double)] = [
            (-203.52, 38.20, 165.12), (-117.50, 51.48, 222.53), (0, 62, 268), (117.50, 51.48, 222.53), (203.52, 38.20, 165.12),
        ]
        let pills = ParlaSphereGeometry.pills(angle: 0, minimumRadius: 0.3 / (34.0 / ParlaSphereGeometry.side))
        XCTAssertEqual(pills.count, expected.count)
        XCTAssertEqual(pills.last, ParlaSphereGeometry.pill(longitude: 0)) // centre drawn last
        for (pill, want) in zip(pills.sorted { $0.x < $1.x }, expected) {
            XCTAssertEqual(pill.x, want.x, accuracy: 0.01); XCTAssertEqual(pill.rx, want.rx, accuracy: 0.01)
            XCTAssertEqual(pill.ry, want.ry, accuracy: 0.01)
        }
    }

    /// One 30° step later every pill sits in its neighbour's place (the SVG's 2 s loop).
    func testAThirtyDegreeStepRepeatsThePose() {
        func xs(_ angle: Double) -> [Double] {
            ParlaSphereGeometry.pills(angle: angle, minimumRadius: 0.3).map { ($0.x * 100).rounded() }.sorted()
        }
        XCTAssertEqual(xs(.pi / 6), xs(0))
    }

    /// Levels stretch heights only: the centre by its own level, a 30° pill by the middle one.
    func testLevelsStretchPillHeights() {
        let pills = ParlaSphereGeometry.pills(angle: 0, levels: [1, 0.5, 0], minimumRadius: 0.3).sorted { $0.x < $1.x }
        let rest = ParlaSphereGeometry.pills(angle: 0, minimumRadius: 0.3).sorted { $0.x < $1.x }
        XCTAssertEqual(pills.map(\.x), rest.map(\.x)); XCTAssertEqual(pills.map(\.rx), rest.map(\.rx))
        XCTAssertEqual(pills[2].ry, 268 * 1.2, accuracy: 1e-9)
        XCTAssertEqual(pills[3].ry, rest[3].ry * 1.1, accuracy: 1e-9)
        XCTAssertEqual(pills[4].ry, rest[4].ry, accuracy: 1e-9)
    }

    func testRecorderRMSMapsToAClampedLevel() {
        XCTAssertEqual(ParlaSphereMotion.level(rms: 0), 0)
        XCTAssertEqual(ParlaSphereMotion.level(rms: 0.0625), 0.5)
        XCTAssertEqual(ParlaSphereMotion.level(rms: 2), 1)
        XCTAssertEqual(ParlaSphereMotion.level(rms: -1), 0)
        XCTAssertEqual(ParlaSphereMotion.level(rms: .nan), 0)
    }

    /// Quiet drifts at 0.12 rad/s; speech ripples centre → outer and spins faster, then coasts back.
    func testMotionRespondsToLevelAndSettles() {
        var quiet = ParlaSphereMotion()
        quiet.step(dt: 1, target: 0)
        XCTAssertEqual(quiet.angle, 0.12, accuracy: 1e-9)

        var loud = ParlaSphereMotion()
        loud.step(dt: 0.05, target: 1)
        XCTAssertGreaterThan(loud.levels[0], loud.levels[1]); XCTAssertGreaterThan(loud.levels[1], loud.levels[2])
        for _ in 0..<40 { loud.step(dt: 0.05, target: 1) }
        XCTAssertEqual(loud.levels[2], 1, accuracy: 0.01)
        XCTAssertGreaterThan(loud.speed, 1.5)
        for _ in 0..<200 { loud.step(dt: 0.05, target: 0) }
        XCTAssertEqual(loud.speed, 0.12, accuracy: 0.01)
    }
}
