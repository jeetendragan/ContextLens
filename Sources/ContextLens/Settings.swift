import AppKit
import Combine
import Security
import ServiceManagement
import Speech
import SwiftUI

final class AppSettings {
    static let shared = AppSettings()
    private let defaults = UserDefaults.standard
    private let keyAccount = "anthropic-api-key"

    var model: String {
        get { defaults.string(forKey: "model") ?? "claude-haiku-5-5" }
        set { defaults.set(newValue, forKey: "model") }
    }

    var provider: AIProvider {
        AIProvider(rawValue: defaults.string(forKey: "provider") ?? "") ?? .claude
    }

    /// The open source model in Ollama, such as gemma4:26b.
    var localModel: String { defaults.string(forKey: "localModel") ?? "" }

    var isReady: Bool { makeClient() != nil }

    /// What answers lookups, or nil until it's set up.
    func makeClient() -> (any LLMClient)? {
        switch provider {
        case .local:
            return localModel.isEmpty ? nil : OllamaClient(model: localModel, webSearch: webSearch)
        case .claude:
            guard let apiKey, !apiKey.isEmpty else { return nil }
            return ClaudeClient(apiKey: apiKey, model: model, webSearch: webSearch)
        }
    }

    /// What picks the terms to underline: always the fastest Claude model, or the open source one.
    func makeTermClient() -> (any LLMClient)? {
        switch provider {
        case .local:
            return localModel.isEmpty ? nil : OllamaClient(model: localModel, webSearch: false)
        case .claude:
            guard let apiKey, !apiKey.isEmpty else { return nil }
            return ClaudeClient(apiKey: apiKey, model: TermFinder.model, webSearch: false)
        }
    }

    var webSearch: Bool {
        get { defaults.object(forKey: "webSearch") as? Bool ?? true }
        set { defaults.set(newValue, forKey: "webSearch") }
    }

    var shortcut: Shortcut {
        get {
            guard let d = defaults.data(forKey: "shortcut"), let sc = try? JSONDecoder().decode(Shortcut.self, from: d)
            else { return .default }
            return sc
        }
        set {
            defaults.set(try? JSONEncoder().encode(newValue), forKey: "shortcut")
            NotificationCenter.default.post(name: .shortcutChanged, object: nil)
        }
    }

    /// Open a card's source links on hover (else only on click / ⌘`).
    var hoverPreviews: Bool {
        get { defaults.object(forKey: "hoverPreviews") as? Bool ?? true }
        set { defaults.set(newValue, forKey: "hoverPreviews") }
    }

    var hoverDelay: Double {
        get { defaults.object(forKey: "hoverDelay") as? Double ?? 0.4 }
        set { defaults.set(newValue, forKey: "hoverDelay") }
    }

    /// Holding the shortcut underlines the terms worth looking up in the front window.
    var holdToHighlight: Bool {
        get { defaults.object(forKey: "holdToHighlight") as? Bool ?? true }
        set { defaults.set(newValue, forKey: "holdToHighlight") }
    }

    /// Language for voice follow-ups (a locale identifier such as en-IN); nil follows the system.
    var voiceLocale: String? {
        get { defaults.string(forKey: "voiceLocale").flatMap { $0.isEmpty ? nil : $0 } }
        set { defaults.set(newValue ?? "", forKey: "voiceLocale") }
    }

    var includeScreenshot: Bool {
        get { defaults.object(forKey: "includeScreenshot") as? Bool ?? true }
        set { defaults.set(newValue, forKey: "includeScreenshot") }
    }

    /// Cached after the first read so the hotkey never touches storage.
    private var cachedKey: String?

