// Better Rocksmith (BRs) - one app for the Rocksmith 2014 (macOS) mods.
// The window only shows state and asks; recursos/brs.zsh (copied into the app)
// is what changes the game's files. Build: ./build.zsh

import SwiftUI
import AppKit
import QuartzCore
import UniformTypeIdentifiers

/// Shared timing so the settings card and the window resize move together.
enum Anim {
    static let duration = 0.5
    static let gear = 0.8
}

// MARK: - Colors (muted: one warm accent, everything else neutral)

extension Color {
    init(hex: UInt32) {
        self.init(red: Double((hex >> 16) & 0xFF) / 255,
                  green: Double((hex >> 8) & 0xFF) / 255,
                  blue: Double(hex & 0xFF) / 255)
    }
    static let brAccent = Color(hex: 0xB3703F)
    static let brOK     = Color(hex: 0x739C80)
    static let brError  = Color(hex: 0xB8665E)
}

// MARK: - Game state

struct GameStatus {
    var loaded = false
    var game = false
    var running = false
    var exe = "original"        // original | installed | partial | missing
    var backup = false
    var python = true
    var fastIntro = "unknown"   // original | patched | unknown

    init() {}
    init(_ kv: [String: String]) {
        loaded = true
        game = kv["game"] == "1"
        running = kv["running"] == "1"
        exe = kv["exe"] ?? "missing"
        backup = kv["backup"] == "1"
        python = kv["python"] != "0"
        fastIntro = kv["fastintro"] ?? "unknown"
    }
    var installed: Bool { exe == "installed" }
    var fastIntroOn: Bool { fastIntro == "patched" }
}

/// A short result line at the top of the Songs tab ("Added 2 songs.").
struct Banner: Identifiable {
    let id = UUID()
    let text: String
}

struct BackendResult {
    var code: Int32 = 1
    var kv: [String: String] = [:]
    var message = ""
}

func runBackend(_ args: [String]) async -> BackendResult {
    await withCheckedContinuation { cont in
        DispatchQueue.global(qos: .userInitiated).async {
            guard let script = Bundle.main.path(forResource: "brs", ofType: "zsh") else {
                cont.resume(returning: BackendResult(message: "Better Rocksmith is missing one of its files (brs.zsh). Download it again.")); return
            }
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/bin/zsh")
            p.arguments = [script] + args
            let pipe = Pipe()
            p.standardOutput = pipe
            p.standardError = FileHandle.nullDevice
            do { try p.run() } catch {
                cont.resume(returning: BackendResult(message: "Couldn't run the installer: \(error.localizedDescription)")); return
            }
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            p.waitUntilExit()
            var r = BackendResult(code: p.terminationStatus)
            var msgs: [String] = []
            for line in String(decoding: data, as: UTF8.self).split(separator: "\n") {
                if line.hasPrefix("MSG ") {
                    msgs.append(String(line.dropFirst(4)).replacingOccurrences(of: "\\n", with: "\n"))
                } else if let eq = line.firstIndex(of: "=") {
                    r.kv[String(line[..<eq])] = String(line[line.index(after: eq)...])
                }
            }
            r.message = msgs.joined(separator: "\n")
            cont.resume(returning: r)
        }
    }
}

// MARK: - Model

@MainActor
final class Model: ObservableObject {
    static let steamPath = NSHomeDirectory() + "/Library/Application Support/Steam/steamapps/common/Rocksmith2014"

    @Published var gamePath: String?
    @Published var status = GameStatus()
    @Published var busy = false
    @Published var tab: Tab = .install
    weak var lib: SongLibrary?          // shows the questions and messages (in the window)
    @Published var fastIntro: Bool {
        didSet { UserDefaults.standard.set(fastIntro, forKey: "fastIntro") }
    }
    private var syncedToggle = false

    init() {
        fastIntro = UserDefaults.standard.object(forKey: "fastIntro") as? Bool ?? true
        gamePath = Model.findGame()
    }

    static func isGame(_ path: String) -> Bool {
        FileManager.default.fileExists(atPath: path + "/Rocksmith2014.app/Contents/MacOS/Rocksmith2014")
    }

    static func findGame() -> String? {
        if let saved = UserDefaults.standard.string(forKey: "gamePath"), isGame(saved) { return saved }
        return isGame(steamPath) ? steamPath : nil
    }

    func refresh() async {
        guard !busy else { return }
        if gamePath == nil || !Model.isGame(gamePath!) { gamePath = Model.findGame() }
        guard let g = gamePath else { status = GameStatus(["game": "0"]); return }
        let r = await runBackend(["status", g])
        status = GameStatus(r.kv)
        // First read with everything installed: the switch shows the real state.
        if !syncedToggle && status.installed && status.fastIntro != "unknown" {
            fastIntro = status.fastIntroOn
        }
        syncedToggle = true
    }

    func chooseGame() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.message = "Select the Rocksmith2014 folder (the one with Rocksmith2014.app inside)."
        panel.prompt = "Select"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        if Model.isGame(url.path) {
            UserDefaults.standard.set(url.path, forKey: "gamePath")
            gamePath = url.path
            Task { await refresh() }
        } else {
            tell(Dialog(symbol: "questionmark.folder", title: "That's not the Rocksmith 2014 folder",
                        message: ["The folder you picked doesn't have Rocksmith2014.app in it.",
                                  "Pick the Rocksmith2014 folder that Steam installed. It's usually in your user folder, under Library › Application Support › Steam › steamapps › common."],
                        choices: Dialog.ok))
        }
    }

    /// A message with just OK.
    func tell(_ d: Dialog) {
        guard let lib else { return }
        Task { _ = await lib.ask(d) }
    }

    func install() {
        if status.loaded && status.game && !status.python {
            tell(Dialog(symbol: "wrench.and.screwdriver", title: "Install the Command Line Tools first",
                        message: ["Better Rocksmith uses Python to change the game's files. Python comes with Apple's Command Line Tools, which aren't on this Mac yet. They're free and only need to be installed once."],
                        steps: ["Open **Terminal** (in Applications › Utilities).",
                                "Type `xcode-select --install` and press Return.",
                                "In the window that opens, click **Install** and wait until it finishes.",
                                "Come back to Better Rocksmith and click **Install** again."],
                        choices: Dialog.ok))
            return
        }
        perform(["install", gamePath ?? "", fastIntro ? "1" : "0"])
    }

    /// Asks first (in the window, like every question in the app), then restores.
    func restore(asking lib: SongLibrary) async {
        let d = Dialog(symbol: "arrow.uturn.backward", title: "Restore the original game?",
                       message: ["The original game files will be copied back from the backup folder."],
                       choices: [.init(title: "Restore", kind: .primary), .init(title: "Cancel", kind: .cancel)])
        guard await lib.ask(d) == 0 else { return }
        perform(["restore", gamePath ?? ""])
    }

    private func perform(_ args: [String]) {
        guard !busy, gamePath != nil else { return }
        busy = true
        Task {
            let r = await runBackend(args)
            busy = false
            await refresh()
            // Success shows in the status and the cards; only a failure gets a message.
            if r.code != 0, let why = r.kv["need_rsbypass"] {
                await askForRSBypass(why, retry: args)
            } else if r.code != 0 {
                let what = args.first == "restore" ? "Restore" : "Install"
                tell(Dialog(symbol: "xmark.octagon", title: "\(what) didn't finish",
                            message: [r.message.isEmpty ? "Something went wrong. The game was left as it was." : r.message],
                            choices: Dialog.ok))
            }
        }
    }

    /// RSBypass couldn't be downloaded (or the download wasn't the official
    /// file): the user can choose an RSBypass.zip they have, then Install runs again.
    private func askForRSBypass(_ why: String, retry args: [String]) async {
        guard let lib else { return }
        let d = Dialog(symbol: "arrow.down.circle", title: "Couldn't get RSBypass",
                       message: [why == "mismatch"
                           ? "The RSBypass file on its author's GitHub page isn't the official 1.9 release that Better Rocksmith knows, so it wasn't used. Nothing was changed."
                           : "Better Rocksmith downloads RSBypass (for custom songs) from its author's GitHub page, and the download didn't work. Check your internet connection and click Install again. Nothing was changed.",
                                 "If you have the official RSBypass 1.9 file (RSBypass.zip), you can choose it instead."],
                       choices: [.init(title: "Choose RSBypass.zip…", kind: .primary), .init(title: "Cancel", kind: .cancel)])
        guard await lib.ask(d) == 0 else { return }
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.zip]
        panel.allowsMultipleSelection = false
        panel.message = "Choose RSBypass.zip (version 1.9, from aik002's GitHub page)."
        panel.prompt = "Use File"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let r = await runBackend(["rsbypass", url.path])
        if r.code == 0 {
            perform(args)
        } else {
            tell(Dialog(symbol: "xmark.octagon", title: "That file can't be used",
                        message: [r.message.isEmpty ? "It isn't the official RSBypass 1.9 file." : r.message],
                        choices: Dialog.ok))
        }
    }

    var fastIntroPending: Bool {
        status.installed && status.fastIntro != "unknown" && fastIntro != status.fastIntroOn
    }
    var primaryTitle: String {
        if status.installed { return fastIntroPending ? "Apply change" : "Reinstall" }
        return "Install"
    }
    var canRestore: Bool { status.exe == "installed" || status.exe == "partial" || status.fastIntroOn }
}

