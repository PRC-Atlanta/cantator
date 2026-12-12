import AppKit
import CantorCore
import SwiftUI

enum SettingsTab: Hashable {
    case outputs, playback, services, folders, planningCenter, claude
}

/// Planning Center and Claude get a pane only while they are in use, chosen in Services.
struct SettingsView: View {
    @AppEnvironment private var model

    var body: some View {
        @Bindable var model = model
        TabView(selection: $model.settingsTab) {
            OutputsSettings().tabItem { Label("Outputs", systemImage: "hifispeaker.2") }.tag(SettingsTab.outputs)
            PlaybackSettings().tabItem { Label("Playback", systemImage: "slider.horizontal.3") }.tag(SettingsTab.playback)
            ServicesSettings().tabItem { Label("Services", systemImage: "calendar.badge.plus") }.tag(SettingsTab.services)
            FolderSettings().tabItem { Label("Folders", systemImage: "folder") }.tag(SettingsTab.folders)
            if model.settings.usesPlanningCenter {
                PlanningCenterSettings().tabItem { Label("Planning Center", systemImage: "calendar") }.tag(SettingsTab.planningCenter)
            }
            if model.settings.llmEnabled {
                ClaudeSettings().tabItem { Label("Claude", systemImage: "sparkle.magnifyingglass") }.tag(SettingsTab.claude)
            }
        }
        .frame(width: 560, height: 560)
        .onChange(of: model.settings.usesPlanningCenter) { _, uses in
            if !uses, model.settingsTab == .planningCenter { model.settingsTab = .services }
        }
        .onChange(of: model.settings.llmEnabled) { _, enabled in
            if !enabled, model.settingsTab == .claude { model.settingsTab = .services }
        }
    }
}

/// Where services come from, whether Claude helps, what happens to new files, and the templates.
private struct ServicesSettings: View {
    @AppEnvironment private var model

    var body: some View {
        Form {
            Section {
                Picker("Services come from", selection: Binding(
                    get: { model.settings.serviceSource },
                    set: { value in model.updateSettings { $0.serviceSource = value } }
                )) {
                    Text("Built in Cantator").tag(ServiceSource.standalone)
                    Text("Planning Center").tag(ServiceSource.planningCenter)
                }
                .pickerStyle(.radioGroup)
            } footer: {
                Text(model.settings.usesPlanningCenter
                    ? "Sync plans from your Planning Center account and match their items to your files. Adds Choose Service… and the sync button to the sidebar, and the Planning Center pane here. Services can still be built by hand."
                    : "No accounts and nothing leaves this Mac. New Service… in the sidebar builds a service, blank, from another service's order or from a template; tracks come from the Library. Planning Center stays out of the way.")
            }
            Section {
                Toggle("Use Claude to file new files and rank ambiguous matches", isOn: Binding(
                    get: { model.settings.llmEnabled },
                    set: { value in model.updateSettings { $0.llmEnabled = value } }
                ))
            } header: {
                Text("Claude (optional)")
            } footer: {
                Text("Works with services built here or synced. Uses the Claude account that Claude Code on this Mac is signed in to, and counts toward its usage. Claude gets file names, folder names, durations and item titles, never paths or audio, and nothing it suggests is applied until you accept it. On, it adds the Claude pane here, its status at the bottom of the sidebar and Resolve Ambiguous in the Service toolbar. Off, Cantator guesses from names.")
            }
            ClaudeConnectorSection()
            Section {
                Picker("New files", selection: Binding(
                    get: { model.settings.newFileHandling },
                    set: { value in model.updateSettings { $0.newFileHandling = value } }
                )) {
                    Text("Show me the list").tag(NewFileHandling.ask)
                    Text("Add them to the library quietly").tag(NewFileHandling.quiet)
                }
                .pickerStyle(.radioGroup)
            } footer: {
                Text(model.settings.newFileHandling == .ask
                    ? "The New Files list, with titles and tags guessed from the names, once no service is loaded and nothing is playing."
                    : "Files wait under New Files in the sidebar for \(NewFileInbox.quietWaitDays) days, so you can title and file them when you have time. After that they are ordinary library tracks.")
            }
            Section {
                if model.settings.templates.isEmpty {
                    Text("None yet. Save any service as a template from its toolbar.").foregroundStyle(.secondary)
                }
                ForEach(model.settings.templates) { template in
                    HStack {
                        VStack(alignment: .leading, spacing: 1) {
                            Text(template.name)
                            Text("\(template.summary) · saved \(template.savedAt.formatted(date: .abbreviated, time: .omitted))")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("Delete") { model.deleteTemplate(template.id) }
                    }
                }
            } header: {
                Text("Templates")
            } footer: {
                Text("A template keeps the sections and item titles, never the tracks.")
            }
            Section {
                Picker("Keep past services for", selection: Binding(
                    get: { model.settings.keepPastServicesWeeks },
                    set: { value in model.updateSettings { $0.keepPastServicesWeeks = value } }
                )) {
                    Text("4 weeks").tag(4)
                    Text("8 weeks").tag(8)
                    Text("6 months").tag(26)
                    Text("Forever").tag(0)
                }
            } footer: {
                Text("Services built in Cantator fold under Past Services once they are over, then leave after this long. Their play history stays with the tracks. Synced services come and go with the sync.")
            }
        }
        .formStyle(.grouped)
    }
}

private struct OutputsSettings: View {
    @AppEnvironment private var model

