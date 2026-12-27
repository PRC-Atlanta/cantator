import AppKit
import CantorCore
import SwiftUI
import UniformTypeIdentifiers

struct LibraryView: View {
    @AppEnvironment private var model
    let filter: LibraryFilter
    @State private var selection: Set<UUID> = []
    @State private var search = ""
    @FocusState private var focus: Focus?

    private enum Focus { case search, list }
    @State private var sortOrder = [KeyPathComparator(\Track.title)]

    static func needsAttention(_ track: Track) -> Bool {
        track.needsEndPoint || !track.isLocal || !track.isAnalyzed
    }

    private var tracks: [Track] {
        var result = filter == .excluded ? model.library.excludedTracks : model.library.playbackTracks
        switch filter {
        case .all, .excluded: break
        case .attention: result = result.filter(Self.needsAttention)
        case .notDownloaded: result = result.filter { !$0.isLocal && $0.hasCloudOnlyCopy }
        case .tag(let tag): result = result.filter { $0.tags.contains(tag) }
        case .duplicates:
            let ids = Set(model.library.duplicateGroups.flatMap(\.trackIDs))
            result = result.filter { ids.contains($0.id) }
        }
        // Every typed word must be in the title or a filename, ignoring case and accents, so
        // "chiar vale" finds "Chiar și acolo în vale.mp3".
        let words = search.split(separator: " ").map(String.init)
        if !words.isEmpty {
            result = result.filter { track in
                words.allSatisfy { word in
                    track.title.localizedStandardContains(word) || track.files.contains { $0.filename.localizedStandardContains(word) }
                }
            }
        }
        return result.sorted(using: sortOrder)
    }

