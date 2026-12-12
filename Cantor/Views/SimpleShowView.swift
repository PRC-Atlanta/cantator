import CantorCore
import SwiftUI

/// The Simple view, for an operator who is not a mixer. Three columns: the library's tags with
/// the queue under them, its songs, and the song on the right with the same state bar as the Advanced view and four big
/// buttons: Arm, Disarm, GO and Fade. It drives the same `ShowController`, so every safety rule
/// holds: picking a song is silent, Arm is silent, only GO makes the house audible, and GO keeps
/// its guards. The loaded service, if any, stays loaded and comes back with the Advanced view.
struct SimpleRootView: View {
    @State private var columns = NavigationSplitViewVisibility.all

    var body: some View {
        NavigationSplitView(columnVisibility: $columns) {
            VStack(spacing: 0) {
                SimpleTagList()
                Divider()
                SimpleQueueList()
            }
                .navigationSplitViewColumnWidth(min: 170, ideal: 200, max: 260)
                .toolbar { OperatorModeToolbarItem() }
        } content: {
            SimpleSongList()
                .navigationSplitViewColumnWidth(min: 260, ideal: 320, max: 420)
        } detail: {
            SimpleShowView()
        }
    }
}

/// Settings and the switch below, in the sidebar's part of the title bar beside the window buttons,
/// so both are on every screen of both views. Settings sits before the system's sidebar button.
struct OperatorModeToolbarItem: ToolbarContent {
    var body: some ToolbarContent {
        ToolbarItem(placement: .automatic) {
            SettingsLink { Label("Settings", systemImage: "gearshape") }
                .help("Settings (Command-,)")
        }
        ToolbarItem(placement: .navigation) { OperatorModeToggle() }
    }
}

/// Advanced or Simple. Off while a cue is armed or playing, since the two views arm different
/// things, and in Show Mode, which is a lock.
struct OperatorModeToggle: View {
    @AppEnvironment private var model

    var body: some View {
        Picker("View", selection: Binding(get: { model.settings.operatorMode }, set: { model.setOperatorMode($0) })) {
            Text("Advanced").tag(OperatorMode.full)
            Text("Simple").tag(OperatorMode.simple)
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .fixedSize()
        .disabled(model.show.showMode || model.show.state.holdsHouseEngine || model.isLoadingService)
        .help("Advanced: the service's cue list with waveform, EQ and every key. Simple: pick a song from the library, then Arm, GO and Fade.")
    }
}

/// All Songs and each tag that has a playable song, with counts.
private struct SimpleTagList: View {
    @AppEnvironment private var model

    private static let all = "\u{0}all"

    var body: some View {
        let songs = model.library.playbackTracks
        let tags = model.library.allTags.filter { tag in songs.contains { $0.tags.contains(tag) } }
        List(selection: Binding(get: { model.simpleTag ?? Self.all }, set: { model.simpleTag = $0 == Self.all ? nil : $0 })) {
            Label("All Songs", systemImage: "music.note.list")
                .badge(songs.count)
                .tag(Self.all)
            ForEach(tags, id: \.self) { tag in
                Label(PlaybackCategory.display(tag), systemImage: "tag")
                    .badge(songs.filter { $0.tags.contains(tag) }.count)
                    .tag(tag)
            }
        }
        .navigationTitle("Library")
    }
}

/// The queue, under the tags: songs dragged in from the song list, in the order the operator means
/// to play them. Clicking one picks it, as in the song list, and never plays. When a queued song
/// has played and ended, the next one is picked.
private struct SimpleQueueList: View {
    @AppEnvironment private var model
    @State private var isTargeted = false