    var body: some View {
        let routing = model.settings.routing
        Form {
            Section("House") {
                devicePicker("Device", selection: routing.houseDeviceUID) { uid in
                    model.updateSettings { $0.routing.houseDeviceUID = uid }
                }
                pairPicker(uid: routing.houseDeviceUID, first: routing.houseFirstChannel) { first in
                    model.updateSettings { $0.routing.houseFirstChannel = first }
                }
            }
            Section("Cue (headphones)") {
                devicePicker("Device", selection: routing.cueDeviceUID) { uid in
                    model.updateSettings { $0.routing.cueDeviceUID = uid }
                }
                pairPicker(uid: routing.cueDeviceUID, first: routing.cueFirstChannel) { first in
                    model.updateSettings { $0.routing.cueFirstChannel = first }
                }
                if routing.sharesOutputs {
                    Label("House and cue must use different outputs.", systemImage: "xmark.octagon.fill")
                        .foregroundStyle(Theme.danger)
                }
            }
            Section {
                Toggle("Move macOS sounds off the house output while a service is loaded", isOn: Binding(
                    get: { model.settings.isolateSystemSound },
                    set: { value in model.updateSettings { $0.isolateSystemSound = value } }
                ))
            }
        }
        .formStyle(.grouped)
        // The next arm uses these, so they are part of the show.
        .disabled(model.show.showMode || model.show.state.holdsHouseEngine)
    }

    private func devicePicker(_ title: String, selection: String?, set: @escaping (String?) -> Void) -> some View {
        Picker(title, selection: Binding(get: { selection }, set: set)) {
            Text("None").tag(String?.none)
            ForEach(model.devices) { device in
                Text(device.name).tag(String?.some(device.uid))
            }
            if let selection, !model.devices.contains(where: { $0.uid == selection }) {
                Text("Disconnected device").tag(String?.some(selection))
            }
        }
    }

    @ViewBuilder
    private func pairPicker(uid: String?, first: Int, set: @escaping (Int) -> Void) -> some View {
        if let device = model.devices.first(where: { $0.uid == uid }), device.outputChannels > 2 {
            Picker("Outputs", selection: Binding(get: { first }, set: set)) {
                ForEach(Array(stride(from: 0, to: device.outputChannels - 1, by: 2)), id: \.self) { channel in
                    Text("\(channel + 1)-\(channel + 2)").tag(channel)
                }
            }
        }
    }
}

private struct PlaybackSettings: View {
    @AppEnvironment private var model