    /// Always in view above the list, whichever library list is chosen. In the toolbar the field
    /// folded away behind the track actions.
    private var searchBar: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Search titles and file names", text: $search)
                    .textFieldStyle(.plain)
                    .focused($focus, equals: .search)
                    // Return ends the search and hands the keys to the list, so the arrows move through what was found.
                    .onSubmit { focus = .list }
                    .onExitCommand {
                        if search.isEmpty { focus = .list } else { search = "" }
                    }
                if !search.isEmpty {
                    Button { search = "" } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary) }
                        .buttonStyle(.plain)
                        .help("Clear the search")
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background(RoundedRectangle(cornerRadius: 7).fill(Color.primary.opacity(0.07)))
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            Divider()
        }
        .background(.bar)
        // Command-F, as the toolbar field had. Invisible rather than hidden: a hidden button's
        // shortcut does not always fire.
        .background {
            Button("Search") { focus = .search }
                .keyboardShortcut("f")
                .opacity(0)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }

    var body: some View {
        let tracks = tracks
        Table(of: Track.self, selection: $selection, sortOrder: $sortOrder) {
            TableColumn("Title", value: \.title) { track in
                Text(track.title).lineLimit(1)
            }
            .width(min: 200, ideal: 300)
            TableColumn(filter == .excluded ? "Why" : "Tags") { (track: Track) in
                Text(track.exclusion?.reason ?? track.tags.joined(separator: ", ")).foregroundStyle(.secondary).lineLimit(1)
                    .help(track.exclusion?.reason ?? "")
            }
            .width(min: 70, ideal: filter == .excluded ? 260 : 110)
            TableColumn("Length", value: \.durationSec) { track in
                Text(TimeText.plain(track.durationSec)).font(.system(.body, design: .monospaced))
            }
            .width(60)
            TableColumn("Local") { (track: Track) in
                if track.isLocal {
                    Image(systemName: "internaldrive").foregroundStyle(.secondary).help("On this Mac")
                } else if track.hasCloudOnlyCopy {
                    Image(systemName: "icloud").foregroundStyle(Theme.armed).help("Not downloaded")
                } else {
                    Image(systemName: "questionmark.folder").foregroundStyle(Theme.danger).help("File is missing")
                }
            }
            .width(44)
            TableColumn("End") { (track: Track) in
                Image(systemName: track.endSec != nil ? "checkmark.circle" : track.needsEndPoint ? "circle" : "minus.circle")
                    .foregroundStyle(track.endSec == nil ? Color.secondary : Color.primary)
                    .help(track.endSec != nil ? "End point set"
                        : track.needsEndPoint ? "No end point, and the file ends in silence"
                        : "No end point needed: the sound runs to the end of the file")
            }
            .width(36)
            TableColumn("LUFS") { (track: Track) in
                Text(track.integratedLUFS.map { String(format: "%.1f", $0) } ?? "-")
                    .font(.system(.body, design: .monospaced))
                    .foregroundStyle(.secondary)
            }
            .width(56)
            TableColumn("Files") { (track: Track) in
                Text("\(track.files.count)").foregroundStyle(.secondary)
            }
            .width(40)
        } rows: {
            ForEach(tracks) { track in
                // Drag onto a service in the sidebar, or onto an item in a service.
                TableRow(track).draggable(TrackDrag.payload(track.id))
            }
        }
        .contextMenu(forSelectionType: UUID.self) { ids in
            TrackActions(ids: ids, clearSelection: { selection = [] })
            Divider()
            AddToServiceMenu(trackIDs: inTableOrder(ids))
        }
        .onDeleteCommand { exclude(selection) }
        .overlay {
            if tracks.isEmpty, !search.trimmingCharacters(in: .whitespaces).isEmpty {
                ContentUnavailableView(
                    "No Matches", systemImage: "magnifyingglass",
                    description: Text("No title or file name in this list contains “\(search)”.")
                )
            }
        }
        .focused($focus, equals: .list)
        .safeAreaInset(edge: .top, spacing: 0) { searchBar }
        .inspector(isPresented: .constant(true)) {
            Group {
                if selection.count == 1, let id = selection.first, let track = model.library.track(id: id) {
                    // A new identity per track, so text typed for one never lands on the next.
                    TrackInspector(track: track).id(track.id)
                } else if selection.count > 1 {
                    SelectionInspector(ids: selection, clearSelection: { selection = [] })
                } else {
                    ContentUnavailableView(
                        "No Track Selected", systemImage: "waveform",
                        description: Text("Shift-click or Command-click to select several tracks, or press Command-A for all.")
                    )
                }
            }
            .inspectorColumnWidth(min: 320, ideal: 380, max: 460)
        }
        .navigationTitle("Library")
        .navigationSubtitle(subtitle)
        // Leaving a list clears what was selected in it, so actions never reach hidden tracks.
        .onChange(of: filter) { selection = [] }
        // A search can hide selected tracks too.
        .onChange(of: search) { selection.formIntersection(Set(tracks.map(\.id))) }
        .onChange(of: selection) { model.preparePlayNow(selectedTrack) }
        .toolbar {
            ToolbarItem {
                PlayNowButton(track: selectedTrack)
            }
            ToolbarItemGroup {
                TrackActions(ids: selection, clearSelection: { selection = [] })
                    .labelStyle(.titleAndIcon)
            }
            ToolbarItem {
                let count = model.notDownloadedPlaybacks.count
                Button {
                    model.makeAllLocal()
                } label: {
                    Label("Make All Local", systemImage: "icloud.and.arrow.down")
                }
                .disabled(count == 0 || model.copiesLeft > 0 || model.show.showMode)
                .help(count == 0
                    ? "Every playback is on this Mac"
                    : "Download the \(count == 1 ? "playback" : "\(count) playbacks") only in the cloud into ~/Music/Cantor, one at a time")
            }
            ToolbarItem {
                ImportButton()
            }
            ToolbarItem {
                Button {
                    model.rescan()
                } label: {
                    Label("Rescan", systemImage: "arrow.clockwise")
                }
                .disabled(model.isScanning)
                .help("Rescan your folders")
            }
        }
    }

    private var selectedTrack: Track? {
        guard selection.count == 1, let id = selection.first else { return nil }
        return model.library.track(id: id)
    }

    private func inTableOrder(_ ids: Set<UUID>) -> [UUID] {
        tracks.map(\.id).filter(ids.contains)
    }

    private func exclude(_ ids: Set<UUID>) {
        let ids = ids.filter { model.library.track(id: $0)?.isExcluded == false }
        guard !ids.isEmpty else { return }
        model.excludeTracks(ids)
        selection = []
    }

    private var subtitle: String {
        if !selection.isEmpty { return "\(selection.count) of \(tracks.count) selected" }
        if let status = model.imports.status {
            return status.paused ? "Import paused until the show is idle" : "Importing \(status.filename) · \(status.percent)%"
        }
        if model.isScanning { return "Scanning" }
        if model.copiesLeft > 0 {
            return model.show.state.holdsHouseEngine ? "Copying paused until the show is idle" : "Copying \(model.copiesLeft) to ~/Music/Cantor"
        }
        if model.analyzingCount > 0 { return "Analyzing \(model.analyzingCount)" }
        if filter == .excluded { return "\(model.library.excludedTracks.count) left out of matching" }
        return "\(model.library.playbackTracks.count) tracks"
    }
}

