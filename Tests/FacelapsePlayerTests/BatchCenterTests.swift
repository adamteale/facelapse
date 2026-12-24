import Combine
import FacelapseTestSupport
import XCTest
@testable import FacelapseCore
@testable import facelapse_player

/// Batch jobs end to end, on a fake library and a sandbox cache. Every frame
/// already has its crop, so nothing asks Photos for an image, and the pose
/// workers are shell scripts standing in for LivePortrait and MediaPipe.
final class BatchCenterTests: XCTestCase {
    private var sandbox: SandboxCache!
    private var library: FakePhotosLibrary!
    private var center: BatchCenter!
    private var cache: CropCache { sandbox.cache }
    private var tools: URL { sandbox.root.appendingPathComponent("liveportrait") }

    override func setUpWithError() throws {
        sandbox = SandboxCache("batch")
        library = try FakePhotosLibrary(at: sandbox.root.appendingPathComponent("Photos.sqlite"))
        center = BatchCenter(cache: cache)
        center.attach(database: try PhotoLibraryDB(copyAt: library.url))
        center.livePortraitRepo = tools.path
    }

    override func tearDown() {
        center.jobs.forEach(center.cancel)
        for name in ["PYTHON", "SCRIPT", "MODEL"] { unsetenv("FACELAPSE_MP_\(name)") }
        library.close()
        sandbox.remove()
    }

    // MARK: - Helpers

    private func person(_ pk: Int64) -> Person {
        Person(id: pk, fullName: "P\(pk)", displayName: "P\(pk)", faceCount: 1,
               keyFacePK: nil, keyFaceUUID: nil)
    }

    /// A person whose faces "<pk>F<i>" have crops; the first `turned` of them
    /// are turned enough to need pose-normalizing.
    @discardableResult
    private func addPerson(_ pk: Int64, faces: Int, turned: Int = 0) throws -> [String] {
        try library.addPerson(pk, name: "P\(pk)", faceCount: faces)
        return try (0..<faces).map { i in
            var face = FakePhotosLibrary.Face(
                "\(pk)F\(i)", person: pk, date: 1_600_000_000 + Double(i) * 86_400)
            face.yaw = i < turned ? 0.3 : 0.01
            try library.add(face)
            let shade = 0.3 + 0.4 * Double(i) / Double(max(1, faces))
            try sandbox.write(
                TestCrops.jpeg((shade, 0.4, 0.5), square: (0.9, 0.8, shade)),
                faceUUID: face.uuid, tier: "raw")
            return face.uuid
        }
    }

    private func exists(_ faceUUID: String, _ tier: String) -> Bool {
        FileManager.default.fileExists(atPath: cache.cropURL(faceUUID: faceUUID, tier: tier).path)
    }

    private func wait(
        _ what: String, timeout: Double = 15, until condition: () -> Bool,
        file: StaticString = #filePath, line: UInt = #line
    ) {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition(), Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        XCTAssertTrue(condition(), "timed out: \(what)", file: file, line: line)
    }

    private func finish(
        _ job: BatchJob?, file: StaticString = #filePath, line: UInt = #line
    ) throws {
        let job = try XCTUnwrap(job, file: file, line: line)
        wait("job to end", until: { job.phase.isTerminal }, file: file, line: line)
    }

    // MARK: - Materialize

    func testOpeningAPersonGradesTheirCropsOnce() throws {
        let faces = try addPerson(1, faces: 4)
        let job = center.ensureMaterializeJob(person: person(1))
        try finish(job)
        XCTAssertEqual(job.phase, .done, job.progressText)
        XCTAssertEqual(job.frames.map(\.faceUUID), faces)
        XCTAssertEqual(Set(job.looks.keys), Set(faces))
        for face in faces { XCTAssertTrue(exists(face, "fixed"), face) }

        // Reopening must leave the graded tier alone.
        let graded = cache.cropURL(faceUUID: faces[0], tier: "fixed")
        try Data("untouched".utf8).write(to: graded)
        XCTAssertTrue(center.ensureMaterializeJob(person: person(1)) === job)
        XCTAssertEqual(job.phase, .running)
        try finish(job)
        XCTAssertEqual(job.phase, .done, job.progressText)
        XCTAssertEqual(try Data(contentsOf: graded), Data("untouched".utf8))

        // Unless the last color pass was cut short.
        cache.beginColorPass(personPK: 1)
        center.ensureMaterializeJob(person: person(1))
        try finish(job)
        XCTAssertNotEqual(try Data(contentsOf: graded), Data("untouched".utf8))
        XCTAssertFalse(cache.needsColorPass(
            personPK: 1, after: MaterializeResult(), cachedFrames: job.frames))
    }

