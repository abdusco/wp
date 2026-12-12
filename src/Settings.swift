import AppKit
import Carbon.HIToolbox
import Foundation
import ServiceManagement
import SwiftUI

enum HTTPState: Equatable { case stopped, listening(UInt16), failed(String) }

enum BlurTransitionSpeed: String, CaseIterable {
    case fast, normal, slow

    var title: String {
        switch self {
        case .fast: "Fast"
        case .normal: "Normal"
        case .slow: "Slow"
        }
    }

    var duration: CFTimeInterval {
        switch self {
        case .fast: 0.3
        case .normal: 0.6
        case .slow: 1.0
        }
    }
}

enum BlurTransitionStyle: String, CaseIterable {
    case instant, crossfade, focusPull

    var title: String {
        switch self {
        case .instant: "Instant"
        case .crossfade: "Crossfade"
        case .focusPull: "Focus pull"
        }
    }
}

let autoCycleIntervals: [(label: String, seconds: TimeInterval)] = [
    ("5s", 5), ("10s", 10), ("30s", 30), ("1m", 60), ("5m", 300), ("15m", 900),
    ("30m", 1800), ("1h", 3600), ("2h", 7200), ("6h", 21600), ("12h", 43200), ("24h", 86400),
]

enum HotkeyAction: String, CaseIterable, Codable {
    case next, prev, nextCurrentDisplay, prevCurrentDisplay, toggleBlur, toggleShuffle, toggleAutoCycle

    var title: String {
        switch self {
        case .next: "Next image"
        case .prev: "Previous image"
        case .nextCurrentDisplay: "Next image on display under cursor"
        case .prevCurrentDisplay: "Previous image on display under cursor"
        case .toggleBlur: "Toggle blur"
        case .toggleShuffle: "Toggle shuffle"
        case .toggleAutoCycle: "Toggle auto cycle"
        }
    }

    var carbonID: UInt32 { UInt32(Self.allCases.firstIndex(of: self)!) + 1 }
}

struct Hotkey: Codable, Equatable {
    var keyCode: UInt32
    var modifiers: UInt32
    var key: String

    var display: String {
        [(controlKey, "⌃"), (optionKey, "⌥"), (shiftKey, "⇧"), (cmdKey, "⌘")]
            .filter { modifiers & UInt32($0.0) != 0 }.map(\.1).joined() + key
    }
}

let functionKeyCodes = [
    kVK_F1, kVK_F2, kVK_F3, kVK_F4, kVK_F5, kVK_F6, kVK_F7, kVK_F8, kVK_F9, kVK_F10,
    kVK_F11, kVK_F12, kVK_F13, kVK_F14, kVK_F15, kVK_F16, kVK_F17, kVK_F18, kVK_F19, kVK_F20,
]

let specialKeyNames: [Int: String] = Dictionary(uniqueKeysWithValues: functionKeyCodes.enumerated().map { ($1, "F\($0 + 1)") }).merging([
    kVK_LeftArrow: "←", kVK_RightArrow: "→", kVK_UpArrow: "↑", kVK_DownArrow: "↓", kVK_Space: "Space",
    kVK_Return: "↩", kVK_Tab: "⇥", kVK_Delete: "⌫", kVK_ForwardDelete: "⌦", kVK_Home: "↖", kVK_End: "↘", kVK_PageUp: "⇞", kVK_PageDown: "⇟",
]) { a, _ in a }

struct Source: Codable, Identifiable, Equatable {
    var path: String
    var enabled = true
    var id: String { path }
}

final class AppState: ObservableObject {
    enum Change { case sources, blurAmount, autoCycle, http, hotkeys }
    private let d = UserDefaults.standard
    var onChange: (Change) -> Void = { _ in }

