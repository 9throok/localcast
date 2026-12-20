import AppKit
import SwiftUI

/// `LocalCast --snapshot DIR` draws the menu in a few sample states to PNG files and quits
/// (for checking the design without clicking through it).
enum Snapshot {
    @MainActor
    static func runIfAsked() {
        let args = CommandLine.arguments
        guard let index = args.firstIndex(of: "--snapshot"), index + 1 < args.count else { return }
        let folder = URL(fileURLWithPath: args[index + 1])
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        NSApplication.shared.setActivationPolicy(.accessory)
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            for sample in ["ready", "live", "file", "problem"] {
                let model = CastModel()
                model.showSample(sample)
                let view = NSHostingView(rootView: MenuView(previewOptions: sample == "ready").environmentObject(model)
                    .background(Color(nsColor: .windowBackgroundColor)))
                view.appearance = NSAppearance(named: appearance)
                let size = view.fittingSize
                view.frame = NSRect(origin: .zero, size: size)
                let window = NSWindow(contentRect: view.frame, styleMask: [.borderless], backing: .buffered, defer: false)
                window.appearance = NSAppearance(named: appearance)
                window.backgroundColor = appearance == .darkAqua ? NSColor(white: 0.16, alpha: 1) : NSColor(white: 0.96, alpha: 1)
                window.contentView = view
                view.layoutSubtreeIfNeeded()
                RunLoop.main.run(until: Date().addingTimeInterval(0.3))
                guard let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { continue }
                view.cacheDisplay(in: view.bounds, to: bitmap)
                let name = "\(sample)-\(appearance == .darkAqua ? "dark" : "light").png"
                try? bitmap.representation(using: .png, properties: [:])?.write(to: folder.appendingPathComponent(name))
            }
        }
        exit(0)
    }
}

@main
struct LocalCastApp: App {
    @NSApplicationDelegateAdaptor private var delegate: AppDelegate
    @StateObject private var model = CastModel()

    init() {
        MainActor.assumeIsolated { Snapshot.runIfAsked() }
    }

    var body: some Scene {
        MenuBarExtra {
            MenuView()
                .environmentObject(model)
                .onAppear { delegate.model = model }
        } label: {
            Image(systemName: model.isCasting ? "tv.inset.filled" : "tv")
        }
        .menuBarExtraStyle(.window)
    }
}

/// Tells the TV to stop before the app quits.
final class AppDelegate: NSObject, NSApplicationDelegate {
    weak var model: CastModel?

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        MainActor.assumeIsolated { model?.stopAndWait() }
        return .terminateNow
    }
}

// MARK: - The menu

struct MenuView: View {
    @EnvironmentObject private var model: CastModel
    @State private var showOptions: Bool
    @State private var showDetails = false