/// Picks audio files and converts them into ~/Music/Cantor as m4a. Used in the toolbar and the File menu.
struct ImportButton: View {
    @AppEnvironment private var model

    var body: some View {
        Button {
            Self.choose(model)
        } label: {
            if let status = model.imports.status {
                Label {
                    Text(Self.text(status)).monospacedDigit()
                } icon: {
                    ProgressView(value: status.fraction).progressViewStyle(.circular).controlSize(.small)
                }
            } else {
                Label("Import…", systemImage: "square.and.arrow.down")
            }
        }
        .disabled(!model.canImport)
        .help(model.imports.status.map { status in
            status.paused
                ? "Import waits while a cue is armed or playing, or Show Mode is on."
                : "Converting \(status.filename). Choose more files to add them after it."
        }
            ?? "Convert audio files, or the audio from movies, to m4a in ~/Music/Cantor and add them to the library")
    }

    static func text(_ status: ImportQueue.Status) -> String {
        let count = status.total > 1 ? " \(status.number) of \(status.total)" : ""
        if status.paused { return "Import paused\(count)" }
        return count.isEmpty ? "Importing \(status.percent)%" : "Importing\(count) · \(status.percent)%"
    }

    static func choose(_ model: AppModel) {
        let panel = NSOpenPanel()
        panel.title = "Import Audio"
        panel.prompt = "Import"
        panel.message = "Files are converted to m4a. From a movie, only the audio is kept. Some file types need FFmpeg."
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        panel.allowedContentTypes = Importer.pickableExtensions.compactMap { UTType(filenameExtension: $0) }
        guard panel.runModal() == .OK else { return }
        model.importFiles(panel.urls)
    }
}

/// Exclude, Include, Make Local and Tag for the selected tracks. Used in the toolbar, the
/// right-click menu and the inspector when several tracks are selected.
/// Emergency: one click on a track, one click here, and it plays on the house output. It skips
/// the service, the arm-to-GO wait and the Show Mode lock, then hands over to the Show view.
private struct PlayNowButton: View {
    @AppEnvironment private var model
    let track: Track?

    var body: some View {
        let loading = track != nil && model.playNowLoading == track?.id
        Button {
            if let track { model.playNow(track) }
        } label: {
            Label(loading ? "Loading…" : "Arm + Play", systemImage: "play.fill")
                .labelStyle(.titleAndIcon)
        }
        .buttonStyle(.borderedProminent)
        .tint(Theme.danger)
        .disabled(!canPlay || model.playNowLoading != nil)
        .help(help)
    }

    private var canPlay: Bool {
        guard let track, track.isLocal else { return false }
        switch model.show.state {
        case .idle, .armed, .faulted: return true
        default: return false
        }
    }

    private var help: String {
        guard let track else { return "Select one track to play it on the house output right away" }
        if !track.isLocal { return "\(track.title) is not on this Mac yet" }
        if !canPlay { return "A cue is playing. Stop it first." }
        return "Play \(track.title) on the house output now, skipping arm and the service"
    }
}

private struct TrackActions: View {
    @AppEnvironment private var model
    let ids: Set<UUID>
    let clearSelection: () -> Void

    var body: some View {
        let tracks = ids.compactMap { model.library.track(id: $0) }
        let included = Set(tracks.filter { !$0.isExcluded }.map(\.id))
        let excluded = Set(tracks.filter(\.isExcluded).map(\.id))
        let locked = model.show.showMode
        Button {
            model.excludeTracks(included)
            clearSelection()
        } label: {
            Label("Exclude", systemImage: "eye.slash")
        }
        .disabled(included.isEmpty || locked)
        .help("Not a playback: leave out of matching and the library lists (Delete)")

        Button {
            model.keepTracks(excluded)
            clearSelection()
        } label: {
            Label("Include", systemImage: "eye")
        }
        .disabled(excluded.isEmpty || locked)
        .help("This is a playback: bring back from Excluded")

        if let id = included.first, included.count == 1, ids.count == 1, !model.otherDuplicates(of: id).isEmpty {
            Button {
                model.keepOnly(id)
            } label: {
                Label("Keep This One", systemImage: "checkmark.square")
            }
            .disabled(locked)
            .help("Keep this copy and move the others that look like the same song to Excluded")
        }

        Button {
            model.queueCopies(tracks.map(\.id))
        } label: {
            Label("Make Local", systemImage: "arrow.down.circle")
        }
        .disabled(tracks.isEmpty)
        .help("Copy to ~/Music/Cantor, downloading from Drive if needed")

        TagMenu(ids: ids)

        Button {
            model.sortWithClaude(included)
            clearSelection()
        } label: {
            Label(model.settings.llmEnabled ? "Sort with Claude" : "Sort", systemImage: "sparkle")
        }
        .disabled(included.isEmpty || locked)
        .help(model.settings.llmEnabled
            ? "Ask Claude which are playbacks, with a title and tag for each, and review them all in one list"
            : "Review the selected tracks in one list, with titles and tags guessed from their names. Turn on Claude in Settings for better suggestions.")
    }
}

