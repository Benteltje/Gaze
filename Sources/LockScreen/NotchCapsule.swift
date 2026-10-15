import AppKit
import Observation
import SwiftUI

/// Live state for the lock screen panel.
///
/// The phase lives in an observable model rather than being passed as a plain value,
/// because the panel is hosted in an `NSHostingView` that outlives any single phase.
/// Replacing the hosting view's `rootView` on each change destroys the SwiftUI view's
/// identity, which resets its `@State` and leaves the transitions with nothing to animate
/// between — the symptom is a glyph that appears, sits still, and vanishes.
@Observable
@MainActor
final class NotchCapsuleModel {
	enum Phase: Equatable {
		/// Screen is locked, nobody in frame. A padlock, no camera activity implied.
		case locked
		case scanning
		case notRecognised
		/// Gaze couldn't check at all: a camera that stopped, a missing model, a lockout,
		/// a changed password. Its own phase so the panel never says "Try again" about
		/// something trying again can't fix.
		case unavailable(String)
		/// Matched the enrolled face, but the anti-spoof model judged it a fake — a photo
		/// or a screen held to the camera. Its own phase, not `notRecognised`, because it
		/// is a different answer: "that is your face, but it isn't you here."
		case spoofRejected
		/// Recognised, and now being asked to prove they are present — blink, turn, nod.
		///
		/// Between the match and the password, and only when the user has asked for it. The
		/// object detector catches a device held in frame; this catches the case it cannot,
		/// a photograph filling the whole frame with no bezel to see. A photo cannot blink.
		///
		/// The prompt travels with the phase rather than being read from a model, because
		/// the panel is drawn by an `NSHostingView` in a different process context from the
		/// watcher that picks the action, and a shared observable across that boundary is a
		/// great deal of machinery for one short string.
		case challenge(prompt: String, symbol: String, hintX: CGFloat, hintY: CGFloat, pulses: Bool, isReturningToRest: Bool = false)
		/// The password has been submitted and macOS has not confirmed the unlock yet.
		/// Waiting, neutrally: the padlock stays closed and there is no tick.
		///
		/// A tick here would read as a completed unlock while the login window is still
		/// deciding. `.success` is autofill-only; confirmation arrives as `.unlocked`.
		case pending
		/// Autofill filled the password into a saved app. The tick.
		///
		/// The Mac unlock path never presents this between submission and confirmation —
		/// that gap is `.pending`. Collapsing the two announced an outcome the Mac had
		/// not confirmed yet.
		case success
		/// The Mac is actually open. The padlock lets go.
		///
		/// Separate from `pending` because they are separate events, and the gap between them
		/// is real: pending is this app saying "that was you, here is your password", and the
		/// padlock opening is the Mac agreeing. Collapsing the two meant the padlock opened
		/// while the login window was still deciding — announcing an outcome we had not been
		/// told yet.
		case unlocked

		/// Compact whenever the padlock is the thing being shown.
		///
		/// A panel that hangs open all the while the Mac is locked is a permanent lump
		/// under the notch; one that sits flush and grows when it has something to say is
		/// a status indicator.
		///
		/// Success and pending keep the panel open to carry the tick and the waiting words.
		/// Unlocked is back to resting: the panel is already on its way home and the
		/// padlock is the only thing left to say.
		var isCompact: Bool { self == .locked || self == .unlocked }

		/// The words shown beneath the mark while waiting for macOS to confirm the unlock.
		static let pendingCaption = "Waiting for macOS"
		/// Neutral waiting symbol: an hourglass, never a tick or an opening padlock.
		static let pendingSymbol = "hourglass"
		/// The words shown when the face does not match, with a retry cue.
		static let notRecognisedCaption = "Not recognised. Try again."
		/// The mark's own symbol for a miss, matching the Settings face glyph.
		static let notRecognisedSymbol = "faceid"
		/// The words shown when the anti-spoof check refuses the attempt.
		///
		/// It does not say "photo": the detector looks for a phone, screen or print
		/// anywhere in frame, so a real face can be refused because of a monitor or a
		/// picture on the wall behind it. Naming a cause the app cannot be sure of
		/// accuses the owner of something they did not do. "Use your password" rather
		/// than "try again" because looking again will not clear it.
		static let spoofRejectedCaption = "Face rejected. Use your password."
		/// A blocked-by-a-check symbol, rather than one naming a cause.
		static let spoofRejectedSymbol = "exclamationmark.shield"
		/// The brief tick after Follow the light passes, so it is clear it worked.
		static let movementDoneCaption = "Done"
		static let movementDoneSymbol = "checkmark"

		/// The words the panel shows, where the phase carries its own.
		var challengePrompt: String? {
			if case .challenge(let prompt, _, _, _, _, _) = self { return prompt }
			return nil
		}

		/// Every caption the panel can show: challenge words, the neutral pending
		/// message, or the two rejection captions. Other padlock-closed states
		/// carry no caption.
		var captionText: String? {
			if let prompt = challengePrompt { return prompt }
			if case .pending = self { return Self.pendingCaption }
			if case .notRecognised = self { return Self.notRecognisedCaption }
			if case .spoofRejected = self { return Self.spoofRejectedCaption }
			if case .unavailable(let message) = self { return message }
			return nil
		}

		/// The symbol beside the caption, if the phase carries one.
		var captionSymbol: String? {
			if case .challenge(_, let symbol, _, _, _, _) = self { return symbol }
			if case .pending = self { return Self.pendingSymbol }
			if case .notRecognised = self { return Self.notRecognisedSymbol }
			if case .spoofRejected = self { return Self.spoofRejectedSymbol }
			if case .unavailable = self { return "exclamationmark.triangle.fill" }
			return nil
		}

		/// An outward movement prompt with the gate's progress, in two-movement mode.
		///
		/// The first presentation reads "… · 1 of 2" and the second "… · 2 of 2", so a
		/// fresh prompt after a completed movement reads as progress rather than a reset.
		/// One-movement mode stays exactly as-is: with nothing to count, a suffix would
		/// be clutter. Return-to-rest prompts never pass through here — the animated
		/// return stays captionless by design.
		///
		/// Pure presentation: the gate keeps the count, and `reset()` clears it, so a
		/// reset can never leave a stale "2 of 2" behind — the next presentation is
		/// recomputed from the cleared gate.
		static func outwardPrompt(_ prompt: String, completedActions: Int, requiredActions: Int) -> String {
			guard requiredActions == 2 else { return prompt }
			return "\(prompt) · \(completedActions + 1) of \(requiredActions)"
		}

		/// How the mark should move to demonstrate the action, if it should.
		var challengeHint: (x: CGFloat, y: CGFloat, pulses: Bool)? {
			if case .challenge(_, _, let x, let y, let pulses, _) = self { return (x, y, pulses) }
			return nil
		}

		/// The action's own symbol, shown beside the words rather than instead of the face.
		var challengeSymbol: String? {
			if case .challenge(_, let symbol, _, _, _, _) = self { return symbol }
			return nil
		}

		var isReturningToRest: Bool {
			if case .challenge(_, _, _, _, _, let returning) = self { return returning }
			return false
		}

		/// What the mark in the panel announces to VoiceOver.
		///
		/// On the phase rather than on either mark, because there are two marks — the drawn
		/// head and the native unlock animation — and they must say the same thing. One
		/// statement of it is what stops them drifting.
		var markAccessibilityLabel: String {
			switch self {
			case .challenge(let prompt, _, _, _, _, _): prompt
			case .scanning: "Looking for your face"
			case .pending: "Waiting for macOS"
			case .success: "Face verified"
			case .notRecognised: "Face not recognised. Try again."
			case .spoofRejected: "Face rejected. Use your password."
			case .unavailable(let message): message
			case .locked: "Locked"
			case .unlocked: "Unlocked"
			}
		}
	}

