import Foundation
import FacelapseCore
import CoreGraphics
import ImageIO
import Vision
import Photos

func fileSizeString(_ url: URL) -> String {
    let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0
    return ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .file)
}

func circDiff(_ a: Double, _ b: Double) -> Double {
    var d = fmod(a - b, 2 * Double.pi)
    if d > Double.pi { d -= 2 * Double.pi }
    if d < -Double.pi { d += 2 * Double.pi }
    return abs(d)
}

func meanPoint(_ pts: UnsafePointer<CGPoint>, count: Int) -> CGPoint {
    var sumX: CGFloat = 0, sumY: CGFloat = 0
    for i in 0..<count { sumX += pts[i].x; sumY += pts[i].y }
    return CGPoint(x: sumX / CGFloat(count), y: sumY / CGFloat(count))
}

extension DateFormatter {
    static let isoUTC: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd"
        f.timeZone = TimeZone(secondsFromGMT: 0)
        return f
    }()
}

func printUsage() {
    print("""
    facelapse — Face-aging timelapse from the Apple Photos face index

    USAGE:
        facelapse status                  Show live database + snapshot state
        facelapse people [--limit N] [--refresh]
                                          List named people by face count
        facelapse curate NAME|PK          Curation stats for a person
        facelapse thumbnail NAME|PK PATH  Extract picker thumbnail JPEG
        facelapse sheet NAME|PK [--sample N] [--out DIR] [--skip-vision]
                                          Aligned-contact sheet + debug overlays
        facelapse calibrate NAME|PK       Measure DB coordinate convention vs Vision
        facelapse materialize NAME|PK [--max N]
                                          Render + cache aligned crops (resumable)
        facelapse frontalize NAME|PK [--min-yaw D] [--jobs K] [--limit N] [--clear] [--realign-tier]
                                          S3 pose-normalize batch; --realign-tier = mediapipe rigid realign of existing tier crops in place (no re-render)
        facelapse dense NAME|PK           Batch-generate 468-pt mediapipe landmarks for the canonical tier (morphs don't need them)
        facelapse canonical NAME|PK       Bake the experimental canonical tier (template-warped crops; player 'canonical view' toggle)
                                          Aligned-contact sheet + debug overlays
    """)
}

let args = Array(CommandLine.arguments.dropFirst())
setbuf(stdout, nil)  // unbuffered: progress survives kills

if args.isEmpty {
    printUsage()
    exit(2)
}

