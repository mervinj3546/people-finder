import Foundation
import CoreGraphics
import CryptoKit

struct Match: Identifiable, Hashable {
    var id: String { url.path }  // stable across list rebuilds, so thumbnails keep their state
    let url: URL
    let score: Float
}

/// Append-only binary embedding cache so a 90k scan is resumable and
/// thresholds can be re-tuned without re-scanning.
/// Record: u32 pathLen | path utf8 | u32 faceCount | faceCount * 512 float32.
final class EmbeddingCache {
    private let fileURL: URL
    private var handle: FileHandle?
    private(set) var entries: [String: [[Float]]] = [:]

    /// One cache file per source folder.
    static func fileURL(for sourceRoot: URL) -> URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("DadFinder", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let key = sourceRoot.path.data(using: .utf8)!.base64EncodedString()
            .replacingOccurrences(of: "/", with: "_")
        return dir.appendingPathComponent("cache-\(key.suffix(40)).bin")
    }

    /// Deletes the saved scan results for a source folder.
    static func delete(for sourceRoot: URL) {
        try? FileManager.default.removeItem(at: fileURL(for: sourceRoot))
    }

    init(sourceRoot: URL) {
        fileURL = Self.fileURL(for: sourceRoot)
        loadExisting()
        if !FileManager.default.fileExists(atPath: fileURL.path) {
            FileManager.default.createFile(atPath: fileURL.path, contents: nil)
        }
        handle = try? FileHandle(forWritingTo: fileURL)
        try? handle?.seekToEnd()
    }

    private func loadExisting() {
        guard let data = try? Data(contentsOf: fileURL) else { return }
        var i = 0
        func readU32() -> UInt32? {
            guard i + 4 <= data.count else { return nil }
            let v = data.subdata(in: i..<i+4).withUnsafeBytes { $0.load(as: UInt32.self) }
            i += 4
            return v
        }
        while let pathLen = readU32() {
            guard i + Int(pathLen) <= data.count,
                  let path = String(data: data.subdata(in: i..<i+Int(pathLen)), encoding: .utf8)
            else { break }
            i += Int(pathLen)
            guard let count = readU32() else { break }
            let byteCount = Int(count) * 512 * 4
            guard i + byteCount <= data.count else { break }
            var faces: [[Float]] = []
            for f in 0..<Int(count) {
                let start = i + f * 512 * 4
                let v = data.subdata(in: start..<start + 512 * 4).withUnsafeBytes {
                    Array($0.bindMemory(to: Float.self))
                }
                faces.append(v)
            }
            i += byteCount
            entries[path] = faces
        }
    }

    func append(path: String, faces: [[Float]]) {
        entries[path] = faces
        guard let handle else { return }
        var data = Data()
        let pathData = path.data(using: .utf8)!
        var len = UInt32(pathData.count), cnt = UInt32(faces.count)
        withUnsafeBytes(of: &len) { data.append(contentsOf: $0) }
        data.append(pathData)
        withUnsafeBytes(of: &cnt) { data.append(contentsOf: $0) }
        for f in faces { f.withUnsafeBytes { data.append(contentsOf: $0) } }
        try? handle.write(contentsOf: data)
    }

    func close() { try? handle?.close(); handle = nil }
}

@MainActor
final class ScanModel: ObservableObject {
    enum Phase: Equatable { case idle, enumerating, scanning, done, failed(String) }

    @Published var phase: Phase = .idle
    @Published var totalFiles = 0
    @Published var processed = 0
    @Published var skippedFromCache = 0
    @Published var allScores: [String: Float] = [:]  // path -> best score
    @Published var threshold: Float = 0.35 { didSet { if threshold != oldValue { invalidateDuplicates() } } }
    /// Copy filter, applied after the scan. At or below `threshold` means "all matches".
    @Published var copyMinScore: Float = 0.2 { didSet { if copyMinScore != oldValue { invalidateDuplicates() } } }
    @Published var dupMode: DupMode = .off { didSet { if dupMode != oldValue { invalidateDuplicates() } } }
    @Published var dupChecking = false
    @Published var dupProgress = 0
    @Published var dupTotal = 0
    @Published var dupChecked = false
    @Published var duplicatePaths: Set<String> = []
    @Published var copyTotal = 0

    enum DupMode: String, CaseIterable, Identifiable {
        case off = "Copy all"
        case exact = "Skip exact copies"
        case near = "Skip exact and near-identical copies"
        var id: String { rawValue }
    }

    // Hash caches survive re-checks, so changing a slider and re-checking is fast.
    private var exactHashes: [String: String] = [:]
    private var visualHashes: [String: UInt64] = [:]
    private var dupTask: Task<Void, Never>?
    @Published var copied = 0
    @Published var copyDone = false