    private func binding<T>(_ path: WritableKeyPath<AppSettings, T>) -> Binding<T> {
        Binding(get: { model.settings[keyPath: path] }, set: { value in model.updateSettings { $0[keyPath: path] = value } })
    }

    var body: some View {
        Form {
            Section("Fades") {
                Stepper("Panic fade: \(String(format: "%.1f", model.settings.panicFadeSec)) s", value: binding(\.panicFadeSec), in: 0.2...5, step: 0.1)
                Stepper("Default end fade: \(String(format: "%.1f", model.settings.defaultFadeOutSec)) s", value: binding(\.defaultFadeOutSec), in: 0...15, step: 0.5)
            }
            .disabled(model.show.showMode)
            Section("Level") {
                Toggle("Match track loudness", isOn: binding(\.normalize))
                Stepper("Target: \(String(format: "%.0f", model.settings.targetLUFS)) LUFS", value: binding(\.targetLUFS), in: -30 ... -10, step: 1)
                    .disabled(!model.settings.normalize)
            }
            .disabled(model.show.showMode)
            if model.show.showMode {
                Text("Fades and levels are locked in Show Mode.").foregroundStyle(.secondary)
            }
            Section("Appearance") {
                Picker("Appearance", selection: binding(\.appearance)) {
                    Text("Dark").tag("dark")
                    Text("Light").tag("light")
                    Text("System").tag("system")
                }
            }
        }
        .formStyle(.grouped)
    }
}

/// Secrets go straight to the Keychain and are never kept in app state.
private struct SecretField: View {
    let title: String
    let key: Keychain.Key
    @State private var value = ""
    @State private var isSaved = false
    @State private var failure: String?

    var body: some View {
        LabeledContent(title) {
            HStack {
                SecureField(title, text: $value, prompt: Text(isSaved ? "Saved in Keychain" : "Not set")).labelsHidden()
                Button("Save") {
                    do {
                        try Keychain.write(value, for: key)
                        value = ""
                        isSaved = (try? Keychain.lookup(key)) != nil
                        failure = nil
                    } catch {
                        failure = error.localizedDescription
                    }
                }
                .disabled(value.isEmpty)
                Button("Clear") {
                    do {
                        try Keychain.write("", for: key)
                        isSaved = false
                        failure = nil
                    } catch {
                        failure = error.localizedDescription
                    }
                }
                .disabled(!isSaved)
            }
        }
        .onAppear {
            do {
                isSaved = try Keychain.lookup(key) != nil
            } catch {
                // Denied access is not the same as no token.
                isSaved = true
                failure = error.localizedDescription
            }
        }
        if let failure { Text(failure).foregroundStyle(Theme.danger) }
    }
}

private struct PlanningCenterSettings: View {
    @AppEnvironment private var model

