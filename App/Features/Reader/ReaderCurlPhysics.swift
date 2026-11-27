import Foundation

// The paper model behind the reader's page turn: how a leaf bends, and how it falls.
//
// Adapted from Sheafs' `PageCurl` and `FlipSpring`
// (Sheafs/Reader/PageFlip/PageFlipPhysics.swift, commit 9f7961aae5b0803256772d030a1934d96ecfd77a,
// https://github.com/kad-air/sheafs), reworked into pure, directly testable values for the
// Metal renderer in ReaderCurlAnimation.swift. The bending model, the two-phase solve and the
// travelling radius are Sheafs' own derivation, kept intact.
//
// MIT License
//
// Copyright (c) 2026 Sheafs contributors
// Copyright (c) 2026 Legado iOS contributors
//
// Permission is hereby granted, free of charge, to any person obtaining a copy
// of this software and associated documentation files (the "Software"), to deal
// in the Software without restriction, including without limitation the rights
// to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
// copies of the Software, and to permit persons to whom the Software is
// furnished to do so, subject to the following conditions:
//
// The above copyright notice and this permission notice shall be included in all
// copies or substantial portions of the Software.
//
// THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
// IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
// FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
// AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
// LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
// OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
// SOFTWARE.

/// The shape of one leaf of paper being turned, in the sheet's own coordinates: the leaf is a
/// strip of width `width` hinged at x = 0 (the spine) with its free edge at x = `width` when it
/// lies flat. Pulling the free edge toward the spine does not fold the paper, it bends it: the
/// sheet lies flat from the hinge to `flat`, wraps around a cylinder of radius `radius` whose
/// axis is parallel to the spine, and whatever is left after half a turn lies flat again on top,
/// heading back toward the spine. Paper does not stretch, so the length of that path is always
/// `width`; that is the whole model, and what makes the free edge, the bulge and the part already
/// turned over move the way a real page does.
///
/// The turn has two phases. While the fall carries the free edge across, the bend keeps its
/// radius and travels toward the spine (`flat` shrinks to 0). Once the bend has reached the spine
/// the leaf is past vertical and falls: the radius shrinks to nothing and the leaf lands flat on
/// the other side.
struct ReaderCurlShape: Equatable, Sendable {
    var width: Double
    /// The sheet lies flat on its original side from the hinge to here.
    var flat: Double
    var radius: Double

    /// The radius the bend settles to while travelling, as a fraction of the leaf's width; the
    /// bend is gentler (1.5×) while the edge has only just lifted, like a page that is not yet
    /// committed to turning.
    static let restRadiusFraction = 0.17

    /// The radius of the bend for a turn `amount` of the way through, before the fall.
    static func travellingRadius(width: Double, amount: Double) -> Double {
        let rest = min(width * restRadiusFraction, width / 4)
        let lift = 1 - smoothstep(0, 0.3, amount)
        return rest * (1 + 0.5 * lift)
    }

    /// Where the free edge is, in sheet coordinates (`width` flat, `-width` fully turned).
    var edge: Double { point(at: width).x }

    /// The deformed position of the point `s` along the sheet from the hinge (x across the page,
    /// z up off it).
    func point(at s: Double) -> (x: Double, z: Double) {
        guard s.isFinite, width.isFinite else { return (0, 0) }
        if s <= flat || radius <= 0 {
            return s <= flat ? (s, 0) : (flat - (s - flat), 0)
        }
        let theta = (s - flat) / radius
        if theta <= .pi {
            return (flat + radius * sin(theta), radius * (1 - cos(theta)))
        }
        return (flat - (s - flat - .pi * radius), 2 * radius)
    }

    /// The free edge for a sheet flat to `flat` with a bend of `radius`.
    static func edge(width: Double, flat: Double, radius: Double) -> Double {
        ReaderCurlShape(width: width, flat: flat, radius: radius).edge
    }

    /// The curl for a turn `amount` (0 flat, 1 turned over) of the way through: the free edge
    /// moves at a steady pace from `width` to `-width`, and the bend follows from the paper's
    /// length. The shape is continuous in `amount`, including across the two phases.
    static func solve(amount rawAmount: Double, width: Double) -> ReaderCurlShape {
        guard width.isFinite, width > 0 else { return ReaderCurlShape(width: 0, flat: 0, radius: 0) }
        let amount = min(1, max(0, rawAmount.isFinite ? rawAmount : 0))
        let target = width - 2 * width * amount
        let radius = travellingRadius(width: width, amount: amount)
        // Phase 1: with the bend at the spine the edge is at πR − W; until the target gets there
        // the bend keeps its radius and we solve for where the sheet leaves the surface.
        if target >= .pi * radius - width {
            if amount <= 0 { return ReaderCurlShape(width: width, flat: width, radius: radius) }
            var low = 0.0, high = width
            for _ in 0 ..< 48 {
                let mid = (low + high) / 2
                if edge(width: width, flat: mid, radius: radius) < target { low = mid } else { high = mid }
            }
            return ReaderCurlShape(width: width, flat: (low + high) / 2, radius: radius)
        }
        // Phase 2: the leaf is past vertical and falls, the bend at the spine shrinking away.
        return ReaderCurlShape(width: width, flat: 0, radius: max(0, (target + width) / .pi))
    }