// MARK: - Audio settings (RSAnyInput.ini)

struct AudioDevices {
    var inputs: [String] = []
    var outputs: [String] = []

    static func load() async -> AudioDevices {
        await withCheckedContinuation { cont in
            DispatchQueue.global().async {
                let p = Process()
                p.executableURL = URL(fileURLWithPath: "/usr/sbin/system_profiler")
                p.arguments = ["SPAudioDataType", "-json"]
                let pipe = Pipe(); p.standardOutput = pipe; p.standardError = FileHandle.nullDevice
                var d = AudioDevices()
                if (try? p.run()) != nil {
                    let data = pipe.fileHandleForReading.readDataToEndOfFile()
                    p.waitUntilExit()
                    if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                       let top = (json["SPAudioDataType"] as? [[String: Any]])?.first,
                       let items = top["_items"] as? [[String: Any]] {
                        func channels(_ v: Any?) -> Int { Int("\(v ?? "0")") ?? 0 }
                        for it in items {
                            guard let name = it["_name"] as? String, !name.isEmpty else { continue }
                            if channels(it["coreaudio_device_input"]) > 0, !d.inputs.contains(name) { d.inputs.append(name) }
                            if channels(it["coreaudio_device_output"]) > 0, !d.outputs.contains(name) { d.outputs.append(name) }
                        }
                    }
                }
                cont.resume(returning: d)
            }
        }
    }
}

struct IniFile {
    let path: String
    var lines: [String]

    init(gamePath: String) {
        path = gamePath + "/RSAnyInput.ini"
        let text = (try? String(contentsOfFile: path, encoding: .utf8))
            ?? Bundle.main.path(forResource: "RSAnyInput", ofType: "ini").flatMap { try? String(contentsOfFile: $0, encoding: .utf8) }
            ?? ""
        lines = text.components(separatedBy: "\n")
        if lines.last == "" { lines.removeLast() }
    }

    private func isKey(_ line: String, _ key: String) -> Bool {
        let t = line.trimmingCharacters(in: .whitespaces)
        guard t.hasPrefix(key) else { return false }
        return t.dropFirst(key.count).trimmingCharacters(in: .whitespaces).hasPrefix("=")
    }

    func get(_ key: String) -> String {
        for l in lines where isKey(l, key) {
            if let eq = l.firstIndex(of: "=") { return l[l.index(after: eq)...].trimmingCharacters(in: .whitespaces) }
        }
        return ""
    }

    mutating func set(_ key: String, _ value: String) {
        if let i = lines.firstIndex(where: { isKey($0, key) }) { lines[i] = "\(key)=\(value)" }
        else { lines.append("\(key)=\(value)") }
    }

    func save() throws { try (lines.joined(separator: "\n") + "\n").write(toFile: path, atomically: true, encoding: .utf8) }
}

/// Audio settings, shown inside the Audio input fix card when the gear is clicked.
struct AudioPanel: View {
    let gamePath: String
    let onDone: () -> Void
    @State private var ini: IniFile?
    @State private var devices = AudioDevices()
    @State private var device = ""
    @State private var channel = 0
    @State private var output = ""
    @State private var saved: [String]?      // values as loaded, to detect changes
    @State private var error: String?

    private var current: [String] { [device, String(channel), output] }
    private var changed: Bool { saved != nil && saved != current }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            row("Rocksmith input") {
                Picker("", selection: $device) {
                    Text("Automatic (recommended)").tag("")
                    ForEach(withCurrent(devices.inputs, device), id: \.self) { Text($0).tag($0) }
                }
            }
            row("Channel") {
                Picker("", selection: $channel) {
                    Text("Automatic (all)").tag(0)
                    ForEach(1...8, id: \.self) { Text("Channel \($0) only").tag($0) }
                }
            }
            row("Sound output") {
                Picker("", selection: $output) {
                    Text("macOS default").tag("")
                    ForEach(withCurrent(devices.outputs, output), id: \.self) { Text($0).tag($0) }
                }
            }
            HStack(spacing: 8) {
                // The line is always there (empty until something changes), so the card doesn't jump.
                Text(error ?? "Changes apply the next time you launch the game.")
                    .font(.caption)
                    .foregroundColor(error == nil ? .brAccent : .brError)
                    .opacity(changed || error != nil ? 1 : 0)
                    .lineLimit(1)
                Spacer(minLength: 0)
                Button("Save") { save() }.buttonStyle(PrimaryButtonStyle(compact: true))
            }
            .padding(.top, 2)
        }
        .task {
            let f = IniFile(gamePath: gamePath)
            ini = f
            device = f.get("Device")
            channel = min(max(Int(f.get("InputChannel")) ?? 0, 0), 8)
            output = f.get("OutputDevice")
            saved = current
            devices = await AudioDevices.load()
        }
    }

    private func row<P: View>(_ label: String, @ViewBuilder _ picker: () -> P) -> some View {
        HStack(spacing: 8) {
            Text(label).font(.callout).foregroundColor(.secondary).frame(width: 104, alignment: .leading)
            picker().labelsHidden().fixedSize()
            Spacer(minLength: 0)
        }
    }

    /// Device list plus the saved value, even if that device is unplugged right now.
    private func withCurrent(_ list: [String], _ current: String) -> [String] {
        current.isEmpty || list.contains(current) ? list : list + [current]
    }

    private func save() {
        guard changed, var f = ini else { onDone(); return }
        f.set("Device", device)
        f.set("InputChannel", String(channel))
        f.set("OutputDevice", output)
        // "Fallback" (no interface plugged in) is not user-editable: the ini keeps its value.
        do { try f.save(); onDone() } catch { self.error = "Couldn't save: \(error.localizedDescription)" }
    }
}