    /// Stored in a user-only file, not the Keychain: this app is self-signed without a team ID, so
    /// macOS ties Keychain access to each build's hash and asks again after every rebuild.
    /// A key left in the Keychain by older builds is moved to the file once (one last prompt).
    var apiKey: String? {
        get {
            if let cachedKey { return cachedKey }
            if let k = KeyFile.read() {
                cachedKey = k
            } else if let legacy = Keychain.get(keyAccount) {
                KeyFile.write(legacy)
                cachedKey = legacy
            } else {
                cachedKey = ProcessInfo.processInfo.environment["ANTHROPIC_API_KEY"]
            }
            return cachedKey
        }
        set {
            if let v = newValue?.trimmed, !v.isEmpty {
                KeyFile.write(v)
                cachedKey = v
            } else {
                KeyFile.delete()
                cachedKey = nil
            }
        }
    }
}

/// ~/Library/Application Support/Context Lens/anthropic-api-key, readable only by the user (0600).
enum KeyFile {
    private static var dir: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Context Lens", isDirectory: true)
    }
    private static var file: URL { dir.appendingPathComponent("anthropic-api-key") }

    static func read() -> String? {
        guard let s = try? String(contentsOf: file, encoding: .utf8) else { return nil }
        let t = s.trimmed
        return t.isEmpty ? nil : t
    }

    static func write(_ value: String) {
        let fm = FileManager.default
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        fm.createFile(atPath: file.path, contents: Data(value.utf8), attributes: [.posixPermissions: 0o600])
        try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    }

    static func delete() {
        try? FileManager.default.removeItem(at: file)
    }
}

enum Keychain {
    private static let service = "com.jeet.ContextLens"

    private static func query(_ account: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: account]
    }

    static func get(_ account: String) -> String? {
        var q = query(account)
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let data = out as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func set(_ value: String, account: String) {
        delete(account)
        var q = query(account)
        q[kSecValueData as String] = Data(value.utf8)
        SecItemAdd(q as CFDictionary, nil)
    }

    static func delete(_ account: String) {
        SecItemDelete(query(account) as CFDictionary)
    }
}

// MARK: - Settings window

enum SettingsSection: String, CaseIterable, Identifiable {
    case general = "General", ai = "AI", cards = "Cards & previews", permissions = "Permissions", health = "Health", about = "About"
    var id: String { rawValue }
    var icon: String {
        switch self {
        case .general: "gearshape"
        case .ai: "sparkles"
        case .cards: "rectangle.stack"
        case .permissions: "lock.shield"
        case .health: "waveform.path.ecg"
        case .about: "info.circle"
        }
    }
}

struct SettingsView: View {
    @State private var section: SettingsSection? = .general
    var initial: SettingsSection = .general

    var body: some View {
        NavigationSplitView {
            List(SettingsSection.allCases, selection: $section) { s in
                Label(s.rawValue, systemImage: s.icon).tag(s)
            }
            .navigationSplitViewColumnWidth(190)
        } detail: {
            Group {
                switch section ?? .general {
                case .general: GeneralPane()
                case .ai: AIPane()
                case .cards: CardsPane()
                case .permissions: PermissionsPane()
                case .health: HealthPane()
                case .about: AboutPane()
                }
            }
            .formStyle(.grouped)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        }
        .frame(width: 780, height: 560)
        .onAppear { section = initial }
        .onReceive(NotificationCenter.default.publisher(for: .showSettingsSection)) { note in
            if let s = note.object as? SettingsSection { section = s }
        }
    }
}

struct GeneralPane: View {
    @State private var launchAtLogin = LoginItem.isEnabled
    @AppStorage("holdToHighlight") private var holdToHighlight = true
    @State private var loginError: String?

