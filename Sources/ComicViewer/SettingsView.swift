import ComicCore
import SwiftUI

struct SettingsView: View {
    @AppStorage(Prefs.layout) private var layout = PageLayout.single.rawValue
    @AppStorage(Prefs.direction) private var direction = ReadingDirection.leftToRight.rawValue
    @AppStorage(Prefs.background) private var background = ReaderBackground.dark.rawValue
    @AppStorage(Prefs.showStatusBar) private var showStatusBar = true
    @AppStorage(Prefs.panelStorage) private var panelStorage = PanelStorage.ask.rawValue
    @AppStorage(Prefs.pageBeforePanels) private var pageBeforePanels = false
    @AppStorage(Prefs.pageAfterPanels) private var pageAfterPanels = false
    @AppStorage(Prefs.claudeKeySet) private var claudeKeySet = false
    @AppStorage(Prefs.claudeModel) private var claudeModel = ClaudePanelReader.Model.haiku.rawValue
    @State private var apiKey = ""
    @State private var keyStatus: KeyStatus = .unchecked

    private enum KeyStatus: Equatable { case unchecked, checking, accepted, failed(String) }

    var body: some View {
        Form {
            Section("New comics open with") {
                Picker("Page layout", selection: $layout) {
                    ForEach(PageLayout.allCases, id: \.rawValue) { Text($0.title).tag($0.rawValue) }
                }
                Picker("Reading direction", selection: $direction) {
                    ForEach(ReadingDirection.allCases, id: \.rawValue) { Text($0.title).tag($0.rawValue) }
                }
            }
            Section {
                Toggle("Show the whole page before its panels", isOn: $pageBeforePanels)
                Toggle("Show the whole page again after its panels", isOn: $pageAfterPanels)
            } header: {
                Text("Reading panel by panel")
            } footer: {
                Text("Applies from the next page you turn to.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section {
                Picker("Save panel edits", selection: $panelStorage) {
                    ForEach(PanelStorage.allCases, id: \.rawValue) { Text($0.title).tag($0.rawValue) }
                }
            } header: {
                Text("Panels")
            } footer: {
                Text("Saving in the comic file adds a small file to a CBZ or folder so your edits travel with the comic. Pages are never changed. CBR and PDF comics can’t be written to; their edits stay in Comic Viewer.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section {
                SecureField("Anthropic API key", text: $apiKey, prompt: Text("sk-ant-…"))
                    .onChange(of: apiKey) { _, key in
                        ClaudeKey.store(key)
                        claudeKeySet = ClaudeKey.stored != nil
                        keyStatus = .unchecked
                    }
                Picker("Model", selection: $claudeModel) {
                    ForEach(ClaudePanelReader.Model.allCases, id: \.rawValue) { Text($0.title).tag($0.rawValue) }
                }
                HStack {
                    Button("Check Key") { checkKey() }
                        .disabled(apiKey.trimmingCharacters(in: .whitespaces).isEmpty || keyStatus == .checking)
                    switch keyStatus {
                    case .unchecked: EmptyView()
                    case .checking: ProgressView().controlSize(.small)
                    case .accepted: Label("Key accepted", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                    case .failed(let why): Label(why, systemImage: "xmark.circle.fill").foregroundStyle(.red).lineLimit(2)
                    }
                }
            } header: {
                Text("Panels read by Claude (optional, with your own Anthropic API key)")
            } footer: {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Comic Viewer works fully without this, and does not include access to Claude. If you have your own Anthropic account, you can enter its API key here; the panel editor then gets an Ask Claude button next to Detect. Pressing it sends the page on screen to Anthropic with your key, and Anthropic bills your account: roughly a tenth of a cent a page with Haiku, several cents with the larger models. Pages are never sent unless you press the button. The answer is saved the same way as panels you set by hand. The key is stored in your keychain and goes nowhere but Anthropic.")
                    HStack(spacing: 12) {
                        Link("Get an API key", destination: URL(string: "https://console.anthropic.com/settings/keys")!)
                        Link("Anthropic’s privacy policy", destination: URL(string: "https://www.anthropic.com/legal/privacy")!)
                    }
                }
                .font(.caption).foregroundStyle(.secondary)
            }
            Section("Appearance") {
                Picker("Background", selection: $background) {
                    ForEach(ReaderBackground.allCases, id: \.rawValue) { Text($0.title).tag($0.rawValue) }
                }
                Toggle("Show status bar", isOn: $showStatusBar)
            }
        }
        .formStyle(.grouped)
        .frame(width: 480, height: 820)
        .onAppear {
            apiKey = ClaudeKey.stored ?? ""
            claudeKeySet = !apiKey.isEmpty
        }
    }

    private func checkKey() {
        let key = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        keyStatus = .checking
        Task {
            do {
                try await ClaudePanelReader.check(apiKey: key)
                keyStatus = .accepted
            } catch {
                keyStatus = .failed(error.localizedDescription)
            }
        }
    }
}