// MARK: - Building blocks

struct IconTile: View {
    let symbol: String
    var size: CGFloat = 36
    var body: some View {
        RoundedRectangle(cornerRadius: size * 0.26, style: .continuous)
            .fill(Color.primary.opacity(0.07))
            .frame(width: size, height: size)
            .overlay(Image(systemName: symbol).font(.system(size: size * 0.44, weight: .semibold)).foregroundColor(.secondary))
    }
}

/// Two eighth notes joined by a beam (♫).
struct BeamedNotes: Shape {
    func path(in r: CGRect) -> Path {
        let w = r.width, h = r.height
        func pt(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: r.minX + x * w, y: r.minY + y * h) }
        var p = Path()
        // Note heads: ovals tilted like printed music.
        for (cx, cy) in [(0.22, 0.83), (0.76, 0.73)] as [(CGFloat, CGFloat)] {
            let t = CGAffineTransform(translationX: r.minX + cx * w, y: r.minY + cy * h).rotated(by: -0.42)
            p.addEllipse(in: CGRect(x: -0.2 * w, y: -0.13 * h, width: 0.4 * w, height: 0.26 * h), transform: t)
        }
        // Stems, on the right side of each head.
        let stem = 0.085 * w
        p.addRect(CGRect(x: r.minX + 0.395 * w - stem, y: r.minY + 0.17 * h, width: stem, height: 0.62 * h))
        p.addRect(CGRect(x: r.minX + 0.935 * w - stem, y: r.minY + 0.07 * h, width: stem, height: 0.62 * h))
        // Beam, slanting up to the right.
        p.move(to: pt(0.395 - 0.085, 0.13)); p.addLine(to: pt(0.935, 0.0))
        p.addLine(to: pt(0.935, 0.17)); p.addLine(to: pt(0.395 - 0.085, 0.30)); p.closeSubpath()
        return p
    }
}

/// Icon of the Custom songs card: beamed notes with a small gear beside them.
/// The gear sits on a disc of the tile's own color, so it cuts the notes cleanly.
struct CustomSongsIcon: View {
    var size: CGFloat = 36
    private var tileFill: some View {
        ZStack {
            Color(nsColor: .controlBackgroundColor)
            Color.primary.opacity(0.07)
        }
    }
    var body: some View {
        ZStack {
            tileFill
            BeamedNotes().fill(Color.secondary)
                .frame(width: size * 0.48, height: size * 0.54)
                .offset(x: -size * 0.08, y: -size * 0.04)
            Image(systemName: "gearshape.fill")
                .font(.system(size: size * 0.3, weight: .semibold))
                .foregroundColor(.secondary)
                .padding(size * 0.045)
                .background(Circle().fill(Color(nsColor: .controlBackgroundColor)).overlay(Circle().fill(Color.primary.opacity(0.07))))
                .offset(x: size * 0.25, y: size * 0.22)
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: size * 0.26, style: .continuous))
    }
}

/// A question inside the window: dims what's behind it, buttons in the app's style.
struct DialogView: View {
    let dialog: Dialog
    let onChoose: (Int) -> Void

    var body: some View {
        ZStack {
            Color.black.opacity(0.3)
                .contentShape(Rectangle())
                .onTapGesture {}                     // clicks behind the dialog do nothing
            card
                .transition(.scale(scale: 0.96).combined(with: .opacity))
        }
    }

    private var card: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                IconTile(symbol: dialog.symbol)
                Text(dialog.title).font(.headline)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if !dialog.files.isEmpty { files }
            ForEach(dialog.message, id: \.self) { p in
                Text(p).font(.callout).fixedSize(horizontal: false, vertical: true)
            }
            if !dialog.steps.isEmpty {
                VStack(alignment: .leading, spacing: 7) {
                    ForEach(Array(dialog.steps.enumerated()), id: \.offset) { i, step in
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Text("\(i + 1).").font(.callout.weight(.semibold)).foregroundColor(.brAccent)
                                .frame(width: 16, alignment: .trailing)
                            Text(.init(step)).font(.callout).fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
            }
            VStack(spacing: 8) {
                ForEach(Array(dialog.choices.enumerated()), id: \.offset) { i, c in
                    switch c.kind {
                    case .primary:
                        Button(c.title) { onChoose(i) }
                            .buttonStyle(PrimaryButtonStyle(stretch: true))
                            .keyboardShortcut(.defaultAction)
                    case .cancel:
                        Button(c.title) { onChoose(i) }
                            .buttonStyle(.plain)
                            .foregroundColor(.secondary)
                            .frame(maxWidth: .infinity).padding(.vertical, 4)
                            .contentShape(Rectangle())
                            .keyboardShortcut(.cancelAction)
                    }
                }
            }
            .padding(.top, 2)
        }
        .padding(18)
        .frame(width: dialog.steps.isEmpty ? 330 : 430)        // instructions get more room, so they stay short
        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Color(nsColor: .windowBackgroundColor)))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(Color.primary.opacity(0.1)))
        .shadow(color: .black.opacity(0.3), radius: 24, y: 10)
    }

    /// The files, in a box that scrolls (like the rest of the app: no scroll
    /// bar, no bounce). Up to 4 rows show; with more, half of the 5th peeks out.
    private var files: some View {
        let row: CGFloat = 20, gap: CGFloat = 6, pad: CGFloat = 10
        let visible = dialog.files.count > 4 ? 4.5 : CGFloat(dialog.files.count)
        return PlainScroll {
            VStack(alignment: .leading, spacing: gap) {
                ForEach(Array(dialog.files.enumerated()), id: \.offset) { i, f in
                    HStack(spacing: 8) {
                        Image(systemName: "doc").font(.system(size: 11)).foregroundColor(.secondary)
                        Text(f).font(.callout).lineLimit(1).truncationMode(.middle)
                        Spacer(minLength: 4)
                        if i < dialog.tags.count { Tag(text: dialog.tags[i], color: .secondary) }
                        else if let t = dialog.fileTag { Tag(text: t, color: .secondary) }
                    }
                    .frame(height: row)
                }
            }
            .padding(pad)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(height: visible * (row + gap) - gap + 2 * pad)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.primary.opacity(0.05)))
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
    }
}

/// The form for a custom song's title, artist, album and year, in the dialog style.
struct SongEditView: View {
    let song: Song
    let onCancel: () -> Void
    let onSave: (SongDetails) -> Void
    @State private var title: String
    @State private var artist: String
    @State private var album: String
    @State private var year: String
    @State private var picture: URL?          // a new cover, not saved yet
    @State private var dropping = false

    init(song: Song, onCancel: @escaping () -> Void, onSave: @escaping (SongDetails) -> Void) {
        self.song = song; self.onCancel = onCancel; self.onSave = onSave
        _title = State(initialValue: song.title)
        _artist = State(initialValue: song.artist)
        _album = State(initialValue: song.album)
        _year = State(initialValue: song.year.map(String.init) ?? "")
    }

