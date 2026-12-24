import CoreGraphics
import Foundation
import Vision

/// Where the features are in a crop, for morphing one photo into the next.
/// Apple's own points, so every Mac can make them: on 180 real crops they
/// were within 1 to 2 pixels of MediaPipe's (2026-12-24).
public enum FacePoints {
    /// The size of the space the points are in, whatever size the crop is.
    public static let space = CGSize(width: 512, height: 512)
    public static let count = 88
    /// Crops have the eyes at a fixed place. A face further off than this is
    /// someone else, or a wrong reading.
    static let maxOffset = 50.0

    /// Always in the same order, y down; nil when the crop's face can't be read.
    public static func find(in crop: CGImage) -> [CGPoint]? {
        let request = VNDetectFaceLandmarksRequest()
        request.constellation = .constellation76Points
        try? VNImageRequestHandler(cgImage: crop).perform([request])
        let eyes = CGPoint(x: 0.5 * space.width, y: 0.45 * space.height)
        return (request.results ?? []).compactMap { face -> (points: [CGPoint], offset: Double)? in
            guard let all = face.landmarks?.allPoints, all.pointCount == 76 else { return nil }
            let points = all.pointsInImage(imageSize: space)
                .map { CGPoint(x: $0.x, y: space.height - $0.y) }
            // The corners of both eyes.
            let corners = [0, 1, 7, 8].map { points[$0] }
            return (points, hypot(corners.map(\.x).reduce(0, +) / 4 - eyes.x,
                                  corners.map(\.y).reduce(0, +) / 4 - eyes.y))
        }
        .filter { $0.offset <= maxOffset }
        .min { $0.offset < $1.offset }.map { withForehead($0.points) }
    }

    /// Apple's points end at the eyebrows, where a morph fades out, so the
    /// brows showed double. This repeats them higher up, on the forehead.
    private static func withForehead(_ points: [CGPoint]) -> [CGPoint] {
        func middle(_ range: Range<Int>) -> CGPoint {
            CGPoint(x: points[range].map(\.x).reduce(0, +) / Double(range.count),
                    y: points[range].map(\.y).reduce(0, +) / Double(range.count))
        }
        let eyes = middle(0..<14), mouth = middle(26..<40)
        return points + points[14..<26].map {
            CGPoint(x: $0.x + (eyes.x - mouth.x) * 0.7, y: $0.y + (eyes.y - mouth.y) * 0.7)
        }
    }
}

extension CropCache {
    /// The points of the crop at `url`, found once and kept under `points/`
    /// until that crop changes. Straightened crops have their features
    /// elsewhere, so every version of a photo has its own.
    public func facePoints(of url: URL) -> [CGPoint]? {
        let saved = pointsURL(of: url)
        if let saved, modified(saved) >= modified(url),
           let data = try? Data(contentsOf: saved),
           let points = try? JSONDecoder().decode([CGPoint].self, from: data),
           points.count == FacePoints.count {
            return points
        }
        guard let crop = TimelapseExporter.decodedImage(url),
              let points = FacePoints.find(in: crop) else { return nil }
        if let saved, let data = try? JSONEncoder().encode(points) {
            _ = try? writeAtomic(data, to: saved)
        }
        return points
    }

    /// Where the points of the crop at `url` are kept; nil outside this cache.
    public func pointsURL(of url: URL) -> URL? {
        let root = directory.standardizedFileURL.path + "/", path = url.standardizedFileURL.path
        guard path.hasPrefix(root) else { return nil }
        return directory.appendingPathComponent("points/\(path.dropFirst(root.count)).json")
    }

    private func modified(_ url: URL) -> Date {
        // Not from the URL, which remembers an earlier answer.
        (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate]
            as? Date ?? .distantPast
    }
}