	var phase: Phase = .scanning
	/// Deepen the tint when the wallpaper behind is light, or glass goes pale and the
	/// glyph disappears into it.
	var prefersOpaque = false
	/// Mirrors `Preferences.notchStyle`, captured when the panel is shown.
	var style: Preferences.NotchStyle = .normal
	/// Mirrors `Preferences.panelShape`, captured when the panel is shown.
	var shape: Preferences.PanelShape = .attached
	/// Mirrors `Preferences.glyphPlacement`.
	var glyphPlacement: Preferences.GlyphPlacement = .centred
	/// Mirrors `Preferences.nativeUnlockAnimation`, captured when the panel is shown.
	///
	/// Display only: it chooses which mark the panel draws, never whether Gaze checks a
	/// face or unlocks.
	var usesNativeAnimation = true
	/// Mirrors `Preferences.unlockAnimationColour`, captured when the panel is shown.
	var animationColour: Preferences.UnlockAnimationColour = .blue
	var transparency: Double = 0.3
	/// Mirrors `Preferences.showNotchCaptions`, captured when the panel is shown.
	/// Display only: captions reserve space only when enabled.
	var showsCaptions = true
	/// Drives the grow-out and retract-back. False collapses the panel to the notch's own
	/// height, where it is hidden behind the cutout.
	var isExpanded = false
}

/// The island's measurements, in one place.
///
/// Shared with the controller because the window has to be built big enough to hold what the
/// view will draw, and the two disagreeing is how the shadow ended up clipped against the
/// window's edge.
enum IslandMetrics {
	/// Between the housing and the island, so it reads as a separate object rather than as
	/// the panel with its corners filed off.
	static let gap: CGFloat = 8

	/// Empty space below the island for its shadow to fall into.
	static let shadowRoom: CGFloat = 24

	/// The window's drop for an island of a given cutout width.
	static func dropHeight(cutoutWidth: CGFloat) -> CGFloat {
		gap + cutoutWidth + shadowRoom
	}
}

/// The panel's timings, in one place.
///
/// They have to be shared, because the controller tears the window down on a timer and the
/// view animates on a curve — and when those two numbers lived apart they disagreed. The
/// teardown fired at 0.5s against a spring whose *response* alone was 0.58, so the last third
/// of every retract was cut off and the panel appeared to snap out of the notch.
enum NotchAnimation {

	/// Growing out. A spring, because the panel emerges from a physical object and should
	/// carry a little momentum doing it — and because a spring survives interruption, which
	/// matters when a face arrives while the panel is still on its way out.
	///
	/// Tuned for the travel it now covers. The panel is a square hanging a hundred and
	/// eighty points down the screen, not a bar opening twenty, so the response is longer
	/// — 0.3s read as a snap on that much distance — and the damping is loose enough to
	/// actually leave the notch with the momentum the comment promises: 0.9 is almost
	/// critically damped and barely moves as anything but a lerp.
	static let expand = Animation.spring(response: 0.36, dampingFraction: 0.8)
	static let reducedDuration: TimeInterval = 0.14
	static let reduced = Animation.easeOut(duration: reducedDuration)
	static let feedback = Animation.easeOut(duration: 0.18)
	static let islandExpand = Animation.spring(response: 0.36, dampingFraction: 0.94)

	/// Going home. Ease-out, and quicker than the grow.
	///
	/// Two changes from `.smooth(duration: 0.55)`.
	///
	/// The curve: `.smooth` is SwiftUI's stock ease, and stock easings are too weak to read
	/// as deliberate — this is the strong ease-out (0.23, 1, 0.32, 1), which leaves
	/// immediately and settles slowly.
	///
	/// The duration: 550ms was longer than the grow, which is backwards. An entrance is the
	/// part somebody is waiting for; an exit is the part they have already stopped caring
	/// about, and holding a panel on screen for over half a second after its job is done is
	/// how a status indicator starts feeling like an obstacle.
	static let retractDuration: TimeInterval = 0.22
	static var retract: Animation {
		.timingCurve(0.23, 1, 0.32, 1, duration: retractDuration)
	}

	/// Between phases — the drop opening and closing as the state changes.
	///
	/// Ease-in-**out**, not ease-out: this is not something entering or leaving, it is the
	/// same object changing shape on screen, and movement between two on-screen states wants
	/// symmetry at both ends.
	static let phaseDuration: TimeInterval = 0.24
	static var phase: Animation {
		.timingCurve(0.4, 0, 0.2, 1, duration: phaseDuration)
	}

	/// How long the controller must leave the window alive after asking it to retract.
	/// The margin is for the frame the animation finishes on.
	static var teardownDelay: TimeInterval { max(retractDuration, phaseDuration) + 0.16 }
}

/// The one statement of how the semi-glass tint responds to its slider.
///
/// The lock screen panel and the settings preview both draw this; when the formula lived in
/// each separately they disagreed, and a preview that disagrees with the thing it previews
/// is worse than none.
enum NotchGlass {
	/// 0 = clear, 1 = opaque. Runs nearly the whole visible range so the slider does
	/// something at every position; clamped so a light-wallpaper boost can't flatten its
	/// top end into a single value.
	static func semiTint(transparency: Double, boost: Double) -> Double {
		min(0.96, 0.92 - 0.80 * transparency + boost)
	}

	/// Clearer than it was: a lower base tint so the wallpaper moves through it,
	/// with a specular edge over the glass so it still reads as a panel.
	static func liquidTint(boost: Double) -> Double {
		min(0.55, 0.20 + boost)
	}
}

/// The panel that drops out of the notch while Gaze runs.
///
/// Shaped to read as the notch itself growing downwards: same width as the camera
/// housing, square across the top where it meets the cutout, rounded only along the
/// bottom — the way the Dynamic Island expands.
struct NotchCapsule: View {

	@Bindable var model: NotchCapsuleModel
	var width: CGFloat
	var height: CGFloat
	/// Top strip hidden behind the physical cutout. Content is centred below it.
	var notchInset: CGFloat = 0
	/// The physical cutout's width. The window is wider than it, and the difference is the
	/// screen either side of the camera housing — where a padlock can sit at menu bar height
	/// without dropping anything out of the notch at all.
	var cutoutWidth: CGFloat = 0
	/// False on screens without a physical notch, where Connected + Beside the camera
	/// falls back to the centred panel.
	var hasNotch: Bool = true

	@Environment(\.accessibilityReduceMotion) private var systemReduceMotion
	@Environment(\.notchReduceMotion) private var previewReduceMotion
	private var reduceMotion: Bool { systemReduceMotion || previewReduceMotion }
	// Reduce Motion skips the grow-out by reading as expanded, so opacity must never gate on isExpanded — that would blank the resting padlock.
	private var expanded: Bool { reduceMotion || model.isExpanded }

