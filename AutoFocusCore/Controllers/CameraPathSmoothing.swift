import CoreMedia
import Foundation

/// Refine the camera path after detecting walks, so changing the resting
/// composition can't cause a later walk to be missed.
struct CameraPathSmoothing {
	let states: [FrameData<ShotState>]
	let observations: [FrameData<CGPoint?>]
	let tracker: ShotTracker

	func refinedStates(torsoWidth: CGFloat) -> [FrameData<ShotState>] {
		guard let first = states.firstIndex(where: { $0.value.subjectCenter != nil }) else { return states }
		let size = tracker.targetOutput
		let times = states.map(\.presentationTime.seconds)
		let x = states.map(\.value.bounds.midX)
		let y = states.map(\.value.bounds.midY)

		// Reserve space for the torso plus a 5% margin when the speaker
		// reaches the dead-zone boundary. Ease in adjustments over the next
		// 10% of available width, regardless of output aspect ratio.
		let spareWidth = size.width * 0.45 - tolerance - torsoWidth / 2
		let strength = min(1, max(0, spareWidth / (size.width * 0.1)))
		var horizontal = x
		if strength > 0 {
			let targets = horizontalTargets(centers: x, first: first)
			horizontal = smooth(targets, times: times, first: first, axis: \.x, size: size.width, pinned: fastWalkBoundaries())
		}
		let vertical = smooth(y, times: times, first: first, axis: \.y, size: size.height)
		var result = states
		for i in first ..< states.count {
			let dx = (horizontal[i] - x[i]) * strength
			let dy = vertical[i] - y[i]
			result[i].value.bounds = states[i].value.bounds.offsetBy(dx: dx, dy: dy)
			result[i].value.target = states[i].value.target.offsetBy(dx: dx, dy: dy)
		}
		return result
	}

	private var tolerance: CGFloat { tracker.targetOutput.width * tracker.horizontalDeadZoneHalfWidthFactor }

	private func horizontalTargets(centers: [CGFloat], first: Int) -> [CGFloat] {
		let observed = Set(observations.map(\.presentationTime))
		var targets = centers
		var previousEnd = first
		var start = first
		while start < states.count {
			var end = start
			while end + 1 < states.count, centers[end + 1] == centers[start] {
				end += 1
			}
			defer { start = end + 1 }
			// Split at reversals too, so progress within each pan is monotone.
			if end == start, start > first, end + 1 < states.count,
			   (centers[start] - centers[start - 1]) * (centers[start + 1] - centers[start]) > 0
			{
				continue
			}
			if end > start {
				let samples = (start ... end).filter { observed.contains(states[$0].presentationTime) }
				composeHold(start ... end, samples: samples[...], targets: &targets)
			}

			// Retain the measured changes in walking speed between holds.
			let travel = centers[start] - centers[previousEnd]
			if travel != 0, start > previousEnd + 1 {
				for i in (previousEnd + 1) ..< start {
					let progress = (centers[i] - centers[previousEnd]) / travel
					targets[i] = targets[previousEnd] + (targets[start] - targets[previousEnd]) * progress
				}
			}
			previousEnd = end
		}

		// Don't push the speaker past the dead zone. Where the source edge
		// already prevents centering, preserve at least the original clearance.
		for i in first ..< states.count {
			guard let point = states[i].value.subjectCenter else { continue }
			let lower = min(centers[i], point.x - tolerance)
			let upper = max(centers[i], point.x + tolerance)
			targets[i] = min(upper, max(lower, targets[i]))
		}
		return targets
	}

	private func composeHold(_ hold: ClosedRange<Int>, samples: ArraySlice<Int>, targets: inout [CGFloat]) {
		guard let center = settledCenter(samples) else { return }
		if abs(center - targets[hold.lowerBound]) > tracker.targetOutput.width * 0.02 {
			for i in hold {
				targets[i] = center
			}
		}

		// A wide crop can contain several distinct resting positions. Follow
		// a sustained displacement beyond 15% of the frame, but let short
		// excursions and missing observations break the run.
		var remaining = samples
		while let i = remaining.first {
			guard let point = states[i].value.subjectCenter else {
				remaining = remaining.dropFirst()
				continue
			}
			let direction = point.x > center ? 1.0 : -1.0
			let away = remaining.prefix { j in
				guard let p = states[j].value.subjectCenter else { return false }
				return (p.x - center) * direction > tracker.targetOutput.width * 0.15
			}
			if let target = settledCenter(away), let last = away.last {
				// Extend the correction to the actual motion boundary. A
				// refined pan may begin between two pose observations.
				let lower = i == samples.first ? hold.lowerBound : i
				let upper = last == samples.last ? hold.upperBound : last
				for j in lower ... upper {
					targets[j] = target
				}
			}
			remaining = remaining.dropFirst(max(1, away.count))
		}
	}