    var body: some View {
        let queue = model.simpleQueue
        VStack(spacing: 0) {
            HStack {
                Text("Queue").font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
                Spacer()
                Button("Clear") { model.clearSimpleQueue() }
                    .buttonStyle(.borderless)
                    .font(.system(size: 11))
                    .focusable(false)
                    .disabled(queue.isEmpty)
                    .help("Empty the queue. The songs stay in the library.")
            }
            .padding(.horizontal, 16)
            .padding(.top, 10)
            .padding(.bottom, 4)
            List(selection: Binding(
                get: { model.simpleTrackID.flatMap { id in queue.contains { $0.id == id } ? id : nil } },
                set: { if let id = $0 { model.selectSimpleTrack(id) } }
            )) {
                ForEach(Array(queue.enumerated()), id: \.element.id) { index, track in
                    let isCurrent = model.show.activeCue?.track?.id == track.id
                    HStack(spacing: 8) {
                        Text("\(index + 1)").font(.system(size: 11, design: .monospaced)).foregroundStyle(.secondary)
                        Text(track.title).font(.system(size: 13, weight: isCurrent ? .semibold : .regular)).lineLimit(1)
                        Spacer(minLength: 2)
                        if isCurrent, model.show.state != .idle {
                            let style = StateStyle(model.show.state)
                            Image(systemName: style.symbol).foregroundStyle(style.color ?? .secondary)
                        }
                    }
                    .tag(track.id)
                    .help(track.title)
                    .contextMenu {
                        Button("Remove from Queue") { model.removeFromSimpleQueue(track.id) }
                    }
                }
                .onMove { model.moveSimpleQueue(from: $0, to: $1) }
                .onInsert(of: [.utf8PlainText]) { index, providers in
                    // The index is in the list as shown, which leaves out removed songs the saved
                    // queue may still hold, so the spot goes by the song shown there.
                    let anchor = queue.indices.contains(index) ? queue[index].id : nil
                    Self.loadTrackIDs(providers) { model.addToSimpleQueue($0, before: anchor) }
                }
            }
            .overlay {
                if queue.isEmpty {
                    Text("Drag songs here")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .allowsHitTesting(false)
                }
            }
        }
        .frame(minHeight: 120)
        .overlay {
            RoundedRectangle(cornerRadius: 6)
                .strokeBorder(Color.primary.opacity(isTargeted ? 0.7 : 0), lineWidth: 2)
                .padding(4)
                .allowsHitTesting(false)
        }
        // A drop anywhere in the section, off a row, goes to the end.
        .dropDestination(for: String.self) { items, _ in
            let ids = TrackDrag.trackIDs(items)
            guard !ids.isEmpty else { return false }
            model.addToSimpleQueue(ids)
            return true
        } isTargeted: { isTargeted = $0 }
    }

    /// The track ids in a drop between rows, which arrives as item providers.
    private static func loadTrackIDs(_ providers: [NSItemProvider], then add: @escaping @MainActor ([UUID]) -> Void) {
        for provider in providers {
            _ = provider.loadObject(ofClass: String.self) { text, _ in
                guard let text else { return }
                let ids = TrackDrag.trackIDs([text])
                guard !ids.isEmpty else { return }
                Task { @MainActor in add(ids) }
            }
        }
    }
}

/// The songs under the chosen tag, by title, with a search field. Selecting never plays.
private struct SimpleSongList: View {
    @AppEnvironment private var model
    @State private var search = ""
    @FocusState private var searching: Bool

    private var tracks: [Track] {
        var result = model.library.playbackTracks
        if let tag = model.simpleTag { result = result.filter { $0.tags.contains(tag) } }
        if !search.isEmpty {
            let query = search.lowercased()
            result = result.filter { $0.title.lowercased().contains(query) || $0.primaryFilename.lowercased().contains(query) }
        }
        return result.sorted { $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending }
    }

    var body: some View {
        let tracks = tracks
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Search songs", text: $search)
                    .textFieldStyle(.plain)
                    .focused($searching)
                    // Return ends the search, so the next keys reach the transport.
                    .onSubmit { searching = false }
                if !search.isEmpty {
                    Button { search = "" } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary) }
                        .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background(RoundedRectangle(cornerRadius: 7).fill(Color.primary.opacity(0.07)))
            .padding(10)
            Divider()
            List(tracks, selection: Binding(get: { model.simpleTrackID }, set: { model.selectSimpleTrack($0) })) { track in
                SimpleSongRow(track: track, isCurrent: model.show.activeCue?.track?.id == track.id, state: model.show.state)
                    .contentShape(Rectangle())
                    .draggable(TrackDrag.payload(track.id))
                    .contextMenu {
                        Button("Add to Queue") { model.addToSimpleQueue([track.id]) }
                    }
                    .tag(track.id)
            }
            .overlay {
                if tracks.isEmpty {
                    ContentUnavailableView(
                        search.isEmpty ? "No Songs" : "No Matches", systemImage: "music.note",
                        description: Text(search.isEmpty ? "Songs in the watched folders appear here." : "No song title or file name contains “\(search)”.")
                    )
                }
            }
        }
        .navigationTitle(model.simpleTag.map(PlaybackCategory.display) ?? "All Songs")
        // The keys don't work while the search field has focus, and the big buttons don't take it,
        // so pressing Arm lets go of it: Space must be GO, not a space in the search. Only Arm does,
        // never a change of state, which could take the field away mid-word and turn typing into keys.
        .onChange(of: model.simpleArmPresses) { searching = false }
    }
}