    /// Colour matching starts once every photo is counted, and can take
    /// minutes: it has to say so rather than sit on a full bar.
    func testTheStageAfterTheCountHasAName() throws {
        try addPerson(1, faces: 4)
        try addPerson(2, faces: 1)
        try addPerson(3, faces: 1)
        let job = center.ensureMaterializeJob(person: person(1))
        center.ensureMaterializeJob(person: person(2))
        let queued = center.ensureMaterializeJob(person: person(3))
        XCTAssertEqual(queued.stageText, "waiting for another batch to finish")

        var afterCount: (text: String, fraction: Double?)?
        let watch = job.$materializing.filter { !$0 }.first()
            .receive(on: DispatchQueue.main)
            .sink { _ in afterCount = (job.stageText, job.stageFraction) }
        defer { watch.cancel() }
        try finish(job)
        XCTAssertEqual(afterCount?.text, "matching colours")
        XCTAssertNil(try XCTUnwrap(afterCount).fraction)
        XCTAssertEqual(job.stageText, "4 photos ready")
        try finish(queued)
    }

    /// Every row settles. Outcomes used to be inferred from counter changes,
    /// and when several workers reported close together some rows were
    /// skipped for good (23 of these 300, typically).
    func testEveryRowGetsItsFinalStatus() throws {
        try library.addPerson(1, name: "P1")
        let crop = try TestCrops.jpeg((0.5, 0.4, 0.3), square: (0.9, 0.8, 0.7))
        for i in 0..<300 {
            let face = FakePhotosLibrary.Face(
                "F\(i)", person: 1, date: 1_600_000_000 + Double(i) * 86_400)
            try library.add(face)
            for tier in ["raw", "fixed"] {
                try sandbox.write(crop, faceUUID: face.uuid, tier: tier)
            }
        }
        let job = center.ensureMaterializeJob(person: person(1))
        try finish(job)
        XCTAssertEqual(job.phase, .done, job.progressText)
        XCTAssertEqual(job.rows.count, 300)
        XCTAssertEqual(job.rows.filter { $0.status != "ok" }.count, 0)
    }

    func testTwoJobsRunAtOnceAndTheRestFollow() throws {
        for pk in Int64(1)...4 { try addPerson(pk, faces: 2) }
        let jobs = (Int64(1)...4).map { center.ensureMaterializeJob(person: person($0)) }
        XCTAssertEqual(jobs.map(\.phase), [.running, .running, .waiting, .waiting])
        XCTAssertTrue(center.ensureMaterializeJob(person: person(1)) === jobs[0],
                      "reopening a person joins their running job")
        XCTAssertEqual(center.jobs.count, 4)

        var mostAtOnce = 0
        center.onJobPulse = { [unowned self] _, _ in
            mostAtOnce = max(mostAtOnce, center.runningCount)
        }
        for job in jobs { try finish(job) }
        XCTAssertEqual(jobs.map(\.phase), [.done, .done, .done, .done])
        XCTAssertEqual(mostAtOnce, 2)
    }

    func testCancellingAQueuedJobLetsTheNextOneRun() throws {
        for pk in Int64(1)...4 { try addPerson(pk, faces: 2) }
        let jobs = (Int64(1)...4).map { center.ensureMaterializeJob(person: person($0)) }
        center.cancel(jobs[2])
        XCTAssertEqual(jobs[2].phase, .cancelled)
        for job in jobs { try finish(job) }
        XCTAssertEqual(jobs.map(\.phase), [.done, .done, .cancelled, .done])
        XCTAssertTrue(jobs[2].frames.isEmpty, "it never started")
    }