/// Shown in place of the track inspector when several tracks are selected.
private struct SelectionInspector: View {
    @AppEnvironment private var model
    let ids: Set<UUID>
    let clearSelection: () -> Void

    var body: some View {
        let tracks = ids.compactMap { model.library.track(id: $0) }
        Form {
            Section {
                LabeledContent("Selected", value: "\(tracks.count) tracks")
                LabeledContent("Total length", value: TimeText.plain(tracks.reduce(0) { $0 + $1.durationSec }))
                let excluded = tracks.filter(\.isExcluded).count
                if excluded > 0 { LabeledContent("Excluded", value: "\(excluded)") }
                let notLocal = tracks.filter { !$0.isLocal }.count
                if notLocal > 0 { LabeledContent("Not on this Mac", value: "\(notLocal)") }
            }
            Section("Actions") {
                VStack(alignment: .leading, spacing: 8) {
                    TrackActions(ids: ids, clearSelection: clearSelection)
                        .labelStyle(.titleAndIcon)
                    AddToServiceMenu(trackIDs: tracks.sorted { $0.title < $1.title }.map(\.id))
                        .fixedSize()
                }
            }
            Section("Titles") {
                ForEach(tracks.sorted { $0.title < $1.title }.prefix(50), id: \.id) { track in
                    Text(track.title).lineLimit(1)
                }
                if tracks.count > 50 { Text("and \(tracks.count - 50) more").foregroundStyle(.secondary) }
            }
        }
        .formStyle(.grouped)
    }
}

private struct TrackInspector: View {
    @AppEnvironment private var model
    @Environment(\.openWindow) private var openWindow
    let track: Track
    @State private var tagText = ""
    /// The track the end point panel is open for. It opens for a track that ends in silence with
    /// no end point and stays open while the end is set, so it never vanishes mid-drag.
    @State private var endPanelFor: UUID?

    private var editing: Bool { !model.show.showMode }

