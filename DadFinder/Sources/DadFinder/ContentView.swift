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

    @State private var people: [PersonSamples] = [PersonSamples(name: "Person 1")]
    @State private var sourceFolder: URL?
    @State private var destFolder: URL?
    @State private var confirmingStop = false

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

            HStack {
                Text("1. Sample photos").font(.headline)
                Spacer()
                Button {
                    people.append(PersonSamples(name: "Person \(people.count + 1)"))
                } label: { Label("Add person", systemImage: "person.badge.plus") }
                .buttonStyle(.borderless)
            }
            ScrollView {
                VStack(spacing: 10) {
                    ForEach($people) { $person in
                        PersonCard(person: $person,
                                   canRemove: people.count > 1,
                                   onAdd: { urls in urls.forEach { addSample($0, to: person.id) } },
                                   onRemoveSample: { removeSample($0, from: person.id) },
                                   onRemovePerson: { removePerson(person.id) })
                    }
                }
            }
            .frame(maxHeight: 340)
            .fixedSize(horizontal: false, vertical: true)
            let withFaces = people.filter { $0.faceCount > 0 }.count
            if withFaces >= 2 {
                Picker("Find photos with", selection: $model.matchMode) {
                    ForEach(MatchMode.allCases) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                Text(model.matchMode == .any
                     ? "A photo matches if any of these people is in it."
                     : "A photo matches only if all of these people are in it.")
                    .font(.callout).foregroundStyle(Color.dimText)
            } else {
                Text("Tip: use photos where the person appears alone.")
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
                .disabled(sourceFolder == nil || !model.hasSamples || engine == nil)
                if case .failed(let msg) = model.phase {
                    Text(msg).foregroundStyle(.red).font(.caption)
                }
            case .enumerating:
                ProgressView("Listing photos…")
                Button("Stop", role: .destructive) { confirmingStop = true }
            case .scanning:
                ProgressView(value: Double(model.processed), total: Double(max(model.totalFiles, 1))) {
                    Text("Scanning \(model.processed.formatted()) / \(model.totalFiles.formatted())")
                }
                if model.skippedFromCache > 0 {
                    Text("\(model.skippedFromCache.formatted()) already scanned earlier (cached)")
                        .font(.callout).foregroundStyle(Color.dimText)
                }
                HStack {
                    Button("Pause (progress is saved)") { model.cancel(); model.phase = .idle }
                    Button("Stop", role: .destructive) { confirmingStop = true }
                }
            }
        }
        .confirmationDialog("Stop the scan?", isPresented: $confirmingStop) {
            Button("Stop and delete progress", role: .destructive) { model.stop(source: sourceFolder) }
            Button("Keep scanning", role: .cancel) {}
        } message: {
            Text("All scan progress for this folder is deleted. The next scan starts from the beginning. Your photos are not changed.")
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

            if model.phase == .done {
                copyOptions
            } else {
                Text("Copy options appear when the scan is complete.")
                    .font(.callout).foregroundStyle(Color.dimText)
            }

            HStack {
                Button {
                    if let dest = destFolder { model.copyMatches(to: dest) }
                } label: {
                    Label("Copy \(model.copyCandidates.count) photos to destination", systemImage: "square.and.arrow.down.on.square")
                }
                .buttonStyle(.borderedProminent)
                .disabled(destFolder == nil || model.copyCandidates.isEmpty || !model.copyReady)
                if model.copied > 0 && !model.copyDone {
                    ProgressView(value: Double(model.copied), total: Double(max(model.copyTotal, 1)))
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

    private var copyOptions: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Copy only at or above")
                Slider(value: $model.copyMinScore, in: 0.2...0.95)
                Text(model.copyMinScore <= model.threshold
                     ? "All" : String(format: "%.0f%%", model.copyMinScore * 100))
                    .monospacedDigit().frame(width: 40, alignment: .trailing)
            }
            HStack {
                Picker("Duplicates", selection: $model.dupMode) {
                    ForEach(ScanModel.DupMode.allCases) { Text($0.rawValue).tag($0) }
                }
                .fixedSize()
                if model.dupMode != .off {
                    Button("Find duplicates") { model.findDuplicates() }
                        .disabled(model.dupChecking)
                }
            }
            if model.dupChecking {
                ProgressView(value: Double(model.dupProgress), total: Double(max(model.dupTotal, 1))) {
                    Text("Checking \(model.dupProgress) / \(model.dupTotal)").font(.callout)
                }
            } else if model.dupMode != .off {
                Text(model.dupChecked
                     ? "\(model.duplicatePaths.count) duplicates found. Only the highest-confidence copy of each photo is copied."
                     : "Click Find duplicates before you copy.")
                    .font(.callout).foregroundStyle(Color.dimText)
            }
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 8).fill(.white.opacity(0.04)))
    }

    // MARK: - Samples

    private func addSample(_ url: URL, to personID: UUID) {
        guard let engine, let idx = people.firstIndex(where: { $0.id == personID }),
              !people[idx].urls.contains(url) else { return }
        people[idx].urls.append(url)
        Task.detached {
            let faces = ImageLoader.load(url: url).flatMap { try? engine.embeddings(in: $0) } ?? []
            await MainActor.run {
                // The person or sample may have been removed while loading.
                guard let i = people.firstIndex(where: { $0.id == personID }),
                      people[i].urls.contains(url) else { return }
                people[i].faceCounts[url] = faces.count
                people[i].embeddings[url] = faces
                syncModel()
            }
        }
    }

    private func removeSample(_ url: URL, from personID: UUID) {
        guard let idx = people.firstIndex(where: { $0.id == personID }) else { return }
        people[idx].urls.removeAll { $0 == url }
        people[idx].faceCounts[url] = nil
        people[idx].embeddings[url] = nil
        syncModel()
    }

    private func removePerson(_ personID: UUID) {
        people.removeAll { $0.id == personID }
        syncModel()
    }

    private func syncModel() {
        model.personEmbeddings = people.map { $0.allEmbeddings }
    }
}