    var body: some View {
        Form {
            Section {
                LabeledContent("Sync With", value: model.planningCenterSource == .token ? "API token" : "Claude connector")
                if let source = model.lastPlanningCenterSource {
                    LabeledContent("Last sync", value: source == .connector ? "Claude connector" : "API token")
                }
            } footer: {
                Text(model.planningCenterSource == .token
                    ? "Reads Planning Center directly with the token below. Claude isn't involved. If the token stops working and Claude is on, the Planning Center connector on your Claude account is used instead."
                    : "With no token below, reads the next \(PlanningCenterConnector.plansPerType) plans of each service type through the Planning Center connector on your Claude account, using Claude Code. Claude can only use the connector's read-only Services tools, and Cantator reads the plans from the connector's own answers. Claude does see item titles and descriptions, which can include names. It can take a few minutes and counts toward your Claude usage. Attachment filenames aren't available this way, so matching keeps the ones from the last token sync. Add a token to read Planning Center directly instead.")
            }
            Section {
                let types = model.knownServiceTypes
                let importAll = model.settings.importAllServiceTypes
                Toggle("Import all service types", isOn: Binding(
                    get: { importAll },
                    set: { value in model.updateSettings { $0.importAllServiceTypes = value } }
                ))
                .toggleStyle(.checkbox)
                if types.isEmpty {
                    Text("Sync once to list your service types.").foregroundStyle(.secondary)
                }
                ForEach(types, id: \.id) { type in
                    Toggle(type.name, isOn: Binding(
                        get: { importAll || !model.settings.hiddenServiceTypeIDs.contains(type.id) },
                        set: { shown in model.setServiceType(type, shown: shown) }
                    ))
                    .toggleStyle(.checkbox)
                    .padding(.leading, 20)
                    .disabled(importAll)
                }
            } header: {
                Text("Service Types")
            } footer: {
                Text(model.settings.importAllServiceTypes
                    ? "Sync Now reads every service type. Turn this off to import only the types you check."
                    : "Sync Now reads only the checked types, and only they appear in the sidebar. Choose Service… still lists every type, so a wedding or funeral can be added when it's needed. A type you check again comes back at the next sync.")
            }
            Section("API Token") {
                SecretField(title: "Application ID", key: .pcoAppID)
                SecretField(title: "Secret", key: .pcoSecret)
                Text("Create a Personal Access Token at api.planningcenteronline.com/oauth/applications.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section {
                HStack {
                    Button("Sync Now") { model.refreshPlans() }.disabled(model.isSyncing || model.show.showMode || model.show.state.holdsHouseEngine)
                    if model.isSyncing {
                        ProgressView().controlSize(.small)
                        Text(model.claudeWorking ?? "Syncing").foregroundStyle(.secondary)
                    }
                }
            } footer: {
                if model.show.showMode { Text("Sync is off in Show Mode, because it can add, drop and replace services. Refresh beside the service in the program reads just that service and keeps every loaded track.") }
            }
        }
        .formStyle(.grouped)
    }
}

/// How to let the Claude app or Claude Code reach Cantator: copy one of two snippets. Cantator
/// cannot add itself, since it has no access to Claude's own settings.
struct ClaudeConnectorSection: View {
    @State private var copied: String?

    private var executable: String { Bundle.main.executablePath ?? "/Applications/Cantator.app/Contents/MacOS/Cantator" }

    private var desktopConfig: String {
        let path = executable.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        return """
        {
          "mcpServers": {
            "cantator": {
              "command": "\(path)",
              "args": ["\(ClaudeConnector.launchArgument)"]
            }
          }
        }
        """
    }

    private var codeCommand: String {
        "claude mcp add --scope user cantator -- '\(executable.replacingOccurrences(of: "'", with: "'\\''"))' \(ClaudeConnector.launchArgument)"
    }

    var body: some View {
        Section {
            LabeledContent("Claude app") {
                Button(copied == "app" ? "Copied" : "Copy Config") { copy(desktopConfig, "app") }
            }
            LabeledContent("Claude Code") {
                Button(copied == "code" ? "Copied" : "Copy Command") { copy(codeCommand, "code") }
            }
        } header: {
            Text("Claude Connector")
        } footer: {
            Text("Lets Claude look through the library and load the Simple view's queue, for example from a typed list or a photo of one. Claude cannot play, arm, stop or change anything. Claude app: Settings, Developer, Edit Config, add the copied entry to the file, then reopen Claude. Claude Code: paste the copied command in Terminal. Do this again if Cantator is moved.")
        }
    }

    private func copy(_ text: String, _ which: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        copied = which
    }
}

struct ClaudeSettings: View {
    @AppEnvironment private var model

    private func binding(_ path: WritableKeyPath<AppSettings, String>) -> Binding<String> {
        Binding(get: { model.settings[keyPath: path] }, set: { value in model.updateSettings { $0[keyPath: path] = value } })
    }