    var body: some View {
        Form {
            if let exclusion = track.exclusion {
                Section("Excluded") {
                    Text(exclusion.reason)
                    Text("Excluded files are left out of matching and the other library lists.")
                        .font(.caption).foregroundStyle(.secondary)
                    Button("This Is a Playback") { model.keepTrack(track.id) }
                        .disabled(!editing)
                }
            }
            Section {
                WaveformEditor(track: track)
                    .frame(height: 110)
                    .listRowInsets(EdgeInsets())
                HStack {
                    let ending = max((track.endSec ?? track.durationSec) - 15, 0)
                    Button {
                        model.toggleAudition(track, fromSec: track.startSec)
                    } label: {
                        let on = model.isAuditioning(track, fromSec: track.startSec)
                        Label(on ? "Stop" : "Preview", systemImage: on ? "stop.fill" : "headphones")
                    }
                    Button {
                        model.toggleAudition(track, fromSec: ending)
                    } label: {
                        let on = model.isAuditioning(track, fromSec: ending)
                        Label(on ? "Stop" : "Preview Ending", systemImage: on ? "stop.fill" : "forward.end")
                    }
                    Spacer()
                    if let position = model.auditionPositionSec {
                        Text(TimeText.tenths(position)).font(.system(.body, design: .monospaced))
                    }
                }
                .disabled(!track.isLocal)
            }

            if endPanelFor == track.id {
                Section("End Point") {
                    EndPointPanel(track: track)
                }
            }

            Section("EQ") {
                let eq = track.eq ?? TrackEQ()
                EQThumbnail(eq: eq)
                    .frame(height: 44)
                HStack {
                    Button("Edit EQ") { openWindow(id: "eq", value: track.id) }
                    if track.eq != nil {
                        Toggle("On", isOn: Binding(get: { eq.isOn }, set: { value in model.updateTrack(track.id) { $0.eq?.isOn = value } }))
                            .disabled(!editing)
                    }
                    Spacer()
                    Text(eq.isFlat ? "Flat" : "Shaped").foregroundStyle(.secondary)
                }
            }

            Section("Points") {
                secondsField("Start", value: track.startSec) { value in model.updateTrack(track.id) { $0.startSec = value } }
                if let end = track.endSec {
                    secondsField("End", value: end) { value in model.updateTrack(track.id) { $0.endSec = value } }
                } else {
                    LabeledContent("End", value: "Not set")
                }
                HStack {
                    Button("Set End Here") {
                        if let position = model.auditionPositionSec { model.updateTrack(track.id) { $0.endSec = position } }
                    }
                    .disabled(model.auditionPositionSec == nil)
                    if let suggested = track.suggestedEndSec {
                        Button("Use \(TimeText.tenths(suggested))") { model.updateTrack(track.id) { $0.endSec = suggested } }
                            .help("Last point above -50 dBFS")
                    }
                }
                secondsField("Fade Out", value: track.fadeOutSec) { value in model.updateTrack(track.id) { $0.fadeOutSec = value } }
                secondsField("Fade In", value: track.fadeInSec) { value in model.updateTrack(track.id) { $0.fadeInSec = value } }
            }

            Section("Markers") {
                ForEach(track.markers) { marker in
                    HStack {
                        Text(marker.name)
                        Spacer()
                        Text(TimeText.tenths(marker.seconds)).font(.system(.body, design: .monospaced))
                        Button {
                            model.updateTrack(track.id) { $0.markers.removeAll { $0.id == marker.id } }
                        } label: {
                            Image(systemName: "minus.circle")
                        }
                        .buttonStyle(.borderless)
                        .hoverHighlight(outset: 3)
                    }
                }
                Button("Add Marker at Preview Position") {
                    if let position = model.auditionPositionSec {
                        model.updateTrack(track.id) {
                            $0.markers.append(Marker(name: "M\($0.markers.count + 1)", seconds: position))
                            $0.markers.sort { $0.seconds < $1.seconds }
                        }
                    }
                }
                .disabled(model.auditionPositionSec == nil)
            }

            Section("Level") {
                LabeledContent("Integrated", value: track.integratedLUFS.map { String(format: "%.1f LUFS", $0) } ?? "Not analyzed")
                LabeledContent("True Peak", value: track.truePeakDb.map { String(format: "%.1f dBTP", $0) } ?? "Not analyzed")
                LabeledContent("Playback Gain", value: TimeText.decibels(model.gainDb(for: track)))
                LabeledContent("Trim") {
                    Stepper(TimeText.decibels(track.trimDb), value: Binding(
                        get: { track.trimDb },
                        set: { value in model.updateTrack(track.id) { $0.trimDb = min(max(value, -12), 12) } }
                    ), step: 0.5)
                }
            }

            Section("Details") {
                TextField("Title", text: stringBinding(\.title))
                TextField("Key", text: stringBinding(\.key))
                TextField("Notes", text: stringBinding(\.notes), axis: .vertical).lineLimit(2...4)
                LabeledContent("Tags") {
                    HStack {
                        Text(track.tags.isEmpty ? "None" : track.tags.map(PlaybackCategory.display).joined(separator: ", "))
                            .foregroundStyle(.secondary)
                        TagMenu(ids: [track.id]).labelStyle(.iconOnly).fixedSize()
                    }
                }
                TextField("Add tag", text: $tagText)
                    .onSubmit {
                        model.addTag(tagText, to: [track.id])
                        tagText = ""
                    }
            }

            Section("Files") {
                ForEach(track.files, id: \.path) { file in
                    VStack(alignment: .leading, spacing: 1) {
                        Text(file.filename).lineLimit(1)
                        Text(file.path).font(.caption2).foregroundStyle(.secondary).lineLimit(2).textSelection(.enabled)
                    }
                }
                Button(model.makingLocal.contains(track.id) ? "Copying" : "Make Local") { model.makeLocal(track) }
                    .disabled(model.makingLocal.contains(track.id))
                    .help("Copy to ~/Music/Cantor. The original stays where it is.")
                AddToServiceMenu(trackIDs: [track.id])
            }
        }
        .formStyle(.grouped)
        .disabled(!editing)
        .onAppear(perform: openEndPanel)
        .onChange(of: track.id) { openEndPanel() }
        // Analysis can finish while the track is shown, and an unanalyzed track already counts as needing one.
        .onChange(of: track.needsEndPoint && track.isAnalyzed) { if track.needsEndPoint { openEndPanel() } }
    }