    private func clean(_ s: String) -> String { s.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var original: SongDetails { SongDetails(title: song.title, artist: song.artist, album: song.album, year: song.year) }
    private var edited: SongDetails {
        SongDetails(title: clean(title), artist: clean(artist), album: clean(album),
                    year: Int(clean(year)) ?? (clean(year).isEmpty ? song.year : nil), art: picture)
    }
    private var yearOK: Bool { clean(year).isEmpty || (Int(clean(year)).map { (1000...2100).contains($0) } ?? false) }
    private var canSave: Bool { !clean(title).isEmpty && !clean(artist).isEmpty && yearOK && edited != original }

    var body: some View {
        ZStack {
            Color.black.opacity(0.3)
                .contentShape(Rectangle())
                .onTapGesture {}
            card.transition(.scale(scale: 0.96).combined(with: .opacity))
        }
    }

    private var card: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 14) {
                cover
                VStack(alignment: .leading, spacing: 3) {
                    Text("Edit song").font(.headline)
                    Text((song.file as NSString).lastPathComponent).font(.caption).foregroundColor(.secondary)
                        .lineLimit(1).truncationMode(.middle)
                }
            }
            VStack(spacing: 8) {
                field("Title", $title)
                field("Artist", $artist)
                field("Album", $album)
                field("Year", $year, width: 70)
                    .onChange(of: year) { v in
                        let digits = String(v.filter(\.isNumber).prefix(4))
                        if digits != v { year = digits }
                    }
            }
            VStack(spacing: 8) {
                Button("Save") { onSave(edited) }
                    .buttonStyle(PrimaryButtonStyle(stretch: true))
                    .keyboardShortcut(.defaultAction)
                    .disabled(!canSave)
                Button("Cancel", action: onCancel)
                    .buttonStyle(.plain)
                    .foregroundColor(.secondary)
                    .frame(maxWidth: .infinity).padding(.vertical, 4)
                    .contentShape(Rectangle())
                    .keyboardShortcut(.cancelAction)
            }
            .padding(.top, 2)
        }
        .padding(18)
        .frame(width: 380)
        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Color(nsColor: .windowBackgroundColor)))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(Color.primary.opacity(0.1)))
        .shadow(color: .black.opacity(0.3), radius: 24, y: 10)
    }

    /// The album art: click it (or drop a picture on it) to pick a new one.
    private var cover: some View {
        Button(action: choosePicture) {
            ZStack(alignment: .bottomTrailing) {
                if let picture, let img = NSImage(contentsOf: picture) {
                    Image(nsImage: img).resizable().interpolation(.high).scaledToFill()
                        .frame(width: 72, height: 72)
                        .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
                } else {
                    AlbumArt(file: song.art, size: 72)
                }
                Image(systemName: "photo").font(.system(size: 10, weight: .semibold)).foregroundColor(.white)
                    .frame(width: 22, height: 22)
                    .background(Circle().fill(Color.black.opacity(0.6)))
                    .padding(4)
            }
            .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous)
                .stroke(Color.brAccent, lineWidth: dropping ? 2 : 0))
        }
        .buttonStyle(.plain)
        .help("Change the album art")
        .onDrop(of: [.fileURL], isTargeted: $dropping) { providers in
            guard let p = providers.first else { return false }
            _ = p.loadObject(ofClass: URL.self) { url, _ in
                guard let url, UTType(filenameExtension: url.pathExtension)?.conforms(to: .image) == true else { return }
                DispatchQueue.main.async { picture = url }
            }
            return true
        }
    }

    private func choosePicture() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image]
        panel.allowsMultipleSelection = false
        panel.message = "Choose a picture for the album art. It's cropped to a square from the center."
        panel.prompt = "Use Picture"
        if panel.runModal() == .OK, let u = panel.url { picture = u }
    }

    private func field(_ label: String, _ text: Binding<String>, width: CGFloat? = nil) -> some View {
        HStack(spacing: 10) {
            Text(label).font(.callout).foregroundColor(.secondary).frame(width: 46, alignment: .leading)
            TextField("", text: text)
                .textFieldStyle(.plain)
                .font(.body)
                .padding(.horizontal, 8).padding(.vertical, 5)
                .frame(width: width)
                .frame(maxWidth: width == nil ? .infinity : nil, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Color.primary.opacity(0.06)))
                .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).stroke(Color.primary.opacity(0.1)))
            if width != nil { Spacer(minLength: 0) }
        }
    }
}

struct Card<Content: View>: View {
    var fill = false        // true: stretch to the height the row/column gives it
    @ViewBuilder var content: Content
    var body: some View {
        content
            .padding(14)
            .frame(maxWidth: .infinity, maxHeight: fill ? .infinity : nil, alignment: fill ? .leading : .topLeading)  // stretched cards keep content centered
            .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color(nsColor: .controlBackgroundColor)))
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(Color.primary.opacity(0.07)))
    }
}

struct FeatureRow<Trailing: View>: View {
    let symbol: String
    let title: String
    let text: String
    var highlight = false   // text in the accent color (e.g. a pending change)
    var tile: AnyView?      // a custom icon tile instead of the SF Symbol
    @ViewBuilder var trailing: Trailing
    var body: some View {
        Card {
            HStack(alignment: .center, spacing: 12) {
                if let tile { tile } else { IconTile(symbol: symbol) }
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.headline)
                    Text(text).font(.callout)
                        .foregroundColor(highlight ? .brAccent : .secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .fixedSize(horizontal: false, vertical: true)
                }
                trailing
            }
        }
    }
}

/// Small square button with just an icon (tooltip says what it does).
struct IconButton: View {
    let symbol: String
    let help: String
    var rotation: Double = 0
    let action: () -> Void
    @Environment(\.isEnabled) private var enabled
    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 14, weight: .semibold))
                .rotationEffect(.degrees(rotation))
                .animation(.easeInOut(duration: Anim.gear), value: rotation)
                .frame(width: 32, height: 32)
                .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.primary.opacity(0.08)))
                .foregroundColor(.primary.opacity(enabled ? 0.85 : 0.3))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(help)
    }
}

/// Main button: flat accent color, same look whether the window is active or not.
struct PrimaryButtonStyle: ButtonStyle {
    var stretch = false
    var compact = false
    @Environment(\.isEnabled) private var enabled
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.body.weight(.semibold))
            .foregroundColor(.white)
            .frame(maxWidth: stretch ? .infinity : nil)
            .padding(.horizontal, compact ? 14 : 18).padding(.vertical, compact ? 5 : 8)
            .background(RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color.brAccent.opacity(enabled ? (configuration.isPressed ? 0.75 : 1) : 0.35)))
            .contentShape(Rectangle())
    }
}

struct SecondaryButtonStyle: ButtonStyle {
    var stretch = false
    var compact = false
    @Environment(\.isEnabled) private var enabled
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.body.weight(.medium))
            .foregroundColor(.primary.opacity(enabled ? 1 : 0.35))
            .frame(maxWidth: stretch ? .infinity : nil)
            .padding(.horizontal, compact ? 12 : 16).padding(.vertical, compact ? 5 : 8)
            .background(RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color.primary.opacity(configuration.isPressed ? 0.16 : 0.08)))
            .contentShape(Rectangle())
    }
}

/// Hides the scroll bars and turns off the rubber-band bounce of the
/// NSScrollView behind a SwiftUI ScrollView.
struct ScrollTuner: NSViewRepresentable {
    func makeNSView(context: Context) -> TunerView { TunerView() }
    func updateNSView(_ v: TunerView, context: Context) { DispatchQueue.main.async { v.tune() } }

    /// Finds the NSScrollView around it (as soon as it's in one) and sets it up.
    final class TunerView: NSView {
        private weak var tuned: NSScrollView?
        private var observers: [NSObjectProtocol] = []
        private var clamping = false

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            tune()
            DispatchQueue.main.async { [weak self] in self?.tune() }
        }