    /// Sample faces per person. Changing samples or mode re-scores every
    /// photo from the faces kept in memory; no re-scan needed.
    var personEmbeddings: [[[Float]]] = [] { didSet { rescore() } }
    @Published var matchMode: MatchMode = .any { didSet { if matchMode != oldValue { rescore() } } }
    var hasSamples: Bool { personEmbeddings.contains { !$0.isEmpty } }
    /// Faces of every scanned photo that has at least one face.
    private var faceStore: [String: [[Float]]] = [:]
    private var scanTask: Task<Void, Never>?
    private var discardOnFinish = false
    private var generation = 0  // ignores late finishes from an earlier scan

    var matches: [Match] {
        allScores.filter { $0.value >= threshold }
            .map { Match(url: URL(fileURLWithPath: $0.key), score: $0.value) }
            .sorted { $0.score > $1.score }
    }

    /// Matches at or above the copy filter, best first.
    var copyFiltered: [Match] {
        let cutoff = max(copyMinScore, threshold)
        return matches.filter { $0.score >= cutoff }
    }

    /// What the Copy button copies: the filtered matches, minus duplicates when checked.
    var copyCandidates: [Match] {
        let list = copyFiltered
        guard dupMode != .off, dupChecked else { return list }
        return list.filter { !duplicatePaths.contains($0.url.path) }
    }

    var copyReady: Bool { phase == .done && !dupChecking && (dupMode == .off || dupChecked) }

    private func invalidateDuplicates() {
        dupTask?.cancel()
        dupChecking = false
        dupChecked = false
        duplicatePaths = []
    }

    /// Finds duplicates among the filtered matches. In each group the
    /// highest-confidence photo is kept and the rest are marked duplicate.
    func findDuplicates() {
        invalidateDuplicates()
        let list = copyFiltered
        let mode = dupMode
        guard mode != .off else { return }
        dupChecking = true
        dupProgress = 0
        dupTotal = list.count
        var exactCache = exactHashes
        var visualCache = visualHashes
        dupTask = Task {
            var keptExact = Set<String>()
            var keptVisual: [UInt64] = []
            var dups = Set<String>()
            for (n, m) in list.enumerated() {
                if Task.isCancelled { return }
                let path = m.url.path
                let needVisual = mode == .near && visualCache[path] == nil
                if exactCache[path] == nil || needVisual {
                    let (e, v) = await Task.detached(priority: .userInitiated) {
                        (exactCache[path] == nil ? DuplicateHasher.exact(url: m.url) : nil,
                         needVisual ? DuplicateHasher.visual(url: m.url) : nil)
                    }.value
                    if let e { exactCache[path] = e }
                    if let v { visualCache[path] = v }
                }
                var isDup = false
                if let e = exactCache[path] {
                    if keptExact.contains(e) { isDup = true }
                }
                if !isDup, mode == .near, let v = visualCache[path] {
                    isDup = keptVisual.contains { DuplicateHasher.distance($0, v) <= DuplicateHasher.nearLimit }
                }
                if isDup {
                    dups.insert(path)
                } else {
                    if let e = exactCache[path] { keptExact.insert(e) }
                    if let v = visualCache[path] { keptVisual.append(v) }
                }
                self.dupProgress = n + 1
            }
            if Task.isCancelled { return }
            self.exactHashes = exactCache
            self.visualHashes = visualCache
            self.duplicatePaths = dups
            self.dupChecked = true
            self.dupChecking = false
        }
    }

    static let imageExtensions: Set<String> = ["jpg", "jpeg", "png", "heic", "heif", "tif", "tiff", "bmp"]

    func cancel() { scanTask?.cancel() }

    /// Stops the scan and throws away its results and saved cache,
    /// so the next scan of this folder starts from zero.
    func stop(source: URL?) {
        if let task = scanTask {
            discardOnFinish = true
            task.cancel()
        } else if let source {
            EmbeddingCache.delete(for: source)
        }
        allScores = [:]
        processed = 0
        totalFiles = 0
        skippedFromCache = 0
        phase = .idle
    }

