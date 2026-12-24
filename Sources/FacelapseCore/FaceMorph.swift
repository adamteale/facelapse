import Foundation
import CoreGraphics
import Vision
import ImageIO

/// Delaunay triangulation (Bowyer–Watson). Pure, deterministic. Used ONCE to
/// triangulate the canonical 76-point face layout; the index triples are then
/// reused for every frame pair (Vision's landmark topology is fixed, so the
/// triangulation is stable across all aligned crops).
public enum Delaunay {
    public struct Triangle: Equatable, Sendable {
        public let a: Int, b: Int, c: Int
        public init(_ a: Int, _ b: Int, _ c: Int) { self.a = a; self.b = b; self.c = c }
    }

    /// Triangulate point indices. Returns [] for degenerate input
    /// (fewer than 3 points, or all collinear).
    public static func triangulate(_ pts: [CGPoint]) -> [Triangle] {
        guard pts.count >= 3 else { return [] }

        // Super-triangle: large enough to contain all points.
        var minX = Double.infinity, minY = Double.infinity
        var maxX = -Double.infinity, maxY = -Double.infinity
        for p in pts {
            minX = min(minX, p.x); maxX = max(maxX, p.x)
            minY = min(minY, p.y); maxY = max(maxY, p.y)
        }
        let dx = max(maxX - minX, 1), dy = max(maxY - minY, 1)
        let dmax = max(dx, dy) * 20
        let midx = (minX + maxX) / 2, midy = (minY + maxY) / 2
        let superA = CGPoint(x: midx - dmax, y: midy - dmax)
        let superB = CGPoint(x: midx + dmax, y: midy - dmax)
        let superC = CGPoint(x: midx, y: midy + dmax)
        var all = pts + [superA, superB, superC]
        let n = pts.count
        var triangles: [Triangle] = [Triangle(n, n + 1, n + 2)]

        for i in 0..<n {
            var bad: [Triangle] = []
            var edges: [(Int, Int)] = []
            for t in triangles {
                if inCircumcircle(all[t.a], all[t.b], all[t.c], all[i]) {
                    bad.append(t)
                    edges += [(t.a, t.b), (t.b, t.c), (t.c, t.a)]
                }
            }
            triangles.removeAll { bad.contains($0) }
            // Boundary edges = edges not shared by two bad triangles.
            for (j, e1) in edges.enumerated() where !edges.enumerated().contains(where: { j2, e2 in
                j2 != j && ((e1.0 == e2.1 && e1.1 == e2.0))
            }) {
                triangles.append(Triangle(e1.0, e1.1, i))
            }
        }
        // Drop any triangle touching the super-triangle.
        return triangles.filter { $0.a < n && $0.b < n && $0.c < n }
    }

    private static func inCircumcircle(_ a: CGPoint, _ b: CGPoint, _ c: CGPoint, _ p: CGPoint) -> Bool {
        let ax = a.x - p.x, ay = a.y - p.y
        let bx = b.x - p.x, by = b.y - p.y
        let cx = c.x - p.x, cy = c.y - p.y
        let d = (ax * ax + ay * ay) * (bx * cy - by * cx)
               - (bx * bx + by * by) * (ax * cy - ay * cx)
               + (cx * cx + cy * cy) * (ax * by - ay * bx)
        return d > 0
    }
}

/// The canonical face mesh: a 76-point layout (Vision's fixed topology, in
/// crop-pixel space of one reference aligned crop) + Delaunay index triples
/// computed ONCE. Every aligned crop's landmarks use the same index order,
/// so one mesh serves all frame pairs.
public struct CanonicalFaceMesh: Codable, Equatable, Sendable {
    public let points: [CGPoint]
    public let triangles: [[Int]]

    public static func build(reference: [CGPoint]) -> CanonicalFaceMesh {
        let tris = Delaunay.triangulate(reference)
        return CanonicalFaceMesh(
            points: reference,
            triangles: tris.map { [$0.a, $0.b, $0.c] })
    }
}