    var body: some View {
        Form {
            Section {
                Toggle("Use Claude to file new files and rank ambiguous matches", isOn: Binding(
                    get: { model.settings.llmEnabled },
                    set: { value in model.updateSettings { $0.llmEnabled = value } }
                ))
                LabeledContent("Claude Account") {
                    HStack {
                        ClaudeStatusLabel(connection: model.claudeConnection)
                        Button("Check") { model.refreshClaudeConnection(verify: true) }
                        if model.claudeConnection == .signedOut {
                            // Terminal would take the transport keys while a cue is up.
                            Button("Sign In…") { model.signInToClaude() }
                                .disabled(model.show.showMode || model.show.state.holdsHouseEngine)
                        }
                    }
                }
                if model.claudeConnection != .connected {
                    Text(model.claudeConnection.detail).foregroundStyle(.secondary)
                }
            } footer: {
                Text("Uses the Claude account that Claude Code is signed in to, and counts toward that account's usage. No API key is used. Claude gets filenames, the two folders above each file, durations, embedded tags, category names and service item titles. It never gets paths or audio, and nothing is applied until you accept it. When Planning Center syncs through the Claude connector, Claude also reads service items' titles and descriptions there. Turning this off hides this pane; turn it on again in Services.")
            }
            Section("Usage") {
                LabeledContent("In Use") {
                    Label(model.claudeConnection.isConnected ? "Yes" : "No", systemImage: model.claudeConnection.isConnected ? "checkmark.circle" : "minus.circle")
                }
                Text(model.claudeConnection.usageSummary).foregroundStyle(.secondary)
                LabeledContent("Right Now") {
                    if let working = model.claudeWorking {
                        HStack(spacing: 6) {
                            ProgressView().controlSize(.small)
                            Text(working)
                        }
                    } else {
                        Text("Idle")
                    }
                }
                LabeledContent("Last Request") {
                    if let use = model.lastClaudeUse {
                        VStack(alignment: .trailing, spacing: 2) {
                            Text("\(use.purpose), \(use.date.formatted(date: .omitted, time: .shortened))")
                            Text(use.failure ?? "Succeeded")
                                .font(.caption)
                                .foregroundStyle(use.failure == nil ? Color.secondary : Theme.armed)
                                .multilineTextAlignment(.trailing)
                        }
                    } else {
                        Text("None since Cantator opened")
                    }
                }
                LabeledContent("Requests Since Opening", value: "\(model.claudeRequestsThisSession)")
            }
            Section {
                TextField("Model", text: binding(\.llmModel), prompt: Text("Account default"))
                TextField("Claude Code Path", text: binding(\.claudePath), prompt: Text("Found automatically"))
            }
        }
        .formStyle(.grouped)
        .onAppear { model.refreshClaudeConnection() }
    }
}

private struct FolderSettings: View {
    @AppEnvironment private var model
    @State private var selection: String?

    var body: some View {
        VStack(alignment: .leading) {
            List(model.settings.folders, id: \.self, selection: $selection) { folder in
                Text(folder).lineLimit(1).truncationMode(.middle)
            }
            HStack {
                Button("Add Folder") { addFolder() }
                Button("Remove") {
                    if let selection {
                        model.updateSettings { $0.folders.removeAll { $0 == selection } }
                    }
                }
                .disabled(selection == nil)
                Spacer()
                Button("Rescan") { model.rescan() }.disabled(model.isScanning)
            }
            // Adding a folder starts a full scan, and its panel takes the keys.
            .disabled(model.show.showMode)
            Text("Cantator watches these folders while it is open, and catches up when it starts. Files that arrive after a folder is added appear under New Files, once no service is loaded and nothing is playing.")
                .font(.callout)
                .foregroundStyle(.secondary)
            if !model.unreadableFiles.isEmpty {
                Text("\(model.unreadableFiles.count) files could not be read as audio.").foregroundStyle(.secondary)
            }
        }
        .padding()
    }

    private func addFolder() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        guard panel.runModal() == .OK else { return }
        let paths = panel.urls.map(\.path)
        model.updateSettings { settings in
            for path in paths where !settings.folders.contains(path) { settings.folders.append(path) }
        }
    }
}
