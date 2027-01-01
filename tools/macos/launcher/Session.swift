// WinMac by sahib453 and the WinMac contributors, https://github.com/sahib453/WinMac. GPL-3.0-or-later, credit required: see NOTICE.
import SwiftUI
import UniformTypeIdentifiers

let root = Bundle.main.bundleURL.deletingLastPathComponent()
let fm = FileManager.default
let logs = root.appendingPathComponent("bench-logs")
let shaderAdvice = """
WinMac translates shaders from the game’s shader pack before play, pre-warming Metal IR and standalone compute pipelines. The first scan can take a few minutes; later starts skip it when the pack and settings match.

To avoid in-game pipeline stutters altogether, use Settings → Speed and memory → Prepare all (or select All pipelines before launch) to prebuild the full Metal pipeline archive outside the game.
"""

@MainActor
final class Session: ObservableObject {
    private let defaults: UserDefaults
    let profile: LaunchProfile
    private var importing = false
    @Published var settings: Settings {
        didSet {
            if !importing { defaults.set(try? JSONEncoder().encode(settings), forKey: profile.key) }
        }
    }

    var configSupport: ConfigFile.Support {
        let family = Catalogue.app.chips.families.first { $0.family == MacHardware.familyNumber }
        return .init(fsrInstalled: fsrInstalled, reducedGrid: fsrReducedGrid, hardwareRays: family?.hardwareRays == true)
    }

    func apply(_ preview: ConfigFile.Preview) throws {
        guard !running else {
            throw CommunityError(message: configText("Quit the game before importing.", "请先退出游戏再导入配置。"))
        }
        let confirmed = try preview.confirmed(settings, support: configSupport)
        try confirmed.save(to: defaults, key: profile.key)
        importing = true
        defer { importing = false }
        settings = confirmed.settings
    }