    func testACancelledRunCanBeReopened() throws {
        let faces = try addPerson(1, faces: 3)
        let job = center.ensureMaterializeJob(person: person(1))
        center.cancel(job)
        XCTAssertEqual(job.phase, .running, "ends once its workers have stopped")
        try finish(job)
        XCTAssertEqual(job.phase, .cancelled)
        XCTAssertFalse(exists(faces[0], "fixed"), "no color pass after a cancel")

        center.ensureMaterializeJob(person: person(1))
        try finish(job)
        XCTAssertEqual(job.phase, .done, job.progressText)
        XCTAssertTrue(exists(faces[0], "fixed"))
    }

    func testJobsThatCannotRunSayWhy() throws {
        try library.addPerson(1, name: "P1")
        let empty = center.ensureMaterializeJob(person: person(1))
        try finish(empty)
        XCTAssertEqual(empty.phase, .failed)
        XCTAssertTrue(empty.emptyResult)

        let offline = BatchCenter(cache: cache)
        let job = offline.ensureMaterializeJob(person: person(1))
        XCTAssertEqual(job.phase, .failed)
        XCTAssertEqual(job.progressText, "library index unavailable")
    }

    // MARK: - Pose-normalize

    private func script(_ url: URL, _ body: String) throws {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("#!/bin/sh\n\(body)\n".utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
    }

    /// Stand-in for run_frontalize.py: $2 driving, $3 source list, $4 output.
    /// Notes each source in `rendered`, and renders all but `failing`.
    private func installPoseWorker(failing: String = "none", then last: String = "") throws {
        try script(tools.appendingPathComponent(".venv/bin/python"), """
            echo "$4" >> staging
            n=0
            while read -r src || [ -n "$src" ]; do
              n=$((n + 1)); name=$(basename "$src" .jpg)
              echo "$name" >> rendered
              [ "$name" = "\(failing)" ] || cp "$src" "$4/$name--driving.jpg"
              echo "[$n/9] $name"
            done < "$3"
            \(last)
            """)
    }

    /// Stand-in for mp_realign.py, with a fixed verdict per face.
    private func installRealign(_ verdicts: [String: String]) throws {
        let results = verdicts.map {
            "{\"file\": \"\($0.key).jpg\", \"uuid\": \"\($0.key)\", \"status\": \"\($0.value)\"}"
        }.joined(separator: ", ")
        let report = "{\"n\": 0, \"ok\": 0, \"already\": 0, \"fail\": 0, \"results\": [\(results)]}"
        let python = sandbox.root.appendingPathComponent("realign")
        try script(python, "cat <<'EOF'\n\(report)\nEOF")
        for name in ["PYTHON", "SCRIPT", "MODEL"] {
            setenv("FACELAPSE_MP_\(name)", python.path, 1)
        }
    }

    private func lines(_ name: String) -> [String] {
        let text = try? String(contentsOf: tools.appendingPathComponent(name), encoding: .utf8)
        return (text ?? "").split(separator: "\n").map(String.init)
    }

    func testPoseRunKeepsOnlyTrustedRendersAndResumes() throws {
        let faces = try addPerson(1, faces: 6, turned: 5)
        try installPoseWorker(failing: faces[4])
        // Face 3 is missing from the report: rendered, but never measured.
        try installRealign([faces[0]: "ok", faces[1]: "already", faces[2]: "fail"])
        cache.storeLandmarks(faceUUID: faces[0], points: [CGPoint(x: 1, y: 1)])
        var harvested = false
        center.onJobPulse = { _, event in
            if case .harvest = event { harvested = true }
        }

        let first = try XCTUnwrap(center.startFrontalize(person: person(1)))
        XCTAssertTrue(center.startFrontalize(person: person(1)) === first, "one at a time")
        try finish(first)
        XCTAssertEqual(first.phase, .done, first.progressText)
        XCTAssertEqual(Set(lines("rendered")), Set(faces[0..<5]), "turned faces only")
        XCTAssertEqual(faces.map { exists($0, "frontal") },
                       [true, true, false, false, false, false])
        XCTAssertEqual(first.progressText, "2 of 5 faces straightened; the rest keep the original")
        XCTAssertTrue(harvested)
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: cache.landmarksURL(for: faces[0]).path),
            "landmarks measured on the old pixels must go")
        XCTAssertEqual(Set(lines("staging")).count, 1)
        for path in lines("staging") {
            XCTAssertFalse(FileManager.default.fileExists(atPath: path), "staging left behind")
        }