    private func openEndPanel() {
        endPanelFor = track.needsEndPoint && track.isAnalyzed && track.durationSec > 0 ? track.id : nil
    }

    private func stringBinding(_ path: WritableKeyPath<Track, String>) -> Binding<String> {
        Binding(get: { track[keyPath: path] }, set: { value in model.updateTrack(track.id) { $0[keyPath: path] = value } })
    }

    private func secondsField(_ title: String, value: Double, set: @escaping (Double) -> Void) -> some View {
        LabeledContent(title) {
            TextField(title, value: Binding(get: { value }, set: set), format: .number.precision(.fractionLength(1)))
                .labelsHidden()
                .multilineTextAlignment(.trailing)
                .font(.system(.body, design: .monospaced))
                .frame(width: 80)
        }
    }
}

/// Dragging near a boundary moves it. Dragging never plays anything.
private struct WaveformEditor: View {
    @AppEnvironment private var model
    let track: Track
    @State private var dragging: Boundary?

    private enum Boundary { case start, end }

    var body: some View {
        GeometryReader { geometry in
            WaveformCanvas(
                peaks: model.peaks(for: track.id), durationSec: track.durationSec, startSec: track.startSec,
                endSec: track.endSec, fadeSec: track.fadeOutSec, markers: track.markers
            )
            .overlay {
                if let message = model.unprocessedMessage(for: track) { UnprocessedLabel(message: message) }
            }
            .overlay(alignment: .topLeading) {
                if let position = model.auditionPositionSec, track.durationSec > 0, model.cueBus.trackID == track.id {
                    Rectangle().fill(Theme.cue).frame(width: 2)
                        .offset(x: geometry.size.width * CGFloat(position / track.durationSec))
                }
            }
            .contentShape(Rectangle())
            // Any drag moves the nearer boundary, so the whole waveform shows the resize pointer.
            .pointerStyle(model.show.showMode ? .default : .columnResize)
            .gesture(DragGesture(minimumDistance: 2).onChanged { value in
                guard track.durationSec > 0, !model.show.showMode else { return }
                let seconds = min(max(Double(value.location.x / geometry.size.width) * track.durationSec, 0), track.durationSec)
                if dragging == nil {
                    let toStart = abs(seconds - track.startSec)
                    let toEnd = abs(seconds - (track.endSec ?? track.durationSec))
                    dragging = toStart < toEnd ? .start : .end
                }
                switch dragging {
                case .start: model.updateTrack(track.id) { $0.startSec = min(seconds, ($0.endSec ?? $0.durationSec) - 0.1) }
                case .end: model.updateTrack(track.id) { $0.endSec = max(seconds, $0.startSec + 0.1) }
                case nil: break
                }
            }.onEnded { _ in dragging = nil })
        }
    }
}

/// The last 20 seconds of a track, drawn large so its end is easy to place. A click or drag sets
/// the end there.
private struct EndPointPanel: View {
    @AppEnvironment private var model
    let track: Track

    static let windowSec = 20.0
    /// Where Preview End started, so the button still stops it after the end moves.
    @State private var previewFrom: Double?
    /// The window while a drag is on, so it doesn't move under the pointer as the end moves.
    @State private var dragWindow: ClosedRange<Double>?