    init(previewOptions: Bool = false) {
        _showOptions = State(initialValue: previewOptions)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            header
            if model.isCasting {
                nowCasting
                livePanel
                actionButton
            } else {
                tvCard
                modeTiles
                modeDetail
                if model.mode != .file { optionsSection }
                actionButton
            }
            if let problem = model.problem, !model.isCasting { problemView(problem) }
            detailsSection
            footer
        }
        .padding(16)
        .frame(width: 380)
        .animation(.easeInOut(duration: 0.2), value: model.phase)
        .animation(.easeInOut(duration: 0.2), value: model.mode)
        .task { if model.devices.isEmpty && !CommandLine.arguments.contains("--snapshot") { await model.findTVs() } }
    }

    // MARK: Header

    private var header: some View {
        HStack(spacing: 10) {
            ZStack {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(LinearGradient(colors: [.indigo, .blue], startPoint: .topLeading, endPoint: .bottomTrailing))
                Image(systemName: "tv").font(.system(size: 15, weight: .semibold)).foregroundStyle(.white)
            }
            .frame(width: 30, height: 30)
            VStack(alignment: .leading, spacing: 0) {
                Text("LocalCast").font(.headline)
                Text(model.isCasting ? "Casting to \(model.tvName)" : "Cast this Mac to your TV")
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer()
            StatusPill(phase: model.phase, startedAt: model.startedAt)
        }
    }

    // MARK: TV

    private var tvCard: some View {
        VStack(spacing: 6) {
            HStack(spacing: 10) {
                Image(systemName: "tv.and.mediabox").font(.title3).foregroundStyle(.secondary).frame(width: 28)
                Picker("TV", selection: $model.deviceID) {
                    ForEach(model.devices) { device in
                        Text("\(device.name)  ·  \(device.model)").tag(device.id)
                    }
                    Divider()
                    Text("By IP address…").tag(CastModel.manualDevice)
                }
                .labelsHidden()
                Button {
                    Task { await model.findTVs() }
                } label: {
                    if model.searching {
                        ProgressView().controlSize(.small).frame(width: 16, height: 16)
                    } else {
                        Image(systemName: "arrow.clockwise")
                    }
                }
                .buttonStyle(.borderless)
                .help("Look for TVs again")
            }
            .padding(10)
            .background(Card())
            if model.deviceID == CastModel.manualDevice {
                TextField("TV's IP address, e.g. 192.168.1.20", text: $model.manualIP)
                    .textFieldStyle(.roundedBorder)
            }
        }
        .disabled(model.isCasting)
    }

    // MARK: Modes

    private var modeTiles: some View {
        LazyVGrid(columns: [GridItem(.flexible(), spacing: 8), GridItem(.flexible(), spacing: 8)], spacing: 8) {
            ForEach(CastModel.Mode.allCases) { mode in
                ModeTile(mode: mode, selected: model.mode == mode) { model.mode = mode }
            }
        }
        .disabled(model.isCasting)
    }

    @ViewBuilder private var modeDetail: some View {
        switch model.mode {
        case .mirror:
            EmptyView()
        case .window:
            HStack {
                Picker("Window", selection: $model.windowID) {
                    if model.windows.isEmpty { Text("No windows found").tag(UInt32(0)) }
                    ForEach(model.windows) { Text($0.title).lineLimit(1).tag($0.id) }
                }
                Button { Task { await model.findWindows() } } label: { Image(systemName: "arrow.clockwise") }
                    .buttonStyle(.borderless)
                    .help("Refresh the window list")
            }
            .disabled(model.isCasting)
            .task { if !CommandLine.arguments.contains("--snapshot") { await model.findWindows() } }
        case .extend:
            HStack(spacing: 12) {
                Picker("Size", selection: $model.extendSize) {
                    Text("1280 × 720").tag("1280x720")
                    Text("1920 × 1080").tag("1920x1080")
                }
                Picker("Side", selection: $model.extendPosition) {
                    ForEach(["left", "right", "above", "below"], id: \.self) { Text($0.capitalized).tag($0) }
                }
            }
            .disabled(model.isCasting)
        case .file:
            fileDetail
        }
    }

    private var fileDetail: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button { model.chooseFile() } label: {
                HStack(spacing: 10) {
                    Image(systemName: model.file == nil ? "film.stack" : "film").font(.title3)
                        .foregroundStyle(model.file == nil ? Color.secondary : Color.accentColor).frame(width: 28)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(model.file?.lastPathComponent ?? "Choose a video…")
                            .lineLimit(1).truncationMode(.middle)
                        Text(model.file == nil ? "MP4, MKV, MOV and more" : "Click to choose another")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                }
                .padding(10)
                .background(Card())
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            HStack(spacing: 8) {
                LabeledField(icon: "clock", placeholder: "Start at 0:00", text: $model.startTime)
                LabeledField(icon: "waveform", placeholder: "Sound: eng", text: $model.audioLanguage).frame(width: 120)
            }
            OptionToggle(icon: "captions.bubble", title: "Subtitles (if the file has them)", isOn: $model.subtitles)
                .font(.callout)
        }
        .disabled(model.isCasting)
    }

    // MARK: Options

    private var optionsSection: some View {
        DisclosureGroup(isExpanded: $showOptions) {
            VStack(alignment: .leading, spacing: 10) {
                OptionToggle(icon: "speaker.wave.2", title: "Send sound to the TV", isOn: $model.sound)
                OptionToggle(icon: "speaker.slash", title: "Silence this Mac while casting", isOn: $model.muteMac)
                    .disabled(!model.sound)
                if model.mode != .window {
                    OptionToggle(icon: "bell.slash", title: "Keep notifications off the TV", isOn: $model.hideNotifications)
                }
                HStack {
                    Label("Delay", systemImage: "timer").frame(width: 110, alignment: .leading)
                    Picker("Delay", selection: $model.latency) {
                        Text("Instant").tag("instant")
                        Text("Balanced").tag("balanced")
                        Text("Smooth").tag("smooth")
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                }
                HStack {
                    Label("Max quality", systemImage: "dial.medium").frame(width: 110, alignment: .leading)
                    Slider(value: $model.bitrate, in: 2...12, step: 1)
                    Text("\(Int(model.bitrate)) Mbps").monospacedDigit().foregroundStyle(.secondary)
                        .frame(width: 58, alignment: .trailing)
                }
            }
            .font(.callout)
            .padding(.top, 8)
        } label: {
            HStack {
                Text("Sound and quality").font(.callout.weight(.medium))
                Spacer()
                if !showOptions {
                    Text(optionsSummary).font(.caption).foregroundStyle(.secondary)
                }
            }
            .contentShape(Rectangle())
            .onTapGesture { withAnimation { showOptions.toggle() } }
        }
        .disabled(model.isCasting)
    }

    private var optionsSummary: String {
        let sound = !model.sound ? "No sound" : model.muteMac ? "Sound on TV" : "Sound on both"
        return "\(sound) · \(model.latency.capitalized) · \(Int(model.bitrate)) Mbps"
    }

    // MARK: Start / stop

    private var actionButton: some View {
        Group {
            switch model.phase {
            case .idle:
                Button { model.start() } label: {
                    Label(startTitle, systemImage: "play.fill").frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(!model.canStart)
            case .starting, .casting:
                Button(role: .destructive) { model.stop() } label: {
                    Label("Stop casting", systemImage: "stop.fill").frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .tint(.red)
                .keyboardShortcut(.cancelAction)
            case .stopping:
                Button {} label: {
                    HStack(spacing: 8) { ProgressView().controlSize(.small); Text("Stopping…") }
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .disabled(true)
            }
        }
        .controlSize(.large)
    }

    private var startTitle: String {
        switch model.mode {
        case .mirror: return "Mirror my screen"
        case .window: return "Cast this window"
        case .extend: return "Use the TV as a 2nd screen"
        case .file: return "Play on the TV"
        }
    }

    // MARK: While casting

    /// What is on the TV right now, in place of the setup controls.
    private var nowCasting: some View {
        let mode = model.castingMode ?? model.mode
        return HStack(spacing: 12) {
            Image(systemName: ModeTile.icon(for: mode))
                .font(.system(size: 20, weight: .medium))
                .foregroundStyle(Color.accentColor)
                .frame(width: 36, height: 36)
                .background(Circle().fill(Color.accentColor.opacity(0.14)))
            VStack(alignment: .leading, spacing: 2) {
                Text(mode.rawValue).font(.callout.weight(.semibold))
                Text(castingDescription(mode)).font(.caption).foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.middle)
            }
            Spacer()
        }
        .padding(10)
        .background(Card())
    }

    private func castingDescription(_ mode: CastModel.Mode) -> String {
        switch mode {
        case .mirror: return "Your whole screen" + (model.sound ? ", with sound" : "")
        case .window: return model.windows.first { $0.id == model.windowID }?.title ?? "One window"
        case .extend:
            return "\(model.extendSize.replacingOccurrences(of: "x", with: " × ")), \(model.extendPosition) of your screen"
        case .file: return model.file?.lastPathComponent ?? "Video file"
        }
    }

    private var livePanel: some View {
        VStack(alignment: .leading, spacing: 10) {
            if model.phase == .starting {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(model.status).font(.callout).lineLimit(2)
                }
            } else if model.castingMode == .file, let playback = model.playback {
                playbackPanel(playback)
            } else {
                HStack(spacing: 6) {
                    StatChip(icon: "film.stack", text: model.live?.fps ?? "–")
                    StatChip(icon: "speedometer", text: model.live?.mbps ?? "–")
                    StatChip(icon: "wifi", text: model.live?.rtt ?? "–")
                    if model.sound {
                        StatChip(icon: model.soundLevel == "silent" ? "speaker" : "speaker.wave.2",
                                 text: model.soundLevel == "silent" ? "quiet" : (model.soundLevel ?? "sound"))
                    }
                }
                if model.castingMode == .extend {
                    Text("Drag windows off the \(model.extendPosition) edge of your screen to put them on the TV.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Card(tint: .green))
    }

    private func playbackPanel(_ playback: CastModel.Playback) -> some View {
        VStack(spacing: 8) {
            if let duration = playback.duration, duration > 0 {
                ProgressView(value: min(playback.current, duration), total: duration)
                    .progressViewStyle(.linear)
            }
            HStack {
                Text(Self.clock(playback.current)).monospacedDigit()
                Spacer()
                Text(playback.state.capitalized).foregroundStyle(.secondary)
                Spacer()
                Text(playback.duration.map(Self.clock) ?? "").monospacedDigit()
            }
            .font(.caption)
            HStack(spacing: 22) {
                Button { model.seek(-60) } label: { Image(systemName: "gobackward.60") }.help("Back 1 minute")
                Button { model.seek(-10) } label: { Image(systemName: "gobackward.10") }.help("Back 10 seconds")
                Button { model.togglePause() } label: {
                    Image(systemName: model.paused ? "play.circle.fill" : "pause.circle.fill").font(.system(size: 30))
                }
                .help(model.paused ? "Play" : "Pause")
                Button { model.seek(10) } label: { Image(systemName: "goforward.10") }.help("Forward 10 seconds")
                Button { model.seek(60) } label: { Image(systemName: "goforward.60") }.help("Forward 1 minute")
            }
            .font(.title3)
            .buttonStyle(.borderless)
        }
    }

    static func clock(_ seconds: Double) -> String {
        let s = Int(max(0, seconds))
        return s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, s / 60 % 60, s % 60)
                         : String(format: "%d:%02d", s / 60, s % 60)
    }

    private func problemView(_ text: String) -> some View {
        Label { Text(text).font(.caption).textSelection(.enabled) } icon: {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Card(tint: .orange))
    }

    // MARK: Details and footer

    private var detailsSection: some View {
        DisclosureGroup(isExpanded: $showDetails) {
            ScrollViewReader { proxy in
                ScrollView {
                    Text(model.log.isEmpty ? "Nothing yet." : model.log.joined(separator: "\n"))
                        .font(.system(size: 10, design: .monospaced))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .textSelection(.enabled)
                    Color.clear.frame(height: 1).id("end")
                }
                .frame(height: 150)
                .padding(6)
                .background(Card())
                .onChange(of: model.log.count) { _, _ in proxy.scrollTo("end") }
            }
            .padding(.top, 6)
        } label: {
            Text("Details").font(.caption).foregroundStyle(.secondary)
                .contentShape(Rectangle())
                .onTapGesture { withAnimation { showDetails.toggle() } }
        }
    }

    private var footer: some View {
        HStack {
            Label("Nothing leaves your network", systemImage: "lock.shield")
                .font(.caption2).foregroundStyle(.secondary)
            Spacer()
            Button("Quit") { NSApp.terminate(nil) }
                .buttonStyle(.borderless)
                .font(.caption)
        }
    }
}

// MARK: - Pieces

/// A soft rounded background for grouped content.
struct Card: View {
    var tint: Color?

    var body: some View {
        RoundedRectangle(cornerRadius: 10, style: .continuous)
            .fill(tint.map { $0.opacity(0.10) } ?? Color.primary.opacity(0.05))
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(tint.map { $0.opacity(0.25) } ?? Color.primary.opacity(0.08))
            )
    }
}

struct ModeTile: View {
    let mode: CastModel.Mode
    let selected: Bool
    let action: () -> Void

    static func icon(for mode: CastModel.Mode) -> String {
        switch mode {
        case .mirror: return "rectangle.on.rectangle"
        case .window: return "macwindow"
        case .extend: return "rectangle.split.2x1"
        case .file: return "play.rectangle"
        }
    }

    private var subtitle: String {
        switch mode {
        case .mirror: return "Your whole screen"
        case .window: return "One app, with its sound"
        case .extend: return "TV as an extra display"
        case .file: return "Full quality, by the TV"
        }
    }

    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 4) {
                Image(systemName: Self.icon(for: mode))
                    .font(.system(size: 18, weight: .medium))
                    .foregroundStyle(selected ? Color.accentColor : Color.secondary)
                    .frame(height: 24, alignment: .leading)
                Text(mode.rawValue).font(.callout.weight(.semibold))
                Text(subtitle).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(10)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(selected ? Color.accentColor.opacity(0.14) : Color.primary.opacity(0.05))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(selected ? Color.accentColor : Color.primary.opacity(0.08), lineWidth: selected ? 1.5 : 1)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

struct StatusPill: View {
    let phase: CastModel.Phase
    let startedAt: Date?

    var body: some View {
        HStack(spacing: 5) {
            Circle().fill(color).frame(width: 7, height: 7)
            if phase == .casting, let startedAt {
                TimelineView(.periodic(from: startedAt, by: 1)) { context in
                    Text("Live  " + MenuView.clock(context.date.timeIntervalSince(startedAt))).monospacedDigit()
                }
            } else {
                Text(label)
            }
        }
        .font(.caption.weight(.medium))
        .padding(.horizontal, 9)
        .padding(.vertical, 4)
        .background(Capsule().fill(color.opacity(0.15)))
        .foregroundStyle(phase == .idle ? Color.secondary : color)
    }

    private var label: String {
        switch phase {
        case .idle: return "Ready"
        case .starting: return "Connecting…"
        case .casting: return "Live"
        case .stopping: return "Stopping…"
        }
    }

    private var color: Color {
        switch phase {
        case .idle: return .gray
        case .starting, .stopping: return .orange
        case .casting: return .green
        }
    }
}

struct StatChip: View {
    let icon: String
    let text: String

    var body: some View {
        Label(text, systemImage: icon)
            .font(.caption.monospacedDigit())
            .lineLimit(1)
            .padding(.horizontal, 7)
            .padding(.vertical, 4)
            .background(Capsule().fill(Color.primary.opacity(0.07)))
    }
}

struct OptionToggle: View {
    let icon: String
    let title: String
    @Binding var isOn: Bool

    var body: some View {
        HStack {
            Label(title, systemImage: icon)
            Spacer()
            Toggle(title, isOn: $isOn).labelsHidden().toggleStyle(.switch).controlSize(.small)
        }
    }
}

struct LabeledField: View {
    let icon: String
    let placeholder: String
    @Binding var text: String

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: icon).foregroundStyle(.secondary)
            TextField(placeholder, text: $text).textFieldStyle(.plain)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(Card())
    }
}