        // Again: only the faces still without a frontal crop.
        try FileManager.default.removeItem(at: tools.appendingPathComponent("rendered"))
        let second = try XCTUnwrap(center.startFrontalize(person: person(1)))
        XCTAssertFalse(second === first)
        XCTAssertEqual(center.jobs.count, 1, "the finished job leaves the list")
        try finish(second)
        XCTAssertEqual(Set(lines("rendered")), Set(faces[2..<5]))
    }

    func testPoseRunWithNothingToDoLaunchesNothing() throws {
        try addPerson(1, faces: 2)
        try installPoseWorker()
        let job = center.startFrontalize(person: person(1))
        try finish(job)
        XCTAssertEqual(job?.phase, .done)
        XCTAssertEqual(lines("rendered"), [])
    }

    func testPoseRunWithoutLivePortraitFails() throws {
        try addPerson(1, faces: 2, turned: 1)
        let job = center.startFrontalize(person: person(1))
        try finish(job)
        XCTAssertEqual(job?.phase, .failed)
    }

    func testCancelStopsTheWorkersAndKeepsNothing() throws {
        let faces = try addPerson(1, faces: 3, turned: 2)
        try installPoseWorker(then: "echo $$ >> pids; exec sleep 30")
        try installRealign([faces[0]: "ok", faces[1]: "ok"])
        let job = try XCTUnwrap(center.startFrontalize(person: person(1)))
        wait("both workers", until: { lines("pids").count == 2 })
        center.cancel(job)
        try finish(job)
        XCTAssertEqual(job.phase, .cancelled)
        for pid in lines("pids").compactMap(Int32.init) {
            XCTAssertEqual(kill(pid, 0), -1, "worker \(pid) is still running")
        }
        XCTAssertEqual(faces.filter { exists($0, "frontal") }, [])
        for path in lines("staging") {
            XCTAssertFalse(FileManager.default.fileExists(atPath: path), "staging left behind")
        }
    }

    /// The pose job's staging folders for a person, in the temp folder.
    private func stagingFolders(person pk: Int64) -> Set<String> {
        let names = (try? FileManager.default
            .contentsOfDirectory(atPath: NSTemporaryDirectory())) ?? []
        return Set(names.filter { $0.hasPrefix("facelapse-frontal-\(pk)-") })
    }

    /// cancel() has no process to stop yet, so it reports "cancelled" on the
    /// spot. The preparation must then launch nothing and keep no staging.
    func testCancelDuringPreparationLaunchesNothing() throws {
        try addPerson(1, faces: 3, turned: 2)
        try installPoseWorker()
        try installRealign([:])
        let stagingBefore = stagingFolders(person: 1)
        center.onJobPulse = { job, event in
            // The frame list is in, the workers are not out yet.
            if case .rowsChanged = event { job.cancel() }
        }
        let job = try XCTUnwrap(center.startFrontalize(person: person(1)))
        try finish(job)
        let preparation = try XCTUnwrap(job.frontalPreparation)
        let prepared = expectation(description: "preparation ends")
        Task { await preparation.value; prepared.fulfill() }
        wait(for: [prepared], timeout: 15)

        XCTAssertEqual(job.phase, .cancelled)
        // Launching sets these before any worker runs, so no wait is needed.
        XCTAssertEqual(job.totalCount, 0, "workers were launched")
        XCTAssertTrue(job.progressText.contains("cancelled"), job.progressText)
        XCTAssertEqual(lines("rendered"), [])
        XCTAssertEqual(
            stagingFolders(person: 1).subtracting(stagingBefore), [], "staging left behind")
    }
}
