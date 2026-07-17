import SwiftUI
import UniformTypeIdentifiers

extension Color {
    /// Muted-but-accessible text on the dark background (~10:1 contrast).
    static let dimText = Color.white.opacity(0.78)
}

struct ContentView: View {
    @StateObject private var model = ScanModel()
    @State private var engine: FaceEngine?
    @State private var engineError: String?

    @State private var sampleURLs: [URL] = []
    @State private var sampleFaceCounts: [URL: Int] = [:]
    @State private var sourceFolder: URL?
    @State private var destFolder: URL?
    @State private var showingSamplePicker = false
    @State private var dropTargeted = false

    // Dark theme: charcoal with a faint teal-green cast, terminal-style.
    private var backgroundGradient: LinearGradient {
        LinearGradient(
            colors: [
                Color(red: 0.07, green: 0.09, blue: 0.10),
                Color(red: 0.09, green: 0.12, blue: 0.12),
                Color(red: 0.06, green: 0.08, blue: 0.08),
            ],
            startPoint: .top, endPoint: .bottom)
    }

    var body: some View {
        HSplitView {
            setupPanel
                .frame(minWidth: 320, maxWidth: 400)
                .background(Color.white.opacity(0.035))
            resultsPanel
                .frame(minWidth: 500)
        }
        .background(backgroundGradient)
        .preferredColorScheme(.dark)
        .tint(Color(red: 0.20, green: 0.78, blue: 0.55))
        .frame(minWidth: 900, minHeight: 620)
        .onAppear {
            do { engine = try FaceEngine() }
            catch { engineError = error.localizedDescription }
        }
    }

    // MARK: - Left panel

    private var setupPanel: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("People Finder").font(.largeTitle.bold())
            if let engineError {
                Label(engineError, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.red)
            }

            Text("1. Sample photos").font(.headline)
            sampleDropZone
            if !sampleURLs.isEmpty {
                ScrollView(.horizontal) {
                    HStack {
                        ForEach(sampleURLs, id: \.self) { url in
                            VStack(spacing: 2) {
                                AsyncThumbnail(url: url, side: 64)
                                let count = sampleFaceCounts[url]
                                Text(count == 0 ? "no face!" : "\(count ?? 0) face\((count ?? 0) == 1 ? "" : "s")")
                                    .font(.caption2)
                                    .foregroundStyle(count == 0 ? Color.red : Color.dimText)
                            }
                            .contextMenu {
                                Button("Remove") { removeSample(url) }
                            }
                        }
                    }
                }
                .frame(height: 88)
                Text("\(model.sampleEmbeddings.count) reference face(s) loaded. Tip: use photos where the person appears alone.")
                    .font(.callout).foregroundStyle(Color.dimText)
            }

            Text("2. Photo source").font(.headline)
            folderRow(url: sourceFolder, prompt: "Choose your source folder…") { sourceFolder = $0 }

            Text("3. Destination folder").font(.headline)
            folderRow(url: destFolder, prompt: "Choose where matches get copied…") { destFolder = $0 }
            Text("Originals are never modified — matches are copied, not moved.")
                .font(.callout).foregroundStyle(Color.dimText)