        func tune() {
            guard let s = enclosingScrollView else { return }
            s.verticalScrollElasticity = .none
            s.horizontalScrollElasticity = .none
            s.hasVerticalScroller = false
            s.hasHorizontalScroller = false
            // Native views inside (the About text) must be cut at the edges too.
            for view in [s, s.contentView] as [NSView] {
                view.wantsLayer = true
                view.layer?.masksToBounds = true
            }
            guard tuned !== s else { return }
            observers.forEach(NotificationCenter.default.removeObserver)
            tuned = s
            let clip = s.contentView
            clip.postsBoundsChangedNotifications = true
            // SwiftUI turns the bounce back on, and a flick (momentum) can still
            // carry the content past its end. So every scroll position is kept
            // inside the content: there is nothing to bounce back from.
            observers = [
                NotificationCenter.default.addObserver(forName: NSView.boundsDidChangeNotification, object: clip, queue: nil) { [weak self] _ in
                    self?.clamp()
                },
                NotificationCenter.default.addObserver(forName: NSScrollView.willStartLiveScrollNotification, object: s, queue: nil) { n in
                    (n.object as? NSScrollView)?.verticalScrollElasticity = .none
                },
            ]
        }

        private func clamp() {
            guard !clamping, let s = tuned else { return }
            let clip = s.contentView
            let doc = clip.documentRect, b = clip.bounds
            let top = doc.minY - s.contentInsets.top
            let bottom = max(top, doc.maxY + s.contentInsets.bottom - b.height)
            let y = min(max(b.origin.y, top), bottom)
            guard abs(y - b.origin.y) > 0.01 else { return }
            clamping = true
            clip.setBoundsOrigin(NSPoint(x: b.origin.x, y: y))
            s.reflectScrolledClipView(clip)
            clamping = false
        }

        deinit { observers.forEach(NotificationCenter.default.removeObserver) }
    }
}

/// ScrollView with no scroll bars and no bounce.
struct PlainScroll<Content: View>: View {
    @ViewBuilder var content: Content
    var body: some View {
        ScrollView(.vertical, showsIndicators: false) {
            content.background(ScrollTuner())
        }
        .clipped()
    }
}

struct InstallHeightKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}
struct FooterHeightKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}

extension View {
    /// Shows or hides a view that stays in the hierarchy (and keeps its state).
    /// The leaving view fades out first, then the new one fades in, while the
    /// window resizes (both within Anim.duration).
    func shown(_ visible: Bool) -> some View {
        opacity(visible ? 1 : 0)
            .animation(visible ? .easeOut(duration: Anim.duration * 0.6).delay(Anim.duration * 0.3)
                               : .easeIn(duration: Anim.duration * 0.3), value: visible)
            .allowsHitTesting(visible)
            .accessibilityHidden(!visible)
    }

    /// Reports this view's height through the preference `K`.
    func reportHeight<K: PreferenceKey>(_ key: K.Type) -> some View where K.Value == CGFloat {
        background(GeometryReader { g in Color.clear.preference(key: key, value: g.size.height) })
    }
}

/// Result message (green check), closable. Errors are dialogs instead.
struct BannerView: View {
    let banner: Banner
    let onClose: () -> Void
    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "checkmark.circle.fill")
                .foregroundColor(.brOK)
            Text(banner.text).font(.callout).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
            Spacer()
            Button(action: onClose) { Image(systemName: "xmark") }.buttonStyle(.plain).foregroundColor(.secondary)
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color.primary.opacity(0.05)))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.brOK.opacity(0.5)))
    }
}

// MARK: - Install tab

struct InstallTab: View {
    @EnvironmentObject var m: Model
    @EnvironmentObject var lib: SongLibrary
    @State private var audioOpen = false

    var body: some View {
        PlainScroll {
            VStack(alignment: .leading, spacing: 12) {
                statusRow

                audioCard
                FeatureRow(symbol: "music.note", title: "Custom songs",
                           text: "Play songs made by the community.",
                           tile: AnyView(CustomSongsIcon())) {
                    HStack(spacing: 8) {
                        IconButton(symbol: "plus", help: "Add songs (.psarc files)") {
                            guard let g = m.gamePath else { return }
                            Task {
                                await lib.chooseFiles(gamePath: g, running: m.status.running) {
                                    withAnimation(.easeInOut(duration: 0.25)) { m.tab = .songs }
                                }
                            }
                        }
                        .disabled(m.gamePath == nil || lib.working != nil)
                        IconButton(symbol: "music.note.list", help: "Open the song library") {
                            withAnimation(.easeInOut(duration: 0.25)) { m.tab = .songs }
                        }
                    }
                }
                FeatureRow(symbol: "forward.fill", title: "Fast intro",
                           text: m.fastIntroPending
                               ? "Click Apply change to turn it \(m.fastIntro ? "on" : "off")."
                               : "Startup logos play faster (25s → 8s).",
                           highlight: m.fastIntroPending) {
                    Toggle("", isOn: $m.fastIntro).toggleStyle(.switch).labelsHidden()
                        .tint(.brAccent).disabled(m.busy)
                }
                gameFolderRow
            }
            .padding(16)
            .reportHeight(InstallHeightKey.self)
        }
    }

    private func setAudio(_ open: Bool) {
        withAnimation(.easeInOut(duration: Anim.duration)) { audioOpen = open }
    }

    /// The Audio input fix card. The gear opens the settings inside the card.
    private var audioCard: some View {
        Card {
            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .center, spacing: 12) {
                    IconTile(symbol: "waveform")
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Audio input fix").font(.headline)
                        Text("Use any audio interface to play!")
                            .font(.callout).foregroundColor(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    IconButton(symbol: "gearshape.fill", help: audioOpen ? "Close without saving" : "Audio settings",
                               rotation: audioOpen ? 180 : 0) { setAudio(!audioOpen) }
                        .disabled(m.gamePath == nil)
                }
                if audioOpen, let g = m.gamePath {
                    Divider()
                    AudioPanel(gamePath: g) { setAudio(false) }
                        .transition(.opacity)
                }
            }
        }
        // While the card grows or shrinks, nothing shows outside its edges.
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    /// "Status", the state, then Install and Restore filling the rest of the line.
    /// The state box always has the width of "Not installed", the longest label,
    /// so nothing moves when the state changes. Its tooltip explains the state.
    private var statusRow: some View {
        let s = m.status
        let (symbol, color, title, detail): (String, Color, String, String) = {
            if !s.loaded { return ("hourglass", .secondary, "Checking…", "Reading the game's files.") }
            if !s.game { return ("questionmark.folder.fill", .brError, "No game", "Rocksmith 2014 wasn't found. Choose your Rocksmith2014 folder.") }
            if s.running { return ("pause.circle.fill", .brAccent, "Game open", "Quit Rocksmith to install or restore.") }
            switch s.exe {
            case "installed": return ("checkmark.circle.fill", .brOK, "Installed", "Launch Rocksmith from Steam.")
            case "partial":   return ("exclamationmark.triangle.fill", .brAccent, "Partial", "Another tool changed the game. Click Install to fix it.")
            default:          return ("circle.dashed", .secondary, "Not installed",
                                      s.fastIntroOn ? "Only fast intro is on. Click Install to add the rest." : "Click Install to turn everything on.")
            }
        }()
        return HStack(spacing: 8) {
            Text("Status").font(.headline).foregroundColor(.secondary)
            HStack(spacing: 6) {
                Image(systemName: symbol).font(.system(size: 16)).foregroundColor(color).frame(width: 18)
                Text(title).font(.headline).lineLimit(1)
            }
            .frame(width: 106, alignment: .leading)          // icon + "Not installed"
            .padding(.horizontal, 10).padding(.vertical, 8)
            .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color(nsColor: .controlBackgroundColor)))
            .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).stroke(Color.primary.opacity(0.07)))
            .help(detail)

            if s.loaded && !s.game {
                Button("Choose folder…") { m.chooseGame() }.buttonStyle(PrimaryButtonStyle(stretch: true))
            } else {
                Button { m.install() } label: {
                    HStack(spacing: 6) {
                        if m.busy { ProgressView().controlSize(.small).colorScheme(.dark) }
                        Text(m.busy ? "Working…" : m.primaryTitle)
                    }
                }
                .buttonStyle(PrimaryButtonStyle(stretch: true))
                .disabled(m.busy || !s.loaded || s.running)

                Button("Restore") { Task { await m.restore(asking: lib) } }
                    .buttonStyle(SecondaryButtonStyle(stretch: true))
                    .help("Restore the original game files")
                    .disabled(m.busy || !s.loaded || s.running || !m.canRestore)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private var gameFolderRow: some View {
        HStack(spacing: 6) {
            Text("Game folder").font(.caption.bold()).foregroundColor(.secondary)
            Text(m.gamePath.map { ($0 as NSString).abbreviatingWithTildeInPath } ?? "not found").font(.caption).foregroundColor(.secondary)
                .lineLimit(1).truncationMode(.middle)
            Spacer(minLength: 4)
            if let g = m.gamePath {
                Button("Show") { NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: g) }.controlSize(.small)
            }
            Button("Change…") { m.chooseGame() }.controlSize(.small)
        }
        .padding(.horizontal, 2)
    }

}