    @Published var sources: [Source] {
        didSet {
            d.set(try? JSONEncoder().encode(sources), forKey: "sources")
            onChange(.sources)
        }
    }
    @Published var autoBlurOnLock: Bool {
        didSet { d.set(autoBlurOnLock, forKey: "autoBlurOnLock") }
    }
    @Published var blurAmount: Double {
        didSet {
            d.set(blurAmount, forKey: "blurAmount")
            onChange(.blurAmount)
        }
    }
    @Published var blurTransitionSpeed: BlurTransitionSpeed {
        didSet { d.set(blurTransitionSpeed.rawValue, forKey: "blurTransitionSpeed") }
    }
    @Published var blurTransitionStyle: BlurTransitionStyle {
        didSet { d.set(blurTransitionStyle.rawValue, forKey: "blurTransitionStyle") }
    }
    @Published var autoCycle: Bool {
        didSet {
            d.set(autoCycle, forKey: "autoCycle")
            onChange(.autoCycle)
        }
    }
    @Published var autoCycleInterval: TimeInterval {
        didSet {
            d.set(autoCycleInterval, forKey: "autoCycleInterval")
            onChange(.autoCycle)
        }
    }
    @Published var httpEnabled: Bool {
        didSet {
            d.set(httpEnabled, forKey: "httpEnabled")
            onChange(.http)
        }
    }
    @Published var httpPort: Int {
        didSet {
            d.set(httpPort, forKey: "httpPort")
            onChange(.http)
        }
    }
    @Published var hotkeys: [HotkeyAction: Hotkey] {
        didSet {
            let map = Dictionary(uniqueKeysWithValues: hotkeys.map { ($0.key.rawValue, $0.value) })
            d.set(try? JSONEncoder().encode(map), forKey: "hotkeys")
            onChange(.hotkeys)
        }
    }
    @Published var httpState: HTTPState = .stopped
    @Published var failedHotkeys: Set<HotkeyAction> = []
    @Published var recordingHotkey: HotkeyAction? {
        didSet { if recordingHotkey != oldValue { onChange(.hotkeys) } }
    }
    @Published private(set) var loginStatus = SMAppService.mainApp.status
    @Published private(set) var loginError: String?

    var enabledSourcePaths: [String] { sources.filter(\.enabled).map(\.path) }
    var loginAvailable: Bool { Bundle.main.bundleIdentifier != nil }
    func refreshLogin() { loginStatus = SMAppService.mainApp.status }

    func setLoginEnabled(_ on: Bool) {
        do {
            if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
            loginError = nil
        } catch {
            loginError = error.localizedDescription
        }
        refreshLogin()
    }

    init() {
        d.register(defaults: [
            "autoBlurOnLock": true, "blurAmount": 50.0,
            "blurTransitionSpeed": BlurTransitionSpeed.normal.rawValue,
            "blurTransitionStyle": BlurTransitionStyle.focusPull.rawValue,
            "autoCycle": false, "autoCycleInterval": 300.0,
            "httpEnabled": false, "httpPort": 9876,
        ])
        sources = d.data(forKey: "sources").flatMap { try? JSONDecoder().decode([Source].self, from: $0) } ?? []
        autoBlurOnLock = d.bool(forKey: "autoBlurOnLock")
        blurAmount = min(100, max(0, d.double(forKey: "blurAmount")))
        blurTransitionSpeed = d.string(forKey: "blurTransitionSpeed").flatMap(BlurTransitionSpeed.init(rawValue:)) ?? .normal
        blurTransitionStyle = d.string(forKey: "blurTransitionStyle").flatMap(BlurTransitionStyle.init(rawValue:)) ?? .focusPull
        autoCycle = d.bool(forKey: "autoCycle")
        autoCycleInterval = d.double(forKey: "autoCycleInterval")
        httpEnabled = d.bool(forKey: "httpEnabled")
        httpPort = d.integer(forKey: "httpPort")
        let map = d.data(forKey: "hotkeys").flatMap { try? JSONDecoder().decode([String: Hotkey].self, from: $0) } ?? [:]
        hotkeys = Dictionary(uniqueKeysWithValues: map.compactMap { k, v in HotkeyAction(rawValue: k).map { ($0, v) } })
    }
}

struct GeneralSettingsView: View {
    @ObservedObject var state: AppState
    var httpPortOverride: UInt16?