do {
    switch args[0] {
    case "status":
        let fm = FileManager.default
        let live = PhotoLibraryDB.defaultDatabase()
        let exists = fm.fileExists(atPath: live.path)
        print("live database:  \(live.path)")
        print("  exists:       \(exists)")
        if exists {
            print("  size:         \(fileSizeString(live))")
        }
        print("snapshot dir:   \(PhotoLibraryDB.indexDirectory().path)")
        let snapshot = try PhotoLibraryDB.prepareIndexCopy()
        let copySize = fileSizeString(snapshot)
        print("  snapshot:     \(snapshot.path)")
        print("  size:         \(copySize)")

    case "people":
        var refresh = false
        var limit: Int? = nil
        var i = 1
        while i < args.count {
            switch args[i] {
            case "--refresh":
                refresh = true
                i += 1
            case "--limit":
                let j = i + 1
                guard j < args.count, let n = Int(args[j]), n > 0 else {
                    fputs("error: --limit needs a positive integer\n", stderr)
                    exit(2)
                }
                limit = n
                i = j + 1
            default:
                fputs("error: unknown argument '\(args[i])'\n", stderr)
                printUsage()
                exit(2)
            }
        }

        if refresh {
            let snapshot = try PhotoLibraryDB.prepareIndexCopy(refresh: true)
            print("refreshed snapshot: \(snapshot.path) (\(fileSizeString(snapshot)))")
        }
        let copied = try PhotoLibraryDB.prepareIndexCopy()
        let db = try PhotoLibraryDB(copyAt: copied)

        let people = try db.people(limit: limit)
        print("Named people: \(people.count) (showing up to \(limit ?? people.count))")
        print(String(repeating: "-", count: 72))
        for person in people {
            let key = person.keyFaceUUID.map { String($0.prefix(8)) } ?? "--------"
            print(String(format: "%8d", person.faceCount),
                  " ", key,
                  "  pk=\(person.id)",
                  "  \(person.fullName)")
        }

    case "curate", "thumbnail":
        let command = args[0]
        guard args.count >= 2 else {
            fputs("error: \(command) needs a person NAME or PK argument\n", stderr)
            printUsage()
            exit(2)
        }
        let copied = try PhotoLibraryDB.prepareIndexCopy()
        let db = try PhotoLibraryDB(copyAt: copied)

        // Resolve NAME | PK to a non-optional person (exits with message otherwise).
        // `curate` joins all remaining words into the name; `thumbnail` treats
        // args[1] as the name and args[2] as the output path.
        let person: Person
        let nameArg: String = command == "curate"
            ? args[1...].joined(separator: " ")
            : args[1]
        if let pk = Int(nameArg) {
            guard let found = try db.people().first(where: { $0.id == Int64(pk) }) else {
                fputs("error: no named person with pk=\(pk)\n", stderr)
                exit(1)
            }
            person = found
        } else {
            guard let found = try db.person(named: nameArg) else {
                fputs("error: no named person matches '\(nameArg)'\n", stderr)
                exit(1)
            }
            person = found
        }

        switch command {
        case "curate":
            let frames = try db.frames(personPK: person.id)
            let result = FrameCurator.curate(frames)
            let stats = result.stats
            func date(_ unix: Double?) -> String {
                unix.map {
                    DateFormatter.isoUTC.string(from: Date(timeIntervalSince1970: $0))
                } ?? "—"
            }
            print("person:            \(person.fullName) (pk=\(person.id))")
            print("raw frames:        \(stats.totalFrames)")
            print("after hard filter: \(stats.afterQuality)")
            print("after bursts:      \(stats.afterBurstDedupe)")
            print("after density:     \(stats.finalCount) "
                  + "(\(date(stats.firstDateUNIX)) → \(date(stats.lastDateUNIX)))")
            print("rejections:")
            for reason in RejectionReason.allCases {
                let n = stats.rejectedCounts[reason] ?? 0
                if n > 0 { print("  \(reason.rawValue.padding(toLength: 14, withPad: " ", startingAt: 0)) \(n)") }
            }
            // S4 preview: smooth path over frames actually in cache.
            let cache = CropCache()
            let cached = frames.filter { cache.hasAnyTier($0) }
            if !cached.isEmpty {
                let smooth = SmoothPath.timeline(
                    from: cached, curation: CurationConfig(), looks: cache.looks(for: cached))
                print("smooth path:       \(smooth.frames.count) of \(cached.count) cached "
                      + "(cost \(String(format: "%.2f", smooth.totalCost)), "
                      + "\(smooth.binCount) bins, \(smooth.candidateCount) candidates)")
            }
        case "thumbnail":
            guard person.keyFacePK != nil else {
                fputs("error: person has no key face\n", stderr)
                exit(1)
            }
            let url = URL(fileURLWithPath: args.count > 2
                ? args[2] : "\(person.displayName.isEmpty ? "person" : person.displayName).jpg")
            let jpeg = try db.keyFaceJPEG(for: person)
            try jpeg?.write(to: url)
            print("wrote picker thumbnail (\(jpeg?.count ?? 0) bytes): \(url.path)")
        default:
            break
        }

    case "sheet":
        var sample = 24
        var outPath: String? = nil
        var skipVision = false
        var i = 2
        while i < args.count {
            switch args[i] {
            case "--sample": sample = Int(args[i + 1]) ?? sample; i += 2
            case "--out": outPath = args[i + 1]; i += 2
            case "--skip-vision": skipVision = true; i += 1
            default:
                fputs("error: unknown sheet argument '\(args[i])'\n", stderr)
                printUsage()
                exit(2)
            }
        }
        guard sample > 0 else { fputs("error: --sample must be positive\n", stderr); exit(2) }

        let copied = try PhotoLibraryDB.prepareIndexCopy()
        let db = try PhotoLibraryDB(copyAt: copied)
        let person: Person
        if let pk = Int(args[1]) {
            guard let found = try db.people().first(where: { $0.id == Int64(pk) }) else {
                fputs("error: no named person with pk=\(pk)\n", stderr); exit(1)
            }
            person = found
        } else {
            guard let found = try db.person(named: args[1]) else {
                fputs("error: no named person matches '\(args[1])' (quote multi-word names)\n", stderr); exit(1)
            }
            person = found
        }

        guard AssetLoader.requestLibraryAuthorization() else {
            fputs("error: Photos access not granted\n", stderr)
            exit(1)
        }

        let curated = FrameCurator.curate(try db.frames(personPK: person.id)).frames
        guard curated.count > 0 else {
            fputs("error: no frames survived curation\n", stderr)
            exit(1)
        }
        let count = min(sample, curated.count)
        let strideStep = count > 1 ? Double(curated.count - 1) / Double(count - 1) : 0
        let selected = (0..<count).map { k in
            curated[min(curated.count - 1, Int(round(Double(k) * strideStep)))]
        }

        let slug = person.displayName.isEmpty
            ? "person-pk-\(person.id)"
            : person.displayName.replacingOccurrences(of: "/", with: "-")
        let dir = URL(fileURLWithPath: outPath ?? "/tmp/facelapse/sheet/\(slug)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        var rows: [String] = []
        var visionFailures = 0
        for (index, frame) in selected.enumerated() {
            let image = try AssetLoader.loadImage(assetUUID: frame.assetUUID)
            var pupilPoints: (CGPoint, CGPoint)? = nil
            var mouthPoint: CGPoint? = nil
            var observation: VNFaceObservation? = nil
            var method = "vision"
            let cropImage: CGImage
            if skipVision {
                cropImage = try FaceAligner.alignFromDatabaseRect(frame: frame, image: image).image
                method = "dbrect"
            } else {
                do {
                    let detected = try FaceAligner.detectForFrame(frame: frame, image: image)
                    observation = detected.observation
                    pupilPoints = (detected.left, detected.right)
                    mouthPoint = detected.mouth
                    cropImage = try FaceAligner.drawAlignedCrop(
                        image: image,
                        sourceLeft: detected.left, sourceRight: detected.right,
                        mouth: detected.mouth,
                        canonical: FaceAligner.Canonical())
                } catch {
                    visionFailures += 1
                    method = "dbrect(fallback: \(error.localizedDescription))"
                    cropImage = try FaceAligner.alignFromDatabaseRect(frame: frame, image: image).image
                }
            }
            let date = DateFormatter.isoUTC.string(
                from: Date(timeIntervalSince1970: frame.dateUNIX))
            let cropFile = "crop-\(String(format: "%03d", index))-\(date).jpg"
            try ImageOutput.jpegData(from: cropImage)
                .write(to: dir.appendingPathComponent(cropFile))
            let overlayFile = "overlay-\(String(format: "%03d", index))-\(date).jpg"
            if let observation {
                try ImageOutput.jpegData(
                    from: try FaceAligner.debugOverlay(
                        frame: frame, image: image,
                        observation: observation, pupils: pupilPoints,
                        mouth: mouthPoint))
                    .write(to: dir.appendingPathComponent(overlayFile))
            }
            rows.append("""
            <figure class="\(frame.faceUUID == curated.last?.faceUUID ? "latest" : "")">
              <img src="\(cropFile)" alt="frame \(index)">
              <figcaption>#\(index) \(date)<br>q\(String(format: "%.2f", frame.quality)) f\(String(frame.faceUUID.prefix(8))) \(method)</figcaption>
            </figure>
            """)
        }
        let html = """
        <!doctype html><meta charset="utf-8">
        <title>facelapse contact sheet — \(person.fullName)</title>
        <style>
          body { background: #111; color: #ddd; font: 12px monospace; }
          main { display: flex; flex-wrap: wrap; gap: 12px; }
          figure { width: 140px; margin: 0; }
          img { width: 140px; height: 140px; object-fit: cover; }
          figcaption { color: #888; padding-top: 2px; }
        </style>
        <h1>\(person.fullName) — \(selected.count) sample frames</h1>
        <main>\(rows.joined(separator: "\n"))</main>
        """
        let htmlFile = dir.appendingPathComponent("contact.html")
        try html.write(to: htmlFile, atomically: true, encoding: .utf8)
        print("person: \(person.fullName) (pk=\(person.id))")
        print("curated: \(curated.count) frames, sampled \(selected.count), "
              + "vision fallbacks \(visionFailures)")
        print("sheet:   \(htmlFile.path)  ← open in a browser")

    case "calibrate":
        // Empirical determination of the Photos-DB coordinate convention:
        // orientation==1, single-face frames; compare DB center/size vs Vision.
        let copied = try PhotoLibraryDB.prepareIndexCopy()
        let calibrateDB = try PhotoLibraryDB(copyAt: copied)
        let resolved: Person?
        if let pk = Int(args[1]) {
            resolved = try calibrateDB.people().first { $0.id == Int64(pk) }
        } else {
            resolved = try calibrateDB.person(named: args[1])
        }
        guard let person = resolved else {
            fputs("error: person not found for '\(args[1])'\n", stderr)
            exit(1)
        }
        guard AssetLoader.requestLibraryAuthorization() else {
            fputs("error: Photos access not granted\n", stderr); exit(1)
        }
        let targetCount = 60
        var hypotheses: [String: [(Double, Double, Double)]] = [:]  // [ (centerErr, sizeErr, _) ]
        var rollEvidence: [(from: Double, neg: Double)] = []
        var used = 0
        let frames = try calibrateDB.frames(personPK: person.id).filter { $0.orientation == 1 }
        for frame in frames where used < targetCount {
            guard let image = try? AssetLoader.loadImage(assetUUID: frame.assetUUID, maxSize: 512)
            else { continue }
            let request = VNDetectFaceLandmarksRequest()
            let handler = VNImageRequestHandler(cgImage: image, orientation: .up, options: [:])
            guard (try? handler.perform([request])) != nil,
                  let results = request.results, results.count == 1,
                  let obs = results.first else { continue }

            let bbox = obs.boundingBox  // normalized, bottom-left origin
            let vCenter = CGPoint(x: bbox.midX, y: bbox.midY)

            func record(_ name: String, _ dbCenter: CGPoint) {
                let err = hypot(dbCenter.x - vCenter.x, dbCenter.y - vCenter.y)
                let sizeErr = abs(frame.size - (bbox.width + bbox.height) / 2)
                hypotheses[name, default: []].append((err, sizeErr, 0))
            }
            record("x,y        ", CGPoint(x: frame.centerX, y: frame.centerY))
            record("x,1-y      ", CGPoint(x: frame.centerX, y: 1 - frame.centerY))
            record("1-x,y      ", CGPoint(x: 1 - frame.centerX, y: frame.centerY))
            record("1-x,1-y    ", CGPoint(x: 1 - frame.centerX, y: 1 - frame.centerY))

            if let landmarks = obs.landmarks,
               let lp = landmarks.leftPupil, let rp = landmarks.rightPupil,
               lp.pointCount > 0, rp.pointCount > 0 {
                let size = CGSize(width: image.width, height: image.height)
                let leftPts: [CGPoint] = lp.pointsInImage(imageSize: size)
                let rightPts: [CGPoint] = rp.pointsInImage(imageSize: size)
                let l = meanPoint(leftPts, count: Int(lp.pointCount))
                let r = meanPoint(rightPts, count: Int(rp.pointCount))
                let theta = atan2(r.y - l.y, r.x - l.x)  // bottom-left, y-up space
                rollEvidence.append((
                    circDiff(theta, CGFloat(frame.roll)),
                    circDiff(theta, -CGFloat(frame.roll))))
            }
            used += 1
        }
        print("calibration on \(used) single-face orientation==1 frames of \(person.fullName):")
        for (name, rows) in hypotheses.sorted(by: { $0.key < $1.key }) {
            let meanErr = rows.map { $0.0 }.reduce(0, +) / Double(rows.count)
            let meanSize = rows.map { $0.1 }.reduce(0, +) / Double(rows.count)
            let within = rows.filter { $0.0 < 0.12 }.count
            print(String(format: "%@  meanCenterErr=%.3f  meanSizeErr=%.3f  (<0.12: %d/%d)",
                         name, meanErr, meanSize, within, rows.count))
        }
        if !rollEvidence.isEmpty {
            let pos = rollEvidence.map { $0.from }.reduce(0, +) / Double(rollEvidence.count)
            let neg = rollEvidence.map { $0.neg }.reduce(0, +) / Double(rollEvidence.count)
            print(String(format: "roll sign: mean|diff| as-is=%.3f  negated=%.3f (smaller wins)", pos, neg))
        }

        // ---- Phase 2: orientation != 1 mapping hypotheses ----
        func mapCenter(_ table: Int, _ o: Int, _ x: Double, _ y: Double) -> (Double, Double) {
            switch (table, o) {
            case (0, _): return (x, y)              // DB already upright
            case (1, _):                             // raw → upright, mine
                switch o {
                case 2: return (1 - x, y)
                case 3: return (1 - x, 1 - y)
                case 4: return (x, 1 - y)
                case 5: return (y, x)
                case 6: return (y, 1 - x)
                case 7: return (1 - y, 1 - x)
                case 8: return (1 - y, x)
                default: return (x, y)
                }
            case (2, _):                             // raw → upright, osxphotos-style
                switch o {
                case 2: return (1 - x, y)
                case 3: return (1 - x, 1 - y)
                case 4: return (x, 1 - y)
                case 5: return (1 - y, 1 - x)
                case 6: return (1 - y, x)
                case 7: return (y, x)
                case 8: return (y, 1 - x)
                default: return (x, y)
                }
            default: return (x, y)
            }
        }

        let nonUpright = try calibrateDB.frames(personPK: person.id)
            .filter { $0.orientation != 1 }
        var perHyp: [String: [Double]] = ["asis": [], "mine": [], "osx": []]
        
        var nonUsed = 0
        for frame in nonUpright where nonUsed < 45 {
            guard let image = try? AssetLoader.loadImage(assetUUID: frame.assetUUID, maxSize: 512)
            else { continue }
            let request = VNDetectFaceRectanglesRequest()
            let handler = VNImageRequestHandler(cgImage: image, orientation: .up, options: [:])
            guard (try? handler.perform([request])) != nil,
                  let results = request.results, results.count == 1,
                  let obs = results.first else { continue }
            let vCenter = CGPoint(x: obs.boundingBox.midX, y: obs.boundingBox.midY)
            for (table, name) in [(0, "asis"), (1, "mine"), (2, "osx")] {
                let (mx, my) = mapCenter(table, frame.orientation, frame.centerX, frame.centerY)
                perHyp[name]?.append(hypot(mx - Double(vCenter.x), my - Double(vCenter.y)))
            }
            nonUsed += 1
        }
        print("\norientation != 1 (\(nonUsed) frames):")
        for (name, errs) in perHyp.sorted(by: { $0.key < $1.key }) {
            guard !errs.isEmpty else { continue }
            let meanErr = errs.reduce(0, +) / Double(errs.count)
            let within = errs.filter { $0 < 0.12 }.count
            print(String(format: "  %@ meanCenterErr=%.3f (<0.12: %d/%d)",
                         name, meanErr, within, errs.count))
        }

    case "probe":
        // Debug: what does Vision see for one asset UUID (or DB face uuid prefix)?
        let copied = try PhotoLibraryDB.prepareIndexCopy()
        let probeDB = try PhotoLibraryDB(copyAt: copied)
        guard AssetLoader.requestLibraryAuthorization() else {
            fputs("error: Photos access not granted\n", stderr); exit(1)
        }
        // Direct indexed lookup by face/asset UUID prefix.
        guard let frame = try probeDB.frame(uuidPrefix: args[1]) else {
            fputs("error: no frame with uuid prefix '\(args[1])'\n", stderr); exit(1)
        }
        let maxSize = args.count > 2 ? (Int(args[2]) ?? 512) : 1200
        let image = try AssetLoader.loadImage(assetUUID: frame.assetUUID, maxSize: maxSize)
        let detected = try FaceAligner.detectForFrame(frame: frame, image: image)
        let obs = detected.observation
        func f(_ v: NSNumber?) -> String { v.map { String(format: "%.3f", $0.floatValue) } ?? "nil" }
        func g(_ v: VNConfidence) -> String { String(format: "%.3f", v) }
        print("image \(image.width)x\(image.height) (frame orientation \(frame.orientation))")
        print("db: center(\(frame.centerX),\(frame.centerY)) size \(frame.size) roll \(frame.roll) yaw \(frame.yaw)")
        print("chosen bbox: \(detected.observation.boundingBox)")
        print("pupilsTL: L\(detected.left) R\(detected.right)")
        print("mouthTL:  \(detected.mouth.map(String.init(describing:)) ?? "nil")")
        print("vision:   roll \(f(obs.roll)) yaw \(f(obs.yaw)) pitch \(f(obs.pitch)) confidence \(g(obs.confidence))")
        if let t = FaceAligner.similarity(sourceLeft: detected.left, sourceRight: detected.right,
                                         canonical: FaceAligner.Canonical()) {
            let dist = hypot(detected.right.x - detected.left.x, detected.right.y - detected.left.y)
            print("similarity: a=\(t.a) b=\(t.b) c=\(t.c) | pupilDist=\(dist) | scale=\(hypot(t.a, t.b))")
            let crop = try FaceAligner.drawAlignedCrop(
                image: image, sourceLeft: detected.left, sourceRight: detected.right,
                mouth: detected.mouth, canonical: FaceAligner.Canonical())
            try ImageOutput.jpegData(from: crop).write(to: URL(fileURLWithPath: "/tmp/facelapse/probe_crop.jpg"))
            print("crop saved: /tmp/facelapse/probe_crop.jpg")
        }
        // Raw untransformed crop of the chosen bbox (no alignment, no flips):
        // shows what the image content at the chosen face location actually is.
        let b = detected.observation.boundingBox
        let px = CGRect(x: b.minX * CGFloat(image.width),
                        y: b.minY * CGFloat(image.height),
                        width: b.width * CGFloat(image.width),
                        height: b.height * CGFloat(image.height))
        if let cropped = image.cropping(to: px) {
            try ImageOutput.jpegData(from: cropped).write(to: URL(fileURLWithPath: "/tmp/facelapse/probe_raw_bbox.jpg"))
            print("raw bbox crop saved: /tmp/facelapse/probe_raw_bbox.jpg")
        }
        try ImageOutput.jpegData(from: image).write(to: URL(fileURLWithPath: "/tmp/facelapse/probe_decoded.jpg"))
        print("plain decode saved: /tmp/facelapse/probe_decoded.jpg")
        let overlay = try FaceAligner.debugOverlay(
            frame: frame, image: image, observation: detected.observation,
            pupils: (detected.left, detected.right), mouth: detected.mouth)
        try ImageOutput.jpegData(from: overlay).write(to: URL(fileURLWithPath: "/tmp/facelapse/probe_overlay.jpg"))
        print("overlay saved: /tmp/facelapse/probe_overlay.jpg")

        // Ground truth: the raw bytes PHImageManager hands back + its
        // orientation hint. This reveals what space the DB/decoder assume.
        let fetch = PHAsset.fetchAssets(withLocalIdentifiers: [frame.assetUUID], options: nil)
        guard let asset = fetch.firstObject else { fputs("error: asset gone\n", stderr); exit(1) }
        let opts = PHImageRequestOptions()
        opts.isSynchronous = true
        opts.isNetworkAccessAllowed = true
        opts.version = .current
        var wroteRaw = false
        PHImageManager.default().requestImageDataAndOrientation(for: asset, options: opts) {
            data, uti, orientation, info in
            if let data, !wroteRaw {
                try? data.write(to: URL(fileURLWithPath: "/tmp/facelapse/probe_rawdata." + (
                    (uti as String?)?.hasPrefix("public.heic") ?? false ? "heic" : "jpg")))
                print("raw data: \(data.count) bytes UTI \(uti as String? ?? "?") orientation \(orientation.rawValue)")
                wroteRaw = true
            }
        }

    case "materialize":
        var maxFrames: Int? = nil
        var allowNetwork = false  // default: local-only, cloud frames counted & skipped
        var strength = 0.6
        var noRecolor = false
        var i = 2
        while i < args.count {
            switch args[i] {
            case "--max": maxFrames = Int(args[i + 1]); i += 2
            case "--network": allowNetwork = true; i += 1
            case "--strength": strength = Double(args[i + 1]) ?? strength; i += 2
            case "--no-recolor": noRecolor = true; i += 1
            case "--tight-zoom": FaceAligner.Canonical.interEye = 0.30; i += 1
            default:
                fputs("error: unknown materialize argument '\(args[i])'\n", stderr)
                printUsage(); exit(2)
            }
        }
        let copied = try PhotoLibraryDB.prepareIndexCopy()
        let matDB = try PhotoLibraryDB(copyAt: copied)
        let resolved: Person?
        if let pk = Int(args[1]) {
            resolved = try matDB.people().first { $0.id == Int64(pk) }
        } else {
            resolved = try matDB.person(named: args[1])
        }
        guard let person = resolved else {
            fputs("error: person not found for '\(args[1])'\n", stderr); exit(1)
        }
        guard AssetLoader.requestLibraryAuthorization() else {
            fputs("error: Photos access not granted\n", stderr); exit(1)
        }
        var toMaterialize = FrameCurator.hardFiltered(
            try matDB.frames(personPK: person.id))
        toMaterialize.sort { $0.dateUNIX < $1.dateUNIX }
        let cache = CropCache()
        if let maxFrames, maxFrames > 0 { toMaterialize = Array(toMaterialize.prefix(maxFrames)) }
        let already = toMaterialize.filter { cache.has($0) }.count
        print("person:            \(person.fullName) (pk=\(person.id))")
        print("playlist:          \(toMaterialize.count) (\(already) raw crops cached; \(allowNetwork ? "network on" : "LOCAL-ONLY: cloud frames skipped"))")
        print("cache dir:         \(cache.directory.path)")
        FileHandle.standardOutput.write(Data("\n\n".utf8))
        let start = Date()
        var lastPrint = 0
        let result = cache.materialize(
            frames: toMaterialize, allowNetwork: allowNetwork,
            logURL: cache.logURL(personPK: person.id),
            onProgress: { p in
            if p.done - lastPrint >= 25 || p.done == p.total {
                lastPrint = p.done
                let elapsed = max(0.001, Date().timeIntervalSince(start))
                print(String(format: "%d/%d (%.1f/s) ok=%d failed=%d cloud-skipped=%d — %@",
                             p.done, p.total, Double(p.done) / elapsed,
                             p.running.succeeded, p.running.failed, p.running.skippedCloud,
                             isoDayLabel(p.frame.dateUNIX)))
            }
            },
            shouldStop: { false })
        print(String(format: "raw pass done in %.1f s: ok=%d failed=%d cloud=%d",
                     Date().timeIntervalSince(start),
                     result.succeeded, result.failed, result.skippedCloud))
        for (reason, count) in result.failureReasons.sorted(by: { $0.value > $1.value }) {
            print("  [\(count)x] \(reason)")
        }

        // Color pass: stats over raw crops → median reference → fixed tier.
        guard !noRecolor, strength > 0 else { print("color pass skipped"); exit(0) }
        var colorFlow = true
        var cfI = 2
        while cfI < args.count {
            if args[cfI] == "--no-colorflow" { colorFlow = false }
            cfI += 1
        }
        let colorStart = Date()
        let eligible = toMaterialize.filter { cache.has($0) }
        var statsList: [ChannelStats?] = []
        for frame in eligible {
            if let data = try? Data(contentsOf: cache.rawURL(for: frame)),
               let s = ColorNormalizer.stats(forCropData: data) {
                statsList.append(s)
            } else {
                statsList.append(nil)
            }
        }
        if colorFlow {
            let targets = ColorNormalizer.computeTargets(stats: statsList, anchorEvery: 25)
            let fixed = try cache.recolor(frames: eligible, targets: targets, strength: strength)
            print(String(format: "color flow pass done in %.1f s: \(fixed) failures (strength \(strength))",
                         Date().timeIntervalSince(colorStart)))
            exit(0)
        }
        guard let reference = ColorReference.compute(from: statsList.compactMap({ $0 })) else {
            print("color pass: not enough crops (\(statsList.count))"); exit(0)
        }
        try ColorNormalizer.saveReference(
            reference, to: cache.referenceURL(personPK: person.id))
        print("color reference:   mean \(reference.mean.map { String(format: "%.2f", $0) }) "
              + "std \(reference.std.map { String(format: "%.2f", $0) }) from \(statsList.count) crops")
        let failures = try cache.recolor(
            frames: eligible, reference: reference, strength: strength) { done, total, failed, _ in
            if done % 100 == 0 || done == total {
                print("color: \(done)/\(total) (failed \(failed))")
            }
        }
        print(String(format: "color pass done in %.1f s: \(failures) failures "
                     + "(fixed/ tier: \(cache.fixedCount) files, strength \(strength))",
                     Date().timeIntervalSince(colorStart)))

    case "preprobe":
        // Single full-image download with timing — diagnoses download behavior.
        let copied = try PhotoLibraryDB.prepareIndexCopy()
        let preDB = try PhotoLibraryDB(copyAt: copied)
        guard AssetLoader.requestLibraryAuthorization() else {
            fputs("error: Photos access not granted\n", stderr); exit(1)
        }
        // args[1] = date prefix like 2015-06 → find a hardFiltered-representative face uuid.
        var found: Frame? = nil
        if let person = try preDB.people(limit: 1).first {
            found = try preDB.frames(personPK: person.id).first(where: {
                DateFormatter.isoUTC.string(
                    from: Date(timeIntervalSince1970: $0.dateUNIX)).hasPrefix(args[1])
            })
        }
        guard let frame = found else {
            fputs("error: no frame near '\(args[1])'\n", stderr); exit(1)
        }
        let dateLabel = DateFormatter.isoUTC.string(from: Date(timeIntervalSince1970: frame.dateUNIX))
        print("asset: \(frame.assetUUID) date \(dateLabel)")
        print("requesting full image (data request, network on)…")
        let start = Date()
        do {
            let image = try AssetLoader.loadImage(
                assetUUID: frame.assetUUID, maxSize: 1200, allowNetwork: true)
            print("GOT image \(image.width)x\(image.height) in \(Date().timeIntervalSince(start))s")
        } catch {
            print("FAILED in \(Date().timeIntervalSince(start))s: \(error.localizedDescription)")
        }

    case "morph-proto":
        // Visual prototype: render the morph crossfade of playlist pair N
        // at several t values into /tmp/morph-proto/ + an index.html sheet.
        var pairIndex = -1
        var protoT: [Double] = [0.25, 0.5, 0.75]
        var protoCanonical = false
        var pi = 2
        while pi < args.count {
            switch args[pi] {
            case "--pair": pairIndex = Int(args[pi + 1]) ?? -1; pi += 2
            case "--t":
                protoT = args[pi + 1].split(separator: ",").compactMap { Double($0) }
                pi += 2
            case "--canonical": protoCanonical = true; pi += 1
            default:
                fputs("error: unknown morph-proto argument '\(args[pi])'\n", stderr)
                printUsage(); exit(2)
            }
        }
        let mpCopied = try PhotoLibraryDB.prepareIndexCopy()
        let mpDB = try PhotoLibraryDB(copyAt: mpCopied)
        let mpPerson: Person?
        if let pk = Int(args[1]) {
            mpPerson = try mpDB.people().first { $0.id == Int64(pk) }
        } else {
            mpPerson = try mpDB.person(named: args[1])
        }
        guard let mp = mpPerson else {
            fputs("error: person not found\n", stderr); exit(1)
        }
        guard AssetLoader.requestLibraryAuthorization() else {
            fputs("error: Photos access not granted\n", stderr); exit(1)
        }
        let mpCache = CropCache()
        let mpFiltered = FrameCurator.hardFiltered(
            try mpDB.frames(personPK: mp.id), config: .acquisition)
        let mpPlaylist = SmoothPath.select(
            FrameCurator.curate(mpFiltered).frames.filter { mpCache.hasAnyTier($0) }
        ).frames
        guard mpPlaylist.count >= 2 else {
            fputs("error: need >= 2 materialized frames\n", stderr); exit(1)
        }
        if pairIndex < 0 || pairIndex >= mpPlaylist.count - 1 {
            pairIndex = mpPlaylist.count / 2 - 1
        }
        let frameA = mpPlaylist[pairIndex], frameB = mpPlaylist[pairIndex + 1]
        guard let ptsA = mpCache.cropLandmarks(faceUUID: frameA.faceUUID),
              let ptsB = mpCache.cropLandmarks(faceUUID: frameB.faceUUID),
              ptsA.count == ptsB.count,
              let imgA = try? Data(contentsOf: mpCache.cropURL(faceUUID: frameA.faceUUID)),
              let imgB = try? Data(contentsOf: mpCache.cropURL(faceUUID: frameB.faceUUID)),
              let srcA = CGImageSourceCreateWithData(imgA as CFData, nil),
              let srcB = CGImageSourceCreateWithData(imgB as CFData, nil),
              let cgA = CGImageSourceCreateImageAtIndex(srcA, 0, nil),
              let cgB = CGImageSourceCreateImageAtIndex(srcB, 0, nil)
        else {
            fputs("error: crops/landmarks unavailable for pair \(pairIndex)\n", stderr); exit(1)
        }
        let mesh = CanonicalFaceMesh.build(reference: ptsA)
        let outDir = URL(fileURLWithPath: "/tmp/morph-proto")
        try? FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
        func writeJPEG(_ img: CGImage, _ name: String) {
            let dst = outDir.appendingPathComponent(name)
            guard let dest = CGImageDestinationCreateWithURL(
                dst as CFURL, "public.jpeg" as CFString, 1, nil) else { return }
            CGImageDestinationAddImage(dest, img, [
                kCGImageDestinationLossyCompressionQuality: 0.9] as CFDictionary)
            CGImageDestinationFinalize(dest)
        }
        var html = "<html><body style='background:#222'><div style='color:#eee;font-family:monospace'>"
        html += "<p>\(mp.fullName) · pair \(pairIndex): \(frameA.faceUUID.prefix(8)) → \(frameB.faceUUID.prefix(8))\(protoCanonical ? " · canonical-lock" : "")</p>"
        for (label, img) in [("before", cgA), ("after", cgB)] {
            let dst = outDir.appendingPathComponent("\(label).jpg")
            writeJPEG(img, "\(label).jpg")
            html += "<span style='margin:4px'><img src='\(dst.lastPathComponent)' width=200><br>\(label)</span>"
        }
        for t in protoT {
            guard let out = FaceMorphRender.render(
                before: cgA, after: cgB, beforePoints: ptsA, afterPoints: ptsB,
                mesh: mesh, t: t, canonical: protoCanonical) else {
                fputs("error: render failed at t=\(t)\n", stderr); exit(1)
            }
            writeJPEG(out, "t\(Int(t * 100)).jpg")
            let dst = outDir.appendingPathComponent("t\(Int(t * 100)).jpg")
            html += "<span style='margin:4px'><img src='\(dst.lastPathComponent)' width=200><br>t=\(t)</span>"
        }
        html += "</div></body></html>"
        try html.write(to: outDir.appendingPathComponent("index.html"), atomically: true, encoding: .utf8)
        print("wrote \(outDir.path)/index.html (pair \(pairIndex) of \(mpPlaylist.count - 1))")
        print("open it: open \(outDir.path)/index.html")

    case "frontalize":
        // S3 batch: pose-normalize materialized crops via LivePortrait into
        // the frontal/ tier. Resumable (existing outputs skipped), parallel
        // (K driver processes), disk-checked, clearable (--clear).
        var minYaw = 5.0 * .pi / 180  // degrees → radians
        var jobs = 2
        var limit = 0
        var clear = false
        var realignTier = false
        var fi = 2
        while fi < args.count {
            switch args[fi] {
            case "--min-yaw": minYaw = (Double(args[fi + 1]) ?? 5.0) * .pi / 180; fi += 2
            case "--jobs": jobs = max(1, Int(args[fi + 1]) ?? 2); fi += 2
            case "--limit": limit = max(0, Int(args[fi + 1]) ?? 0); fi += 2
            case "--clear": clear = true; fi += 1
            case "--realign-tier": realignTier = true; fi += 1
            default:
                fputs("error: unknown frontalize argument '\(args[fi])'\n", stderr)
                printUsage(); exit(2)
            }
        }
        let fzCopied = try PhotoLibraryDB.prepareIndexCopy()
        let fzDB = try PhotoLibraryDB(copyAt: fzCopied)
        let fzPerson: Person?
        if let pk = Int(args[1]) {
            fzPerson = try fzDB.people().first { $0.id == Int64(pk) }
        } else {
            fzPerson = try fzDB.person(named: args[1])
        }
        guard let fz = fzPerson else {
            fputs("error: person not found\n", stderr); exit(1)
        }
        let fzCache = CropCache()
        let allFrames = FrameCurator.hardFiltered(
            try fzDB.frames(personPK: fz.id), config: .acquisition)
            .filter { fzCache.has($0) }

        if clear {
            var freed: Int64 = 0
            var n = 0
            for f in allFrames where fzCache.hasFrontal(f) {
                let u = fzCache.frontalURL(for: f)
                freed += Int64((try? u.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0)
                try? FileManager.default.removeItem(at: u)
                n += 1
            }
            print("cleared \(n) frontal crops (\(ByteCountFormatter.string(fromByteCount: freed, countStyle: .file))) for \(fz.fullName)")
            exit(0)
        }

        // Resumability: the filesystem IS the state — existing frontal
        // outputs are skipped, so interrupt + rerun continues where it left.
        var candidates = allFrames.filter {
            abs($0.yaw) > minYaw && !fzCache.hasFrontal($0)
        }
        if limit > 0 { candidates = Array(candidates.prefix(limit)) }

        // --realign-tier: mediapipe rigid realign of ALREADY-rendered tier
        // crops, in place — fixes a displaced tier without a GPU re-render
        // (realign-v2). Idempotent:
        // aligned crops are measured and skipped, never double-warped.
        if realignTier {
            guard FrontalRealign.isAvailable else {
                fputs("error: mediapipe toolchain missing — need \(FrontalRealign.venvPython)\n", stderr)
                exit(1)
            }
            let tierPaths = allFrames.filter { fzCache.hasFrontal($0) }
                .map { fzCache.frontalURL(for: $0).path }
            guard !tierPaths.isEmpty else {
                print("nothing to realign (empty frontal tier)"); exit(0)
            }
            print("realign-tier: \(tierPaths.count) crops (mediapipe, in place)…")
            let t0 = Date()
            guard let report = FrontalRealign.realignFiles(tierPaths) else {
                fputs("error: realign pass failed to run\n", stderr); exit(1)
            }
            print("  " + report.summary)
            // Warped crops changed pixels: their landmark sidecars (shared
            // per-face slot, measured on the pre-warp render) are now stale
            // and feed the mesh morph wrong geometry. Drop them — the next
            // cropLandmarks call re-extracts from the canonical pixels.
            // ("already" crops kept their pixels — sidecars stay valid.)
            var sidecarsDropped = 0
            let srm = FileManager.default
            for r in report.results where r.status == "ok" {
                let sidecar = fzCache.landmarksURL(for: r.uuid)
                do { try srm.removeItem(at: sidecar); sidecarsDropped += 1 }
                catch {}
            }
            if sidecarsDropped > 0 { print("  dropped \(sidecarsDropped) stale landmark sidecars") }
            // Gate failures stay displaced by definition — remove them so
            // playback falls back to the canonical raw crop, same semantics
            // as the harvest gate (a resume re-renders them into the tier).
            var removed = 0
            let rfm = FileManager.default
            for r in report.results where !r.adoptable {
                do { try rfm.removeItem(atPath: r.file); removed += 1 }
                catch { print("  remove failed for \(r.uuid.prefix(8))") }
                print("  rejected \(r.uuid.prefix(8)) (\(r.reason ?? "?"))")
            }
            if removed > 0 {
                print("  removed \(removed) gate failures from the tier → raw fallback")
            }
            print("done in \(Int(Date().timeIntervalSince(t0)))s")
            exit(0)
        }

        guard !candidates.isEmpty else {
            print("nothing to frontalize (\(allFrames.count) materialized, all done or below \(minYaw)° yaw)")
            exit(0)
        }

        // Driving frame: the most frontal cached face (min |yaw|, decent q).
        guard let driving = allFrames.filter({ $0.quality >= 0.45 })
            .min(by: { abs($0.yaw) < abs($1.yaw) })
        else { fputs("error: no driving frame available\n", stderr); exit(1) }

        // Disk check: crops are ~50-150 KB each; require 1 GB headroom.
        let freeBytes = (try? fzCache.directory
            .resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?
            .volumeAvailableCapacityForImportantUsage
        if let freeBytes, freeBytes < 1_000_000_000 {
            fputs("error: only \(ByteCountFormatter.string(fromByteCount: freeBytes, countStyle: .file)) free — need ≥ 1 GB\n", stderr)
            exit(1)
        }

        let repoDir = ToolPaths.livePortrait
        let venvPython = ToolPaths.livePortraitPython
        let driver = ToolPaths.script("run_frontalize.py")
        for path in [venvPython, driver] where !FileManager.default.fileExists(atPath: path) {
            fputs("error: missing \(path) — run tools/setup.sh straighten first\n", stderr); exit(1)
        }

        let staging = NSTemporaryDirectory() + "facelapse-frontal-\(Int(Date().timeIntervalSince1970))"
        try? FileManager.default.createDirectory(atPath: staging, withIntermediateDirectories: true)
        let drivingPath = fzCache.rawURL(for: driving).path

        // Round-robin split across K driver processes (each loads models
        // once; 2-3 processes saturate the GPU without thrashing MPS).
        let batches: [[Frame]] = (0..<max(1, jobs)).map { j -> [Frame] in
            candidates.enumerated().compactMap { $0.offset % max(1, jobs) == j ? $0.element : nil }
        }
        print("frontalize: \(candidates.count) crops, \(batches.count) workers, driving \(driving.faceUUID.prefix(8)) (yaw \(String(format: "%+.1f", driving.yaw)))°)")
        let t0 = Date()

        let group = DispatchGroup()
        for (j, batch) in batches.enumerated() where !batch.isEmpty {
            group.enter()
            DispatchQueue.global().async {
                let listPath = "\(staging)/sources-\(j).txt"
                let lines = batch.map { fzCache.rawURL(for: $0).path }.joined(separator: "\n")
                try? lines.write(toFile: listPath, atomically: true, encoding: .utf8)
                let p = Process()
                p.executableURL = URL(fileURLWithPath: venvPython)
                p.arguments = [driver, drivingPath, listPath, staging]
                p.environment = [
                    "PYTORCH_ENABLE_MPS_FALLBACK": "1",
                    "PYTHONPATH": repoDir,
                ]
                p.currentDirectoryURL = URL(fileURLWithPath: repoDir)
                try? p.run()
                p.waitUntilExit()
                if p.terminationStatus != 0 {
                    print("worker \(j): exited \(p.terminationStatus)")
                }
                group.leave()
            }
        }
        group.wait()

        // realign-v2: rigidly warp staged renders onto the canonical eye
        // line before adoption (mediapipe; adopted-as-is when the toolchain
        // is missing — the old behavior).
        var realigned: FrontalRealign.Report?
        if FrontalRealign.isAvailable {
            print("frontalize: mediapipe realign pass…")
            realigned = FrontalRealign.realignStaging(at: staging)
            if let r = realigned {
                print("  " + r.summary)
                let reasons = Dictionary(grouping: r.results.filter { !$0.adoptable },
                    by: { $0.reason ?? "?" })
                    .map { "\($0.key):\($0.value.count)" }.sorted().joined(separator: " ")
                if !reasons.isEmpty { print("  rejection reasons: \(reasons)") }
            } else { print("  realign pass failed — adopting unvalidated renders") }
        }

        // Harvest: staging outputs are named "<uuid>.jpg--<driving>.jpg".
        var moved = 0
        var bytes: Int64 = 0
        var rejectedCount = 0
        let fm = FileManager.default
        let stagedFiles = (try? fm.contentsOfDirectory(atPath: staging)) ?? []
        for f in candidates {
            guard !fzCache.hasFrontal(f) else { continue }
            // run_frontalize.py deletes the 3-panel concat after each run,
            // so exactly one file per crop remains (the single result).
            guard let hit = stagedFiles.first(where: { $0.hasPrefix(f.faceUUID) }) else {
                print("  missing output for \(f.faceUUID.prefix(8))")
                continue
            }
            // Rejected renders are deleted so a resume re-renders them.
            if let realigned,
               !(realigned.result(forUUID: f.faceUUID)?.adoptable ?? false) {
                try? fm.removeItem(at: URL(fileURLWithPath: staging).appendingPathComponent(hit))
                rejectedCount += 1
                continue
            }
            let src = URL(fileURLWithPath: staging).appendingPathComponent(hit)
            let dst = fzCache.frontalURL(for: f)
            try? fm.createDirectory(
                at: dst.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? fm.moveItem(at: src, to: dst)
            // Adopted render changed the face's pixels: any sidecar measured
            // on the pre-realign (raw/turned) render is now stale geometry
            // for the mesh morph — drop it; the next cropLandmarks call
            // re-extracts from the canonical pixels.
            try? fm.removeItem(at: fzCache.landmarksURL(for: f.faceUUID))
            bytes += Int64((try? dst.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0)
            moved += 1
        }
        let done = allFrames.filter { fzCache.hasFrontal($0) }.count
        print("frontalize: moved \(moved) (\(ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file))), tier now \(done)/\(allFrames.count) materialized · \(Int(Date().timeIntervalSince(t0)))s elapsed")
        if rejectedCount > 0 {
            print("frontalize: \(rejectedCount) renders rejected by realign gates → raw fallback (rerun to retry)")
            // Keep the evidence: rejected staged renders (with the realign
            // report reasons above) are the diagnostic for gate churn.
            print("frontalize: staging kept at \(staging)")
        } else {
            try? fm.removeItem(atPath: staging)
        }
        exit(0)

    case "dense":
        // Dense landmarks: batch-generate MediaPipe 468-pt sidecars for
        // a person's cached crops (frontal-preferred — geometry must match
        // the pixels playback serves). Resumable (existing dense skipped).
        guard args.count >= 2 else {
            fputs("error: dense needs NAME|PK\n", stderr); printUsage(); exit(2)
        }
        let dCopied = try PhotoLibraryDB.prepareIndexCopy()
        let dDB = try PhotoLibraryDB(copyAt: dCopied)
        let dPerson: Person?
        if let pk = Int(args[1]) {
            dPerson = try dDB.people().first { $0.id == Int64(pk) }
        } else {
            dPerson = try dDB.person(named: args[1])
        }
        guard let dP = dPerson else {
            fputs("error: person not found\n", stderr); exit(1)
        }
        let dCache = CropCache()
        guard FrontalRealign.isAvailable else {
            fputs("error: mediapipe toolchain missing — need \(FrontalRealign.venvPython)\n", stderr)
            exit(1)
        }
        let dFrames = try FrameCurator.hardFiltered(
            try dDB.frames(personPK: dP.id), config: .acquisition)
            .filter { dCache.has($0) }
        var paths: [String] = []
        for f in dFrames {
            let dense = dCache.denseLandmarksURL(for: f.faceUUID)
            if FileManager.default.fileExists(atPath: dense.path) { continue }
            paths.append(dCache.playbackURL(for: f).path)
        }
        guard !paths.isEmpty else {
            print("dense: nothing to do (all covered)"); exit(0)
        }
        print("dense: \(paths.count) crops for \(dP.fullName)…")
        let t0 = Date()
        guard let report = FrontalRealign.realignFiles(
            paths, denseRoot: dCache.directory.appendingPathComponent("raw").path) else {
            fputs("error: dense pass failed to run\n", stderr); exit(1)
        }
        // The pass reports warp decisions; in --dense-only mode every
        // detected face lands as "already" and the sidecar is the payload.
        let covered = report.results.filter { $0.adoptable }.count
        print("dense: \(covered)/\(report.n) crops covered · \(Int(Date().timeIntervalSince(t0)))s")
        exit(0)

    case "canonical":
        // EXPERIMENTAL: bake the canonical tier — every covered crop warped
        // (piecewise-affine, dense landmarks) onto the person's per-index
        // median template, so landmark geometry is IDENTICAL for every
        // frame. The player's "canonical view" toggle serves it. Known
        // trade-off: expressions flatten (2D canonicalization).
        guard args.count >= 2 else {
            fputs("error: canonical needs NAME|PK\n", stderr); printUsage(); exit(2)
        }
        // --template median  (default): the person's own per-index median —
        //   subtle warp, expressions relax toward their own average.
        // --template family: median across ALL people's dense sets — a
        //   blended ideal face; visibly transforms the stills.
        // --force: re-bake crops that already exist (needed when switching
        //   template modes over an existing tier).
        var templateMode = "median"
        var force = false
        var ci = 2
        while ci < args.count {
            switch args[ci] {
            case "--template": templateMode = args[ci + 1]; ci += 2
            case "--force": force = true; ci += 1
            default:
                fputs("error: unknown canonical argument '\(args[ci])'\n", stderr)
                printUsage(); exit(2)
            }
        }
        guard templateMode == "median" || templateMode == "family" else {
            fputs("error: --template must be 'median' or 'family'\n", stderr); exit(2)
        }
        let cCopied = try PhotoLibraryDB.prepareIndexCopy()
        let cDB = try PhotoLibraryDB(copyAt: cCopied)
        let cPerson: Person?
        if let pk = Int(args[1]) {
            cPerson = try cDB.people().first { $0.id == Int64(pk) }
        } else {
            cPerson = try cDB.person(named: args[1])
        }
        guard let cP = cPerson else {
            fputs("error: person not found\n", stderr); exit(1)
        }
        let cCache = CropCache()
        let cFrames = try FrameCurator.hardFiltered(
            try cDB.frames(personPK: cP.id), config: .acquisition)
            .filter { cCache.hasFrontal($0) }
        // Template: per-index median of the dense sets (frontal-served
        // pixels = what playback shows in canonical view).
        var sets: [[CGPoint]] = []
        var bake: [(frame: Frame, pts: [CGPoint])] = []
        for f in cFrames {
            guard let pts = cCache.denseLandmarks(faceUUID: f.faceUUID) else { continue }
            sets.append(pts)
            bake.append((f, pts))
        }
        guard templateMode != "family" || sets.count >= 3 || FileManager.default.fileExists(
            atPath: cCache.canonicalTemplateURL(personPK: 0).path
                .replacingOccurrences(of: "-0.json", with: "-family.json"))
        else {
            fputs("error: family template needs dense data\n", stderr); exit(1)
        }
        let template: [CGPoint]
        if templateMode == "family" {
            // Cross-person ideal: per-index median over dense sets sampled
            // across EVERYONE in the cache (all crops are eye-pinned to the
            // same canonical frame, so sets are comparable). Cached to
            // canonical-template-family.json; recomputed with --force.
            let familyURL = cCache.directory
                .appendingPathComponent("raw", isDirectory: true)
                .appendingPathComponent("canonical-template-family.json", isDirectory: false)
            if !force, let data = try? Data(contentsOf: familyURL),
               let sidecar = try? JSONDecoder().decode(LandmarkSidecar.self, from: data) {
                template = sidecar.points
                print("canonical: family template (cached, \(template.count) pts)")
            } else {
                var allSets: [[CGPoint]] = []
                let denseRoot = cCache.directory.appendingPathComponent("raw", isDirectory: true)
                if let e = FileManager.default.enumerator(at: denseRoot, includingPropertiesForKeys: nil) {
                    for case let f as URL in e where f.pathExtension == "json"
                        && f.lastPathComponent.hasSuffix(".dense.json") {
                        if allSets.count >= 600 { break }
                        if let d = try? Data(contentsOf: f),
                           let s = try? JSONDecoder().decode(DenseLandmarkSidecar.self, from: d),
                           s.points.count == DenseLandmarkSidecar.expectedCount {
                            allSets.append(s.points.map { CGPoint(x: $0[0], y: $0[1]) })
                        }
                    }
                }
                guard let t = CanonicalTemplate.median(from: allSets) else {
                    fputs("error: not enough dense data for a family template\n", stderr)
                    exit(1)
                }
                if let data = try? JSONEncoder().encode(LandmarkSidecar(points: t)) {
                    try? data.write(to: familyURL, options: .atomic)
                }
                template = t
                print("canonical: family template from \(allSets.count) sets across all people")
            }
        } else {
            guard let t = CanonicalTemplate.median(from: sets) else {
                fputs("error: need ≥3 dense-covered frames for a template\n", stderr)
                exit(1)
            }
            template = t
            print("canonical: template from \(sets.count) dense sets (\(template.count) pts); baking \(bake.count) crops…")
        }
        // The overlay + dots read the person template file regardless of
        // which mode baked the tier.
        cCache.saveCanonicalTemplate(template, personPK: cP.id)
        print("canonical: baking \(bake.count) crops against the \(templateMode) template…")
        let t0 = Date()
        var baked = 0
        var bytes: Int64 = 0
        let cs = CGColorSpace(name: CGColorSpace.sRGB)!
        for (f, pts) in bake {
            if !force, cCache.hasCanonical(f) { baked += 1; continue }  // resume
            let srcURL = cCache.frontalURL(for: f)
            guard let data = try? Data(contentsOf: srcURL),
                  let srcCG = CGImageSourceCreateWithData(data as CFData, nil),
                  let img = CGImageSourceCreateImageAtIndex(srcCG, 0, nil),
                  // SINGLE resample: the image warped from its own dense
                  // landmarks onto the template at full weight (exterior
                  // transparent, composited over the original below).
                  // (render(before:after:t:) with t=1 blends 100% pass-B and
                  // returned the UN-warped image — the canonical no-op of
                  // 2026-10-10.)
                  let warped: CGImage = {
                      let mesh = CanonicalFaceMesh.build(reference: pts)
                      return FaceMorphRender.warpedToTarget(
                        before: img,
                        beforePoints: pts, targetPoints: template,
                        mesh: mesh) ?? img
                  }(),
                  let ctx = CGContext(
                    data: nil, width: img.width, height: img.height,
                    bitsPerComponent: 8, bytesPerRow: img.width * 4,
                    space: cs,
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
            else { print("  skip \(f.faceUUID.prefix(8))"); continue }
            ctx.interpolationQuality = .high
            ctx.draw(img, in: CGRect(x: 0, y: 0, width: img.width, height: img.height))
            ctx.draw(warped, in: CGRect(x: 0, y: 0, width: img.width, height: img.height))
            guard let out = ctx.makeImage() else { continue }
            let dst = cCache.canonicalURL(for: f)
            try? FileManager.default.createDirectory(
                at: dst.deletingLastPathComponent(), withIntermediateDirectories: true)
            guard let dest = CGImageDestinationCreateWithURL(
                dst as CFURL, "public.jpeg" as CFString, 1, nil) else {
                print("  encode failed \(f.faceUUID.prefix(8))"); continue
            }
            CGImageDestinationAddImage(dest, out, [
                kCGImageDestinationLossyCompressionQuality: 0.9,
            ] as CFDictionary)
            guard CGImageDestinationFinalize(dest) else {
                print("  encode failed \(f.faceUUID.prefix(8))"); continue
            }
            baked += 1
            bytes += Int64((try? dst.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0)
            if baked % 200 == 0 {
                print("  \(baked)/\(bake.count) · \(Int(Date().timeIntervalSince(t0)))s")
            }
        }
        print("canonical: \(baked)/\(bake.count) baked (\(ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file))) · \(Int(Date().timeIntervalSince(t0)))s — toggle 'canonical view' in the player")
        exit(0)

    case "export":
        var opts = TimelapseExporter.Options()
        var outPath: String? = nil
        var fromDate: Double? = nil
        var toDate: Double? = nil
        var excludeSunglasses = false
        var durationOpt: Double? = nil
        var pacing = Pacing()
        var fadeOpt: Double? = nil
        var widthOpt: Int? = nil
        func dayTimestamp(_ s: String, endOfDay: Bool = false) -> Double? {
            let df = DateFormatter()
            df.dateFormat = "yyyy-MM-dd"
            df.timeZone = TimeZone(secondsFromGMT: 0)
            guard let d = df.date(from: s) else { return nil }
            return d.timeIntervalSince1970 + (endOfDay ? 86_399 : 0)
        }
        var i = 2
        while i < args.count {
            switch args[i] {
            case "--content-fps": pacing.setSpeed(Double(args[i+1]) ?? pacing.photosPerSecond); i += 2
            case "--fade": fadeOpt = Double(args[i+1]); i += 2
            case "--display-fps": opts.displayFPS = Int(args[i+1]) ?? opts.displayFPS; i += 2
            case "--size": widthOpt = Int(args[i+1]); i += 2
            case "--shape":
                guard i + 1 < args.count, let shape = ExportShape(rawValue: args[i+1]) else {
                    let names = ExportShape.allCases.map(\.rawValue).joined(separator: ", ")
                    fputs("error: --shape takes one of: \(names)\n", stderr); exit(2)
                }
                opts.shape = shape; i += 2
            case "--codec": opts.codec = (args[i+1] == "hevc") ? .hevc : .h264; i += 2
            case "--out": outPath = args[i+1]; i += 2
            case "--from": fromDate = dayTimestamp(args[i+1]); i += 2
            case "--to": toDate = dayTimestamp(args[i+1], endOfDay: true); i += 2
            case "--canonical": opts.canonical = true; i += 1
            case "--drift": opts.drift = true; i += 1
            case "--labels": opts.showDateLabel = true; i += 1
            case "--no-sunglasses": excludeSunglasses = true; i += 1
            case "--duration": durationOpt = Double(args[i+1]); i += 2
            default:
                fputs("error: unknown export argument '\(args[i])'\n", stderr)
                printUsage(); exit(2)
            }
        }
        // Tall shapes default to the width phones and Instagram use.
        opts.outputSize = widthOpt ?? (opts.shape == .square ? opts.outputSize : 1080)
        let copied = try PhotoLibraryDB.prepareIndexCopy()
        let expDB = try PhotoLibraryDB(copyAt: copied)
        let personResolved: Person?
        if let pk = Int(args[1]) {
            personResolved = try expDB.people().first { $0.id == Int64(pk) }
        } else {
            personResolved = try expDB.person(named: args[1])
        }
        guard let person = personResolved else {
            fputs("error: person not found for '\(args[1])'\n", stderr); exit(1)
        }
        // The playlist = curated AND cached frames, then S4 smooth path
        // (same rules as the player).
        let hardFiltered = FrameCurator.hardFiltered(try expDB.frames(personPK: person.id))
        let cache = CropCache()
        let cached = FrameCurator.filterByDate(
            hardFiltered.filter { cache.hasAnyTier($0) }, from: fromDate, to: toDate)
        // Eye-contact aware playlist (sidecar-memoized landmarks; first run
        // pays one Vision pass per frame).
        let eyeStats = Dictionary(uniqueKeysWithValues: cached.compactMap { f -> (String, GazeAnalysis.EyeStats)? in
            guard let pts = cache.cropLandmarks(faceUUID: f.faceUUID),
                  let stats = GazeAnalysis.eyeStats(pts) else { return nil }
            return (f.faceUUID, stats)
        })
        let sunglassesFiltered = excludeSunglasses
            ? FrameCurator.excludingGlassesTypes(
                cached, values: SmoothPathConfig.defaultSunglassesValues)
            : cached
        let ready = SmoothPath.timeline(
            from: sunglassesFiltered, curation: CurationConfig(),
            looks: cache.looks(for: sunglassesFiltered), eyeStats: eyeStats).frames
        guard ready.count >= 2 else {
            fputs("error: only \(ready.count) frames materialized for \(person.fullName) — run materialize first\n", stderr)
            exit(1)
        }
        // --duration: derive the speed so the whole timeline fits the
        // requested real-time length (displayFPS stays fixed). The fade
        // follows the speed unless --fade pins it.
        if let d = durationOpt, d > 0.1 {
            pacing.setDuration(d, count: ready.count)
        }
        opts.contentFPS = pacing.photosPerSecond
        opts.fadeFrames = fadeOpt ?? pacing.fadeFrames
        if opts.showDateLabel {
            // Birthday for the age label: persisted birthdays.json (pk-keyed).
            let bURL = cache.directory.appendingPathComponent("birthdays.json")
            if let data = try? Data(contentsOf: bURL),
               let dict = try? JSONDecoder().decode([Int64: Double].self, from: data),
               let b = dict[person.id] {
                opts.birthUNIX = b
            }
        }
        let defaultName = "facelapse-\(person.displayName.isEmpty ? "person" : person.displayName).mov"
        let destination = URL(fileURLWithPath: outPath ?? "/tmp/facelapse/\(defaultName)")
        let displayFrames = Int(Double(ready.count - 1) * Double(opts.displayFPS) / opts.contentFPS)
        let header = "export: \(person.fullName) · \(ready.count) frames · \(displayFrames) display frames @\(opts.displayFPS)fps · \(opts.codec.rawValue)"
        print(header)
        let started = Date()
        let exportStep = max(1, displayFrames / 20)
        if opts.outputSize > 512, AssetLoader.requestLibraryAuthorization() {
            let sharp = cache.prepareSharp(frames: ready, allowNetwork: true)
            print("  \(sharp) of \(ready.count) photos in full detail")
        }
        try TimelapseExporter.export(
            frames: ready, cache: cache, options: opts, to: destination) { done, total in
            if done % exportStep == 0 || done == total {
                let pct = Int(Double(done) / Double(total) * 100)
                print("  \(done)/\(total) (\(pct)%)")
            }
        }
        let sizeNumber = (try? FileManager.default.attributesOfItem(atPath: destination.path)[.size] as? Int) ?? 0
        let sizeLabel = ByteCountFormatter.string(fromByteCount: Int64(sizeNumber), countStyle: .file)
        let elapsed = Date().timeIntervalSince(started)
        print("wrote \(destination.path) (\(sizeLabel)) in \(String(format: "%.1f", elapsed))s")

    case "--help", "-h", "help":
        printUsage()

    default:
        fputs("error: unknown command '\(args[0])'\n", stderr)
        printUsage()
        exit(2)
    }
} catch let error as LocalizedError {
    fputs("error: \(error.localizedDescription)\n", stderr)
    exit(1)
} catch {
    fputs("error: \(error)\n", stderr)
    exit(1)
}

// CoreImage's render-service threads can keep the process alive after
// top-level code returns; terminate explicitly.
exit(0)