private struct SimpleSongRow: View {
    let track: Track
    let isCurrent: Bool
    let state: ShowState

    var body: some View {
        let style = StateStyle(isCurrent ? state : .idle)
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(track.title).font(.system(size: 14, weight: isCurrent ? .semibold : .regular)).lineLimit(1)
                let detail = ([TimeText.plain((track.endSec ?? track.durationSec) - track.startSec)] + track.tags.map(PlaybackCategory.display)).joined(separator: " · ")
                Text(detail).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 4)
            if isCurrent, state != .idle {
                Image(systemName: style.symbol).foregroundStyle(style.color ?? .secondary)
            } else if !track.isLocal {
                Image(systemName: track.hasCloudOnlyCopy ? "icloud" : "questionmark.folder")
                    .foregroundStyle(track.hasCloudOnlyCopy ? Theme.armed : Theme.danger)
                    .help(track.hasCloudOnlyCopy ? "Not downloaded" : "File is missing")
            }
        }
        .padding(.vertical, 3)
    }
}

/// The right side: the state bar, the song, the buttons.
struct SimpleShowView: View {
    static let minWidth: CGFloat = 560

    @AppEnvironment private var model

    var body: some View {
        VStack(spacing: 0) {
            StateBar()
            Divider()
            SimpleSongCard()
            Divider()
            SimpleTransportBar()
            Divider()
            SimpleKeyLegend()
        }
        .frame(minWidth: Self.minWidth)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Theme.showBackground)
        .navigationTitle(model.frontCue?.title ?? "Simple")
    }
}

/// The song the show is on: engaged, or else picked. Big, with what matters before pressing Arm.
private struct SimpleSongCard: View {
    @AppEnvironment private var model

    var body: some View {
        let show = model.show
        Group {
            if let cue = model.frontCue, let track = cue.track {
                let engaged = show.activeCue?.id == cue.id && show.state.holdsHouseEngine
                let style = StateStyle(engaged ? show.state : .idle)
                VStack(alignment: .leading, spacing: 14) {
                    Spacer(minLength: 0)
                    Text(track.title)
                        .font(.system(size: 34, weight: .bold))
                        .lineLimit(2)
                        .minimumScaleFactor(0.6)
                    HStack(spacing: 18) {
                        info("LENGTH", TimeText.plain((track.endSec ?? track.durationSec) - track.startSec))
                        if !track.tags.isEmpty { info("TAGS", track.tags.map(PlaybackCategory.display).joined(separator: ", ")) }
                        info("FADE", "\(String(format: "%.1f", track.fadeOutSec)) s")
                    }
                    if !track.notes.isEmpty {
                        Text(track.notes).font(.system(size: 14)).foregroundStyle(.secondary).lineLimit(3)
                    }
                    if track.durationSec > 0 {
                        SimplePlayBar(track: track, engaged: engaged, color: style.color)
                    }
                    if engaged {
                        EmptyView()
                    } else if !track.isLocal {
                        Label(track.hasCloudOnlyCopy ? "Not downloaded to this Mac yet, so it cannot be armed." : "The file is missing, so it cannot be armed.", systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(Theme.armed)
                            .font(.system(size: 14, weight: .medium))
                    } else if model.playNowLoading == track.id {
                        Label("Loading…", systemImage: "arrow.down.circle").foregroundStyle(.secondary).font(.system(size: 14, weight: .medium))
                    }
                    Spacer(minLength: 0)
                }
                .padding(28)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            } else {
                ContentUnavailableView(
                    "Pick a Song", systemImage: "music.note.list",
                    description: Text("Choose a song from the list. Nothing plays until you press Arm, then GO.")
                )
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Theme.panel)
    }

    private func info(_ title: String, _ value: String, color: Color? = nil) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
            Text(value).font(.system(size: 16, weight: .medium)).foregroundStyle(color ?? .primary).lineLimit(1)
        }
        .accessibilityElement(children: .combine)
    }
}

