import CoreGraphics
import CoreMedia
import Testing
@testable import AutoFocusCore

struct CameraPathTests {
	@Test(arguments: [
		CGSize(width: 1920, height: 1080),
		CGSize(width: 1080, height: 1920),
		CGSize(width: 1440, height: 1440),
		CGSize(width: 2560, height: 1080),
	])
	func aLeanAtTheEndOfAWalkDoesNotSetTheRestingComposition(size: CGSize) async throws {
		let x = 1920.0
		let lean = size.width * 0.11
		let xs = [x - 800, x - 800, x - 400, x + lean, x + lean, x, x - 8, x + 6]
			+ Array(repeating: x, count: 18)
		let states = try await track(xs, size: size)
		for frame in states.suffix(24) {
			#expect(abs(frame.value.bounds.midX - x) < 1)
		}
		try checkGeometry(states, size: size)
	}

	@Test(arguments: [0.25, 0.5, 1.0])
	func sustainedSideStepInsideTheDeadZoneGetsOneSmoothPanEachWay(interval: Double) async throws {
		let xs: [Double?] = (0 ... Int(18 / interval)).map { index in
			let t = Double(index) * interval
			return (6 ..< 12).contains(t) ? 1540 : 1920
		}
		let states = try await track(xs, interval: interval)
		let centers = states.map(\.value.bounds.midX)
		#expect(abs(centers.first! - 1920) < 1)
		#expect(abs(centers[centers.count / 2] - 1540) < 8)
		#expect(abs(centers.last! - 1920) < 1)
		let steps = zip(centers, centers.dropFirst()).map { $1 - $0 }
		#expect(steps.allSatisfy { abs($0) < 65 })
		#expect(steps.map { abs($0) }.reduce(0, +) < 765)
	}

	@Test
	func aBriefLeanOrMissingObservationDoesNotMoveAStableShot() async throws {
		let states = try await track([1920, 1920, 1920, 1920, 2290, 2290, nil, nil, 2280, 2280, 1920, 1920, 1920, 1920])
		#expect(states.allSatisfy { $0.value.bounds.midX == 1920 })
	}

	@Test
	func aShortVerticalMoveCannotPullTheFaceOutOfTheCrop() async throws {
		let size = CGSize(width: 1280, height: 720)
		let frames = (0 ... 24).map { index in
			FrameData<CGPoint?>(
				presentationTime: CMTime(value: Int64(index), timescale: 8),
				value: CGPoint(x: 1920, y: index == 12 ? 1700 : 950),
			)
		}
		let states = try await VideoReframer.trackSubjectCenters(
			frames,
			tracker: ShotTracker(sourceSize: sourceSize, outputSize: size),
			trackingInterval: CMTime(value: 1, timescale: 8),
		)
		try checkGeometry(states, size: size)
	}

	@Test
	func abruptCorrectionEasesAtBothEndsWithoutOvershooting() async throws {
		let xs = Array(repeating: 1600.0, count: 9) + Array(repeating: 2200.0, count: 9)
		let states = try await track(xs)
		let centers = states.map(\.value.bounds.midX)
		let steps = zip(centers, centers.dropFirst()).map { $1 - $0 }
		#expect(steps.allSatisfy { $0 >= -0.001 && $0 < 85 })
		#expect(zip(steps, steps.dropFirst()).allSatisfy { abs($1 - $0) < 30 })
		#expect(centers.first == 1600)
		#expect(centers.last == 2200)
	}

	@Test
	func tightFramingPreservesShoulderClearance() async throws {
		let size = CGSize(width: 800, height: 1000)
		let xs = [1920.0, 1730, 1730, 1920, 2080, 2080, 2080, 2080, 2080, 2080, 2080]
		let states = try await track(xs, size: size, torsoWidth: 360)
		#expect(states.allSatisfy { $0.value.bounds.midX == 1920 })
		try checkGeometry(states, size: size)
	}

	@Test
	func verticalCorrectionsEaseAndKeepTheEyeLineVisible() async throws {
		let points = (0 ... 16).map { index in
			FrameData<CGPoint?>(
				presentationTime: CMTime(value: Int64(index), timescale: 2),
				value: CGPoint(x: 1920, y: index < 8 ? 1600 : 1250),
			)
		}
		let states = try await VideoReframer.trackSubjectCenters(
			points, tracker: ShotTracker(sourceSize: sourceSize, outputSize: landscape),
			trackingInterval: CMTime(value: 1, timescale: 8),
		)
		let ys = states.map(\.value.bounds.midY)
		#expect(zip(ys, ys.dropFirst()).allSatisfy { $0 - $1 >= -0.001 && $0 - $1 < 40 })
		#expect(ys.first! - ys.last! > 200)
		try checkGeometry(states, size: landscape)
	}

	private let landscape = CGSize(width: 1920, height: 1080)
	private let sourceSize = CGSize(width: 3840, height: 2160)

	private func track(
		_ xs: [Double?],
		size: CGSize = CGSize(width: 1920, height: 1080),
		interval: Double = 0.5,
		torsoWidth: CGFloat = 0,
	) async throws -> [FrameData<ShotState>] {
		let points = xs.enumerated().map { index, x in
			FrameData(
				presentationTime: CMTime(seconds: 40 + Double(index) * interval, preferredTimescale: 600),
				value: x.map { CGPoint(x: $0, y: 1600) },
			)
		}
		return try await VideoReframer.trackSubjectCenters(
			points, tracker: ShotTracker(sourceSize: sourceSize, outputSize: size),
			trackingInterval: CMTime(value: 1, timescale: 8), torsoWidth: torsoWidth,
		)
	}

	private func checkGeometry(_ states: [FrameData<ShotState>], size: CGSize) throws {
		for frame in states {
			let state = frame.value
			#expect(state.bounds.size == size)
			#expect(CGRect(origin: .zero, size: sourceSize).contains(state.bounds))
			#expect(try state.bounds.contains(#require(state.subjectCenter)))
			#expect(abs(state.target.midX - state.bounds.midX) < 0.001)
			#expect(abs(state.target.minY - state.bounds.minY - 0.4 * size.height) < 0.001)
		}
	}
}
