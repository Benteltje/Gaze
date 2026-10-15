import SwiftUI

/// The panel's outline: rounded at the bottom, and joined to the housing at the top.
///
/// Two ways of doing that join, because there are two things that need one.
///
///   - **`.outward`** is the panel that hangs below the housing, and it is the one that
///     matters. Its top edge is held at the *cutout's own width*, straight down as far as
///     the bottom of the housing, and only then opens outward on a shoulder into a body
///     that is a good third wider than the cutout. That is the whole reason it can be
///     wider at all: the part sitting behind the housing is never wider than the housing,
///     so the extra width only ever appears below it. A rectangle that was simply wider
///     would put wings of black either side of the camera the moment it was drawn.
///
///   - **`.inward`** is the older flare, and it is the right one for the ear flank. There
///     the top edge is the widest thing on screen — it runs to the screen edge across the
///     menu bar — and the walls tuck in beneath it.
///
/// What makes a panel read as the notch *growing* rather than as a box stuck underneath it
/// is that there is no corner anywhere at the join: the side wall bends into the shoulder
/// and keeps going. Both flares are drawn as curves tangent to a vertical wall at each end
/// for exactly that reason, and the bottom reuses `UnevenRoundedRectangle`'s own path so
/// the corners there stay Apple's continuous curvature rather than becoming circular arcs.
///
/// The idea that the flare is what makes a notch panel look attached come from reading
/// Glance (MIT, © 2026 Jonathan Zhou) — <https://github.com/jonnyoo/glance>. Its
/// `NotchShape` lifts the real continuous control points out of a rendered
/// `UnevenRoundedRectangle`; this composes primitives instead, which keeps Apple's
/// curvature without the path surgery. See NOTICE.
struct NotchPanelShape: Shape {

	/// Which way the top turns: opening outward below the housing, or inward from the
	/// screen edge above it.
	enum Flare { case inward, outward }

	var flare: Flare = .inward

	/// How far the flare runs horizontally, each side.
	///
	/// For `.outward` that is also exactly how much wider the body is than its own top
	/// edge, which is what holds the top band to the cutout's width.
	var topRadius: CGFloat
	/// Vertical run of an `.outward` flare. A quarter turn is as tall as it is wide; the
	/// shoulder this panel wants is steeper than that, which reads as a shoulder rather
	/// than a funnel, so it is stated separately. Ignored for `.inward`.
	var flareHeight: CGFloat = 0
	/// Straight section above an `.outward` flare — the height of the housing, so the
	/// band is exactly what the physical cutout covers. Ignored for `.inward`.
	var topBand: CGFloat = 0
	/// The ordinary inward rounding at the bottom two corners.
	var bottomRadius: CGFloat

	/// Animatable, so growing and retracting interpolates the outline rather than swapping
	/// between two of them. Without this the panel would pop between shapes whenever the
	/// radius changes with height.
	///
	/// `flare` and `topBand` are not: both are fixed by the screen and by the style, and
	/// neither changes while a panel is on screen.
	var animatableData: AnimatablePair<CGFloat, AnimatablePair<CGFloat, CGFloat>> {
		get { AnimatablePair(topRadius, AnimatablePair(flareHeight, bottomRadius)) }
		set {
			topRadius = newValue.first
			flareHeight = newValue.second.first
			bottomRadius = newValue.second.second
		}
	}

	func path(in rect: CGRect) -> Path {
		switch flare {
		case .inward: return inwardPath(in: rect)
		case .outward: return outwardPath(in: rect)
		}
	}

	// MARK: - Outward (the panel hanging below the housing)

