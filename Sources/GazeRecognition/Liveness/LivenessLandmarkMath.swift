import Foundation
import Vision

extension LivenessChallenge {

	// MARK: - Landmark measurements

	private static func regionAspectRatio(_ region: VNFaceLandmarkRegion2D?) -> Float? {
		guard let points = region?.normalizedPoints, points.count >= 4 else { return nil }
		var minX = points[0].x
		var maxX = minX
		var minY = points[0].y
		var maxY = minY
		for point in points.dropFirst() {
			minX = min(minX, point.x)
			maxX = max(maxX, point.x)
			minY = min(minY, point.y)
			maxY = max(maxY, point.y)
		}
		guard maxX - minX > 0.0001 else { return nil }
		return Float((maxY - minY) / (maxX - minX))
	}

	/// Average eye openness — the eye landmark box's height over its width. ~0.30 open, dips
	/// below ~0.14 on a blink.
	package static func eyeOpenness(_ landmarks: VNFaceLandmarks2D?) -> Float? {
		guard let landmarks,
			let left = regionAspectRatio(landmarks.leftEye),
			let right = regionAspectRatio(landmarks.rightEye)
		else { return nil }
		return max(left, right)
	}

	/// Pupil shift within the eye, as a fraction of eye width: (pupil.x - eyeCentre.x)
	/// / eyeWidth per eye, averaged across the usable eyes. Positive means the pupils
	/// sit toward +x in landmark space, which reads as the person's own left — the
	/// same polarity as yaw, where a leftward turn increases the angle.
	package static func gazeOffset(_ landmarks: VNFaceLandmarks2D?) -> Double? {
		func shift(eye: VNFaceLandmarkRegion2D?, pupil: VNFaceLandmarkRegion2D?) -> Double? {
			guard let outline = eye?.normalizedPoints, outline.count >= 2,
				let dots = pupil?.normalizedPoints, !dots.isEmpty
			else { return nil }
			var minX = outline[0].x
			var maxX = minX
			for point in outline.dropFirst() {
				minX = min(minX, point.x)
				maxX = max(maxX, point.x)
			}
			guard maxX - minX >= 1e-3 else { return nil }
			let pupilX = dots.reduce(0.0) { $0 + $1.x } / Double(dots.count)
			return (pupilX - (minX + maxX) / 2) / (maxX - minX)
		}
		let left = shift(eye: landmarks?.leftEye, pupil: landmarks?.leftPupil)
		let right = shift(eye: landmarks?.rightEye, pupil: landmarks?.rightPupil)
		if let left, let right { return (left + right) / 2 }
		return left ?? right
	}

	/// Mouth openness — the inner-lip box's height over the mouth's width. Near 0 closed,
	/// well above 0.3 with the mouth open. Normalised by mouth width so it's scale-free.
	package static func mouthOpenness(_ landmarks: VNFaceLandmarks2D?) -> Float? {
		regionAspectRatio(landmarks?.innerLips)
	}
}