    @Published var running = false
    @Published var settingUp = false
    @Published var dmg: URL?
    @Published var arm64Dmg: URL?
    @Published var arm64Loader: URL?
    @Published var arm64Profile: URL?
    @Published var status = "Idle"
    @Published var output = ""
    @Published var error: String?
    @Published var log: URL?
    private var task: Process?
    private var temporary = false
    private var timer: Timer?

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        do {
            profile = try LaunchProfile(path: ProcessInfo.processInfo.environment["WM_LAUNCHER_PRESET"])
        } catch {
            FileHandle.standardError.write(Data("Cannot open launcher preset. Check its path and settings.\n".utf8))
            exit(EXIT_FAILURE)
        }
        Settings.runtimeDefault = Settings.defaultRuntime(root: root)
        let saved = defaults.data(forKey: profile.key)
        settings = profile.restore(saved)
        // A new installation starts with what is recommended for this Mac. A preset of the player's own stays as it is.
        if saved == nil && !profile.isolated { settings = Self.plan.apply(Self.plan.recommended, to: settings, ram: MacHardware.ramGB) }
        // Bring the Wine prefixes' saves and controls into the saves folder before the Controls page reads them.
        if savesShared { SavesFolder.run(root: root, ["prepare"], environment: launchEnvironment) }
        savesFolder = SavesFolder.current(environment: launchEnvironment)
        readF10()
        redstone = settings.redstoneGlance()
    }

    // MARK: Settings chosen together

    /// What the three choices of Play mean on this Mac.
    static let plan = Plan.of(Catalogue.app.chips, family: MacHardware.familyNumber, ram: MacHardware.ramGB, fanless: MacHardware.fanless)

    /// The settings before the last change that Play or the tuning guide made, as long as nothing was changed since.
    struct Undo: Equatable {
        let before: [[String: String]]
        let after: [[String: String]]
        let title: String
        /// The name of the copy under Configs, when one was made.
        let kept: String?
    }
    @Published private var lastChange: Undo?
    private static func parts(_ s: Settings) -> [[String: String]] { [s.values, s.extra] }
    var undo: Undo? { lastChange.flatMap { $0.after == Self.parts(settings) ? $0 : nil } }

    /// Changes settings in one go. A mix of the player's own that would be lost is kept under Configs first.
    func change(to new: Settings, title: String, backup: String? = nil) {
        guard !running, new.values != settings.values || new.extra != settings.extra else { return }
        if let backup { SavedConfigs(defaults: defaults).add(SavedConfig(name: backup, from: settings, backup: true)) }
        lastChange = Undo(before: Self.parts(settings), after: Self.parts(new), title: title, kept: backup)
        settings = new
    }

    func undoChange() {
        guard !running, let undo else { return }
        settings.values = undo.before[0]
        settings.extra = undo.before[1]
        lastChange = nil
    }

    // MARK: Choices made in the game

    /// What is saved with F10 (settings.ini), without the entries at default.
    @Published private(set) var f10: [String: String] = [:]
    /// What `clearF10` took out, for Undo.
    @Published private(set) var f10Cleared: [String: String] = [:]

    /// Only the shared saves folder is looked at: elsewhere the app does not know which file the game reads.
    private var f10File: URL? { savesShared ? F10.file(in: savesFolder) : nil }

    func readF10() {
        let now = f10File.flatMap { try? String(contentsOf: $0, encoding: .utf8) }.map(F10.read) ?? [:]
        if now != f10 { f10 = now }
    }

    /// Puts these choices back to default, so that the settings of the app count. Every other line of the file stays.
    func clearF10(_ list: [F10Win]) {
        let old = f10.filter { entry in list.contains { $0.key == entry.key } }
        if writeF10(old.mapValues { _ in "default" }) { f10Cleared.merge(old) { _, new in new } }
    }

    func undoF10() { if writeF10(f10Cleared) { f10Cleared = [:] } }
    func forgetF10() { f10Cleared = [:] }

    private func writeF10(_ values: [String: String]) -> Bool {
        // The game keeps its own copy of the choices while it runs.
        guard !running, let file = f10File?.resolvingSymlinksInPath() else { return false }
        do {
            try F10.setting(String(contentsOf: file, encoding: .utf8), values).write(to: file, atomically: true, encoding: .utf8)
        } catch {
            self.error = "The choices saved in the game could not be changed.\n\n" + error.localizedDescription
            return false
        }
        readF10()
        return true
    }

    /// The saved choices that the game takes in place of these settings.
    func f10Wins(over other: Settings? = nil) -> [F10Win] { F10.wins(f10, over: other ?? settings, in: .app) }

    @Published var savesFolder = SavesFolder.current()
    private var launchEnvironment: [String: String] { settings.process(root: root).environment ?? [:] }
    /// False when WINMAC_SAVES_FOLDER=0, WINMAC_DATA_DIR or data_dir in winmac.toml keep saves elsewhere.
    var savesShared: Bool { SavesFolder.used(by: launchEnvironment, root: root) }
    var activeSavesFolder: URL? { SavesFolder.effective(environment: launchEnvironment, root: root) }
    var cacheFolderURL: URL? {
        guard !settings.cacheDir.isEmpty else { return nil }
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: settings.cacheDir, isDirectory: &isDir), isDir.boolValue else { return nil }
        return URL(fileURLWithPath: settings.cacheDir)
    }
    var savesDefault: Bool {
        savesFolder.resolvingSymlinksInPath() == SavesFolder.defaultFolder(environment: launchEnvironment).resolvingSymlinksInPath()
    }

    /// Copies the saves folder into one the player picks (tools/macos/saves-folder.sh set) and uses it from then on.
    func chooseSavesFolder() {
        guard !running else { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.prompt = "Use This Folder"
        panel.message = "Your saves, in-game settings and controls are copied here. The current folder is left as it is."
        guard panel.runModal() == .OK, let url = panel.url?.resolvingSymlinksInPath() else { return }
        if !settings.cacheDir.isEmpty, Settings.pathsOverlap(settings.cacheDir, url.path) {
            error = "Your saves stay where they were.\n\nChoose a saves folder separate from your shader cache folder."
            return
        }
        moveSaves(["set", url.path])
    }

    func resetSavesFolder() {
        guard !running else { return }
        let target = SavesFolder.defaultFolder(environment: launchEnvironment).path
        if !settings.cacheDir.isEmpty, Settings.pathsOverlap(settings.cacheDir, target) {
            error = "Your saves stay where they were.\n\nChoose a saves folder separate from your shader cache folder."
            return
        }
        moveSaves(["reset"])
    }

    func chooseCacheFolder() {
        guard !running else { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.prompt = "Use This Folder"
        panel.message = "Translated shaders, pipelines and Metal caches will be stored here."
        if !settings.cacheDir.isEmpty, fm.fileExists(atPath: settings.cacheDir) {
            panel.directoryURL = URL(fileURLWithPath: settings.cacheDir)
        }
        guard panel.runModal() == .OK, let url = panel.url?.resolvingSymlinksInPath() else { return }
        if let issue = Settings.directoryProblem(url.path, root: root, savesFolder: activeSavesFolder) { error = issue; return }
        settings.cacheDir = url.path
        settings.extra["WINMAC_CACHE_DIR"] = nil
    }

    private func moveSaves(_ arguments: [String]) {
        if let problem = SavesFolder.run(root: root, arguments, environment: launchEnvironment) {
            error = "Your saves stay where they were.\n\n" + problem
        }
        savesFolder = SavesFolder.current(environment: launchEnvironment)
        f10Cleared = [:]
        readF10()
    }

    var checks: [(String, Bool)] {
        let list = [
            ("WinMac source folder", "setup.sh"),
            ("Launch scripts", "tools/macos/repro-native.sh"),
            ("CrossOver Wine", "target/wine-cx/bin/wine"),
            ("Game Porting Toolkit components", "target/wine-cx/lib/external/D3DMetal.framework"),
            ("Native Metal bridge", "target/metal/x86_64-windows/winmac_metal.dll")
        ]
        return list.map { ($0.0, fm.fileExists(atPath: root.appendingPathComponent($0.1).path)) }
    }

    var arm64Installed: Bool { Settings.arm64Installed(root: root) }
    var arm64CrossArch: Bool { Settings.arm64CrossArchInstalled(root: root) }
    var arm64Outdated: Bool { Settings.arm64WineOutdated(root: root) }

    /// The engine under Rosetta, whichever Wine the settings name.
    var engineReady: Bool { !engineOutdated && !checks.contains { !$0.1 } }
    var needsSetup: Bool { settings.wineArm64 ? !arm64Installed : !engineReady }

    /// The ready-built engine, or nil for one built from source.
    var engine: EngineInfo? { EngineInfo.installed(root: root) }
    /// A ready-built engine belongs to one version of WinMac: an update of the app brings its own.
    var engineOutdated: Bool {
        guard let engine, let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String else { return false }
        return engine.version != version
    }
    @Published var installingEngine = false
    @Published var benchmarking = false
    @Published var engineFailure: String?

    /// Plays a scene with the settings of the app (tools/macos/benchmark.py), which closes the game itself.
    func startBenchmark(scene: URL, name: String) {
        guard !running else { return }
        if let issue = settings.problem(root: root, savesFolder: activeSavesFolder) { error = issue; return }
        if needsSetup { error = "Missing components. See Setup for what is left to do."; return }
        // Apple's Python comes with the command line tools; without them this path only offers to install them.
        let tools = Process()
        tools.executableURL = URL(fileURLWithPath: "/usr/bin/xcode-select")
        tools.arguments = ["-p"]
        tools.standardOutput = FileHandle.nullDevice
        tools.standardError = FileHandle.nullDevice
        guard (try? tools.run()) != nil else { return }
        tools.waitUntilExit()
        guard tools.terminationStatus == 0 else {
            error = "Benchmarks need Apple’s command line tools, for the Python in them. Run xcode-select --install in Terminal, then try again."
            return
        }
        benchmarking = true
        benchmarkStopped = false
        run(settings.benchmarkProcess(root: root, scene: scene, name: name), setup: false)
        if !running { benchmarking = false }
    }

    /// The runner closes the game when it is asked to stop, as at the end of a scene.
    func stopBenchmark() {
        guard benchmarking else { return }
        benchmarkStopped = true
        task?.interrupt()
    }
    private(set) var benchmarkStopped = false

    /// Installs the ready-built engine (tools/macos/install-engine.sh). Its log is kept in bench-logs like setup's.
    func installEngine(dmg: URL?, replace: Bool) {
        guard !running else { return }
        engineFailure = nil
        installingEngine = true
        run(Settings.engineProcess(root: root, dmg: dmg, replace: replace), setup: true)
        if !running { installingEngine = false }
    }

    /// The ready-built Native ARM64 Wine (tools/macos/install-arm64.sh), from the Setup page.
    @Published private(set) var installingArm64 = false
    @Published private(set) var arm64Failure: String?
    var arm64Package: EngineInfo? { EngineInfo.arm64(root: root) }
    /// Built here: it stays with the build from source, also when a new version of WinMac needs it built again.
    var arm64FromSource: Bool { arm64Package == nil && fm.fileExists(atPath: root.appendingPathComponent("target/wine-arm64/bin/wine").path) }

    func installArm64Package(dmg: URL?, replace: Bool) {
        guard !running else { return }
        arm64Failure = nil
        installingArm64 = true
        run(Settings.arm64PackageProcess(root: root, dmg: dmg, replace: replace), setup: true)
        if !running { installingArm64 = false }
    }

    func choose(_ kind: String) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = kind == "folder"
        panel.canChooseFiles = !panel.canChooseDirectories
        if kind == "loader" {
            panel.allowedContentTypes = [.applicationBundle, .zip]
            panel.treatsFilePackagesAsDirectories = false
        } else if panel.canChooseFiles {
            let ext = kind == "arm64dmg" ? "dmg" : kind
            panel.allowedContentTypes = [UTType(filenameExtension: ext) ?? .data]
        }
        guard panel.runModal() == .OK, let url = panel.url?.resolvingSymlinksInPath() else { return }
        switch kind {
        case "dmg": dmg = url
        case "arm64dmg": arm64Dmg = url
        case "loader": arm64Loader = url
        case "provisionprofile": arm64Profile = url
        case "folder": settings.folder = url.path
        case "toml": settings.profile = url.path
        default:
            settings.exe = url.path
            settings.folder = url.deletingLastPathComponent().path
        }
    }

    func refresh() {
        guard let log, let file = try? FileHandle(forReadingFrom: log) else { return }
        defer { try? file.close() }
        guard let end = try? file.seekToEnd() else { return }
        try? file.seek(toOffset: end > 12000 ? end - 12000 : 0)
        if let data = try? file.read(upToCount: 12000) {
            let tail = String(decoding: data, as: UTF8.self)
            if output != tail { output = tail }
        }
    }

    func cleanUp() {
        if temporary, !running, let log { try? fm.removeItem(at: log) }
    }

    func start(prepareRecent: Bool = false, prewarmMode: String? = nil) {
        guard !running else { return }
        if let issue = settings.problem(root: root, savesFolder: activeSavesFolder) { error = issue; return }
        if needsSetup { error = "Missing components. See Setup for what is left to do."; return }
        run(settings.process(root: root, prepareRecent: prepareRecent, prewarmMode: prewarmMode), setup: false)
    }

    func setup() {
        guard !running else { return }
        run(Settings.setupProcess(root: root, dmg: dmg), setup: true)
    }

    /// For the Wine that plays. While the native one is chosen but not there, that is the engine's.
    var fsrInstalled: Bool { Settings.fsrInstalled(root: root, arm64: settings.wineArm64 && arm64Installed) }
    var fsrReducedGrid: Bool { Settings.fsrReducedGrid(root: root) }
    var fsrCost: String? { Settings.fsrCost(root: root) }

    /// The optional FSR 4 upscaler, from the Setup page. Its log is kept in bench-logs like setup's.
    func installFSR() {
        guard !running else { return }
        run(Settings.fsrProcess(root: root), setup: true)
    }

    // MARK: AMD Redstone

    /// Read at a glance at the start and after a setup, and compared file by file by `checkRedstone`.
    @Published private(set) var redstone = Settings.Redstone.missing
    @Published private(set) var redstoneNeural: Settings.RedstoneNeural?
    @Published private(set) var installingRedstone = false
    @Published private(set) var redstoneFailure: String?

    /// Chosen here, or with F10 while the choice is left to the game, or the default where neither chose.
    var redstoneChosen: Bool {
        guard settings.inactiveReason(generatedFrames.id) == nil else { return false }
        if let here = settings.values[generatedFrames.id] { return here == "3" }
        guard let there = f10["frame_generation"]?.lowercased(), there != "default" else { return settings.redstoneByDefault }
        return there == "redstone"
    }

    /// It makes the frames because nobody chose, here or with F10.
    var redstoneIsDefault: Bool {
        settings.values[generatedFrames.id] == nil && ["default", nil].contains(f10["frame_generation"]?.lowercased()) && settings.redstoneByDefault
    }

    /// What stands between AMD Redstone and its frames, for the settings and the Play page. Nil when nothing does, or it is not chosen.
    var redstoneMissing: (text: String, button: String)? {
        guard redstoneChosen else { return nil }
        return redstoneIsDefault ? settings.defaultNote(redstone, neural: redstoneNeural) : Settings.redstoneNote(redstone)
    }

    /// What it depends on besides the files: another folder, output size or Wine needs another look.
    var redstoneTopic: String { settings.redstoneFolder.path + "|" + (settings.neuralSize ?? "") }

    func checkRedstone() async {
        // It reads about 35 MB and starts Python, so not beside the game or while the files are being made.
        guard !running else { return }
        let asked = settings, topic = redstoneTopic
        let found = await Task.detached { asked.redstoneCheck(root: root) }.value
        guard !running, topic == redstoneTopic, !Task.isCancelled else { return }
        if redstone != found.state { redstone = found.state }
        if redstoneNeural != found.neural { redstoneNeural = found.neural }
    }

    /// Installs, updates or repairs the optional AMD Redstone, or makes it again when it is good. Its log is kept in bench-logs like setup's.
    func installRedstone() { runRedstone(settings.redstoneInstall(root: root, state: redstone)) }

    /// Makes its networks for the Neural Engine at the output size of the settings. Nothing is downloaded for that.
    func prepareRedstoneNeural() {
        guard let size = settings.neuralSize else { return }
        runRedstone(settings.redstoneProcess(root: root, ["--neural", size]))
    }

    private func runRedstone(_ p: Process) {
        guard !running else { return }
        redstoneFailure = nil
        installingRedstone = true
        run(p, setup: true)
        if !running { installingRedstone = false }
    }

    /// The optional Native ARM64 Wine runtime, from the Setup page. Its log is kept in bench-logs like setup's.
    func installARM64() {
        guard !running else { return }
        run(Settings.arm64SetupProcess(root: root, dmg: arm64Dmg ?? dmg, signedLoader: arm64Loader, profile: arm64Profile), setup: true)
    }

    private func run(_ p: Process, setup: Bool) {
        cleanUp()
        do {
            temporary = !setup && !settings.keepLog
            let dir = temporary ? fm.temporaryDirectory : logs
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            let file = dir.appendingPathComponent("winmac-\(UUID().uuidString).log")
            try Data().write(to: file, options: .withoutOverwriting)
            log = file
            let writer = try FileHandle(forWritingTo: file)
            defer { try? writer.close() }
            p.standardOutput = writer
            p.standardError = writer
            p.standardInput = FileHandle.nullDevice
            p.terminationHandler = { [weak self] proc in
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    self.timer?.invalidate()
                    self.refresh()
                    self.running = false
                    self.readF10()
                    self.task = nil
                    self.settingUp = false
                    // A setup may have brought Native ARM64 Wine, which is the default then.
                    if setup { Settings.runtimeDefault = Settings.defaultRuntime(root: root) }
                    if self.benchmarking {
                        self.benchmarking = false
                        // The Benchmarks page shows the result, or why there is none.
                        self.status = proc.terminationStatus == 0 ? "Benchmark finished" : "Benchmark without a score"
                        return
                    }
                    if self.installingEngine {
                        self.installingEngine = false
                        // Said in the step itself, where the button to try again is.
                        self.engineFailure = proc.terminationStatus == 0 ? nil
                            : EngineProgress.failure(log: self.output) ?? "The engine could not be installed. The log says more."
                        self.status = proc.terminationStatus == 0 ? "Engine installed" : "Engine not installed"
                        return
                    }
                    if self.installingArm64 {
                        self.installingArm64 = false
                        // Said in its panel, where the button to try again is.
                        self.arm64Failure = proc.terminationStatus == 0 ? nil
                            : EngineProgress.failure(log: self.output) ?? "Native ARM64 Wine could not be installed. The log says more."
                        self.status = proc.terminationStatus == 0 ? "Native ARM64 Wine installed" : "Native ARM64 Wine not installed"
                        return
                    }
                    if self.installingRedstone {
                        self.installingRedstone = false
                        // Said in its panel, where the button to try again is.
                        self.redstoneFailure = proc.terminationStatus == 0 ? nil : Settings.redstoneFailure(log: self.output)
                        self.status = self.redstoneFailure == nil ? "AMD Redstone is ready" : "AMD Redstone is not set up"
                        self.redstone = self.settings.redstoneGlance()
                        Task { await self.checkRedstone() }
                        return
                    }
                    self.status = proc.terminationStatus == 0 ? (setup ? "Setup complete" : "Session ended") : "Exit code \(proc.terminationStatus)"
                    if proc.terminationStatus != 0 { self.error = "WinMac stopped. See Log for details.\n\n" + String(self.output.suffix(450)) }
                }
            }
            try p.run()
            task = p
            output = ""
            running = true
            settingUp = setup
            status = setup ? "Setting up" : "Running"
            timer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
                Task { @MainActor in self?.refresh() }
            }
        } catch { self.error = error.localizedDescription }
    }
}