    /// How far the curl's axis may tilt from the spine's direction, in radians, when the leaf
    /// is held `grab` of the way down its height (0 top, 1 bottom): a corner leads the turn, as
    /// when you pull a page by its corner. The tilt fades as the turn proceeds and is capped so
    /// the axis never crosses the hinge within the page (a bound edge cannot lift).
    func tilt(amount: Double, grab: Double, height: Double) -> Double {
        Self.tilt(amount: amount, grab: grab, flat: flat, height: height)
    }

    static func tilt(amount: Double, grab: Double, flat: Double, height: Double) -> Double {
        let lead = min(1, max(-1, (grab - 0.5) * 2))
        let wanted = 0.22 * lead * (1 - min(1, max(0, amount)))
        let farthest = max(grab, 1 - grab) * height
        guard farthest > 0, flat > 0 else { return 0 }
        let cap = atan(flat / farthest)
        return min(cap, max(-cap, wanted))
    }

    static func smoothstep(_ edge0: Double, _ edge1: Double, _ x: Double) -> Double {
        guard edge0 != edge1 else { return x < edge0 ? 0 : 1 }
        let t = min(1, max(0, (x - edge0) / (edge1 - edge0)))
        return t * t * (3 - 2 * t)
    }
}

/// A critically damped spring on one value: the released leaf falls toward its resting state
/// with whatever velocity it was let go with, slowing into the landing without bouncing (paper
/// settling onto paper does not bounce). Stepped in closed form, so the frame rate does not
/// change the motion and a dropped frame cannot explode it.
struct ReaderCurlSpring: Equatable, Sendable {
    var value: Double
    var velocity: Double
    var target: Double
    /// Stiffness; the spring settles in roughly 7.6 / omega seconds.
    var omega: Double = 24

    init(value: Double = 0, velocity: Double = 0, target: Double = 1, omega: Double = 24) {
        self.value = value
        self.velocity = velocity
        self.target = target
        self.omega = omega
    }

    mutating func step(_ dt: Double) {
        guard dt.isFinite, dt > 0, omega > 0, value.isFinite, velocity.isFinite else { return }
        let x0 = value - target
        let k = velocity + omega * x0
        let decay = exp(-omega * dt)
        value = target + (x0 + k * dt) * decay
        velocity = (velocity - omega * k * dt) * decay
    }

    /// Under two thousandths of the travel — a couple of points on a page — so the
    /// uncovering has finished by the time it is invisible.
    var isSettled: Bool { abs(value - target) < 0.0015 && abs(velocity) < 0.02 }
}

// MARK: - The finger

/// What a drag does to the leaf, as arithmetic: how far it has carried the free edge, how fast it
/// is going, and whether letting go lands the page. Pure, so the gesture can be tested without a
/// surface, a renderer or a finger.
///
/// The finger carries the free edge across two leaf widths, so a drag of one width has the leaf
/// half turned; that is why `amount` is already normalized and no depth is kept anywhere.
enum ReaderCurlGesture {
    /// The amount the leaf has turned — 0 resting on its page, 1 landed on the other side — after
    /// the finger has travelled `fingerTravel` points, for a leaf that starts on the right.
    static func amount(fingerTravel: CGFloat, width: CGFloat, flip: CGFloat) -> CGFloat {
        amount(fingerTravel: fingerTravel, width: width, flip: flip, reversed: false)
    }

    /// The same for a leaf that starts turned, the previous page on a single display, which runs
    /// from 1 back to 0 as the finger travels on.
    static func amount(fingerTravel: CGFloat, width: CGFloat, flip: CGFloat,
                       reversed: Bool) -> CGFloat {
        guard width > 0, width.isFinite, fingerTravel.isFinite, flip.isFinite else { return 0 }
        let rest = reversed ? -width : width
        let edge = rest + flip * fingerTravel
        return min(max((width - edge) / (2 * width), 0), 1)
    }

    /// How fast the amount is changing, per second, from the finger's horizontal speed.
    static func rate(velocityX: CGFloat, width: CGFloat, flip: CGFloat) -> CGFloat {
        guard width > 0, width.isFinite, velocityX.isFinite, flip.isFinite else { return 0 }
        return -flip * velocityX / (2 * width)
    }

    /// Whether letting go at `amount`, moving at `rate`, puts the leaf on the other page: the rate
    /// is projected a fifth of a second ahead and compared with the middle of the turn, given a
    /// little either way so that a short flick still commits.
    static func lands(amount: CGFloat, rate: CGFloat, reversed: Bool) -> Bool {
        guard amount.isFinite, rate.isFinite else { return false }
        let projected = amount + rate * 0.22
        return reversed ? projected <= 0.72 : projected >= 0.28
    }

    /// Whether a drag is the reader turning the page at all: it must have moved, and sideways more
    /// than up, so scrolling the text never starts a turn.
    static func accepts(translation: CGSize) -> Bool {
        let dx = translation.width
        let dy = translation.height
        guard dx.isFinite, dy.isFinite else { return false }
        guard dx != 0 || dy != 0 else { return false }
        return abs(dx) * 2 >= abs(dy)
    }
}