	/// Proportional to what is actually showing, not to the window.
	///
	/// This was a constant 15 derived from the window height, so a panel retracting through
	/// its last twenty points kept a 15pt radius on a shape only a few points tall — which
	/// is what made the retract go square and hard right before it vanished. Tying the
	/// radius to the visible drop lets it round off to nothing as the panel closes.
	/// Floored, not just derived.
	///
	/// A radius proportional to the drop goes to nothing as the panel retracts, and the last
	/// thing you see before it disappears is a hard-cornered rectangle. The floor keeps the
	/// resting lip rounded, which is the whole reason it hangs below the cutout at all.
	/// Scaled to the panel, not capped at a number chosen for a smaller one.
	///
	/// It was 15, then 26 — each a constant picked while the panel was one size, and each
	/// reading as a square-cornered box once it wasn't: the corner was there but too tight
	/// to see against a couple of hundred points of height. The ceiling is a little over a
	/// quarter of the panel's own width now, so it is round on any screen instead of round
	/// on the one it was tuned on.
	///
	/// The floor and the divisor are untouched, so the radius still shrinks away as the
	/// panel retracts and the last thing on screen is a rounded lip rather than a hard
	/// rectangle. The ceiling only ever binds on a fully dropped panel.
	///
	/// A curve this size takes a real bite out of the two bottom corners, so the caption
	/// is given the wall's own bite back to wrap inside — see `captionMaxWidth`. The mark
	/// is nowhere near it.
	private var cornerRadius: CGFloat {
		usesCompactBar ? 9 : min(max(0, width) * 0.28, max(9, max(0, visibleHeight) / 1.9))
	}

	/// Width the caption may use, so the bottom corner never runs out from under it.
	///
	/// Nothing in the drop is clipped — only the panel's own background is — so a caption
	/// line that reached past the curve would go on printing itself onto the wallpaper
	/// beside the black. That reads as a bug rather than as type; wrapping a little
	/// earlier does not.
	///
	/// This is the corner's horizontal bite, `r − √(r² − (r − d)²)`, measured at the
	/// caption's lowest possible line: two of them, under the mark, `40pt` down from
	/// where the mark's frame ends (7pt of spacing plus ~27pt for a second line of 11pt
	/// type, against the 28pt band the layout reserves). Above the curve the bite is zero
	/// and the caption gets the full width, which is what it had before the corner grew —
	/// so a small radius is a no-op here.
	private var captionMaxWidth: CGFloat {
		let radius = cornerRadius
		let distance = (visibleHeight - glyphSide - 40) / 2
		guard distance > 0, radius > distance else { return width }
		let bite = radius - sqrt(2 * radius * distance - distance * distance)
		return max(0, width - 2 * bite)
	}

	// MARK: - Island

	/// Whether this panel is the detached island rather than the attached drop.
	///
	/// Compact phases stay attached whatever the setting: the resting padlock lives in the
	/// menu bar band, and an island cannot be at rest — it is the thing that pops out.
	private var isIsland: Bool { model.shape == .island && showsDrop }

	private static var islandGap: CGFloat { IslandMetrics.gap }

	/// A rounded card hanging below the housing, the way Apple Pay's drops from the
	/// Dynamic Island — a continuous squircle, never a wide slab.
	private var islandShape: RoundedRectangle {
		RoundedRectangle(cornerRadius: min(28, islandHeight * 0.32), style: .continuous)
	}

	/// One dimension, used for both.
	/// As wide as the housing it comes out of.
	///
	/// It was a fraction of the window, and the window is deliberately wider than the cutout
	/// — so the island came out narrower than the notch and read as unrelated to it. Matching
	/// the cutout is what makes it look like the thing the notch handed down.
	private var islandSide: CGFloat {
		let available = height - notchInset - Self.islandGap - Self.islandShadowRoom
		return max(0, min(cutoutWidth > 0 ? cutoutWidth : width * 0.52, available))
	}

	private static var islandShadowRoom: CGFloat { IslandMetrics.shadowRoom }

	private var islandHeight: CGFloat { islandSide }
	private var islandWidth: CGFloat { islandSide }

	/// How far the island travels on its way out of the housing.
	///
	private var islandHiddenOffset: CGFloat { -12 }

	/// Nebulark's gradient: black at the top running into green at the bottom.
	///
	/// Green only ever appears while the island is doing something — it has no resting
	/// state — so this keeps the rule the rest of the app follows, that green means Gaze
	/// and nothing else, while taking the look he built.
	/// Two gradients, not one, because they were two jobs sharing a stop list.
	///
	/// Turning the green down also turned the *black* down — the stops ran from black at the
	/// top to green at the bottom, so the bottom of the panel had nothing dark left in it and
	/// the glass simply showed the wallpaper through. Over a bright desktop the island came
	/// out pale blue.
	///
	/// The dark keeps the panel legible from top to bottom. The green is a separate wash on
	/// top of it, so it can be dialled to a hint without taking the ground with it.
	private var islandTint: LinearGradient {
		LinearGradient(
			stops: [
				.init(color: .black.opacity(0.94 + lightWallpaperBoost), location: 0),
				.init(color: .black.opacity(0.90 + lightWallpaperBoost), location: 0.45),
				.init(color: .black.opacity(0.84 + lightWallpaperBoost), location: 1),
			],
			startPoint: .top,
			endPoint: .bottom)
	}

	/// A hint, at the bottom, and nowhere else.
	private var islandGreen: LinearGradient {
		LinearGradient(
			stops: [
				.init(color: .clear, location: 0.42),
				.init(color: Theme.faceID.opacity(0.05), location: 0.72),
				.init(color: Theme.faceID.opacity(0.15), location: 1),
			],
			startPoint: .top,
			endPoint: .bottom)
	}

	/// Whether the phase is drawn as the resting bar rather than the dropped panel.
	///
	/// Normally this is just `phase.isCompact`, and every geometry decision below reads
	/// it here rather than the phase, so there is one answer to "which shape is drawn".
	///
	/// The one exception is the unlock. `.unlocked` collapses immediately in the drawn-head
	/// design because the padlock opening is the only thing left to say, and it says it
	/// from the bar — but the watcher keeps the panel alive for three seconds after the
	/// unlock (`LockWatcher.unlockAnimationDuration`), and the native animation has
	/// something worth showing for those three seconds: the tick. With it on, the panel
	/// stays dropped and plays that clip before retracting.
	///
	/// Guarded on the clips actually being in the bundle: a build without them falls
	/// straight through to the old behaviour rather than holding a panel open on an
	/// animation it cannot play.
	private var isCompactPhase: Bool {
		guard model.phase == .unlocked, model.usesNativeAnimation,
			NativeUnlockAssets.isAvailable(colour: model.animationColour)
		else { return model.phase.isCompact }
		return false
	}

	/// How far the top corners flare out into the screen edge.
	///
	/// Grows with the panel rather than being fixed. Collapsed, the panel is hidden behind
	/// the physical cutout and a flare there would put two curves on screen that belong to
	/// nothing; as it drops, the flare opens with it so the join is always the width of the
	/// thing it is joining.
	private var usesCompactBar: Bool { isIsland || isCompactPhase }

	/// Whether the drop is actually out rather than tucked behind the cutout.
	///
	/// Two conditions because two different things open it. `expanded` only ever changes
	/// when the window is mounted or dismissed; the growth itself comes from the phase
	/// stopping being compact, since `currentHeight` is what that reads. Keying the motion
	/// on either alone left it keyed on the one that never fired at the interesting moment.
	private var isDropOut: Bool { expanded && !isCompactPhase }

	// MARK: - Ear flank (Connected + Beside the camera)

	/// Connected with the mark beside the camera: black flanking the housing on both
	/// sides, never over it. The middle of the row is the physical cutout, so nothing
	/// is drawn there.
	///
	/// Only Connected offers the choice, and only on a screen with a physical notch to
	/// flank — without one this falls back to the centred panel, as before.
	private var isEarFlank: Bool {
		model.shape == .attached && model.glyphPlacement == .ear && hasNotch
	}