	/// A rounded-bottom rectangle at the *body's* width, with the two top corners punched
	/// back out of it.
	///
	/// The shoulders used to be filled wedges laid against a narrower body. Every join
	/// between those pieces was two antialiased edges on the same coordinate — a faint seam
	/// running down each side of the panel — and the bottom rounding belonged to whichever
	/// piece owned it, so the panel was square-cornered for the whole first stretch of its
	/// travel while it was still inside the flare. One rectangle and two holes has neither
	/// problem: the bottom is Apple's geometry in every frame, and the only edges in the
	/// result are the outline's own.
	///
	/// Winding is the whole mechanism. The rectangle is added in the ordinary direction and
	/// each hole in the opposite one, so under the non-zero rule the holes take their area
	/// straight back out again.
	private func outwardPath(in rect: CGRect) -> Path {
		// Clamped, because every one of these is driven by the panel's height and the panel
		// starts at nothing. Unclamped, a height smaller than the band produces a
		// self-crossing path that renders as a knot for the first frames of the animation.
		let run = max(0, min(topRadius, rect.width / 2))
		let band = max(0, min(topBand, max(0, rect.height)))
		let span = max(0, min(flareHeight, max(0, rect.height - band)))
		let bottom = max(0, min(bottomRadius, rect.width / 2, max(0, rect.height)))

		var path = Path()
		path.addPath(
			UnevenRoundedRectangle(
				topLeadingRadius: 0,
				bottomLeadingRadius: bottom,
				bottomTrailingRadius: bottom,
				topTrailingRadius: 0,
				style: .continuous
			).path(in: rect))

		guard run > 0 else { return path }

		// Enough to clear the rectangle's own edge. Punching exactly to the boundary leaves
		// the rectangle's antialiased edge behind as a hairline along the top of the panel.
		let bite: CGFloat = 1

		let bandTop = rect.minY + band
		let base = bandTop + span
		let mid = bandTop + span / 2
		let left = rect.minX + run
		let right = rect.maxX - run
		let outside = rect.minX - bite
		let beyond = rect.maxX + bite
		let above = rect.minY - bite

		// Left: everything outside the housing's wall, down to where the shoulder has
		// opened fully. The curve leaves the wall going down and reaches the body's wall
		// going down, so with the wall above it the outline is one unbroken line — no
		// corner at the top of the shoulder, none at the bottom.
		path.move(to: CGPoint(x: left, y: above))
		path.addLine(to: CGPoint(x: outside, y: above))
		path.addLine(to: CGPoint(x: outside, y: base))
		path.addCurve(
			to: CGPoint(x: left, y: bandTop),
			control1: CGPoint(x: outside, y: mid),
			control2: CGPoint(x: left, y: mid))
		path.closeSubpath()

		// Right: the mirror, wound the other way round so that it subtracts as well.
		path.move(to: CGPoint(x: right, y: above))
		path.addLine(to: CGPoint(x: right, y: bandTop))
		path.addCurve(
			to: CGPoint(x: beyond, y: base),
			control1: CGPoint(x: right, y: mid),
			control2: CGPoint(x: beyond, y: mid))
		path.addLine(to: CGPoint(x: beyond, y: above))
		path.closeSubpath()

		return path
	}

	// MARK: - Inward (the ear flank, drawn across the menu bar)

	/// The older join: a body inset from the frame, with a concave quarter turn at each
	/// top corner running out to meet the screen edge, so the bar's walls bend into the
	/// top edge instead of meeting it in a hard corner.
	///
	/// The two halves are drawn differently on purpose. The bottom reuses
	/// `UnevenRoundedRectangle`'s own path so its corners stay Apple's continuous
	/// curvature; the flares are quadratic curves, which is exact for this shape — a
	/// concave quarter turn from a vertical wall to a horizontal edge is what a quadratic
	/// with the control point at the corner draws.
	private func inwardPath(in rect: CGRect) -> Path {
		// Clamped, because both radii are driven by the panel's height and the panel starts
		// at zero. Unclamped, a height smaller than the radius produces a self-crossing
		// path that renders as a knot for the first frames of the animation.
		let top = max(0, min(topRadius, rect.width / 2))
		let bottom = max(0, min(bottomRadius, max(0, rect.width / 2 - top), rect.height))

		// The body sits between the two flares. Its top corners are square because they are
		// not corners in the finished outline — they are where each flare hands over.
		let body = CGRect(
			x: rect.minX + top, y: rect.minY,
			width: max(0, rect.width - top * 2), height: rect.height)

		// Three filled regions rather than one traced outline.
		//
		// Tracing the whole thing by hand meant redrawing the bottom corners, and the
		// point of using `UnevenRoundedRectangle` is that its continuous curvature is
		// already correct. These abut exactly — the flares' inner edges are the body's
		// walls — so under non-zero winding they fill as one shape with no seam, and the
		// bottom stays Apple's geometry untouched.
		var path = Path()

		path.addPath(
			UnevenRoundedRectangle(
				topLeadingRadius: 0,
				bottomLeadingRadius: bottom,
				bottomTrailingRadius: bottom,
				topTrailingRadius: 0,
				style: .continuous
			).path(in: body))

		guard top > 0 else { return path }

		// The wedges reach a point *inside* the body rather than stopping exactly on its
		// wall.
		//
		// Abutting on the same coordinate looks correct and renders wrong: both edges get
		// antialiased against the background, so the join shows as a faint seam running
		// down each side of the panel. Overlapping by a point puts the boundary inside
		// filled area where it cannot be seen, and changes nothing about the outline — the
		// body already covers everything the overlap adds.
		let bite: CGFloat = 1

		// Left flare: along the screen edge, down the body's wall, then a concave quarter
		// turn back out to where it started. A quadratic with its control point at the
		// corner is exactly that turn.
		path.move(to: CGPoint(x: rect.minX, y: rect.minY))
		path.addLine(to: CGPoint(x: body.minX + bite, y: rect.minY))
		path.addLine(to: CGPoint(x: body.minX + bite, y: rect.minY + top))
		path.addQuadCurve(
			to: CGPoint(x: rect.minX, y: rect.minY),
			control: CGPoint(x: body.minX, y: rect.minY))
		path.closeSubpath()

		path.move(to: CGPoint(x: rect.maxX, y: rect.minY))
		path.addQuadCurve(
			to: CGPoint(x: body.maxX - bite, y: rect.minY + top),
			control: CGPoint(x: body.maxX, y: rect.minY))
		path.addLine(to: CGPoint(x: body.maxX - bite, y: rect.minY))
		path.addLine(to: CGPoint(x: rect.maxX, y: rect.minY))
		path.closeSubpath()

		return path
	}
}