    var body: some View {
        Form {
            Section("Shortcut") {
                ShortcutRecorder()
                Text("Point at text (or select it) and press the shortcut. It works in every app.")
                    .font(.caption).foregroundStyle(.secondary)
                Toggle("Hold the shortcut to underline terms worth looking up", isOn: $holdToHighlight)
                Text("Hold it for a moment and Context Lens underlines the names, places, acronyms and jargon in the front window. Hover over or click an underline for its card.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("Startup") {
                Toggle("Open Context Lens when you log in", isOn: $launchAtLogin)
                    .onChange(of: launchAtLogin) { _, on in
                        loginError = LoginItem.set(on)
                        launchAtLogin = LoginItem.isEnabled
                    }
                if let loginError { Text(loginError).font(.caption).foregroundStyle(.orange) }
            }
            Section("How to use") {
                VStack(alignment: .leading, spacing: 6) {
                    Text("• Point at a name, company or term and press \(AppSettings.shared.shortcut.label) for a card.")
                    Text("• Hold \(AppSettings.shared.shortcut.label) to underline the terms worth knowing on the page; hover over one or click it for its card. Esc, a click elsewhere or another press clears them.")
                    Text("• Point at a link (or a web address in plain text) to open it in your browser.")
                    Text("• Select text inside a card or preview and press the shortcut again to stack a new card.")
                    Text("• Esc closes the card you're in. Drag a card by its top bar to keep it open.")
                    Text("• Cards stay with the window or tab you started in, and hide while you're elsewhere.")
                }
                .font(.callout)
            }
        }
    }
}

struct AIPane: View {
    @State private var apiKey = AppSettings.shared.apiKey ?? ""
    @State private var saved = false
    @AppStorage("model") private var model = "claude-haiku-5-5"
    @AppStorage("webSearch") private var webSearch = true
    @AppStorage("provider") private var provider = AIProvider.claude.rawValue