/// One person's sample photos and the faces found in them.
struct PersonSamples: Identifiable {
    let id = UUID()
    var name: String
    var urls: [URL] = []
    var faceCounts: [URL: Int] = [:]
    var embeddings: [URL: [[Float]]] = [:]

    var allEmbeddings: [[Float]] { urls.flatMap { embeddings[$0] ?? [] } }
    var faceCount: Int { allEmbeddings.count }
}

struct PersonCard: View {
    @Binding var person: PersonSamples
    let canRemove: Bool
    let onAdd: ([URL]) -> Void
    let onRemoveSample: (URL) -> Void
    let onRemovePerson: () -> Void
    @State private var dropTargeted = false
    @State private var showingPicker = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                TextField("Name", text: $person.name)
                    .textFieldStyle(.roundedBorder)
                if canRemove {
                    Button(role: .destructive, action: onRemovePerson) {
                        Image(systemName: "trash")
                    }
                    .buttonStyle(.borderless)
                    .help("Remove this person")
                }
            }
            VStack(spacing: 4) {
                Image(systemName: "person.crop.rectangle.badge.plus").font(.title3)
                Text("Drag 5–10 photos here").font(.callout)
                Button("or browse…") { showingPicker = true }
                    .buttonStyle(.link)
            }
            .frame(maxWidth: .infinity, minHeight: 70)
            .background(RoundedRectangle(cornerRadius: 10)
                .strokeBorder(dropTargeted ? Color.accentColor : Color.white.opacity(0.45),
                              style: StrokeStyle(lineWidth: 2, dash: [6])))
            .onDrop(of: [.fileURL], isTargeted: $dropTargeted) { providers in
                for p in providers {
                    _ = p.loadObject(ofClass: URL.self) { url, _ in
                        if let url { DispatchQueue.main.async { onAdd([url]) } }
                    }
                }
                return true
            }
            .fileImporter(isPresented: $showingPicker,
                          allowedContentTypes: [.image], allowsMultipleSelection: true) { result in
                if case .success(let urls) = result { onAdd(urls) }
            }
            if !person.urls.isEmpty {
                ScrollView(.horizontal) {
                    HStack {
                        ForEach(person.urls, id: \.self) { url in
                            VStack(spacing: 2) {
                                AsyncThumbnail(url: url, side: 64)
                                let count = person.faceCounts[url]
                                Text(count == 0 ? "no face!" : "\(count ?? 0) face\((count ?? 0) == 1 ? "" : "s")")
                                    .font(.caption2)
                                    .foregroundStyle(count == 0 ? Color.red : Color.dimText)
                            }
                            .contextMenu {
                                Button("Remove") { onRemoveSample(url) }
                            }
                        }
                    }
                }
                .frame(height: 88)
                Text("\(person.faceCount) reference face(s)")
                    .font(.caption).foregroundStyle(Color.dimText)
            }
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color.white.opacity(0.04)))
    }
}

struct AsyncThumbnail: View {
    let url: URL
    let side: CGFloat
    @State private var image: NSImage?
    @State private var failed = false

    var body: some View {
        Group {
            if let image {
                Image(nsImage: image)
                    .resizable().aspectRatio(contentMode: .fill)
            } else if failed {
                Rectangle().fill(.quaternary)
                    .overlay(Image(systemName: "exclamationmark.triangle").foregroundStyle(.secondary))
                    .help("Could not load preview. Double-click to open the file.")
            } else {
                Rectangle().fill(.quaternary)
                    .overlay(ProgressView().controlSize(.small))
            }
        }
        .frame(width: side, height: side)
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .task(id: url) {
            let target = side * 2
            failed = false
            let img = await Task.detached(priority: .userInitiated) { () -> NSImage? in
                guard let cg = ImageLoader.load(url: url, maxPixel: Int(target)) else { return nil }
                return NSImage(cgImage: cg, size: .zero)
            }.value
            image = img
            failed = (img == nil)
        }
    }
}