	// Only actual detections vote. Interpolated states must not give a lean
	// or a gap more influence when the tracking frame rate is increased.
	private func settledCenter(_ indices: ArraySlice<Int>) -> CGFloat? {
		let detected = indices.filter { states[$0].value.subjectCenter != nil }
		guard detected.count >= 3, let a = detected.first, let b = detected.last,
		      (states[b].presentationTime - states[a].presentationTime).seconds >= 2
		else { return nil }
		let positions = detected.compactMap { states[$0].value.subjectCenter?.x }.sorted()
		let median = (positions[(positions.count - 1) / 2] + positions[positions.count / 2]) / 2
		let halfWidth = tracker.targetOutput.width / 2
		return min(tracker.sourceSize.width - halfWidth, max(halfWidth, median))
	}

	// Respect the measured timing when a single fast step would take the
	// speaker from the middle of the crop past its edge.
	private func fastWalkBoundaries() -> Set<CMTime> {
		var pinned = Set<CMTime>()
		let width = tracker.targetOutput.width
		for (a, b) in zip(observations, observations.dropFirst()) {
			guard let p = a.value, let q = b.value else { continue }
			let duration = (b.presentationTime - a.presentationTime).seconds
			if abs(q.x - p.x) > max(width / 2, duration * width * tracker.maximumOriginTravelPerSecondFactor) {
				pinned.insert(a.presentationTime)
				pinned.insert(b.presentationTime)
			}
		}
		return pinned
	}

	/// Minimize squared distance to the targets and squared velocity, both
	/// integrated over time. Each position couples only to its two neighbors,
	/// so a tridiagonal solve takes two linear passes. This preserves constant
	/// velocity without the lag of a forward-only filter.
	private func smooth(
		_ positions: [CGFloat],
		times: [Double],
		first: Int,
		axis: KeyPath<CGPoint, CGFloat>,
		size: CGFloat,
		pinned: Set<CMTime> = [],
	) -> [CGFloat] {
		let last = times.count - 1
		guard last > first + 1 else { return positions }
		let smoothingTime = 0.45
		var result = positions
		var weights = Array(repeating: 0.0, count: positions.count)
		for i in (first + 1) ..< last {
			let before = times[i] - times[i - 1]
			let after = times[i + 1] - times[i]
			guard before > 0, after > 0, !pinned.contains(states[i].presentationTime) else { continue }
			// Fade to the exact planned position as the speaker approaches
			// either edge. Zero freedom fixes this sample in the solve.
			let offset = states[i].value.subjectCenter.map { abs($0[keyPath: axis] - positions[i]) / size } ?? 0
			let freedom = min(1, max(0, (0.35 - offset) / 0.1))
			guard freedom > 0 else { continue }
			let strength = smoothingTime * smoothingTime * freedom
			let left = strength / before
			let right = strength / after
			let fidelity = (before + after) / 2
			let diagonal = fidelity + left * (1 - weights[i - 1]) + right
			weights[i] = right / diagonal
			result[i] = (positions[i] * fidelity + left * result[i - 1]) / diagonal
		}
		for i in ((first + 1) ..< last).reversed() {
			result[i] += weights[i] * result[i + 1]
			// An abrupt change can outrun the filter even when the original
			// composition was centered. Keep at least 15% edge clearance
			// whenever the planned shot had that much room.
			if let point = states[i].value.subjectCenter {
				let center = point[keyPath: axis]
				let lower = min(positions[i], center - size * 0.35)
				let upper = max(positions[i], center + size * 0.35)
				result[i] = min(upper, max(lower, result[i]))
			}
			// Avoid subpixel roundoff turning a static shot into a moving one.
			if abs(result[i] - positions[i]) < 1e-8 { result[i] = positions[i] }
		}
		return result
	}
}
