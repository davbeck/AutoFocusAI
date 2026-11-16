import CoreGraphics
import CoreMedia
import Testing
@testable import AutoFocusCore

struct TransientMotionTests {
	@Test
	func briefExcursionLeavesRoomInFrameInsteadOfRecenteringTwice() async throws {
		// Rounded November 15 anchors, source 04:58–05:02. The speaker
		// steps sideways and returns to the lectern within two seconds.
		let frames = subjectFrames([
			(298, 1709), (298.5, 1725), (299, 1908), (299.5, 2142),
			(300, 2181), (300.5, 2140), (301, nil), (301.5, 1882), (302, 1890),
		])
		let plan = try await plan(frames)
		let origins = (0 ... 32).map { step in
			plan.origin(at: CMTime(seconds: 298 + Double(step) / 8, preferredTimescale: 600)).x
		}
		// Move enough to keep the excursion inside the composition window,
		// leaving the speaker free to move without a matching reverse pan.
		#expect(origins.max()! - origins.min()! < 240)
		#expect(zip(origins, origins.dropFirst()).allSatisfy { $1 >= $0 })
		#expect(plan.origin(at: CMTime(seconds: 300, preferredTimescale: 600)).x + 810 >= 2181)
	}

	@Test
	func briefExcursionDoesNotSuppressSubsequentWalk() async throws {
		let frames = subjectFrames([
			(0, 1709), (0.5, 2142), (1, 2181), (1.5, 1882),
			(2, 1882), (3, 2600), (4, 2600), (5, 2600),
		])
		let plan = try await plan(frames)
		#expect(plan.origin(at: CMTime(seconds: 4, preferredTimescale: 600)).x > 1900)
	}

	@Test
	func sustainedDepartureStillFinishesCentered() async throws {
		let frames = subjectFrames([
			(0, 1709), (0.5, 2142), (1, 2181), (2, 2181), (3, 2181), (4, 2181),
		])
		let plan = try await plan(frames)
		let settled = plan.origin(at: CMTime(seconds: 4, preferredTimescale: 600))
		#expect(abs(settled.x + 540 - 2181) < 0.01)
	}

	@Test
	func slowReacquisitionAfterMissingDetectionsDoesNotExtendPan() async throws {
		// Source 37:32–37:42: a return to the lectern, followed by a long
		// detection gap. The last 98px must not become an eight-second pan.
		let frames = subjectFrames([
			(0, 1578), (0.5, 1722), (1, nil), (1.5, nil), (2.5, 1910),
			(3, nil), (4, nil), (5, nil), (6, nil), (7, nil),
			(8, nil), (9, nil), (10, 2009), (10.5, 2009),
		])
		let plan = try await plan(frames)
		let beforeGap = plan.origin(at: CMTime(seconds: 2.5, preferredTimescale: 600))
		let duringGap = plan.origin(at: CMTime(seconds: 6, preferredTimescale: 600))
		let afterGap = plan.origin(at: CMTime(seconds: 10.5, preferredTimescale: 600))
		#expect(abs(beforeGap.x - duringGap.x) < 0.01)
		#expect(abs(beforeGap.x - afterGap.x) < 0.01)
	}

	@Test(arguments: [false, true], [CGSize(width: 1920, height: 1080), CGSize(width: 1080, height: 1920)])
	func excursionNearSourceEdgeKeepsSubjectVisible(mirrored: Bool, outputSize: CGSize) async throws {
		let frames = subjectFrames([(0, 720), (1, 100), (2, 700), (3, 700)]).map { frame in
			FrameData<CGPoint?>(presentationTime: frame.presentationTime, value: frame.value.map {
				CGPoint(x: mirrored ? 3840 - $0.x : $0.x, y: $0.y)
			})
		}
		let states = try await VideoReframer.trackSubjectCenters(
			frames,
			tracker: ShotTracker(sourceSize: CGSize(width: 3840, height: 2160), outputSize: outputSize),
			trackingInterval: CMTime(value: 1, timescale: 8),
		)
		for state in states {
			#expect(try state.value.bounds.contains(#require(state.value.subjectCenter)))
		}
	}

	private func subjectFrames(_ values: [(Double, Double?)]) -> [FrameData<CGPoint?>] {
		values.map { time, x in
			FrameData(presentationTime: CMTime(seconds: time, preferredTimescale: 600), value: x.map { CGPoint(x: $0, y: 1620) })
		}
	}

	private func plan(_ frames: [FrameData<CGPoint?>]) async throws -> VideoReframer.CropMotionPlan {
		try await VideoReframer.cropMotionPlan(
			for: frames,
			tracker: ShotTracker(sourceSize: CGSize(width: 3840, height: 2160), outputSize: CGSize(width: 1080, height: 1920)),
			initialOrigin: .zero,
			precision: CMTime(value: 1, timescale: 8),
		)
	}
}