// MARK: - About tab (documentation style)

struct AboutTab: View {
    // Text width inside the About tab: the tab's width minus side padding.
    @State private var textWidth = Win.width - 44

    /// Text under the headings starts this far in, so the headings stand out.
    static let indent: CGFloat = 16

    /// One block of About.md.
    enum Block: Hashable {
        case heading(String), subheading(String), para(String)
        case item(marker: String, text: String)       // "•" or "1."
    }

    /// The About text, read from About.md in the app's resources.
    /// Supports # headings, ## subheadings, paragraphs, "- " bullets and "1. " numbered items;
    /// inside them, [links](url), `code`, *italic* and **bold**.
    static let blocks: [Block] = {
        guard let url = Bundle.main.url(forResource: "About", withExtension: "md"),
              let md = try? String(contentsOf: url, encoding: .utf8) else { return [.para("About.md is missing.")] }
        return parse(md)
    }()

    static func parse(_ md: String) -> [Block] {
        var out: [Block] = []
        var lines: [String] = []                       // the paragraph being read
        var lastBlank = true
        func flush() { if !lines.isEmpty { out.append(.para(lines.joined(separator: " "))); lines = [] } }
        for raw in md.components(separatedBy: .newlines) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            defer { lastBlank = line.isEmpty }
            if line.isEmpty { flush(); continue }
            if line.hasPrefix("## ") { flush(); out.append(.subheading(String(line.dropFirst(3)))) }
            else if line.hasPrefix("# ") { flush(); out.append(.heading(String(line.dropFirst(2)))) }
            else if line.hasPrefix("- ") { flush(); out.append(.item(marker: "•", text: String(line.dropFirst(2)))) }
            else if let m = line.range(of: #"^\d+\.\s+"#, options: .regularExpression) {
                flush(); out.append(.item(marker: line[m].trimmingCharacters(in: .whitespaces), text: String(line[m.upperBound...])))
            } else if !lastBlank, lines.isEmpty, case .item(let mk, let t)? = out.last {
                out[out.count - 1] = .item(marker: mk, text: t + " " + line)   // a list item's next line
            } else { lines.append(line) }
        }
        flush()
        return out
    }

    var body: some View {
        PlainScroll {
            VStack(alignment: .leading, spacing: 10) {
                ForEach(Array(Self.blocks.enumerated()), id: \.offset) { i, b in
                    block(b, after: i > 0 ? Self.blocks[i - 1] : nil)
                }
            }
            .padding(.horizontal, 22).padding(.vertical, 18)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .background(GeometryReader { g in
            Color.clear
                .onAppear { textWidth = max(100, g.size.width - 44) }
                .onChange(of: g.size.width) { textWidth = max(100, $0 - 44) }
        })
    }

    @ViewBuilder private func block(_ b: Block, after prev: Block?) -> some View {
        switch b {
        case .heading(let t):
            // A short accent line under each section title.
            VStack(alignment: .leading, spacing: 5) {
                Text(t).font(.system(size: 20, weight: .bold))
                Capsule().fill(Color.brAccent).frame(width: 28, height: 3)
            }
            .padding(.top, prev == nil ? 0 : 16)
        case .subheading(let t):
            Text(t).font(.system(size: 16, weight: .semibold)).foregroundColor(.brAccent).padding(.top, 6)
        case .para(let t):
            RichText(markdown: t, width: textWidth - Self.indent)
                .padding(.leading, Self.indent)
        case .item(let m, let t):
            // Items of one list sit a little closer together than paragraphs.
            let inList: Bool = { if case .item? = prev { return true } else { return false } }()
            RichText(markdown: t, width: textWidth - Self.indent, marker: m)
                .padding(.leading, Self.indent).padding(.top, inList ? -2 : 0)
        }
    }
}

/// A paragraph with inline markdown: [links](url), `code`, *italic*, **bold**.
/// Drawn by an NSTextView so links are underlined and show the hand cursor.
private struct TabVisibleKey: EnvironmentKey { static let defaultValue = true }
extension EnvironmentValues {
    /// False while the tab holding the view is hidden behind the other one.
    var tabVisible: Bool {
        get { self[TabVisibleKey.self] }
        set { self[TabVisibleKey.self] = newValue }
    }
}

struct RichText: NSViewRepresentable {
    let markdown: String
    let width: CGFloat
    var marker: String? = nil       // "•" or "1." for a list item
    @Environment(\.tabVisible) private var visible

    func makeNSView(context: Context) -> FixedWidthTextView {
        let tv = FixedWidthTextView(frame: NSRect(x: 0, y: 0, width: width, height: 10))
        tv.fixedWidth = width
        tv.isEditable = false
        tv.isSelectable = false          // plain arrow cursor; links handled below
        tv.drawsBackground = false
        tv.textContainerInset = .zero
        tv.textContainer?.lineFragmentPadding = 0
        tv.textContainer?.widthTracksTextView = false
        tv.textContainer?.containerSize = NSSize(width: width, height: .greatestFiniteMagnitude)
        tv.linkTextAttributes = Self.linkStyle
        tv.textStorage?.setAttributedString(Self.render(markdown, marker: marker))
        // Height: exactly the text's. Width: whatever the tab gives it, so the
        // window can get narrower again (the width is set from the tab's size).
        tv.setContentHuggingPriority(.required, for: .vertical)
        tv.setContentCompressionResistancePriority(.required, for: .vertical)
        tv.setContentHuggingPriority(.defaultLow, for: .horizontal)
        tv.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return tv
    }

    func updateNSView(_ tv: FixedWidthTextView, context: Context) {
        if tv.fixedWidth != width {                       // the window was resized
            tv.fixedWidth = width
            tv.textContainer?.containerSize = NSSize(width: width, height: .greatestFiniteMagnitude)
            tv.remeasure()
        }
        // A hidden tab's text must not take clicks or set the cursor. Hide it
        // once it has faded out; show it right away when its tab comes back.
        if visible {
            tv.isHidden = false
        } else {
            DispatchQueue.main.asyncAfter(deadline: .now() + Anim.duration * 0.3) { [weak tv] in
                if !visible { tv?.isHidden = true }
            }
        }
    }