	private enum EarFlankMetrics {
		/// Black beside the cutout on each side. The resting silhouette is the cutout
		/// plus twice this, and grows only sideways from there.
		static let flank: CGFloat = 54
		/// The cutout's own height cannot change, so this is the visible black below it.
		static let heightBump: CGFloat = 8
		static let topRadius: CGFloat = 12
		static let bottomRadius: CGFloat = 12
		static let lockSize: CGFloat = 15
		static let faceSize: CGFloat = 30
		/// Past this width the caption truncates with an ellipsis. The window controller
		/// sizes the ear window for this, so the two must change together.
		static let maxCaptionWidth: CGFloat = 170
	}

	// MARK: - Dynamic Island

	/// A true floating capsule under the notch, on every Mac.
	private var isDynamicIsland: Bool { model.shape == .dynamicIsland }

	private enum DynamicIslandMetrics {
		static let restingWidth: CGFloat = 126
		static let restingHeight: CGFloat = 37
		/// With something to say the island grows only a little taller and exactly as
		/// wide as its words: a Mac has no hardware island to hide in, so a large dark
		/// panel reads as empty space rather than as the island opening.
		static let activeHeight: CGFloat = 44
		static let successWidth: CGFloat = 170
		/// Below the notch's bottom edge — or below the safe area top with no notch.
		static let topGap: CGFloat = 6
		static let edgeInset: CGFloat = 12
		static let glyphSize: CGFloat = 15
		static let restingFaceSize: CGFloat = 24
		static let activeFaceSize: CGFloat = 30
		/// Past this total width the words truncate.
		static let maxWidth: CGFloat = 340
		/// One spring for every change of size, so width, height and radius move as one.
		static let morph = Animation.spring(response: 0.4, dampingFraction: 0.82)
		/// The small celebratory scale on success, up and back.
		static let successPulse = Animation.spring(response: 0.32, dampingFraction: 0.6)
	}


	/// The one-line caption on the face-side flank. Only the phases that carry
	/// guidance show it here: challenge prompts and the two rejection captions. Pending
	/// and success keep the resting silhouette.
	///
	/// Same titles the island carries: the prompt without its " · N of M" step suffix,
	/// which the flank has no room for — the island splits that half into a subtitle.
	///
	/// `.scanning` and `.success` are the two it did *not* carry, and that omission is what
	/// moved the mark. The flank measured its width from whatever sentence was in hand, so
	/// a plain rejection — the first words an unchallenged scan ever sees — had to grow the
	/// silhouette underneath the mark by ~146pt at the very moment the failure animation
	/// began. A scan with a movement prompt had no such jump, because the prompt had
	/// already widened the bar: exactly the asymmetry between the two paths.
	///
	/// Everything but the closed padlock now speaks, so the bar opens once when the attempt
	/// starts and no later caption can ask it to move again.
	private var earCaption: String? {
		guard model.showsCaptions else { return nil }
		switch model.phase {
		case .challenge(let prompt, _, _, _, _, _) where !prompt.isEmpty:
			let parts = prompt.components(separatedBy: " · ")
			return parts.count > 1 ? parts.dropLast().joined(separator: " · ") : prompt
		case .scanning:
			return "Looking for you"
		case .pending:
			return NotchCapsuleModel.Phase.pendingCaption
		case .notRecognised:
			return NotchCapsuleModel.Phase.notRecognisedCaption
		case .spoofRejected:
			return NotchCapsuleModel.Phase.spoofRejectedCaption
		case .unavailable(let message):
			return message
		case .success, .unlocked:
			return "Unlocked"
		default:
			return nil
		}
	}

	/// The measured words for the face-side flank, capped so a long prompt cannot push
	/// the silhouette past its window. A number, not a hug, so the
	/// flank width below animates as one value instead of re-measuring text each frame.
	private var earMessageWidth: CGFloat {
		guard let caption = earCaption else { return 0 }
		return min(Self.textWidth(caption, size: 12, weight: .semibold), EarFlankMetrics.maxCaptionWidth)
	}

	/// The face-side flank widens only to carry a message: resting width plus the reserved
	/// words and the gap between face and text. No words, no widening.
	///
	/// Reserved at the *longest* message the flank can carry rather than measured from the
	/// one in hand, so the silhouette is one number for the whole attempt. Sizing it to the
	/// sentence made the bar itself the thing that moved: each caption's length became a
	/// different silhouette, and the mark's neighbours grew and shrank under it. The text
	/// still hugs its own measure inside that slot, so short words look natural — it is only
	/// the black behind them that stops changing.
	private var earFaceFlankWidth: CGFloat {
		guard earCaption != nil else { return EarFlankMetrics.flank }
		return EarFlankMetrics.flank + 6 + EarFlankMetrics.maxCaptionWidth
	}

	private var isEarUnlocked: Bool {
		model.phase == .success || model.phase == .unlocked
	}

	private var earNotchHeight: CGFloat { notchInset + EarFlankMetrics.heightBump }

	private var earLock: some View {
		Image(systemName: isEarUnlocked ? "lock.open.fill" : "lock.fill")
			.accessibilityHidden(true)
			.font(.system(size: EarFlankMetrics.lockSize, weight: .semibold))
			.foregroundStyle(.white)
			.contentTransition(.symbolEffect(.replace))
	}

	private var earFace: some View {
		NotchFaceMark(phase: model.phase, usesNativeAnimation: model.usesNativeAnimation,
			colour: model.animationColour, active: model.isExpanded && !isCompactPhase)
			.frame(width: EarFlankMetrics.faceSize, height: EarFlankMetrics.faceSize)
	}

	private var earShape: NotchPanelShape {
		NotchPanelShape(
			topRadius: EarFlankMetrics.topRadius, bottomRadius: EarFlankMetrics.bottomRadius)
	}

	/// The silhouette fill, honouring Style like the island does.
	@ViewBuilder
	private var earSilhouette: some View {
		switch model.style {
		case .normal:
			earShape.fill(.black)
		case .semiLiquidGlass:
			earShape
				.fill(.black.opacity(glassTint))
				.background { earShape.fill(.ultraThinMaterial) }
		case .liquidGlass:
			Color.clear.glassEffect(
				.clear.tint(.black.opacity(liquidTint)),
				in: earShape)
				.overlay { liquidEdge(over: earShape) }
		}
	}