    var body: some View {
        let intervalIdx = Binding(
            get: { Double(autoCycleIntervals.firstIndex { $0.seconds == state.autoCycleInterval } ?? 4) },
            set: { state.autoCycleInterval = autoCycleIntervals[Int($0.rounded())].seconds }
        )
        let (listening, statusText): (Bool, String) = switch state.httpState {
        case .stopped: (false, "Stopped")
        case .listening(let p): (true, "Listening on port \(p)")
        case .failed(let r): (false, "Failed: \(r)")
        }
        Form {
            Section {
                Toggle("Start at login", isOn: Binding(get: { state.loginStatus == .enabled }, set: { state.setLoginEnabled($0) }))
                    .disabled(!state.loginAvailable)
            } footer: {
                if !state.loginAvailable {
                    Text("Only available when running wp.app, not the bare binary.").foregroundStyle(.secondary)
                } else if state.loginStatus == .requiresApproval {
                    HStack {
                        Text("Needs approval in System Settings → Login Items.").foregroundStyle(.secondary)
                        Button("Open") { SMAppService.openSystemSettingsLoginItems() }.buttonStyle(.link)
                    }
                } else if let err = state.loginError {
                    Text(err).foregroundStyle(.red)
                }
            }
            Section("Blur") {
                LabeledContent("Amount") {
                    HStack {
                        Slider(value: Binding(get: { state.blurAmount }, set: { state.blurAmount = $0.rounded() }), in: 0...100)
                        Text("\(Int(state.blurAmount))%").monospacedDigit().frame(width: 40, alignment: .trailing)
                    }
                }
                Picker("Transition style", selection: $state.blurTransitionStyle) {
                    ForEach(BlurTransitionStyle.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                Picker("Transition", selection: $state.blurTransitionSpeed) {
                    ForEach(BlurTransitionSpeed.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                .disabled(state.blurTransitionStyle == .instant)
                Toggle("Blur when the screen locks or sleeps", isOn: $state.autoBlurOnLock)
            }
            Section("Auto Cycle") {
                LabeledContent("Interval") {
                    HStack {
                        Slider(value: intervalIdx, in: 0...Double(autoCycleIntervals.count - 1), step: 1)
                        Text(autoCycleIntervals[Int(intervalIdx.wrappedValue)].label).monospacedDigit().frame(width: 32, alignment: .trailing)
                    }
                }
            }
            Section {
                Toggle("Enable HTTP API", isOn: $state.httpEnabled)
                TextField("Port", value: $state.httpPort, format: .number.grouping(.never)).disabled(!state.httpEnabled)
                LabeledContent("Status") {
                    HStack(spacing: 6) {
                        Circle().fill(listening ? Color.green : Color.red).frame(width: 8, height: 8)
                        Text(statusText)
                    }
                }
            } header: {
                Text("HTTP API")
            } footer: {
                VStack(alignment: .leading, spacing: 4) {
                    if let httpPortOverride {
                        Text("PORT=\(String(httpPortOverride)) is set in the environment, so the API runs on that port and these settings apply on the next launch without it.")
                    }
                    Text("GET /next, /prev, /blur, /auto-cycle. Add ?current_display=true to /next or /prev to change only the display under the cursor.")
                    Text("Listens on all network interfaces, so other devices on your network can reach it.")
                }
                .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .onAppear { state.refreshLogin() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in state.refreshLogin() }
    }
}

struct SourcesSettingsView: View {
    @ObservedObject var state: AppState
    let overridden: Bool
    @State private var selection: Set<String> = []
    @State private var isDropTarget = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            VStack(spacing: 0) {
                List(selection: $selection) {
                    ForEach(state.sources) { src in
                        HStack(spacing: 8) {
                            Toggle("Enabled", isOn: Binding(
                                get: { state.sources.first { $0.id == src.id }?.enabled ?? false },
                                set: { v in if let i = state.sources.firstIndex(where: { $0.id == src.id }) { state.sources[i].enabled = v } }
                            ))
                            .toggleStyle(.checkbox)
                            .labelsHidden()
                            VStack(alignment: .leading, spacing: 1) {
                                Text(URL(fileURLWithPath: src.path).lastPathComponent)
                                Text((src.path as NSString).abbreviatingWithTildeInPath).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        .padding(.vertical, 2)
                    }
                }
                .listStyle(.plain)
                .onDeleteCommand(perform: removeSelected)
                .overlay { if state.sources.isEmpty { Text("Drop folders here or click +").foregroundStyle(.secondary) } }
                Divider()
                HStack(spacing: 0) {
                    Button(action: addFolders) { Image(systemName: "plus").frame(width: 24, height: 20) }.help("Add folders")
                    Divider().frame(height: 14)
                    Button(action: removeSelected) { Image(systemName: "minus").frame(width: 24, height: 20) }
                        .help("Remove selected folders")
                        .disabled(selection.isEmpty)
                    Spacer()
                }
                .buttonStyle(.borderless)
                .padding(.horizontal, 4)
                .padding(.vertical, 2)
            }
            .background(Color(nsColor: .controlBackgroundColor))
            .clipShape(RoundedRectangle(cornerRadius: 6))
            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(
                isDropTarget ? Color.accentColor : Color(nsColor: .separatorColor), lineWidth: isDropTarget ? 2 : 1))
            .onDrop(of: [.fileURL], isTargeted: $isDropTarget) { providers in
                for p in providers {
                    _ = p.loadObject(ofClass: URL.self) { url, _ in
                        guard let url, (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true else { return }
                        DispatchQueue.main.async { add([url]) }
                    }
                }
                return true
            }
            if overridden {
                Text("Paths passed on the command line are in use. Changes here apply on the next launch without arguments.")
                    .font(.callout).foregroundStyle(.secondary)
            }
        }
        .padding(20)
    }

    private func removeSelected() {
        state.sources.removeAll { selection.contains($0.id) }
        selection = []
    }

    private func add(_ urls: [URL]) {
        let known = Set(state.sources.map(\.path))
        state.sources += urls.map(\.path).filter { !known.contains($0) }.map { Source(path: $0) }
    }

    private func addFolders() {
        let p = NSOpenPanel()
        p.canChooseDirectories = true
        p.canChooseFiles = false
        p.allowsMultipleSelection = true
        p.prompt = "Add"
        if p.runModal() == .OK { add(p.urls) }
    }
}

struct HotkeysSettingsView: View {
    @ObservedObject var state: AppState
    @State private var monitor: Any?

    var body: some View {
        Form {
            Section {
                ForEach(HotkeyAction.allCases, id: \.self) { action in
                    let rec = state.recordingHotkey == action
                    let hk = state.hotkeys[action]
                    LabeledContent(action.title) {
                        HStack(spacing: 6) {
                            if state.failedHotkeys.contains(action) {
                                Image(systemName: "exclamationmark.triangle.fill")
                                    .foregroundStyle(.yellow)
                                    .help("Couldn't register. Another app or another action here already uses this shortcut.")
                            }
                            Button(action: { rec ? stop() : start(action) }) {
                                Text(rec ? "Type shortcut…" : hk?.display ?? "Record Shortcut")
                                    .foregroundStyle(hk == nil || rec ? .secondary : .primary)
                                    .frame(minWidth: 110)
                            }
                        }
                    }
                }
            } footer: {
                Text("Click a shortcut to record a new one. Esc cancels, Delete clears. Shortcuts need ⌘, ⌥ or ⌃ unless they use a function key.")
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .onChange(of: state.recordingHotkey) { if $0 == nil { removeMonitor() } }
        .onDisappear(perform: stop)
    }

    private func start(_ action: HotkeyAction) {
        removeMonitor()
        state.recordingHotkey = action
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) {
            handle($0, for: action)
            return nil
        }
    }

    private func handle(_ event: NSEvent, for action: HotkeyAction) {
        let code = Int(event.keyCode)
        let flags = event.modifierFlags.intersection([.control, .option, .shift, .command])
        if code == kVK_Escape {
            stop()
            return
        }
        if flags.isEmpty && (code == kVK_Delete || code == kVK_ForwardDelete) {
            state.hotkeys[action] = nil
            stop()
            return
        }
        guard functionKeyCodes.contains(code) || !flags.isDisjoint(with: [.control, .option, .command]) else {
            NSSound.beep()
            return
        }
        var mods: UInt32 = 0
        for (f, c) in [(.control, controlKey), (.option, optionKey), (.shift, shiftKey), (.command, cmdKey)] as [(NSEvent.ModifierFlags, Int)] where flags.contains(f) {
            mods |= UInt32(c)
        }
        let key = specialKeyNames[code] ?? (event.characters(byApplyingModifiers: []) ?? "?").uppercased()
        state.hotkeys[action] = Hotkey(keyCode: UInt32(code), modifiers: mods, key: key)
        stop()
    }

    private func stop() {
        removeMonitor()
        state.recordingHotkey = nil
    }

    private func removeMonitor() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
    }
}