/// The whole recording as a bar, with the part that plays lit and its saved start and end flagged
/// with their times, so a song that begins partway through shows it at a glance. While the song is
/// engaged the bar fills to where it is; in Practice it is taller and a click moves the song there.
private struct SimplePlayBar: View {
    @AppEnvironment private var model
    let track: Track
    let engaged: Bool
    let color: Color?

    var body: some View {
        let show = model.show
        let length = track.durationSec
        let start = min(max(track.startSec, 0), length)
        let end = min(max(engaged ? show.endSec : track.endSec ?? length, start), length)
        let barHeight: CGFloat = engaged && show.practiceMode ? 28 : 10
        // A start well into the recording is a choice worth noticing, not trimmed silence.
        let startColor = start >= 5 ? Theme.armed : Color.secondary
        GeometryReader { geometry in
            let width = geometry.size.width
            let x = { (seconds: Double) in width * CGFloat(seconds / length) }
            ZStack(alignment: .topLeading) {
                // The recording, and the part of it that plays.
                Capsule().fill(Color.primary.opacity(0.10)).frame(height: barHeight)
                RoundedRectangle(cornerRadius: 2).fill(Color.primary.opacity(0.30))
                    .frame(width: max(x(end) - x(start), 2), height: barHeight)
                    .offset(x: x(start))
                if engaged {
                    let here = min(max(show.positionSec, 0), length)
                    // Played so far, from the start point, or from the click if that was before it.
                    let from = min(start, here)
                    RoundedRectangle(cornerRadius: 2).fill(color ?? .primary)
                        .frame(width: max(x(here) - x(from), 0), height: barHeight)
                        .offset(x: x(from))
                    Rectangle().fill(Color.white)
                        .frame(width: 2, height: barHeight + 6)
                        .offset(x: x(here) - 1, y: -3)
                }
                flag("START", start, at: x(start), width: width, barHeight: barHeight, color: startColor)
                flag("END", end, at: x(end), width: width, barHeight: barHeight, color: .secondary)
            }
            .contentShape(Rectangle().size(width: width, height: barHeight))
            .gesture(SpatialTapGesture().onEnded { tap in
                guard engaged, show.practiceMode, width > 0, tap.location.y <= barHeight else { return }
                show.seek(toSec: Double(tap.location.x / width) * length)
            })
            .pointerStyle(engaged && show.practiceMode ? .link : .default)
        }
        .frame(height: barHeight + 40)
        .help(engaged && show.practiceMode ? "Click to play from here" : "The lit part is what plays, from its Start to its End.")
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Plays from \(TimeText.plain(start)) to \(TimeText.plain(end)) of a \(TimeText.plain(length)) recording")
    }

    /// A tick through the bar with its name and time under it, kept inside the bar's width.
    private func flag(_ name: String, _ seconds: Double, at x: CGFloat, width: CGFloat, barHeight: CGFloat, color: Color) -> some View {
        let labelWidth: CGFloat = 64
        // Start reads to the right of its tick and End to the left, unless the edge is too near.
        let leading = name == "START" ? x + labelWidth <= width : x - labelWidth < 0
        return ZStack(alignment: .topLeading) {
            Rectangle().fill(color)
                .frame(width: 2, height: barHeight + 12)
                .offset(x: x - 1)
            VStack(alignment: leading ? .leading : .trailing, spacing: 0) {
                Text(name).font(.system(size: 10, weight: .bold))
                Text(TimeText.plain(seconds)).font(.system(size: 15, weight: .semibold, design: .monospaced))
            }
            .foregroundStyle(color)
            .frame(width: labelWidth, alignment: leading ? .leading : .trailing)
            .offset(x: leading ? x + 5 : x - labelWidth - 5, y: barHeight + 8)
        }
    }
}