    func start(source: URL, engine: FaceEngine) {
        scanTask?.cancel()
        phase = .enumerating
        processed = 0
        skippedFromCache = 0
        allScores = [:]
        faceStore = [:]
        copyDone = false
        discardOnFinish = false
        generation += 1
        let gen = generation

        scanTask = Task {
            let files: [URL] = await Task.detached(priority: .userInitiated) {
                var found: [URL] = []
                let en = FileManager.default.enumerator(at: source,
                    includingPropertiesForKeys: [.isRegularFileKey],
                    options: [.skipsHiddenFiles, .skipsPackageDescendants])
                while let item = en?.nextObject() as? URL {
                    if ScanModel.imageExtensions.contains(item.pathExtension.lowercased()) {
                        found.append(item)
                    }
                }
                return found
            }.value

            if Task.isCancelled {
                self.finishCancelled(source: source, gen: gen)
                return
            }
            self.totalFiles = files.count
            self.phase = .scanning

            let cache = EmbeddingCache(sourceRoot: source)

            // Score cached files instantly.
            var cachedHits = 0
            var pending: [URL] = []
            for url in files {
                if let faces = cache.entries[url.path] {
                    cachedHits += 1
                    self.record(path: url.path, faces: faces)
                } else {
                    pending.append(url)
                }
            }
            self.skippedFromCache = cachedHits
            self.processed = cachedHits

            let workers = max(2, ProcessInfo.processInfo.activeProcessorCount / 2)
            await withTaskGroup(of: (String, [[Float]])?.self) { group in
                var iterator = pending.makeIterator()
                var inFlight = 0
                func addNext() {
                    if let url = iterator.next() {
                        inFlight += 1
                        group.addTask(priority: .userInitiated) {
                            if Task.isCancelled { return nil }
                            guard let img = ImageLoader.load(url: url) else { return (url.path, []) }
                            let faces = (try? engine.embeddings(in: img)) ?? []
                            return (url.path, faces)
                        }
                    }
                }
                for _ in 0..<workers { addNext() }
                while inFlight > 0 {
                    guard let result = await group.next() else { break }
                    inFlight -= 1
                    if Task.isCancelled { break }
                    if let (path, faces) = result {
                        cache.append(path: path, faces: faces)
                        self.record(path: path, faces: faces)
                        self.processed += 1
                    }
                    addNext()
                }
            }
            cache.close()
            if Task.isCancelled {
                self.finishCancelled(source: source, gen: gen)
            } else if gen == self.generation {
                self.phase = .done
                self.scanTask = nil
            }
        }
    }

    private func finishCancelled(source: URL, gen: Int) {
        guard gen == generation else { return }
        if discardOnFinish {
            EmbeddingCache.delete(for: source)
            discardOnFinish = false
        }
        scanTask = nil
    }

    private func record(path: String, faces: [[Float]]) {
        guard !faces.isEmpty else { return }
        faceStore[path] = faces
        let score = MatchScorer.score(faces: faces, people: personEmbeddings, mode: matchMode)
        if score > 0.15 { allScores[path] = score }  // keep low scores out of memory/UI
    }

    /// Re-scores all scanned photos against the current samples and mode.
    private func rescore() {
        invalidateDuplicates()
        var scores: [String: Float] = [:]
        for (path, faces) in faceStore {
            let score = MatchScorer.score(faces: faces, people: personEmbeddings, mode: matchMode)
            if score > 0.15 { scores[path] = score }
        }
        allScores = scores
    }

    /// Copies current matches into `dest`, never touching originals.
    func copyMatches(to dest: URL) {
        let toCopy = copyCandidates
        copyTotal = toCopy.count
        copied = 0
        copyDone = false
        Task.detached(priority: .userInitiated) {
            let fm = FileManager.default
            var done = 0
            for m in toCopy {
                var target = dest.appendingPathComponent(m.url.lastPathComponent)
                if fm.fileExists(atPath: target.path) {
                    let base = m.url.deletingPathExtension().lastPathComponent
                    let ext = m.url.pathExtension
                    var n = 1
                    repeat {
                        target = dest.appendingPathComponent("\(base)-\(n).\(ext)")
                        n += 1
                    } while fm.fileExists(atPath: target.path)
                }
                try? fm.copyItem(at: m.url, to: target)
                done += 1
                let progress = done
                await MainActor.run { self.copied = progress }
            }
            await MainActor.run { self.copyDone = true }
        }
    }
}

/// File hashes for duplicate detection.
enum DuplicateHasher {
    /// Max bit difference between two visual hashes to count as near-identical.
    static let nearLimit = 4

    /// SHA-256 of the file bytes: equal only for byte-identical copies.
    static func exact(url: URL) -> String? {
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { return nil }
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// 64-bit difference hash (dHash) of a 9x8 grayscale thumbnail. Survives
    /// resizing, re-compression and small edits; EXIF rotation is applied first.
    static func visual(url: URL) -> UInt64? {
        guard let img = ImageLoader.load(url: url, maxPixel: 256) else { return nil }
        let w = 9, h = 8
        var px = [UInt8](repeating: 0, count: w * h)
        let ok = px.withUnsafeMutableBytes { buf -> Bool in
            guard let ctx = CGContext(data: buf.baseAddress, width: w, height: h, bitsPerComponent: 8,
                                      bytesPerRow: w, space: CGColorSpaceCreateDeviceGray(),
                                      bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return false }
            ctx.interpolationQuality = .medium
            ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard ok else { return nil }
        var hash: UInt64 = 0
        for y in 0..<h {
            for x in 0..<(w - 1) {
                hash <<= 1
                if px[y * w + x] > px[y * w + x + 1] { hash |= 1 }
            }
        }
        return hash
    }

    static func distance(_ a: UInt64, _ b: UInt64) -> Int { (a ^ b).nonzeroBitCount }
}