    var body: some View {
        Form {
            Section {
                Picker("Answer with", selection: $provider) {
                    Text("Claude").tag(AIProvider.claude.rawValue)
                    Text("Open source model on this Mac").tag(AIProvider.local.rawValue)
                }
            }
            if provider == AIProvider.local.rawValue {
                LocalModelSection()
            } else {
                claude
            }
            Section("Web") {
                Toggle("Search the web for current info", isOn: $webSearch)
                if provider == AIProvider.local.rawValue {
                    if webSearch { SearchSection() }
                } else {
                    Text("Web search adds sources you can preview, and keeps people and company facts current.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
        }
    }

    @ViewBuilder private var claude: some View {
            Section("Claude API key") {
                HStack {
                    SecureField("API key", text: $apiKey, prompt: Text("sk-ant-…"))
                        .onSubmit(save)
                    Button("Paste") {
                        if let s = NSPasteboard.general.string(forType: .string)?.trimmed, !s.isEmpty { apiKey = s; save() }
                    }
                    Button("Save", action: save).keyboardShortcut(.defaultAction)
                }
                HStack {
                    Text("Stored on this Mac in a file only your account can read.")
                        .font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Link("Get a key…", destination: URL(string: "https://platform.claude.com/settings/keys")!)
                        .font(.caption)
                    if saved { Text("Saved").font(.caption).foregroundStyle(.green) }
                }
            }
            Section("Model") {
                Picker("Model", selection: $model) {
                    Text("Haiku 5.5 (fastest)").tag("claude-haiku-5-5")
                    Text("Sonnet 5.5 (balanced)").tag("claude-sonnet-5-5")
                    Text("Opus 5.5 (most capable)").tag("claude-opus-5-5")
                }
            }
    }

    private func save() {
        AppSettings.shared.apiKey = apiKey
        saved = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { saved = false }
    }
}

struct CardsPane: View {
    @AppStorage("includeScreenshot") private var screenshot = true
    @AppStorage("hoverPreviews") private var hoverPreviews = true
    @AppStorage("hoverDelay") private var hoverDelay = 0.4

    var body: some View {
        Form {
            Section("Reading the screen") {
                Toggle("Attach a small screenshot around the pointer", isOn: $screenshot)
                Text("Helps with PDFs, images and apps that don't expose their text. Needs Screen Recording.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("Source links") {
                Toggle("Open a card's source links when you hover over them", isOn: $hoverPreviews)
                HStack {
                    Text("Hover delay")
                    Slider(value: $hoverDelay, in: 0.2...1.5, step: 0.1)
                    Text(String(format: "%.1f s", hoverDelay)).monospacedDigit().frame(width: 44, alignment: .trailing)
                }
                .disabled(!hoverPreviews)
            }
            VoiceSettingsSection()
            Section("Closing cards") {
                Text("Esc closes the card you're in. A new lookup outside the cards replaces any you haven't dragged. Cards hide while you're in another tab, window or app, and come back when you return.")
                    .font(.callout).foregroundStyle(.secondary)
            }
        }
    }
}

/// Voice follow-ups: the language the recognizer listens for (accents are picked up better
/// when it matches, e.g. English (India)).
struct VoiceSettingsSection: View {
    @State private var locale = AppSettings.shared.voiceLocale ?? ""
    @State private var locales: [Locale] = []
    @State private var installed: Set<String> = []

    var body: some View {
        Section("Voice follow-ups") {
            Picker("Language", selection: $locale) {
                Text("Same as macOS (\(Locale.current.localizedString(forIdentifier: Locale.current.identifier) ?? Locale.current.identifier))").tag("")
                ForEach(locales, id: \.identifier) { l in
                    let name = Locale.current.localizedString(forIdentifier: l.identifier) ?? l.identifier
                    Text(installed.contains(l.identifier) ? name : "\(name) · downloads on first use").tag(l.identifier)
                }
            }
            .onChange(of: locale) { _, v in AppSettings.shared.voiceLocale = v.isEmpty ? nil : v }
            Text("Click the mic in a card's follow-up bar and ask. It sends when you pause; Esc cancels. Speech is turned into text on this Mac and is free. Pick your variety of English (for example India or UK) for better results with your accent.")
                .font(.caption).foregroundStyle(.secondary)
        }
        .task {
            if #available(macOS 26.0, *) {
                let all = await SpeechTranscriber.supportedLocales
                installed = Set(await SpeechTranscriber.installedLocales.map(\.identifier))
                locales = all.sorted {
                    (Locale.current.localizedString(forIdentifier: $0.identifier) ?? "") <
                    (Locale.current.localizedString(forIdentifier: $1.identifier) ?? "")
                }
            } else {
                locales = SFSpeechRecognizer.supportedLocales().sorted { $0.identifier < $1.identifier }
            }
        }
    }
}

struct PermissionsPane: View {
    @State private var axTrusted = AXIsProcessTrusted()
    @State private var screenOK = CGPreflightScreenCaptureAccess()
    @State private var micOK = MicCapture.status == .authorized
    private let timer = Timer.publish(every: 1, on: .main, in: .common).autoconnect()

    var body: some View {
        Form {
            Section {
                row("Accessibility", "Reads the text under your pointer. Required.", ok: axTrusted) {
                    _ = AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary)
                    openPane("Privacy_Accessibility")
                }
                row("Microphone", "For asking follow-ups by voice. Optional.", ok: micOK) {
                    if MicCapture.status == .notDetermined {
                        Task { _ = await VoicePermissions.request() }
                    } else {
                        openPane("Privacy_Microphone")
                    }
                }
                row("Screen Recording", "A small screenshot around the pointer for apps that hide their text. Optional.", ok: screenOK) {
                    if !ScreenSnapshot.requestPermission() { openPane("Privacy_ScreenCapture") }
                }
            }
            Section {
                Text("If a permission shows as on in System Settings but not here, turn it off and on again, or remove Context Lens from the list and add it back.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .onReceive(timer) { _ in
            axTrusted = AXIsProcessTrusted()
            screenOK = CGPreflightScreenCaptureAccess()
            micOK = MicCapture.status == .authorized
        }
    }

    private func row(_ title: String, _ detail: String, ok: Bool, action: @escaping () -> Void) -> some View {
        HStack(alignment: .top) {
            Image(systemName: ok ? "checkmark.circle.fill" : "exclamationmark.circle")
                .foregroundStyle(ok ? .green : .orange)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                Text(detail).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            if ok { Text("On").foregroundStyle(.secondary) } else { Button("Grant…", action: action) }
        }
    }

    private func openPane(_ anchor: String) {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(anchor)") {
            NSWorkspace.shared.open(url)
        }
    }
}

struct AboutPane: View {
    private var version: String {
        let v = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
        let b = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?"
        return "\(v) (\(b))"
    }

    var body: some View {
        Form {
            Section {
                HStack(spacing: 14) {
                    Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 64, height: 64)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Context Lens").font(.title3.weight(.semibold))
                        Text("Version \(version)").foregroundStyle(.secondary)
                    }
                }
                Text("Point at anything on screen and get the most useful facts about it, with sources, in a floating card.")
                    .font(.callout)
            }
            Section("Where things live") {
                LabeledContent("API key", value: "~/Library/Application Support/Context Lens")
                LabeledContent("Logs", value: "Console.app, subsystem com.jeet.ContextLens")
            }
        }
    }
}

/// Click, then press the new shortcut. Esc cancels.
struct ShortcutRecorder: View {
    @State private var shortcut = AppSettings.shared.shortcut
    @State private var recording = false
    @State private var message: String?
    @State private var monitor: Any?
    @ObservedObject private var status = HotKeyStatus.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Look up what's under the pointer")
                Spacer()
                Button(action: toggle) {
                    Text(recording ? "Press a shortcut…" : shortcut.label)
                        .frame(minWidth: 120)
                        .monospaced()
                }
                .controlSize(.large)
                if shortcut != .default {
                    Button("Reset") { apply(.default) }
                }
            }
            HStack(spacing: 6) {
                Text("Suggestions:").font(.caption).foregroundStyle(.secondary)
                ForEach(Shortcut.suggestions, id: \.label) { sc in
                    Button(sc.label) { apply(sc) }
                        .buttonStyle(.bordered).controlSize(.small)
                        .disabled(sc == shortcut)
                }
            }
            if let message {
                Text(message).font(.caption).foregroundStyle(.orange)
            } else if let c = shortcut.conflict {
                Text("\(shortcut.label) is also macOS's shortcut for \(c). Context Lens takes it over while it's running.")
                    .font(.caption).foregroundStyle(.orange)
            }
            if !status.registered {
                Text("macOS didn't accept \(shortcut.label). Another app may already use it; pick a different one.")
                    .font(.caption).foregroundStyle(.red)
            }
        }
        .onDisappear(perform: stop)
    }

    private func toggle() { recording ? stop() : start() }

    private func start() {
        message = nil
        recording = true
        NotificationCenter.default.post(name: .shortcutRecording, object: true)   // pause the global hotkey
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            if event.keyCode == UInt16(53) && event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty {
                stop()                         // Esc cancels
                return nil
            }
            let sc = Shortcut(event: event)
            if !sc.hasRequiredModifier {
                message = "Include ⌘, ⌥ or ⌃ so the shortcut doesn't get in the way of typing."
                return nil
            }
            apply(sc)
            return nil
        }
    }

    private func stop() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        if recording {
            recording = false
            NotificationCenter.default.post(name: .shortcutRecording, object: false)
        }
    }

    private func apply(_ sc: Shortcut) {
        stop()
        message = nil
        shortcut = sc
        AppSettings.shared.shortcut = sc
    }
}

/// Launch at login via SMAppService.
enum LoginItem {
    static var isEnabled: Bool { SMAppService.mainApp.status == .enabled }

    /// Returns an error message, or nil on success.
    static func set(_ on: Bool) -> String? {
        do {
            if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
            if on && SMAppService.mainApp.status == .requiresApproval {
                SMAppService.openSystemSettingsLoginItems()
                return "Approve Context Lens in System Settings → General → Login Items."
            }
            return nil
        } catch {
            return "Couldn't change this: \(error.localizedDescription)"
        }
    }
}

extension Notification.Name {
    /// Switches the main window to a section (object: SettingsSection).
    static let showSettingsSection = Notification.Name("ContextLens.showSettingsSection")
}