            Divider()
            scanControls
            Spacer()
        }
        .padding(20)
    }

    private var sampleDropZone: some View {
        VStack(spacing: 6) {
            Image(systemName: "person.crop.rectangle.badge.plus").font(.title)
            Text("Drag 5–10 photos here").font(.callout)
            Button("or browse…") { showingSamplePicker = true }
                .buttonStyle(.link)
        }
        .frame(maxWidth: .infinity, minHeight: 90)
        .background(RoundedRectangle(cornerRadius: 10)
            .strokeBorder(dropTargeted ? Color.accentColor : Color.white.opacity(0.45),
                          style: StrokeStyle(lineWidth: 2, dash: [6])))
        .onDrop(of: [.fileURL], isTargeted: $dropTargeted) { providers in
            for p in providers {
                _ = p.loadObject(ofClass: URL.self) { url, _ in
                    if let url { DispatchQueue.main.async { addSample(url) } }
                }
            }
            return true
        }
        .fileImporter(isPresented: $showingSamplePicker,
                      allowedContentTypes: [.image], allowsMultipleSelection: true) { result in
            if case .success(let urls) = result { urls.forEach(addSample) }
        }
    }

    private func folderRow(url: URL?, prompt: String, onPick: @escaping (URL) -> Void) -> some View {
        HStack {
            Image(systemName: "folder")
            Text(url?.path ?? prompt)
                .lineLimit(1).truncationMode(.middle)
                .foregroundStyle(url == nil ? Color.dimText : Color.primary)
            Spacer()
            Button("Choose…") {
                let panel = NSOpenPanel()
                panel.canChooseDirectories = true
                panel.canChooseFiles = false
                if panel.runModal() == .OK, let picked = panel.url { onPick(picked) }
            }
        }
    }

    private var scanControls: some View {
        VStack(alignment: .leading, spacing: 10) {
            switch model.phase {
            case .idle, .done, .failed:
                Button {
                    if let source = sourceFolder, let engine { model.start(source: source, engine: engine) }
                } label: {
                    Label(model.phase == .idle ? "Scan" : "Re-scan", systemImage: "magnifyingglass")
                        .frame(maxWidth: .infinity)
                }
                .controlSize(.large)
                .buttonStyle(.borderedProminent)
                .disabled(sourceFolder == nil || model.sampleEmbeddings.isEmpty || engine == nil)
                if case .failed(let msg) = model.phase {
                    Text(msg).foregroundStyle(.red).font(.caption)
                }
            case .enumerating:
                ProgressView("Listing photos…")
            case .scanning:
                ProgressView(value: Double(model.processed), total: Double(max(model.totalFiles, 1))) {
                    Text("Scanning \(model.processed.formatted()) / \(model.totalFiles.formatted())")
                }
                if model.skippedFromCache > 0 {
                    Text("\(model.skippedFromCache.formatted()) already scanned earlier (cached)")
                        .font(.callout).foregroundStyle(Color.dimText)
                }
                Button("Pause (progress is saved)") { model.cancel(); model.phase = .idle }
            }
        }
    }

    // MARK: - Right panel

    private var resultsPanel: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Matches: \(model.matches.count)").font(.title2.bold())
                Spacer()
                if model.phase == .done {
                    Label("Scan complete", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                }
            }
            HStack {
                Text("Strictness")
                Slider(value: $model.threshold, in: 0.2...0.6)
                Text(String(format: "%.2f", model.threshold)).monospacedDigit()
            }
            Text("Lower the slider to catch more photos (older / blurrier shots), raise it to cut false matches.")
                .font(.callout).foregroundStyle(Color.dimText)

            ScrollView {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 140), spacing: 10)], spacing: 10) {
                    ForEach(model.matches) { match in
                        VStack(spacing: 4) {
                            AsyncThumbnail(url: match.url, side: 140)
                                .onTapGesture(count: 2) { NSWorkspace.shared.open(match.url) }
                            Text(match.url.lastPathComponent)
                                .font(.caption2).lineLimit(1).truncationMode(.middle)
                            Text(String(format: "%.0f%%", match.score * 100))
                                .font(.caption2).foregroundStyle(Color.dimText)
                        }
                    }
                }
                .padding(.vertical, 4)
            }

            HStack {
                Button {
                    if let dest = destFolder { model.copyMatches(to: dest) }
                } label: {
                    Label("Copy \(model.matches.count) photos to destination", systemImage: "square.and.arrow.down.on.square")
                }
                .buttonStyle(.borderedProminent)
                .disabled(destFolder == nil || model.matches.isEmpty)
                if model.copied > 0 && !model.copyDone {
                    ProgressView(value: Double(model.copied), total: Double(max(model.matches.count, 1)))
                        .frame(width: 160)
                }
                if model.copyDone {
                    Label("Copied \(model.copied) photos", systemImage: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                    Button("Open folder") { if let d = destFolder { NSWorkspace.shared.open(d) } }
                }
                Spacer()
            }
        }
        .padding(20)
    }

    // MARK: - Samples

    private func addSample(_ url: URL) {
        guard !sampleURLs.contains(url), let engine else { return }
        sampleURLs.append(url)
        Task.detached {
            let faces = ImageLoader.load(url: url).flatMap { try? engine.embeddings(in: $0) } ?? []
            await MainActor.run {
                sampleFaceCounts[url] = faces.count
                model.sampleEmbeddings.append(contentsOf: faces)
            }
        }
    }

    private func removeSample(_ url: URL) {
        sampleURLs.removeAll { $0 == url }
        sampleFaceCounts[url] = nil
        // Rebuild embeddings from remaining samples.
        guard let engine else { return }
        let remaining = sampleURLs
        Task.detached {
            var all: [[Float]] = []
            for u in remaining {
                if let img = ImageLoader.load(url: u), let f = try? engine.embeddings(in: img) {
                    all.append(contentsOf: f)
                }
            }
            let result = all
            await MainActor.run { model.sampleEmbeddings = result }
        }
    }
}

struct AsyncThumbnail: View {
    let url: URL
    let side: CGFloat
    @State private var image: NSImage?

    var body: some View {
        Group {
            if let image {
                Image(nsImage: image)
                    .resizable().aspectRatio(contentMode: .fill)
            } else {
                Rectangle().fill(.quaternary)
                    .overlay(ProgressView().controlSize(.small))
            }
        }
        .frame(width: side, height: side)
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .task(id: url) {
            let target = side * 2
            let img = await Task.detached(priority: .utility) { () -> NSImage? in
                guard let cg = ImageLoader.load(url: url, maxPixel: Int(target)) else { return nil }
                return NSImage(cgImage: cg, size: .zero)
            }.value
            image = img
        }
    }
}