/// Notices, the four big buttons and a house meter. The keys and the Transport menu do the same things.
private struct SimpleTransportBar: View {
    @AppEnvironment private var model

    var body: some View {
        let show = model.show
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 8) {
                if let notice = show.notice {
                    Label(notice, systemImage: "exclamationmark.triangle.fill").foregroundStyle(Theme.armed).font(.system(size: 14, weight: .medium))
                }
                if let alert = model.alert {
                    Label(alert, systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(Theme.armed)
                        .font(.system(size: 14, weight: .medium))
                        .lineLimit(2)
                        .help(alert)
                    Button("Dismiss") { model.alert = nil }
                        .buttonStyle(.borderless)
                        .hoverHighlight(outset: 3)
                        .focusable(false)
                }
                if show.notice == nil, model.alert == nil {
                    Text(hint).font(.system(size: 14)).foregroundStyle(.secondary)
                }
                Spacer()
                // On the notice line, so the big buttons keep their room in a narrow window.
                PracticeButton()
            }
            .frame(minHeight: 20)
            HStack(alignment: .bottom, spacing: 12) {
                bigButton("Arm", "A", enabled: canArm) { model.arm() }
                bigButton("Disarm", "D", enabled: isArmedOrHeld || model.playNowLoading != nil) { model.disarm() }
                Spacer().frame(width: 24)
                bigButton("GO", "Space", enabled: isArmedOrHeld, prominent: true) { show.go() }
                bigButton("Fade", "F", enabled: isLiveOrHeld) { show.fadeOut() }
                if case .faulted = show.state {
                    bigButton("Acknowledge", "Return", enabled: true) { show.acknowledgeFault() }
                }
                Spacer()
                MeterGroup(title: "HOUSE", meter: model.houseMeter, width: 150)
            }
        }
        .padding(18)
        .background(EQTheme.chrome)
        .environment(\.colorScheme, .dark)
    }

    /// What to do next, in one line.
    private var hint: String {
        switch model.show.state {
        case .idle: model.simpleTrack == nil ? "Pick a song." : "Arm, then GO when it is time."
        case .armed: "GO plays it. Disarm lets it go."
        case .live: "Fade ends it with its saved fade. Esc stops it."
        case .held: "GO resumes."
        case .fading, .panicking: "Ending."
        case .faulted: "The house output stopped. Acknowledge, then Arm again."
        }
    }

    private var canArm: Bool {
        guard model.show.state == .idle, let track = model.simpleTrack else { return false }
        return track.isLocal && model.playNowLoading == nil
    }

    private var isArmedOrHeld: Bool {
        switch model.show.state {
        case .armed, .held: return true
        default: return false
        }
    }

    private var isLiveOrHeld: Bool {
        switch model.show.state {
        case .live, .held: return true
        default: return false
        }
    }

    private func bigButton(_ title: String, _ key: String, enabled: Bool, prominent: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 2) {
                Text(title).font(.system(size: 18, weight: .bold))
                Text(key).font(.system(size: 11, design: .monospaced)).foregroundStyle(.secondary)
            }
            .frame(minWidth: 96, minHeight: 56)
            .padding(.horizontal, 6)
        }
        .buttonStyle(.bordered)
        .controlSize(.large)
        .tint(prominent ? Theme.neutralAccent : nil)
        .focusable(false)
        .hoverBrighten()
        .disabled(!enabled)
    }
}

private struct SimpleKeyLegend: View {
    var body: some View {
        HStack(spacing: 24) {
            ForEach(Self.items, id: \.0) { key, action in
                HStack(spacing: 6) {
                    Text(key).font(.system(size: 12, weight: .semibold, design: .monospaced))
                    Text(action).font(.system(size: 12)).foregroundStyle(.secondary)
                }
            }
            Spacer()
        }
        .padding(.horizontal, 16)
        .frame(height: 28)
        .background(Theme.panel)
    }

    private static let items = [
        ("A", "Arm"), ("Space", "GO"), ("F", "Fade"), ("D", "Disarm"), ("Esc", "Stop (fade)"), ("Esc Esc", "Stop now"), ("↑ ↓", "Pick song"),
    ]
}