    static let linkStyle: [NSAttributedString.Key: Any] = [
        .foregroundColor: NSColor(Color.brAccent),
        .underlineStyle: NSUnderlineStyle.single.rawValue,
    ]

    static func render(_ md: String, marker: String? = nil) -> NSAttributedString {
        let opts = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        let a = (try? AttributedString(markdown: md, options: opts)) ?? AttributedString(md)
        let base = NSFont.systemFont(ofSize: 14)
        let para = NSMutableParagraphStyle()
        para.lineSpacing = 3
        let out = NSMutableAttributedString()
        if let marker {
            // The marker then a tab; wrapped lines start under the text, not the marker.
            let indent: CGFloat = marker == "•" ? 18 : 24
            para.headIndent = indent
            para.tabStops = [NSTextTab(textAlignment: .left, location: indent)]
            // In the accent color: numbers a bit heavier, bullets a bit bigger.
            let bullet = marker == "•"
            let font = bullet ? NSFont.systemFont(ofSize: 16, weight: .bold) : NSFont.systemFont(ofSize: 14, weight: .semibold)
            out.append(NSAttributedString(string: marker, attributes: [
                .font: font, .foregroundColor: NSColor(Color.brAccent), .paragraphStyle: para,
                .baselineOffset: bullet ? -1 : 0]))
            out.append(NSAttributedString(string: "\t", attributes: [.font: base, .paragraphStyle: para]))
        }
        for run in a.runs {
            let intent = run.inlinePresentationIntent ?? []
            var font = intent.contains(.code) ? NSFont.monospacedSystemFont(ofSize: 13, weight: .regular) : base
            var traits = NSFontDescriptor.SymbolicTraits()
            if intent.contains(.stronglyEmphasized) { traits.insert(.bold) }
            if intent.contains(.emphasized) { traits.insert(.italic) }
            if !traits.isEmpty { font = NSFont(descriptor: font.fontDescriptor.withSymbolicTraits(traits), size: font.pointSize) ?? font }
            var attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: NSColor.labelColor, .paragraphStyle: para]
            if let url = run.link {
                attrs[.link] = url
                attrs.merge(linkStyle) { _, new in new }
            }
            out.append(NSAttributedString(string: String(a[run.range].characters), attributes: attrs))
        }
        return out
    }
}

final class FixedWidthTextView: NSTextView {
    var fixedWidth: CGFloat = 0

    /// Rects of each link on screen, with its URL.
    private func linkRects() -> [(NSRect, URL)] {
        guard let lm = layoutManager, let tc = textContainer, let ts = textStorage else { return [] }
        var out: [(NSRect, URL)] = []
        ts.enumerateAttribute(.link, in: NSRange(location: 0, length: ts.length)) { value, range, _ in
            guard let url = (value as? URL) ?? (value as? String).flatMap(URL.init(string:)) else { return }
            let glyphs = lm.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
            lm.enumerateEnclosingRects(forGlyphRange: glyphs, withinSelectedGlyphRange: NSRange(location: NSNotFound, length: 0), in: tc) { r, _ in
                out.append((r, url))
            }
        }
        return out
    }

    // Hand cursor over links only; the arrow everywhere else. NSTextView sets
    // its own cursor, so it's decided here on every mouse move.
    private var tracking: NSTrackingArea?
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let t = tracking { removeTrackingArea(t) }
        let t = NSTrackingArea(rect: .zero, options: [.mouseMoved, .cursorUpdate, .mouseEnteredAndExited,
                                                      .activeInKeyWindow, .inVisibleRect], owner: self, userInfo: nil)
        addTrackingArea(t)
        tracking = t
    }
    override func resetCursorRects() {}
    private func setCursor(for event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        (linkRects().contains { $0.0.contains(p) } ? NSCursor.pointingHand : NSCursor.arrow).set()
    }
    override func cursorUpdate(with event: NSEvent) { setCursor(for: event) }
    override func mouseMoved(with event: NSEvent) { setCursor(for: event) }
    override func mouseEntered(with event: NSEvent) { setCursor(for: event) }
    override func mouseExited(with event: NSEvent) { NSCursor.arrow.set() }

    override func mouseDown(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        if let (_, url) = linkRects().first(where: { $0.0.contains(p) }) {
            NSWorkspace.shared.open(url)
        } else {
            super.mouseDown(with: event)
        }
    }
    // Measured once per width (the text never changes).
    private var measured: NSSize?
    func remeasure() { measured = nil; invalidateIntrinsicContentSize() }
    override var intrinsicContentSize: NSSize {
        if let m = measured { return m }
        guard let lm = layoutManager, let tc = textContainer else { return super.intrinsicContentSize }
        lm.ensureLayout(for: tc)
        let m = NSSize(width: NSView.noIntrinsicMetric, height: ceil(lm.usedRect(for: tc).height))
        measured = m
        return m
    }
}

// MARK: - Window

// The window can't be resized by hand. Width: fixed. The Install tab's height
// follows its content (no empty space, grows with the audio settings);
// Songs and About get a fixed, taller window.
enum Win {
    static let width: CGFloat = 700          // the Songs filter line fits on one line
    static let tallHeight: CGFloat = 640     // Songs and About
}

enum Tab: String, CaseIterable { case install = "Install", songs = "Songs", about = "About" }

/// The Install | Songs | About switch in the toolbar (its own view, so a tab change
/// only updates it instead of rebuilding the toolbar item).
/// Drawn by the app rather than the native segmented control: the native one
/// has a hover glow that flickers while the window resizes under the mouse.
struct TabPicker: View {
    @Binding var tab: Tab
    @Namespace private var pill
    var body: some View {
        HStack(spacing: 0) {
            ForEach(Tab.allCases, id: \.self) { t in
                Button {
                    withAnimation(.easeInOut(duration: 0.25)) { tab = t }
                } label: {
                    Text(t.rawValue)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundColor(.primary.opacity(tab == t ? 1 : 0.65))
                        .padding(.horizontal, 8).padding(.vertical, 4.5)   // 24 pt tall: the same gap above and below it
                        .background {
                            if tab == t {
                                Capsule().fill(Color.primary.opacity(0.16))
                                    .matchedGeometryEffect(id: "pill", in: pill)
                            }
                        }
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .focusable(false)
            }
        }
        // The toolbar's capsule leaves about 5 pt above and below the
        // highlight; the same at the sides keeps the gap even all around.
        .padding(.horizontal, 5)
    }
}

/// Height of the window's title bar (with the toolbar), measured at runtime.
@MainActor func titleBarHeight() -> CGFloat? {
    guard let w = NSApp.windows.first else { return nil }
    return w.frame.height - w.contentRect(forFrameRect: w.frame).height
}

/// Resizes the window to `height`, keeping its top edge where it is.
@MainActor func resizeWindow(to height: CGFloat, animate: Bool = true) {
    guard height > 0, let w = NSApp.windows.first(where: { $0.isVisible }) ?? NSApp.windows.first else { return }
    var f = w.frame
    guard abs(f.height - height) > 0.5 || f.width != Win.width else { return }
    f.origin.y += f.height - height
    f.size = NSSize(width: Win.width, height: height)
    if let screen = w.screen?.visibleFrame, f.minY < screen.minY { f.origin.y = screen.minY }
    if animate {
        WindowResizer.shared.animate(w, to: f)
    } else {
        WindowResizer.shared.stop()
        w.setFrame(f, display: true)
    }
}

/// Animates the window frame one display frame at a time, with the same
/// ease-in-out curve SwiftUI uses, so the window and the card move together.
/// (AppKit's own frame animation either blocks the app or snaps when shrinking.)
@MainActor final class WindowResizer: NSObject {
    static let shared = WindowResizer()
    private var timer: Timer?
    private weak var window: NSWindow?
    private var from = NSRect.zero, to = NSRect.zero
    private var start: CFTimeInterval = 0