    /// The last 20 seconds, or, when the file ends in a longer silence, the 20 seconds around where
    /// the sound stops, so the music's ending is always in view.
    private var window: ClosedRange<Double> {
        let length = max(track.durationSec, 0.1)
        var upper = length
        if let lastSound = track.suggestedEndSec, lastSound + 5 < length {
            upper = max(lastSound + 5, (track.endSec ?? 0) + 2)
        }
        upper = min(upper, length)
        return min(max(upper - Self.windowSec, track.startSec, 0), upper - 0.1)...upper
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let end = track.endSec {
                Label("Ends at \(TimeText.tenths(end))", systemImage: "checkmark.circle").foregroundStyle(.secondary)
            } else {
                Label("Set where this song ends", systemImage: "exclamationmark.triangle.fill")
                    .font(.headline)
                    .foregroundStyle(Theme.armed)
                Text(explanation).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            EndWaveform(track: track, window: dragWindow ?? window, dragWindow: $dragWindow)
                .frame(height: 90)
            HStack {
                Text(TimeText.tenths(window.lowerBound))
                Spacer()
                Text(window.upperBound < track.durationSec - 0.05 ? "Where the sound stops" : "Last \(Int((window.upperBound - window.lowerBound).rounded())) seconds")
                Spacer()
                Text(TimeText.tenths(window.upperBound))
            }
            .font(.system(.caption, design: .monospaced))
            .foregroundStyle(.secondary)
            HStack {
                if track.endSec == nil, let suggested = track.suggestedEndSec {
                    Button("Use \(TimeText.tenths(suggested))") { model.updateTrack(track.id) { $0.endSec = suggested } }
                        .buttonStyle(.borderedProminent)
                        .tint(Theme.armed)
                        .help("Where the sound stops: the last point above -50 dBFS")
                }
                let fresh = max((track.endSec ?? track.suggestedEndSec ?? track.durationSec) - 8, track.startSec)
                let on = previewFrom.map { model.isAuditioning(track, fromSec: $0) } ?? false
                Button {
                    if on {
                        model.stopAudition()
                        previewFrom = nil
                    } else {
                        previewFrom = fresh
                        model.toggleAudition(track, fromSec: fresh)
                    }
                } label: {
                    Label(on ? "Stop" : "Preview End", systemImage: on ? "stop.fill" : "headphones")
                }
                .disabled(!track.isLocal)
                if let position = model.auditionPositionSec, model.cueBus.trackID == track.id {
                    Button("Set End Here") { model.updateTrack(track.id) { $0.endSec = position } }
                }
                Spacer()
            }
        }
        .padding(10)
        // Amber, the show's color for something to fix, until the end is set.
        .background(RoundedRectangle(cornerRadius: 8).fill(track.needsEndPoint ? Theme.armed.opacity(0.12) : .clear))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(track.needsEndPoint ? Theme.armed : .clear, lineWidth: 1.5))
    }

    private var explanation: String {
        guard let lastSound = track.suggestedEndSec else {
            return "No sound was found in this file. Click in the waveform where it should end."
        }
        let silence = track.durationSec - lastSound
        guard silence > 0 else {
            return "This file's length is an estimate, so where it ends is not known. Click or drag in the waveform to set the end."
        }
        return "The sound stops at \(TimeText.tenths(lastSound)), then the file runs \(String(format: "%.1f", silence)) seconds of silence. Click or drag in the waveform to set the end, or use where the sound stops."
    }
}

private struct EndWaveform: View {
    @AppEnvironment private var model
    let track: Track
    let window: ClosedRange<Double>
    @Binding var dragWindow: ClosedRange<Double>?

    var body: some View {
        GeometryReader { geometry in
            let span = window.upperBound - window.lowerBound
            WaveformCanvas(
                peaks: model.peaks(for: track.id), durationSec: track.durationSec, startSec: track.startSec,
                endSec: track.endSec, fadeSec: track.fadeOutSec, markers: track.markers, window: window
            )
            .overlay(alignment: .topLeading) {
                if let position = model.auditionPositionSec, model.cueBus.trackID == track.id, window.contains(position) {
                    Rectangle().fill(Theme.cue).frame(width: 2)
                        .offset(x: geometry.size.width * CGFloat((position - window.lowerBound) / span))
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 4))
            .contentShape(Rectangle())
            .pointerStyle(model.show.showMode ? .default : .columnResize)
            .help("Click or drag to set the end")
            .gesture(DragGesture(minimumDistance: 0).onChanged { value in
                guard !model.show.showMode, geometry.size.width > 0, track.durationSec > 0 else { return }
                if dragWindow == nil { dragWindow = window }
                // A drag past either edge stops at it, so the end never lands out of view.
                let seconds = min(max(window.lowerBound + Double(value.location.x / geometry.size.width) * span, window.lowerBound), window.upperBound)
                model.updateTrack(track.id) { $0.endSec = min(max(seconds, $0.startSec + 0.1), $0.durationSec) }
            }.onEnded { _ in dragWindow = nil })
        }
    }
}