	@ViewBuilder
	private var earBody: some View {
		HStack(spacing: 0) {
			earLock
				.frame(width: EarFlankMetrics.flank, height: earNotchHeight)
			// The physical cutout itself: reserved space, never drawn over.
			Spacer(minLength: 0)
				.frame(width: cutoutWidth)
			// The mark keeps the same place whether or not there are words beside it.
			//
			// It sat centred in the captionless slot and *led* the row when there were
			// words, so the padding that centres it disappeared the moment a message
			// arrived and took the mark 12pt sideways with it. A rejection is the one thing
			// that brings words to this flank — `.scanning` and `.success` carry none — so
			// it was the rejected animation that jumped while the accepted one sat still.
			//
			// The inset below is exactly the centring the captionless branch gets for free,
			// stated rather than derived, so the two agree.
			if let caption = earCaption {
				HStack(spacing: 6) {
					earFace
						.padding(.leading, (EarFlankMetrics.flank - EarFlankMetrics.faceSize) / 2)
					Text(caption)
						.font(.system(size: 12, weight: .semibold))
						.foregroundStyle(.white)
						.lineLimit(1)
						.truncationMode(.tail)
						.frame(width: earMessageWidth)
						.accessibilityHidden(true)
				}
				.frame(width: earFaceFlankWidth, height: earNotchHeight, alignment: .leading)
				.transition(.opacity)
			} else {
				earFace
					.frame(width: EarFlankMetrics.flank, height: earNotchHeight)
			}
		}
		.padding(.horizontal, 4)
		.background { earSilhouette }
		// Only the face side grows, so matching clear space on the lock side keeps the
		// reserved gap centred on the camera instead of sliding left of it.
		.padding(.leading, earFaceFlankWidth - EarFlankMetrics.flank)
		.frame(height: earNotchHeight)
		.opacity(expanded ? 1 : 0)
		.animation(reduceMotion ? nil : NotchAnimation.phase, value: earCaption ?? "")
		.animation(reduceMotion ? nil : DynamicIslandMetrics.morph, value: earFaceFlankWidth)
		.animation(
			reduceMotion ? nil : (expanded ? NotchAnimation.expand : NotchAnimation.retract),
			value: expanded)
	}

	// MARK: - Dynamic island body

	/// Whether the island has something to say. Locked and pending rest as the
	/// small capsule; scanning cannot tell whether a face is in frame yet, so it
	/// opens — "Looking for you" is something to say.
	private var isDynamicExpanded: Bool {
		switch model.phase {
		case .scanning, .challenge, .notRecognised, .spoofRejected, .unavailable: true
		case .locked, .pending, .success, .unlocked: false
		}
	}

	/// The island's celebratory state.
	///
	/// `.unlocked` joins it only when the native animation is on: the island's resting
	/// capsule is too small for the tick to read, so it grows for the unlock exactly as it
	/// already grows for `.success`. Without the clips, `.unlocked` stays the resting
	/// capsule it has always been.
	private var isDynamicSuccess: Bool {
		model.phase == .success
			|| (model.phase == .unlocked && model.usesNativeAnimation
				&& NativeUnlockAssets.isAvailable(colour: model.animationColour))
	}

	private var isDynamicUnlocked: Bool {
		model.phase == .success || model.phase == .unlocked
	}

	/// The open panel's headline. Challenge prompts arrive with their step count
	/// as a " · N of M" suffix (see `outwardPrompt`), which splits into a title
	/// and a step line; scanning and the rejections carry no step.
	///
	/// Ignores the caption setting on purpose: the island's whole job is to grow and carry
	/// these words, and with captions off it stayed a small capsule while scanning.
	private var dynamicTitle: String? {
		switch model.phase {
		case .challenge(let prompt, _, _, _, _, _) where !prompt.isEmpty:
			let parts = prompt.components(separatedBy: " · ")
			return parts.count > 1 ? parts.dropLast().joined(separator: " · ") : prompt
		case .scanning:
			return "Looking for you"
		case .notRecognised:
			return NotchCapsuleModel.Phase.notRecognisedCaption
		case .spoofRejected:
			return NotchCapsuleModel.Phase.spoofRejectedCaption
		case .unavailable(let message):
			return message
		case .success:
			return "Unlocked"
		default:
			return nil
		}
	}

	private var dynamicSubtitle: String? {
		if case .challenge(let prompt, _, _, _, _, _) = model.phase {
			let parts = prompt.components(separatedBy: " · ")
			if parts.count > 1, let step = parts.last, !step.isEmpty { return step }
		}
		return nil
	}

	private var dynamicHeight: CGFloat {
		isDynamicExpanded ? DynamicIslandMetrics.activeHeight : DynamicIslandMetrics.restingHeight
	}

	/// Always a number, measured from the words when there are any.
	///
	/// It used to be nil with words showing so the capsule could hug them. SwiftUI cannot
	/// interpolate between "hug" and a fixed width, so every open and close re-measured the
	/// text each frame and the morph stuttered. A measured width animates as one value.
	private var dynamicWidth: CGFloat {
		guard (isDynamicExpanded || isDynamicSuccess), let title = dynamicTitle else {
			return isDynamicSuccess ? DynamicIslandMetrics.successWidth : DynamicIslandMetrics.restingWidth
		}
		var words = Self.textWidth(title, size: 13, weight: .semibold)
		if let step = dynamicSubtitle { words += 6 + Self.textWidth(step, size: 12, weight: .medium) }
		words = min(words, DynamicIslandMetrics.maxWidth - 100)
		let chrome = DynamicIslandMetrics.edgeInset * 2 + 20 + DynamicIslandMetrics.activeFaceSize + 20
		// Success measures its word like any other title, with successWidth as the floor
		// rather than the fixed size — a fixed size would clip a wider future caption.
		let minimum = isDynamicSuccess ? DynamicIslandMetrics.successWidth : DynamicIslandMetrics.restingWidth
		return min(DynamicIslandMetrics.maxWidth, max(minimum, (words + chrome).rounded(.up)))
	}