    func animate(_ w: NSWindow, to target: NSRect) {
        if timer != nil, window === w, target == to { return }   // already heading there
        stop()
        window = w; from = w.frame; to = target; start = CACurrentMediaTime()
        let t = Timer(timeInterval: 1.0 / 120, target: self, selector: #selector(step), userInfo: nil, repeats: true)
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    func stop() { timer?.invalidate(); timer = nil }

    @objc private func step() {
        guard let w = window else { stop(); return }
        let t = min(1, (CACurrentMediaTime() - start) / Anim.duration)
        let k = CGFloat(Self.easeInOut(t))
        // Show the new frame only together with content drawn for it.
        w.disableScreenUpdatesUntilFlush()
        func mix(_ a: CGFloat, _ b: CGFloat) -> CGFloat { (a + (b - a) * k).rounded() }
        w.setFrame(NSRect(x: mix(from.minX, to.minX), y: mix(from.minY, to.minY),
                          width: mix(from.width, to.width), height: mix(from.height, to.height)), display: false)
        if t >= 1 { w.setFrame(to, display: false); stop() }
        // Lay out in the same frame, so the content doesn't lag behind the window edge.
        w.layoutIfNeeded()
        w.displayIfNeeded()
        CATransaction.flush()
    }

    /// Cubic bezier (0.42, 0, 0.58, 1): the standard ease-in-out.
    static func easeInOut(_ x: Double) -> Double {
        func bez(_ u: Double, _ p1: Double, _ p2: Double) -> Double {
            3 * (1 - u) * (1 - u) * u * p1 + 3 * (1 - u) * u * u * p2 + u * u * u
        }
        var lo = 0.0, hi = 1.0, u = x
        for _ in 0..<30 {                      // bisection: find u where bez_x(u) = x
            u = (lo + hi) / 2
            if bez(u, 0.42, 0.58) < x { lo = u } else { hi = u }
        }
        return bez(u, 0, 1)
    }
}

struct ContentView: View {
    @EnvironmentObject var m: Model
    @EnvironmentObject var lib: SongLibrary
    @State private var installHeight: CGFloat = 0
    @State private var footerHeight: CGFloat = 0
    @State private var revealed = false      // window shown (after its first sizing)
    @State private var revealing = false
    @State private var headerHeight: CGFloat = 52

    var body: some View {
        VStack(spacing: 0) {
            // All three tabs stay alive; switching only shows one. Rebuilding a tab
            // while the window animates made its content wobble.
            ZStack {
                InstallTab().shown(m.tab == .install)
                SongsTab().shown(m.tab == .songs)
                    .environment(\.tabVisible, m.tab == .songs)
                AboutTab().shown(m.tab == .about)
                    .environment(\.tabVisible, m.tab == .about)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            // Always visible at the bottom, on every tab.
            VStack(spacing: 0) {
                Divider()
                Text("Rocksmith 2014 is a Ubisoft game. Better Rocksmith is an unofficial fan project, not affiliated with Ubisoft.")
                    .font(.caption).foregroundColor(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 20).padding(.vertical, 10)
                    .frame(maxWidth: .infinity)
            }
            .reportHeight(FooterHeightKey.self)
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .overlay {
            if let d = lib.dialog {
                DialogView(dialog: d) { lib.choose($0) }
            } else if let song = lib.editing {
                SongEditView(song: song, onCancel: { lib.cancelEdit() }) { new in
                    guard let g = m.gamePath else { return }
                    Task { await lib.save(song, new, gamePath: g, running: m.status.running) }
                }
                .id(song.id)
            }
        }
        .frame(width: Win.width).frame(maxHeight: .infinity)
        .background(WindowSetup())
        // Native toolbar: tall, everything vertically centered with the
        // window buttons, and the tabs take clicks like any toolbar control.
        .toolbar {
            ToolbarItem(placement: .automatic) { TabPicker(tab: $m.tab) }
        }
        .onPreferenceChange(InstallHeightKey.self) { installHeight = $0; fit() }
        .onPreferenceChange(FooterHeightKey.self) { footerHeight = $0; fit() }
        .onChange(of: m.tab) { _ in fit() }
        .task { m.lib = lib; await m.refresh() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            Task { await m.refresh() }
        }
        .onAppear {
            DispatchQueue.main.async {
                if let h = titleBarHeight(), h > 0 {
                    headerHeight = h
                    fit()
                }
            }
        }
    }

    /// The tab's own window height: Install follows its content, Songs and About are fixed.
    private var presetHeight: CGFloat? {
        if m.tab != .install { return Win.tallHeight }
        guard installHeight > 0, footerHeight > 0 else { return nil }
        return headerHeight + installHeight + footerHeight
    }

    private func fit() {
        guard let preset = presetHeight else { return }
        // SwiftUI makes the window resizable again after it opens: undo that every time.
        NSApp.windows.first?.styleMask.remove(.resizable)
        resizeWindow(to: preset, animate: revealed)
        if !revealed && !revealing {
            // The window opens invisible (see WindowSetup). Give the content a
            // moment to settle, then show it already at its final size.
            revealing = true
            reveal(at: Date().addingTimeInterval(1))
        }
    }

    /// Shows the window once the game status has loaded (it can change the
    /// height by a pixel or two), or at `deadline` at the latest.
    private func reveal(at deadline: Date) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
            guard m.status.loaded || Date() >= deadline else { return reveal(at: deadline) }
            DispatchQueue.main.async {       // let the last layout land first
                fit()
                if let w = NSApp.windows.first {
                    w.styleMask.remove(.resizable)
                    w.center()
                    w.alphaValue = 1
                }
                revealed = true
            }
        }
    }
}

/// Sets up the window as soon as the view joins it, before it's first drawn:
/// invisible until ContentView has sized it, fixed size, no full screen.
struct WindowSetup: NSViewRepresentable {
    final class Probe: NSView {
        private var watch: NSKeyValueObservation?
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let w = window else { return }
            w.alphaValue = 0
            w.styleMask.remove(.resizable)
            // SwiftUI turns resizing back on whenever it relays out the window
            // (switching tabs, opening a song…): take it off again each time.
            watch = w.observe(\.styleMask, options: [.new]) { w, _ in
                guard w.styleMask.contains(.resizable) else { return }
                DispatchQueue.main.async { w.styleMask.remove(.resizable) }
            }
            w.collectionBehavior.insert(.fullScreenNone)
            DispatchQueue.main.async { w.makeFirstResponder(nil) }   // no focus ring on the first button
        }
    }
    func makeNSView(context: Context) -> NSView { Probe() }
    func updateNSView(_ v: NSView, context: Context) {}
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
}

@main
struct BRsApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate
    @StateObject private var model = Model()
    @StateObject private var library = SongLibrary()
    var body: some Scene {
        WindowGroup("Better Rocksmith") {
            ContentView().environmentObject(model).environmentObject(library)
        }
        .windowToolbarStyle(.unified(showsTitle: true))
        .commands { CommandGroup(replacing: .newItem) {} }
    }
}
