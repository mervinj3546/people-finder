import Foundation
import CoreGraphics

struct Match: Identifiable, Hashable {
    let id = UUID()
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

    init(sourceRoot: URL) {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("DadFinder", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        // one cache per source folder
        let key = sourceRoot.path.data(using: .utf8)!.base64EncodedString()
            .replacingOccurrences(of: "/", with: "_")
        fileURL = dir.appendingPathComponent("cache-\(key.suffix(40)).bin")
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
    @Published var threshold: Float = 0.35
    @Published var copied = 0
    @Published var copyDone = false

    var sampleEmbeddings: [[Float]] = []
    private var scanTask: Task<Void, Never>?

    var matches: [Match] {
        allScores.filter { $0.value >= threshold }
            .map { Match(url: URL(fileURLWithPath: $0.key), score: $0.value) }
            .sorted { $0.score > $1.score }
    }

    static let imageExtensions: Set<String> = ["jpg", "jpeg", "png", "heic", "heif", "tif", "tiff", "bmp"]

    func cancel() { scanTask?.cancel() }

    func start(source: URL, engine: FaceEngine) {
        scanTask?.cancel()
        phase = .enumerating
        processed = 0
        skippedFromCache = 0
        allScores = [:]
        copyDone = false
        let samples = sampleEmbeddings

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

            self.totalFiles = files.count
            self.phase = .scanning

            let cache = EmbeddingCache(sourceRoot: source)

            // Score cached files instantly.
            var cachedHits = 0
            var pending: [URL] = []
            for url in files {
                if let faces = cache.entries[url.path] {
                    cachedHits += 1
                    self.record(path: url.path, faces: faces, samples: samples)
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
                        self.record(path: path, faces: faces, samples: samples)
                        self.processed += 1
                    }
                    addNext()
                }
            }
            cache.close()
            if !Task.isCancelled { self.phase = .done }
        }
    }

    private func record(path: String, faces: [[Float]], samples: [[Float]]) {
        var best: Float = -1
        for f in faces {
            for s in samples { best = max(best, FaceEngine.cosine(f, s)) }
        }
        if best > 0.15 { allScores[path] = best }  // keep low scores out of memory/UI
    }

    /// Copies current matches into `dest`, never touching originals.
    func copyMatches(to dest: URL) {
        let toCopy = matches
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
