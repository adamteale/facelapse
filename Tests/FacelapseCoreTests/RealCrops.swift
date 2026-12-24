import XCTest
@testable import FacelapseCore

/// Real face crops for the tests that need Vision to find an actual face.
/// Read-only, and only on a machine whose cache has some.
enum RealCrops {
    /// The first crop Vision can read, with its landmarks. Skips when the
    /// cache is empty or none of the first few crops shows a usable face.
    static func firstReadable() throws -> (faceUUID: String, data: Data, points: [CGPoint]) {
        let raw = CropCache().directory.appendingPathComponent("raw", isDirectory: true)
        let fm = FileManager.default
        // Shard folders only: raw/ also holds .DS_Store and JSON sidecars.
        let shards = ((try? fm.contentsOfDirectory(
            at: raw, includingPropertiesForKeys: [.isDirectoryKey])) ?? [])
            .filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }
            .sorted { $0.path < $1.path }
        let crops = shards.lazy.flatMap { shard in
            ((try? fm.contentsOfDirectory(at: shard, includingPropertiesForKeys: nil)) ?? [])
                .filter { $0.pathExtension == "jpg" }
                .sorted { $0.path < $1.path }
        }.prefix(10)
        guard !crops.isEmpty else { throw XCTSkip("no crops in cache") }
        for url in crops {
            if let data = try? Data(contentsOf: url),
               let points = FaceLandmarks.extract(fromCropData: data) {
                return (url.deletingPathExtension().lastPathComponent, data, points)
            }
        }
        throw XCTSkip("Vision found no face in the first few crops")
    }
}