	private static func textWidth(_ text: String, size: CGFloat, weight: NSFont.Weight) -> CGFloat {
		(text as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: size, weight: weight)]).width.rounded(.up)
	}

	/// One key for the morph, so a single spring drives size and radius together.
	private var dynamicLayoutKey: String {
		"\(isDynamicExpanded)-\(isDynamicSuccess)-\(dynamicTitle ?? "")"
	}

	/// A capsule honouring Style, the way the ear pill did.
	@ViewBuilder
	private var dynamicSilhouette: some View {
		let shape = Capsule(style: .continuous)
		switch model.style {
		case .normal:
			shape.fill(.black)
		case .semiLiquidGlass:
			shape
				.fill(.black.opacity(glassTint))
				.background { shape.fill(.ultraThinMaterial) }
		case .liquidGlass:
			Color.clear.glassEffect(
				.clear.tint(.black.opacity(liquidTint)),
				in: shape)
				.overlay { liquidEdge(over: shape) }
		}
	}

	/// The glyph on the leading end: the movement's own symbol while a prompt is up,
	/// otherwise the lock, opening on success.
	private var dynamicGlyph: some View {
		Image(systemName: model.phase.challengeSymbol ?? (isDynamicUnlocked ? "lock.open.fill" : "lock.fill"))
			.accessibilityHidden(true)
			.font(.system(size: DynamicIslandMetrics.glyphSize, weight: .semibold))
			// Green only on success: the rest of the time the glyph is a status mark, and
			// colour there would spend the confirmation colour before anything is confirmed.
			.foregroundStyle(isDynamicSuccess ? Theme.faceID : .white)
			.contentTransition(.symbolEffect(.replace))
			.frame(width: 20)
	}

	/// One row for every state: glyph, words when there are any, companion. Nothing is
	/// swapped out between states — only the words come and go — so the companion's
	/// renderer is never torn down and rebuilt mid-animation, which is what made the
	/// morph stutter.
	private var dynamicBody: some View {
		HStack(spacing: 10) {
			dynamicGlyph
			if (isDynamicExpanded || isDynamicSuccess), let title = dynamicTitle {
				HStack(spacing: 6) {
					Text(title)
						.font(.system(size: 13, weight: .semibold))
						.foregroundStyle(.white)
					if let step = dynamicSubtitle {
						Text(step)
							.font(.system(size: 12, weight: .medium))
							.foregroundStyle(.white.opacity(0.55))
					}
				}
				.lineLimit(1)
				.truncationMode(.tail)
				// The width cap belongs on the words. Around the capsule it made the black as
				// wide as the cap even at rest.
				.frame(maxWidth: .infinity, alignment: .leading)
				.accessibilityHidden(true)
				// Opacity only: a scale here was a second, differently timed motion inside
				// the morph.
				.transition(.opacity)
			} else {
				Spacer(minLength: 0)
			}
			NotchFaceMark(phase: model.phase, usesNativeAnimation: model.usesNativeAnimation,
				colour: model.animationColour, active: model.isExpanded && !isCompactPhase)
				.frame(width: DynamicIslandMetrics.activeFaceSize, height: DynamicIslandMetrics.activeFaceSize)
				.scaleEffect(isDynamicExpanded ? 1
					: DynamicIslandMetrics.restingFaceSize / DynamicIslandMetrics.activeFaceSize)
		}
		.padding(.horizontal, DynamicIslandMetrics.edgeInset)
		.frame(width: dynamicWidth, height: dynamicHeight)
		.background { dynamicSilhouette }
		// Words arriving mid-morph stay inside the capsule instead of spilling past it.
		.clipShape(Capsule(style: .continuous))
		// Animate the whole island as one layer, so size, radius and contents stay in step.
		.geometryGroup()
		.scaleEffect(reduceMotion || !isDynamicSuccess ? 1 : 1.04)
		.animation(reduceMotion ? nil : DynamicIslandMetrics.successPulse, value: isDynamicSuccess)
		.animation(reduceMotion ? NotchAnimation.reduced : DynamicIslandMetrics.morph, value: dynamicLayoutKey)
		// The top edge stays put while the island grows downward and sideways.
		.padding(.top, notchInset + DynamicIslandMetrics.topGap)
		.scaleEffect(reduceMotion ? 1 : (expanded ? 1 : 0.6), anchor: .top)
		.opacity(expanded ? 1 : 0)
		// No animation on `expanded` here: the outer body already animates it, and a
		// second spring on the same value fought it over scale and opacity mid-morph.
	}

	/// How far the panel widens below the housing, each side.
	///
	/// It used to read `visibleHeight`, which grew it to 17pt a side in the same frames the
	/// panel fell — the drop flared outward *as well as* coming down — so it was frozen at
	/// the resting value instead, a third of a point. That stopped the outline moving
	/// sideways, but it also stopped it flaring at all: the panel ended up a plain
	/// rectangle at exactly the cutout's width.
	///
	/// Derived from the panel's own width, which does not change however the panel is
	/// animating. The shoulder is part of the outline rather than a second thing happening
	/// during the drop: it never moves sideways, it is simply revealed as the panel
	/// descends past the housing that was covering it.
	///
	/// Only where there *is* a housing to hide behind. With no notch on the screen there is
	/// nothing covering the band, so the band is the band: a 180pt neck at the top of the
	/// screen with the body starting below it, which is a panel that has come off the edge
	/// rather than one hanging from it. No notch, no shoulder — the body runs the whole way
	/// up to the edge and the panel is flush again.
	private var flareRadius: CGFloat {
		guard hasNotch else { return 0 }
		return max(0, (backgroundWidth - cutoutWidth) / 2)
	}

	/// The shoulder's vertical run: twice its width. A quarter turn is as tall as it is
	/// wide, which reads as a funnel; this is steeper, and reads as a shoulder.
	private var flareSpan: CGFloat { flareRadius * 2 }

	private var shape: NotchPanelShape {
		NotchPanelShape(
			flare: .outward, topRadius: flareRadius, flareHeight: flareSpan,
			topBand: notchInset, bottomRadius: cornerRadius)
	}

	var body: some View {
		ZStack(alignment: .top) {
			// Grows downward out of the cutout and retracts back into it. Collapsed, the
			// shape is exactly the notch's height, so it is completely hidden behind the
			// physical cutout — nothing appears or disappears, it emerges.
			// The bar is always drawn in the attached and island modes. The ear flank
			// draws its own flanking silhouette instead (see earBody), and the
			// dynamic island draws its own floating capsule (see dynamicBody).
			//
			// Island mode used to draw the island *instead* of it, which left the padlock
			// standing on bare menu bar with nothing behind it — the chip's ground is the
			// bar, and taking the bar away took the ground with it. The bar is the notch;
			// the island is a thing the notch hands down. Both, always.
			if isEarFlank {
				earBody
			} else if isDynamicIsland {
				dynamicBody
			} else {
				background
				// The flare lives *inside* this width now, not outside it: the panel's top
				// band is held back to the cutout's width and the body is the full frame, so
				// the shoulder is the difference between the two. Widening the frame to hold
				// the flare instead would have put the wings either side of the camera.
				.frame(
					width: backgroundWidth,
					height: expanded
						? (isIsland ? restingBarHeight : currentHeight)
						: notchInset)
			}

			// Always in the hierarchy while this is island mode, shown or not.
			//
			// It used to be inserted the moment scanning began, so its offset and scale were
			// already at their final values when it appeared — it popped into place with no
			// travel at all, while the attached panel got the full spring. Keeping the view
			// mounted and animating a *value* is what gives both shapes the same timing.
			if model.shape == .island {
				islandBody
					.frame(width: islandWidth, height: islandHeight)
					// The mark rides *inside* the island rather than being positioned against
					// the window. Drawn separately it stayed at its final place while the
					// island travelled, so the two came apart mid-animation and the glyph
					// hung below a panel that had not arrived yet.
					.overlay { content.frame(width: glyphSide, height: glyphSide) }
					.overlay(alignment: .bottom) {
						challengeCaption
							.padding(.horizontal, 10)
							.padding(.bottom, 14)
					}
					.scaleEffect(islandIsOut || reduceMotion ? 1 : 0.96, anchor: .top)
					.offset(y: islandIsOut || reduceMotion ? 0 : islandHiddenOffset)
					.opacity(islandIsOut ? 1 : 0)
					.padding(.top, notchInset + Self.islandGap)
					.animation(
						reduceMotion ? nil
							: (islandIsOut ? NotchAnimation.islandExpand : NotchAnimation.retract),
						value: islandIsOut)
			}

			// No padlock beside the cutout, and nothing else standing in the screen either
			// side of it — the panel now hangs at exactly the cutout's width.

			if showsDrop && !isIsland && !isEarFlank && !isDynamicIsland {
				VStack(spacing: 7) {
					content
						.frame(width: glyphSide, height: glyphSide)
					challengeCaption
				}
					// `showsDrop` takes the whole view out of the hierarchy the moment the
					// phase goes compact again, and without a transition it went with no
					// animation at all: the mark stopped existing while the panel was still
					// sitting there fully open, a beat before the panel itself moved. Fading
					// it on the way out puts the glyph and the panel leaving together.
					.transition(.opacity)
					.animation(reduceMotion ? nil : NotchAnimation.feedback, value: model.phase.captionText)
					// Centred in the solid band — not the whole window (whose top third is
					// behind the cutout) and not the whole visible drop (whose lower part
					// fades to clear, which would dissolve the glyph along with it).
					.padding(.top, glyphTop)
					.opacity(expanded ? 1 : 0)
					.scaleEffect(expanded || reduceMotion ? 1 : 0.94, anchor: .top)
					// On the way out it rides the panel's own spring, so the glyph and the
					// panel move as one object instead of the glyph arriving on its own 0.18s
					// ease-out a beat ahead of the drop it is standing in — which also put it
					// outside the panel for the frames the panel was still growing into.
					// On the way back it stays quicker than the panel: the glyph has to be
					// gone before the panel closes over it, or the retract reads as two
					// separate events instead of one.
					.animation(
						reduceMotion ? nil
							: (expanded ? NotchAnimation.expand : NotchAnimation.feedback),
						value: expanded)
			}
		}
		.frame(width: width, height: height, alignment: .top)
		// The drop's motion, keyed on whatever actually opens it.
		//
		// Both halves, because both drive it: `expanded` only flips when the window mounts
		// or is dismissed, while the growth itself comes from `isCompactPhase` through
		// `currentHeight`. Keyed on `expanded` alone the spring and the retract curve were
		// almost never the animation that played — the panel opened and closed on the
		// 0.18s feedback ease-out meant for a line of caption text, fast and flat, with
		// nothing of a hundred and eighty points of travel behind it.
		.animation(
			reduceMotion ? nil : (isDropOut ? NotchAnimation.expand : NotchAnimation.retract),
			value: isDropOut)
		// Separate transaction: quicker feedback timing for caption changes only. The phase
		// used to be in this key, which is how the drop ended up on it.
		.animation(
			reduceMotion ? nil : NotchAnimation.feedback,
			value: model.phase.captionText ?? "")
		.symbolEffectsRemoved(reduceMotion)
	}

	private var showsChallengeCaption: Bool {
		model.showsCaptions && model.phase.captionText != nil
	}

	private var hidesReturnCaption: Bool {
		model.phase.isReturningToRest && !reduceMotion
	}

	private var challengeCaption: some View {
		ZStack {
			if showsChallengeCaption, let prompt = model.phase.captionText {
				HStack(spacing: 5) {
					if let symbol = model.phase.captionSymbol {
						Image(systemName: symbol)
							.font(.system(size: 10, weight: .semibold))
							// The words beside it already animate on change; without this the
							// glyph was the one thing that cut. Directional rather than magic:
							// a movement prompt and a rejection share no shape to morph.
							.contentTransition(.symbolEffect(.replace.downUp))
							.accessibilityHidden(true)
					}
					Text(prompt)
						.font(.system(size: 11, weight: .medium))
						.multilineTextAlignment(.center)
						.lineLimit(2)
						.fixedSize(horizontal: false, vertical: true)
				}
				.foregroundStyle(.white)
				// Wrap inside the curve rather than across it.
				.frame(width: captionMaxWidth)
				.opacity(hidesReturnCaption || !model.showsCaptions ? 0 : 1)
				// Always hidden: GazeFaceMark already announces this same text, so
				// exposing the caption would read every state twice.
				.accessibilityHidden(true)
				.id(prompt)
				.transition(.opacity)
			}
		}
	}

	/// The detached island.
	///
	/// Honours Style, which it did not before: the fill was hardcoded, so choosing Normal or
	/// Liquid Glass changed the bar above the island and left the island itself identical.
	/// A style setting that visibly applies to one half of the panel is worse than none.
	///
	/// Nebulark's green stays in every style — it is the island's own identity rather than a
	/// property of the material, and it is the one thing that makes this shape *this* shape.
	private var islandBody: some View {
		islandShape
			.fill(islandFill)
			.background { islandBacking.shadow(color: .black.opacity(0.35), radius: 18, y: 8) }
			.overlay { islandShape.fill(islandGreen).blendMode(.sourceAtop) }
			.overlay { islandEdge }
	}

	/// Liquid glass gets the specular edge; Solid and Frosted get a hairline.
	@ViewBuilder
	private var islandEdge: some View {
		if model.style == .liquidGlass {
			liquidEdge(over: islandShape)
		} else {
			islandShape.strokeBorder(.white.opacity(0.10), lineWidth: 0.5)
		}
	}

	/// The island's own colour, at the density the chosen style asks for.
	private var islandFill: Color {
		switch model.style {
		case .normal:
			return .black
		case .semiLiquidGlass:
			return .black.opacity(
				NotchGlass.semiTint(transparency: model.transparency, boost: lightWallpaperBoost))
		case .liquidGlass:
			return .black.opacity(liquidTint)
		}
	}

	/// A blur behind the translucent styles, and nothing behind the solid one.
	@ViewBuilder
	private var islandBacking: some View {
		if model.style == .normal {
			islandShape.fill(.black)
		} else {
			islandShape.fill(.ultraThinMaterial)
		}
	}

	/// The panel body.
	///
	/// Three styles, chosen in Settings: solid black, or black at a chosen opacity over a
	/// blurred material. The material is applied here rather than relying on `.glassEffect`
	/// to sample the wallpaper — this window lives in its own SkyLight space, so there is
	/// nothing behind it in the compositor for a material to blur, and unbacked glass falls
	/// back to a pale grey slab on a dark lock screen.
	private var background: some View {
		Group {
			switch model.style {
			case .normal:
				// Genuinely opaque, and genuinely *un-faded*.
				//
				// This used to be masked to clear at the bottom like the other two, which
				// meant the one style whose whole promise is "solid black, indistinguishable
				// from the cutout" was neither solid nor black below its first third. It
				// looked washed next to the glass styles it was supposed to contrast with.
				shape.fill(.black)

			case .semiLiquidGlass:
				// Dark, with the wallpaper's light coming through a blur. The slider moves
				// how much — across a range you can actually see.
				//
				// The tint ran 0.55…0.90, a 35% band at the dark end, so dragging the
				// slider from one stop to the other changed almost nothing and the control
				// read as broken. It runs nearly the whole way now.
				shape
					.fill(.black.opacity(glassTint))
					.background { shape.fill(.ultraThinMaterial) }
					.mask { fade }

			case .liquidGlass:
				// The real macOS 26 material — it refracts and picks up what is behind
				// it rather than just being a dark tint over a blur.
				Color.clear
					.glassEffect(
						.clear.tint(.black.opacity(liquidTint)),
						in: shape)
					.overlay { liquidEdge(over: shape) }
					.mask { fade }
			}
		}
	}

	/// Fades to clear toward the bottom, so a glass panel has no visible end and reads as
	/// the notch extending rather than a rectangle stuck under it.
	///
	/// Only while it is extending. The resting bar sits inside the menu bar band, where a
	/// fade has nothing to resolve into — it just softens the one edge that should be as
	/// crisp as the housing it continues, and every other notch app's bar is crisp there.
	private var fade: some View {
		// Applied only when this shape *is* the panel that hangs below the housing.
		//
		// In island and ear modes the background is the resting bar and nothing more — the
		// island is a separate object below it, and on the ear nothing drops at all. A
		// gradient meant for a tall panel was dissolving the bottom third of a shape exactly
		// one notch tall, so the bar came out visibly shorter than the housing beside it.
		// Stating the condition positively is what stops this needing fixing once per mode.
		let stops: [Gradient.Stop] =
			barIsTheDrop
			? [
				.init(color: .black, location: 0),
				.init(color: .black, location: 0.36),
				.init(color: .black.opacity(0.72), location: 0.55),
				.init(color: .black.opacity(0.38), location: 0.76),
				.init(color: .black.opacity(0.12), location: 0.92),
				.init(color: .clear, location: 1),
			]
			: [
				.init(color: .black, location: 0),
				.init(color: .black, location: 1),
			]
		return LinearGradient(stops: stops, startPoint: .top, endPoint: .bottom)
	}

	private var glassTint: Double {
		NotchGlass.semiTint(transparency: model.transparency, boost: lightWallpaperBoost)
	}

	/// Liquid glass follows the Transparency slider too: clearer as it rises.
	/// Scaled rather than direct, so full transparency stays a panel, not a hole.
	private var liquidTint: Double {
		min(0.6, max(0, NotchGlass.liquidTint(boost: lightWallpaperBoost) * (1.2 - model.transparency)))
	}

	/// Specular edge over liquid glass, so the clearer tint still reads as a panel.
	private func liquidEdge<S: Shape>(over shape: S) -> some View {
		// The dark panel recipe from the macOS 27 Figma kit, kept to what reads on a tinted
		// panel: light bands inside the top and bottom edges and thin side rims. Centred
		// strokes clipped to the shape, so they sit inside like strokeBorder but work for
		// the custom panel shape too.
		GeometryReader { proxy in
			let band = min(10 / max(proxy.size.height, 1), 0.5)
			ZStack {
				shape.fill(LinearGradient(stops: [
					.init(color: .white.opacity(0.16), location: 0),
					.init(color: .clear, location: band),
					.init(color: .clear, location: 1 - band),
					.init(color: .white.opacity(0.16), location: 1),
				], startPoint: .top, endPoint: .bottom))
				.blendMode(.plusLighter)
				shape.stroke(
					LinearGradient(
						colors: [.white.opacity(0.45), .white.opacity(0.08), .white.opacity(0.18)],
						startPoint: .top, endPoint: .bottom),
					lineWidth: 1)
				ForEach([CGFloat(-1.25), 1.25], id: \.self) { offset in
					shape.stroke(.white.opacity(0.14), lineWidth: 0.5)
						.offset(x: offset)
						.mask {
							LinearGradient(colors: [.black, .clear],
								startPoint: offset > 0 ? .leading : .trailing, endPoint: .center)
						}
				}
			}
			.clipShape(shape)
		}
		.allowsHitTesting(false)
	}

	/// Extra black mixed in when the wallpaper behind the panel is bright.
	///
	/// `prefersOpaque` was computed on every show — `WallpaperBrightness.isLight(on:)`, set
	/// on the model, and then read by nothing at all. The whole point of measuring it is
	/// this: over a pale wallpaper both glass styles wash out and a white glyph on them has
	/// almost no contrast left. Only the two translucent styles use it; `.normal` is already
	/// solid black and has nothing to gain.
	private var lightWallpaperBoost: Double { model.prefersOpaque ? 0.22 : 0 }

	/// Flush with the cutout while resting, the full drop once it is scanning.
	///
	/// The 11pt lip this had was almost the entire overhang: the notch is 32pt tall and a
	/// notch app's bar sits flush with it, so anything hanging below shows as a second shape
	/// behind the first. Nothing hangs below now — the resting bar occupies the menu bar band
	/// and no more, and its corners round *within* that band, which is what the radius floor
	/// is for.
	private var currentHeight: CGFloat {
		isCompactPhase ? restingBarHeight : height
	}

	/// The bar that carries the padlock: the housing's height plus a single point.
	///
	/// It looked short once, but that was the bottom fade dissolving its lower third rather
	/// than the height being wrong — and a 12pt lip added to "fix" it made the bar hang below
	/// the notch, which is worse than either.
	///
	/// The one point is not a fudge. Flush leaves the bar's bottom edge and the housing's on
	/// exactly the same line, and any rounding in either direction shows as a hairline of
	/// wallpaper between them; a point of overlap guarantees they meet.
	private var restingBarHeight: CGFloat { notchInset + 1 }

	/// The width the panel is drawn at — the body's, in every state.
	///
	/// It collapsed to the cutout's width whenever the panel was not expanded, so that the
	/// retracted bar would end up behind the housing. That is not needed any more, and it
	/// was not free: two widths means the outline changes sideways the moment the panel
	/// starts moving, which is the one thing it must never do.
	///
	/// The retraction is the shape's job instead. The top band is held at the cutout's own
	/// width for the height of the housing, so a panel drawn back up to that height is at
	/// the housing's width whether or not its frame is — fully covered, with the shoulder
	/// that is wider than the housing never reaching past it.
	///
	/// One number in every state, and the bar at rest and the panel once it drops are
	/// separated by a shoulder rather than by a width, which is what makes the drop read as
	/// the notch growing rather than as a pill opening underneath it.
	private var backgroundWidth: CGFloat {
		width
	}

	/// The part of the panel that actually shows below the cutout.
	private var visibleHeight: CGFloat { currentHeight - notchInset }

	/// Whether the island is currently down out of the notch.
	private var islandIsOut: Bool { isIsland && expanded }

	/// True when the background shape is the panel that hangs below the housing, rather than
	/// just the bar the padlock sits on.
	private var barIsTheDrop: Bool { showsDrop && !isIsland }

	/// Whether anything drops out of the notch at all.
	///
	/// The ear flank and the dynamic island carry their captions inline, so neither
	/// uses the drop.
	private var showsDrop: Bool { !isCompactPhase }

	/// Vertical room the challenge caption needs in the drop — held whether or not a
	/// caption is currently showing, and held whatever the phase does.
	///	///
	/// Reserving it on the caption's *presence* is what made the mark change size and
	/// position the instant a prompt cleared, which is the same instant the unlock animation
	/// begins: the tick appeared larger and lower than the face that had just been there, so
	/// the whole mark seemed to jump. The band is now always held, so the mark is one size in
	/// every phase of the drop and only the caption fades in and out beneath it.
	///
	/// Still held against every *phase* — the one thing it is not held against is the Show
	/// captions **setting**, which `glyphTop` reads to decide whether there is a band to sit
	/// above. That is a preference read before the panel is ever shown, so it cannot change
	/// underneath a mark that is already on screen, and the jump this band exists to
	/// prevent stays prevented. Its size half still applies either way, so the mark does not
	/// change size with the setting — only how high it sits.
	private static let captionBand: CGFloat = 28
	/// Square, and never wider than the panel it is standing in.
	///
	/// The drop is drawn at `width`, so `width` is the ceiling — sizing it off anything
	/// wider could put the mark outside the panel. The height binds first on a square
	/// panel, so this only comes into play if the drop is ever made shallower than it is
	/// wide.
	private var glyphSide: CGFloat {
		model.shape == .island
			? min(islandWidth, islandHeight) * 0.62
			: min(width, max(0, visibleHeight - Self.captionBand)) * 0.68
	}

	/// Sits high in the drop, where the panel is still dark enough to carry it.
	///
	/// High rather than centred because of the caption band beneath it. With **Show
	/// captions** off there is no caption ever drawn for the whole time the panel is up,
	/// so there is nothing to be high above: the band counts for zero and the mark centres
	/// in the panel instead. That is exactly half the band — 14pt — of extra drop, which
	/// is the difference between the mark sitting up top with a strip of empty black under
	/// it and sitting where the panel is balanced.
	///
	/// `glyphSide` still reserves the band either way, so the mark is the same size with
	/// captions on or off; only its position changes, and only against a preference that
	/// was read before the panel appeared — never a value that moves under it.
	private var glyphTop: CGFloat {
		guard !isIsland else {
			// Centred, because an island has no fade to stay clear of and no housing to sit
			// under — it is a panel in its own right.
			return notchInset + Self.islandGap + (islandHeight - glyphSide) / 2
		}
		let clearBelow = model.showsCaptions ? Self.captionBand : 0
		return notchInset + max(6, (visibleHeight - glyphSide - clearBelow) / 2)
	}

	private var content: some View {
		NotchFaceMark(phase: model.phase, usesNativeAnimation: model.usesNativeAnimation,
			colour: model.animationColour, active: model.isExpanded && !isCompactPhase)
			.frame(width: glyphSide, height: glyphSide)
	}
}