/// Vision-based 76-point landmark extraction from a single-face ALIGNED
/// crop. No DB-rect guidance needed: the crop contains exactly one face.
/// This replaces the old "bake sidecars at materialize" plan — landmarks are
/// computed on demand from existing crops (cloud frames included) and can be
/// cached next to them.
public enum FaceLandmarks {
    /// Ordered 76-point layout in crop pixel space, or nil when Vision finds
    /// no usable face. Applies the upright guard (rotates a 180° content
    /// face about the eye-line midpoint, same rule as FaceAligner).
    public static func extract(fromCropData data: Data) -> [CGPoint]? {
        let options = [kCGImageSourceShouldCacheImmediately: true] as CFDictionary
        guard let source = CGImageSourceCreateWithData(data as CFData, options),
              let image = CGImageSourceCreateImageAtIndex(source, 0, options)
        else { return nil }
        return extract(from: image)
    }

    public static func extract(from image: CGImage) -> [CGPoint]? {
        let request = VNDetectFaceLandmarksRequest()
        let handler = VNImageRequestHandler(cgImage: image, orientation: .up, options: [:])
        try? handler.perform([request])
        guard let observation = request.results?.max(by: {
            $0.boundingBox.width * $0.boundingBox.height
                < $1.boundingBox.width * $1.boundingBox.height
        }), let landmarks = observation.landmarks,
           let all = landmarks.allPoints,
           all.pointCount >= 68
        else { return nil }

        let size = CGSize(width: image.width, height: image.height)
        let pts = all.pointsInImage(imageSize: size)   // top-left pixel space
        guard pts.count >= 68 else { return nil }

        // Upright guard: mouth centroid must sit BELOW the eye line (y-down).
        // Empirical allPoints layout (GazeAnalysis verification, 8 crops
        // unanimous): eyes 0-13 (corners 0,1,7,8; pupils 6,13), outerLips
        // 26-39, faceContour 59-75 — NOT dlib-68 ordering.
        let eyeY = (pts[0].y + pts[1].y + pts[7].y + pts[8].y) / 4
        let mouthPts = pts[26...39]
        let mouthY = mouthPts.reduce(0.0) { $0 + $1.y } / Double(mouthPts.count)
        var out = Array(pts.prefix(76))
        if mouthY < eyeY {
            // Content rotated 180°: rotate all points π about the eye-line
            // midpoint (x-mirror + y-mirror about that center).
            let midX = (out[0].x + out[7].x) / 2
            out = out.map { CGPoint(x: 2 * midX - $0.x, y: 2 * eyeY - $0.y) }
        }
        return out
    }

    /// Delaunay mesh over a landmark set (used once to build the canonical
    /// mesh from a reference crop).
    public static func mesh(for points: [CGPoint]) -> CanonicalFaceMesh {
        CanonicalFaceMesh.build(reference: points)
    }
}

extension FaceLandmarks {
    /// Pose frontalization : invert the head's horizontal
    /// rotation by un-foreshortening the landmark set about the face midline
    /// (midpoint of the inner eye corners) by 1/cos(yaw).
    ///
    /// This is the cheap 2D approximation of rotating the head to face the
    /// camera: it re-centers the nose midline and un-compresses the far
    /// side. It cannot invent hidden geometry (a strong profile stays a
    /// stretched profile), so yaw is clamped to ±`maxAbsYaw` radians.
    /// Roll and scale are already normalized by the aligner; y is untouched.
    public static func poseFrontalized(
        _ points: [CGPoint], yaw: Double, maxAbsYaw: Double = 0.6
    ) -> [CGPoint] {
        guard points.count >= 14 else { return points }
        let clamped = max(-maxAbsYaw, min(maxAbsYaw, yaw))
        guard abs(clamped) > 1e-4 else { return points }
        let scale = 1.0 / cos(clamped)
        // Inner eye corners ≈ midline (dense and sparse layouts differ).
        let (innerA, innerB) = points.count == DenseLandmarkSidecar.expectedCount
            ? (133, 362) : (1, 8)
        let midX = (points[innerA].x + points[innerB].x) / 2
        return points.map { CGPoint(x: midX + ($0.x - midX) * scale, y: $0.y) }
    }
}
