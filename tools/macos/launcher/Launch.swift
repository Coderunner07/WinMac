// WinMac by sahib453 and the WinMac contributors, https://github.com/sahib453/WinMac. GPL-3.0-or-later, credit required: see NOTICE.
import Foundation
import Metal

/// Passive Setup checks must not launch Apple's developer-tool shims before a toolchain is selected.
struct SetupDeveloperTools {
    let available: Bool

    init(output: (String, [String]) -> String?, isDirectory: (String) -> Bool = { path in
        var directory: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &directory) && directory.boolValue
    }) {
        // xcode-select can report the active directory without asking to install the tools.
        let path = output("/usr/bin/xcode-select", ["-p"])?.trimmingCharacters(in: .whitespacesAndNewlines)
        available = path.map { $0.hasPrefix("/") && isDirectory($0) } ?? false
    }

    func signingMatch(script: String, udid: String?, output: (String, [String]) -> String?) -> String? {
        guard available, let result = output("/usr/bin/python3", ["-c", script, udid ?? ""]) else { return nil }
        let match = result.trimmingCharacters(in: .whitespacesAndNewlines)
        return match.isEmpty ? nil : match
    }

    func metalAvailable(succeeds: (String, [String]) -> Bool) -> Bool {
        available && succeeds("/usr/bin/xcrun", ["metal", "--version"])
    }
}

struct Option: Identifiable {
    let id: String
    let name: String
    let choices: [(String, String)]
    let hint: String
    var defaultLabel: String {
        switch id {
        case "WINMAC_CONSOLE": "Series S (default)"
        case "WINMAC_METALFX_FG_FACTOR": "2× (default)"
        case "WINMAC_METALFX_FG_TARGET": "Off (default)"
        case "WINMAC_METAL_ASPECT_16_9": "Fit 16:9 (default)"
        case "WINMAC_UPSCALER_MODE": "Balanced (58%)"
        case "WINMAC_FIDELITYFX_METALFX": "FSR 4 Lite (default)"
        case "WINMAC_OUTPUT": "Game default"
        case "RAYS": "Automatic"
        case "WINMAC_PREWARM": "Automatic (default)"
        case "WINMAC_KEYMAP": "PC (default)"
        case "WINMAC_KEYS": "On (default)"
        case "WINMAC_WINE_RUNTIME": "Automatic (default)"
        case "WINMAC_REDSTONE_NEURAL": "Automatic (default)"
        case "WINMAC_FG_PICTURES": "2× (default)"
        default: "Default"
        }
    }
    init(_ key: String, _ name: String, _ values: String = "1:On|0:Off", _ hint: String = "") {
        id = ["RAYS", "RAYS_PLUS"].contains(key) ? key : "WINMAC_" + key
        self.name = name
        self.hint = hint
        choices = values.components(separatedBy: "|").map {
            // The value ends at the first colon; a label may hold colons of its own ("16:10").
            let parts = $0.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
            return (parts[0], parts.last!)
        }
    }
}

let quick = [
    // "ps5-pro" is the launcher's own value: the game gets Series X with WINMAC_PRO_LOOK (`environment`). It is the only
    // thing saved, so another choice here puts everything back as it was.
    Option("CONSOLE", "Console profile", "series-x:Series X|ps5-pro:PS5 Pro look (Series X, more detail)", "Series X needs more memory and GPU power."),
    Option("OUTPUT", "Output size", "1280x720:1280 × 720|1664x936:1664 × 936|1728x1080:1728 × 1080 (16:10)|1920x1080:1920 × 1080|2560x1080:2560 × 1080 (21:9)|2304x1440:2304 × 1440 (16:10)|2560x1440:2560 × 1440|3440x1440:3440 × 1440 (21:9)|3456x2160:3456 × 2160 (16:10)|3840x2160:3840 × 2160", "Series S normally outputs 1920 × 1080. The 16:10 sizes fill a MacBook screen and the 21:9 sizes an ultrawide one, with no black bars. At 2304 × 1440 on Series S, set Render quality to 44% to keep most of the frame rate. 2560 × 1440, 3440 × 1440, 3456 × 2160 and 3840 × 2160 need the Series X profile."),
    Option("RAYS", "Lighting", "0:No rays (fill)|1:Hardware rays|compute:Compute rays|hybrid:Hybrid (experimental)"),
    Option("APP", "Game as its own app", "1:On|0:Off", "macOS turns Game Mode on for the game in full screen. Screen recording and agents can also select it by name. On native ARM64 Wine this needs a loader such as CrossOver Preview's."),
    Option("SKIP_INTRO", "Skip intro", "1:On|0:Off", "Skips the opening movie on the next launch.")
]
let renderQuality = Option("UPSCALER_MODE", "Render quality",
    "quality:Quality|" + (44...66).reversed().filter { $0 != 58 }.map { "\($0)%" }.joined(separator: "|"),
    "Balanced (58%) is the default. Quality uses the game’s original render size. Below 58% runs faster and looks softer. At 2304 × 1440, 44% renders about as much as Balanced does at 1728 × 1080.")
// The "fsr4-" values are the launcher's own: the game gets the temporal path with WINMAC_FSR4 and WINMAC_FSR4_MODE
// (tools/macos/fsr4). Unset is FSR 4 Lite on every Apple Silicon Mac (M1 to M4 run it on the port's slower kernels).
// Where the optional FSR 4 bridge is not installed, or FSR 4 cannot start, MetalFX temporal upscales.
let upscaler = Option("FIDELITYFX_METALFX", "Upscaler",
    "fsr4-lite:FSR 4 Lite|fsr4-lite-pixfix:FSR 4 Lite + pixel fix|fsr4-full:FSR 4.1.1 full model|fsr4-full-exact:FSR 4.1.1 full, exact math|fsr4-full-lossy:FSR 4.1.1 full, lossy|fsr4-lite-rg:FSR 4 Lite, reduced grid|fsr4-full-rg:FSR 4.1.1 full, reduced grid|temporal:MetalFX temporal|spatial:MetalFX spatial|bilinear:Bilinear|0:Game",
    "FSR 4 needs its optional component (Setup → FSR 4 upscaler → Install). Above 1920 × 1080 only FSR 4 Lite runs, and a component installed before 20 Dec 2026 must be installed again for it. Otherwise MetalFX temporal upscales. The full models cost more GPU time than Lite. The reduced-grid choices cost less and are lossy.")
// "3" is the launcher's own value, the number F10 has for it too: the game gets frame generation with WINMAC_REDSTONE_FG
// (tools/macos/redstone). Unset leaves it to F10, and without a choice there AMD Redstone makes them where
// `redstoneByDefault` says so, else MetalFX. A choice made here beats the one saved with F10.
let generatedFrames = Option("METALFX_FG", "Frame generation", "0:Off|1:MetalFX|3:AMD Redstone",
    "Adds a made frame between two drawn ones, so motion looks smoother. AMD Redstone makes the frames with AMD’s network. It is the default with Native ARM64 Wine on an M3 or newer, where the Neural Engine does the work: moving edges are cleaner, and input takes a few milliseconds longer. MetalFX is Apple’s way and the default everywhere else. It also steps in where AMD Redstone cannot. Needs macOS 26, and FSR 4 or MetalFX temporal as the upscaler.")
let redstoneNeural = Option("REDSTONE_NEURAL", "Neural Engine for Redstone", "0:Off",
    "Automatic lets the Neural Engine do AMD Redstone’s network, so the graphics chip has less to do. It needs Native ARM64 Wine and an M3 or newer, and is prepared for one output size at a time on Setup → AMD Redstone. Otherwise the graphics chip does all of it.")
let redstonePictures = Option("FG_PICTURES", "Frame multiplier", "3:Up to 3× (experimental)|4:Up to 4× (experimental)",
    "How many frames AMD Redstone may show for each drawn one. 2× is the default and the smoothest. 3× and 4× are experimental: they need a 120 Hz screen, frames are spaced less evenly, and input takes longer. The game itself gets no faster. MetalFX always makes one frame between two.")
let display = [
    renderQuality,
    upscaler,
    generatedFrames,
    redstoneNeural,
    redstonePictures,
    Option("METALFX_FG_FACTOR", "MetalFX multiplier", "2:2×|3:3×|4:4×",
           "How many frames are shown for each one the game draws: 30 becomes 60, 90 or 120. More look smoother, cost GPU time and make the controls answer a little later. Use 4× on a 120 Hz screen. Measured on M5 only. Also in the game: F10, FG multiplier."),
    Option("METALFX_FG_TARGET", "Steady frame rate", "0:Off|60:60 a second|80:80 a second|120:120 a second",
           "Shows this many frames a second, evenly, while the game's own rate goes up and down: more or fewer are made as needed. It decides in place of the multiplier, with MetalFX and with AMD Redstone. Best at or under your screen's refresh rate. Measured on M5 only. Also in the game: F10, FG target."),
    Option("METALFX_FG_CLEAN", "Motion clean-up"),
    Option("METAL_ASPECT_16_9", "Aspect ratio", "0:Stretch to fill", "Fit keeps the picture in proportion with black bars where needed. Stretch fills the window or fullscreen display."),
    Option("METAL_PRESENT_FILTER", "Scaling filter", "nearest:Nearest|linear:Linear|metalfx:MetalFX"),
    Option("METAL_QUIT_KEY", "Command-Q quits at once", "1:On|0:Off", "Ends the game immediately, like Force Quit. Unsaved progress is lost."),
    Option("METAL_RETINA", "Retina resolution", "1:On|0:Off", "Try Off if the window stays black."),
    Option("HDR", "HDR (HDR10)", "1:On|0:Off",
           "Highlights go brighter than white on a screen with HDR, such as a MacBook Pro's XDR display. Other screens stay in SDR. On M5 Macs generated frames show much less tearing with it. You can also turn it off and on in the game: F10, HDR page. If the picture freezes at the start, turn it off."),
    Option("HDR_SCENE_WHITE", "HDR brightness", "150:150 nits|200:200 nits|250:250 nits|300:300 nits|350:350 nits|400:400 nits|450:450 nits|500:500 nits",
           "How bright plain white is in the HDR picture. Raise it if HDR looks too dark. The default is the game's own Paper White. Works with HDR on, macOS 26 or later."),
    Option("HDR_SHADOWS", "HDR dark areas", "0:As they are|0.5:A little brighter|1:Brighter|1.5:Clearly brighter|2:Much brighter|3:Very bright|4:Brightest",
           "Makes dark streets, rooms and nights easier to see. Lamps, signs and the sky stay as they are. The highest steps look flat. Works with HDR on, macOS 26 or later."),
    Option("PREWARM", "Shader cache", "1:Rescan before launch|full:All pipelines before launch|only:Prepare only|0:Off",
           "Prepare shaders, Metal IR, and standalone compute pipelines before play. All pipelines before launch prebuilds every graphics and compute pipeline from the shader pack before starting the game."),
    Option("METAL_FPS_OVERLAY", "Frame rate and pipeline progress"),
    Option("METAL_HUD_SCALE", "Counter size", "1|2|3|4|5|6"),
    Option("SETTINGS_MENU", "In-game settings (F10)")
]
func percentages(_ low: Int) -> String {
    stride(from: low, through: 150, by: 10).map { "\(Double($0)/100):\($0)%" }.joined(separator: "|")
}
let world = [
    Option("METAL_INIT_PROBE_RAYS", "Reflection speckle fix", "1:On|0:Off",
           "Clear stale ray directions to prevent colored flashes in reflections with stand-in lighting."),
    Option("WAIT_FOR_CULL", "Scenery flicker fix", "1:On|0:Off",
           "Wait for the GPU before culling distant scenery. Can stop trees and buildings blinking, but may lower frame rate."),
    Option("CROWD_DENSITY", "Crowds", percentages(0)),
    Option("TRAFFIC_DENSITY", "Traffic", percentages(0)),
    Option("DRAW_SCALE", "Draw distance", percentages(20))
]
// The screen-effect rows (crates/winmac-shader/src/emit/postfx.rs): each effect stays unless set to Off.
// Only the programs that make an effect are translated again, on the next start after a change.
let screenEffects = [
    Option("DEPTH_OF_FIELD", "Depth of field", "1:On|0:Off",
           "Off keeps the whole picture in focus, backgrounds in cutscenes and when aiming included."),
    Option("DARK_EDGES", "Dark screen edges", "1:On|0:Off",
           "Off removes the dark gradient at the top and bottom of the screen. It is strongest at night."),
    Option("VIGNETTE", "Vignette", "1:On|0:Off", "Off removes the darker corners."),
    Option("HEAT_HAZE", "Heat haze", "1:On|0:Off", "Off removes heat shimmer. The sky and haze stay.")
]
let inputOptions = [
    Option("KEYMAP", "Control layout", "pc:PC|playstation:PlayStation|xbox:Xbox (pre-PR #21)|legacy:Legacy",
           "PlayStation uses the PC keys with Cross, Circle, Square and Triangle prompts. Xbox restores the original controls and icons. Change layouts before launching."),
    Option("KEYS", "Press Enter on startup", ":Off", "By default, presses Enter after 20, 30 and 40 seconds."),
    Option("PROMPTS", "Button prompts", "auto:Follow input|keyboard:Keyboard|xbox:Xbox|playstation:PlayStation|nintendo:Nintendo",
           "Native DualSense input follows the last device used by default. Xbox layout keeps Xbox icons. Custom icons require a supported game build."),
    Option("HOST_PADS", "Game controllers", "1:On|0:Off", "Pair a DualSense, Xbox or other SDL-compatible controller with macOS before play."),
    Option("NATIVE_ANY_PAD", "Other controllers natively", "1:On|0:Off", "With DualSense native input on, also reads a DualShock 4 or another controller that macOS pairs but the game does not see."),
    Option("ONE_PAD", "Combine keyboard and controllers", "1:On|0:Off", "On by default. Turn off to expose separate controllers."),
    Option("MOUSE_PAD", "Mouse look"),
    Option("MOUSE_SENS", "Mouse speed", "0.5|0.75|1|1.25|1.5|1.75|2|2.5|3"),
    Option("MOUSE_DEADZONE", "Mouse dead zone", "0|0.05|0.1|0.15|0.2|0.25|0.3"),
    Option("STEER_RAMP", "Gradual steering"),
    Option("STICK_DEADZONE", "Stick dead zone", "0|0.05|0.1|0.15|0.2|0.25|0.3"),
    Option("PAD_RUMBLE", "Wine controller vibration", "1:On|0:Off", "Xbox and other Wine controllers. For native feedback, choose Configure next to DualSense.")
]
let wineRuntime = Option("WINE_RUNTIME", "Wine runtime",
    // "rosetta" is the launcher's own value: the game gets no switch for it. Unset is `Settings.runtimeDefault`.
    "arm64-crossarch:Native ARM64 (CrossArch)|arm64-fex:Native ARM64 (FEX)|rosetta:Rosetta 2",
    "Native ARM64 is the default on macOS 27+ once it is installed (Setup → Native ARM64 Wine): it leaves Rosetta out. Until then, and on older macOS, Rosetta 2 runs the game.")
let memoryOptions = [
    wineRuntime,
    Option("SET", "Performance & memory preset", "16gb:16 GB Mac|m4max-seriesx:M4 Max Series X RT", "Use 16 GB Mac on 16 GB Macs, or M4 Max Series X RT for Series X hardware ray tracing on Apple family 9 (measured on M4 Max 36 GB)."),
    Option("METAL_TEX_MIP_DROP", "Texture levels to skip", "0|1|2|3", "Higher values save memory and soften textures."),
    Option("METAL_BUDGET_GB", "Metal budget (GB)", (4...48).map(String.init).joined(separator: "|")),
    Option("METAL_GOVERNOR", "Release unused textures"),
    Option("METAL_NO_APP_NAP", "Prevent App Nap"),
    Option("METAL_NO_CACHE", "Bypass shader cache"),
    Option("DIAGNOSTICS", "Build with diagnostics")
]
let compute = [Option("COMPUTE_PACK", "Compute helpers of your shader folder"), Option("BVH_BRANCH", "Traversal mode", "2:Previous|3:Standard|4:Experimental")]
let hybrid = [Option("RAYS_PLUS", "Load all replacements")]
private let commonOptions = quick + display + world + screenEffects + inputOptions + memoryOptions
let allOptions = commonOptions + compute + hybrid

// Keep the controller page independent of Wine's input and rumble settings.
enum PadOptions {
    static let prefix = "WINMAC_DUALSENSE"
    static let rgb = prefix + "_LIGHT"
    static let steps = (0...10).map(String.init).joined(separator: "|")
    static let route = [
        Option("DUALSENSE", "Native input", "1:On|0:Off", "Use your DualSense over USB or Bluetooth with Metal."),
        Option("DUALSENSE_FEEDBACK", "Native feedback", "1:On|0:Input only", "Required for the DualSense page in F10."),
        Option("PROMPTS", "Button prompts", "auto:Follow input|keyboard:Keyboard|xbox:Xbox|playstation:PlayStation|nintendo:Nintendo", "Independent of routing. The controller diagram stays unchanged.")
    ]
    static let vibration = [
        Option("DUALSENSE_GRIP", "Grip vibration", steps),
        Option("DUALSENSE_BOOST", "Soft vibration boost", "0:Off|1:Light|2:Medium|3:High", "Lift faint effects while preserving silence and full impacts."),
        Option("DUALSENSE_PULSES", "Short grip pulses"),
        Option("DUALSENSE_SPLIT", "Grip routing", "0:Combined|1:Split", "Separate low and high tones when both grips are available."),
        Option("DUALSENSE_TRIGGER", "Trigger vibration", steps, "Resistance takes priority during a vehicle stop.")
    ]
    static let driving = [
        Option("DUALSENSE_NOTCH", "Adaptive triggers for driving", "1:On|0:Off", "Adds an R2 stop at 70% travel. Adjust braking and resistance in Advanced."),
        Option("DUALSENSE_BRAKE", "Brake resistance", "1:On|0:Off", "Add an L2 stop for recognized braking effects."),
        Option("DUALSENSE_EFFECTS", "Game effects", "1:On|0:Off", "Enable game lighting, adaptive triggers and additional brake detection."),
        Option("DUALSENSE_EARLY_BRAKE", "Early braking", "1:On|0:Off", "Prepares L2 after acceleration and between quick brake taps. Requires brake resistance and game effects."),
        Option("DUALSENSE_SPEED_LIMITER", "Adaptive speed limiter", "1:Allow|0:Off", "Changes driving input. Brake or squeeze R2 to 88% to override. F10 can pause it.")
    ]
    static let stops = [
        Option("DUALSENSE_RESISTANCE", "Vehicle resistance", "0:Off|10:10%|15:15%|20:20%|25:25%|30:30%|35:35%|40:40%"),
        Option("DUALSENSE_ADAPTIVE", "Adaptive resistance", steps, "Game effects outside vehicles.")
    ]
    static let observers = [
        Option("DUALSENSE_MAP", "Map gestures", "1:On|0:Off", "Enable map drag and pinch. Touchpad click always sends View."),
        Option("DUALSENSE_AUDIO", "USB audio observer", "1:On|0:Off", "Enables detailed grip effects over USB or Bluetooth by default. A muted or unavailable controller output falls back to ordinary vibration."),
        Option("DUALSENSE_USB_VOLUME", "Temporary USB volume", "0:Off|1:On", "Raise a silent controller to −12 dB for USB playback. Keep headphones unplugged. Restores the previous level when playback ends."),
        Option("DUALSENSE_USB_DETAIL", "USB detail enhancement", "1:Standard|2:Strong|0:Off", "Boost quiet effects by up to 2.5× or 6×. Both settings preserve full-scale impacts."),
        Option("DUALSENSE_SPEAKER", "USB speaker trial", "1:On|0:Off", "Enable speaker controls in F10, for USB and Bluetooth. Requires the USB audio observer and USB playback."),
        Option("DUALSENSE_TRACE", "Diagnostic trace", "1:On|0:Off", "Write controller activity summaries to the session log.")
    ]
    static let live = [
        Option("DUALSENSE_TOUCHPAD", "Touchpad", "0:Click|1:Map|2:Swipes|3:Both", "Swipes tap the D-pad. Map gestures require the map observer."),
        Option("DUALSENSE_LIGHT_MODE", "Light bar", "0:System|1:Game|2:Custom|3:Off|4:Blue|5:Red|6:Amber|7:White", "Game colors require game effects."),
        Option("DUALSENSE_AUDIO_MODE", "USB haptics", "0:Off|1:Trace only|2:USB playback", "One DualSense on USB or Bluetooth required. F10 shows actual availability and fallback."),
        Option("DUALSENSE_GAIN", "USB strength", steps, "Lower this for gentler vibration, also on Bluetooth. Zero also mutes the controller speaker.")
    ]
    static let speaker = [
        Option("DUALSENSE_CONTROLLER_SPEAKER", "Controller speaker", "1:On|0:Off", "Turn on to hear GPS and phone ringing from the pad on the next launch, over USB or Bluetooth."),
        Option("DUALSENSE_SCANNER", "Police scanner", "0:Off|1:Dispatch|2:Environmental radio|3:Automatic", "Dispatch plays when the game sends it. Automatic adds nearby radio during quiet periods. Off mutes only the scanner."),
        Option("DUALSENSE_SPEAKER_LEVEL", "Speaker volume", steps, "Zero mutes only the controller speaker.")
    ]
    static let all = route + vibration + driving + stops + observers + live + speaker
    static let byKey = Dictionary(uniqueKeysWithValues: all.map { ($0.id, $0) })
    // Presentation only. Collapsing Advanced must never change launch defaults or routing.
    static let basicKeys = Set(["", "_GRIP", "_NOTCH", "_CONTROLLER_SPEAKER", "_SPEAKER_LEVEL"].map { prefix + $0 })
    static let basics = all.filter { basicKeys.contains($0.id) }
    static let advanced: [(title: String, options: [Option], live: Bool)] = [
        ("Input and prompts", route, false),
        ("Vibration", vibration, true),
        ("Driving and game effects", driving, false),
        ("Resistance", stops, true),
        ("Gestures, USB and diagnostics", observers, false),
        ("Touchpad, light and USB", live, true),
        ("Radio", speaker, true)
    ].map { title, options, live in
        (title, options.filter { !basicKeys.contains($0.id) }, live)
    }
    static let keys = Set(byKey.keys).union([rgb])
    static let inherited = ProcessInfo.processInfo.environment
    static func valid(_ key: String, _ value: String) -> Bool {
        if key == rgb { return value.utf8.count == 6 && value.allSatisfy(\.isHexDigit) && value.allSatisfy(\.isASCII) }
        return byKey[key]?.choices.contains(where: { $0.0 == value }) == true
    }
}

extension Settings {
    var padBasics: [Option] {
        PadOptions.basics.filter {
            $0.id != "WINMAC_DUALSENSE_SPEAKER_LEVEL" || padActive($0.id)
        }
    }

    mutating func migratePad() {
        for key in Array(extra.keys) where PadOptions.keys.contains(key) || ["WINMAC_HOST_PADS", "WINMAC_ONE_PAD"].contains(key) {
            let old = extra.removeValue(forKey: key)
            if values[key] == nil { values[key] = old }
        }
        if let prompt = values["WINMAC_PROMPTS"] {
            let key = prompt.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let aliases = ["switch": "nintendo", "0": "keyboard", "ps4": "playstation", "ps5": "playstation"]
            values["WINMAC_PROMPTS"] = aliases[key] ?? key
        }
    }

    mutating func resetPad(to seed: Settings = Settings()) {
        extra["WINMAC_DUALSENSE_SWIPES"] = seed.extra["WINMAC_DUALSENSE_SWIPES"]
        for key in PadOptions.keys {
            extra[key] = nil
            values[key] = seed.values[key]
        }
    }

    func padValue(_ key: String, parent: [String: String] = PadOptions.inherited) -> String? {
        values[key] ?? extra[key] ?? parent[key]
    }

    // Only a direct selection in Basic enables the two launch options. Restoring
    // a profile or disabling either advanced option must never re-enable it.
    mutating func selectPad(_ key: String, _ value: String?) {
        values[key] = value
        if key == "WINMAC_DUALSENSE_CONTROLLER_SPEAKER", value == "1" {
            values["WINMAC_DUALSENSE_AUDIO"] = "1"
            values["WINMAC_DUALSENSE_SPEAKER"] = "1"
        }
    }

    func padDisabledReason(_ key: String, parent: [String: String] = PadOptions.inherited) -> String? {
        // A saved color can always be cleared. The speaker switch enables its
        // own audio prerequisites, so only the general feedback gates apply.
        if key == PadOptions.rgb && values[key] != nil { return nil }
        if key == "WINMAC_DUALSENSE_CONTROLLER_SPEAKER" {
            return padRequirement("WINMAC_DUALSENSE_AUDIO", parent: parent)
        }
        return padRequirement(key, parent: parent)
    }

    var speakerHint: String {
        let key = "WINMAC_DUALSENSE_CONTROLLER_SPEAKER"
        guard padValue(key) != "0" else { return "Speaker off. Navigation plays through your Mac." }
        guard padActive(key) else {
            if padValue(key) == "1" {
                return "Wired audio disabled. Enable USB audio observer and USB speaker trial in Advanced."
            }
            return PadOptions.byKey[key]!.hint
        }
        let mode = padValue("WINMAC_DUALSENSE_AUDIO_MODE") ?? padAudioDefault()
        if mode != "2" { return "Select USB playback under Advanced → USB haptics or in F10 to hear sound." }
        if padValue("WINMAC_DUALSENSE_GAIN") == "0" { return "Set USB strength above zero in Advanced or F10 to hear sound." }
        if padValue("WINMAC_DUALSENSE_SPEAKER_LEVEL") == "0" { return "Raise Speaker volume above zero to hear sound." }
        let tip = padValue("WINMAC_DUALSENSE_USB_VOLUME") == "1"
            ? "Temporary USB volume is on. Leave the headphone jack empty."
            : "If the controller volume is at minimum, see Advanced → Temporary USB volume."
        return "Check F10 → DualSense → Test speaker after launch. " + tip
    }

    func padActive(_ key: String, parent: [String: String] = PadOptions.inherited) -> Bool {
        padRequirement(key, parent: parent) == nil
    }

    // Keep launch eligibility and the instructions for unlocking a row together.
    private func padRequirement(_ key: String, parent: [String: String]) -> String? {
        let prefix = PadOptions.prefix
        func on(_ suffix: String) -> Bool { padValue(prefix + suffix, parent: parent) == "1" }
        if key == "WINMAC_PROMPTS" {
            if playstationLayout { return "The PlayStation layout always shows PlayStation prompts. Choose PC to change them." }
            return xboxLayout ? "In Controls, set Control layout to PC or Legacy to change button prompts." : nil
        }
        if key == prefix { return nil }
        if padValue("WINMAC_HOST_PADS", parent: parent) == "0" {
            return "In Controls, turn on Game controllers."
        }
        guard on("") else { return "Turn on Native input under Basic." }
        if key == prefix + "_FEEDBACK" { return nil }
        if padValue(prefix + "_FEEDBACK", parent: parent) == "0" {
            return "Turn on Native feedback under Advanced → Input and prompts."
        }
        switch key {
        case "WINMAC_DUALSENSE_EARLY_BRAKE", "WINMAC_DUALSENSE_ADAPTIVE", "WINMAC_DUALSENSE_BRAKE",
             "WINMAC_DUALSENSE_EFFECTS", "WINMAC_DUALSENSE_RESISTANCE", "WINMAC_DUALSENSE_SPEED_LIMITER":
            guard on("_NOTCH") else { return "Turn on Adaptive triggers for driving under Basic." }
            if key == prefix + "_EARLY_BRAKE" {
                if !on("_BRAKE") && !on("_EFFECTS") { return "Turn on Brake resistance and Game effects above." }
                if !on("_BRAKE") { return "Turn on Brake resistance above." }
                if !on("_EFFECTS") { return "Turn on Game effects above." }
            }
            if key == prefix + "_ADAPTIVE" && !on("_EFFECTS") {
                return "Turn on Game effects under Advanced → Driving and game effects."
            }
        case "WINMAC_DUALSENSE_USB_DETAIL", "WINMAC_DUALSENSE_USB_VOLUME", "WINMAC_DUALSENSE_SPEAKER":
            if !on("_AUDIO") { return "Turn on USB audio observer above." }
        case "WINMAC_DUALSENSE_AUDIO_MODE", "WINMAC_DUALSENSE_GAIN":
            if !on("_AUDIO") { return "Turn on USB audio observer under Advanced → Gestures, USB and diagnostics." }
        case "WINMAC_DUALSENSE_CONTROLLER_SPEAKER", "WINMAC_DUALSENSE_SCANNER",
             "WINMAC_DUALSENSE_SPEAKER_LEVEL":
            if !on("_AUDIO") || !on("_SPEAKER") {
                let master = padValue(prefix + "_CONTROLLER_SPEAKER", parent: parent)
                if master == "0" || (master == nil && !on("_SPEAKER")) {
                    return key == prefix + "_SCANNER"
                        ? "Turn on Controller speaker under Basic to use the police scanner."
                        : "Turn on Controller speaker under Basic."
                }
                if !on("_AUDIO") && !on("_SPEAKER") {
                    return "Turn on USB audio observer and USB speaker trial under Advanced → Gestures, USB and diagnostics."
                }
                let needed = on("_AUDIO") ? "USB speaker trial" : "USB audio observer"
                return "Turn on \(needed) under Advanced → Gestures, USB and diagnostics."
            }
        default: break
        }
        return nil
    }

    func padAudioDefault(parent: [String: String] = PadOptions.inherited) -> String {
        padValue("WINMAC_DUALSENSE_AUDIO", parent: parent) == "1" ? "2" : "0"
    }

    func padDefault(_ option: Option, parent: [String: String] = PadOptions.inherited) -> String {
        let effects = padValue("WINMAC_DUALSENSE_EFFECTS", parent: parent) == "1"
        func fallback() -> String {
            switch option.id {
            case "WINMAC_PROMPTS":
                let layout = padValue("WINMAC_KEYMAP", parent: parent)
                if layout == "xbox" { return "xbox" }
                if layout == "playstation" { return "playstation" }
                if padValue(PadOptions.prefix, parent: parent) == "1",
                   padValue("WINMAC_HOST_PADS", parent: parent) != "0" { return "auto" }
                return layout == "legacy" ? "xbox" : "keyboard"
            case "WINMAC_DUALSENSE_FEEDBACK": return "1"
            case "WINMAC_DUALSENSE_GRIP", "WINMAC_DUALSENSE_TRIGGER", "WINMAC_DUALSENSE_GAIN": return "10"
            case "WINMAC_DUALSENSE_RESISTANCE": return "20"
            case "WINMAC_DUALSENSE_ADAPTIVE": return effects ? "5" : "0"
            case "WINMAC_DUALSENSE_USB_DETAIL": return "2"
            case "WINMAC_DUALSENSE_CONTROLLER_SPEAKER", "WINMAC_DUALSENSE_SCANNER":
                return padValue("WINMAC_DUALSENSE_SPEAKER", parent: parent) == "1" ? "1" : "0"
            case "WINMAC_DUALSENSE_SPEAKER_LEVEL": return "3"
            case "WINMAC_DUALSENSE_AUDIO_MODE": return padAudioDefault(parent: parent)
            case "WINMAC_DUALSENSE_LIGHT_MODE":
                if padValue(PadOptions.rgb, parent: parent) != nil { return "2" }
                return effects ? "1" : "0"
            case "WINMAC_DUALSENSE_TOUCHPAD":
                let map = padValue("WINMAC_DUALSENSE_MAP", parent: parent) == "1"
                let swipe = padValue("WINMAC_DUALSENSE_SWIPES", parent: parent) == "1"
                return String((map ? 1 : 0) + (swipe ? 2 : 0))
            default: return "0"
            }
        }
        let key = parent[option.id] ?? fallback()
        guard let label = option.choices.first(where: { $0.0 == key })?.1 else { return "Default" }
        return parent[option.id] == nil ? "Default · \(label)" : "Inherited · \(label)"
    }

    var padProblem: String? {
        for (key, value) in values where PadOptions.keys.contains(key) && !PadOptions.valid(key, value) {
            return key == PadOptions.rgb ? "Enter six hexadecimal digits for the DualSense light bar." : "Invalid \(key). Choose a value or reset DualSense."
        }
        if padActive(PadOptions.rgb), padValue("WINMAC_DUALSENSE_LIGHT_MODE") == "2",
           !PadOptions.valid(PadOptions.rgb, padValue(PadOptions.rgb) ?? "") {
            return "Custom light needs a six-digit RGB color."
        }
        return nil
    }
}

struct Settings: Codable {
    var exe = ""
    var folder = ""
    var profile = ""
    var cacheDir = ""
    var keepLog = false
    var values: [String: String] = [:]
    var extra: [String: String] = [:]

    init(exe: String = "", folder: String = "", profile: String = "",
         cacheDir: String = "", keepLog: Bool = false,
         values: [String: String] = [:], extra: [String: String] = [:]) {
        self.exe = exe
        self.folder = folder
        self.profile = profile
        self.cacheDir = cacheDir
        self.keepLog = keepLog
        self.values = values
        self.extra = extra
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        exe = try c.decode(String.self, forKey: .exe)
        folder = try c.decode(String.self, forKey: .folder)
        profile = try c.decode(String.self, forKey: .profile)
        cacheDir = try c.decodeIfPresent(String.self, forKey: .cacheDir) ?? ""
        keepLog = try c.decode(Bool.self, forKey: .keepLog)
        values = try c.decode([String: String].self, forKey: .values)
        extra = try c.decode([String: String].self, forKey: .extra)
    }

    static func winePath(_ path: String) -> String {
        "Z:" + path.replacingOccurrences(of: "/", with: "\\")
    }

    static func macPath(_ value: String) -> String? {
        var raw = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if raw.count >= 3, raw.first == "Z" || raw.first == "z",
           raw[raw.index(after: raw.startIndex)] == ":" {
            raw = String(raw.dropFirst(2)).replacingOccurrences(of: "\\", with: "/")
        }
        guard raw.hasPrefix("/") else { return nil }
        return URL(fileURLWithPath: raw).standardizedFileURL.path
    }

    // The switch could previously be saved as a custom Advanced override.
    mutating func migrateAspectRatio() {
        let key = "WINMAC_METAL_ASPECT_16_9"
        if let old = extra.removeValue(forKey: key), values[key] == nil, old == "0" {
            values[key] = old
        }
    }

    // So could this one, and a custom value would win over the option's menu.
    mutating func migrateGameApp() {
        let key = "WINMAC_APP"
        if let old = extra.removeValue(forKey: key), values[key] == nil, ["0", "1"].contains(old) {
            values[key] = old
        }
    }

    /// The two switches of AMD Redstone, set by hand under All switches, become the options that decide them.
    mutating func migrateRedstone() {
        if extra.removeValue(forKey: "WINMAC_REDSTONE_FG") == "1" { values[generatedFrames.id] = "3" }
        if let old = extra.removeValue(forKey: redstoneNeural.id), old == "0" { values[redstoneNeural.id] = old }
    }

    // Shader cache paths could previously be saved as an All switches override.
    mutating func migrateCacheDirectory() {
        guard let old = extra["WINMAC_CACHE_DIR"] else { return }
        if !cacheDir.isEmpty || old.isEmpty {
            extra.removeValue(forKey: "WINMAC_CACHE_DIR")
        } else if let path = Self.macPath(old) {
            cacheDir = path
            extra.removeValue(forKey: "WINMAC_CACHE_DIR")
        }
    }

    // And the multiplier of frame generation, before it had a menu.
    mutating func migrateFrameFactor() {
        let key = "WINMAC_METALFX_FG_FACTOR"
        if let old = extra.removeValue(forKey: key), values[key] == nil, ["2", "3", "4"].contains(old) {
            values[key] = old
        }
    }

    static func validCustomKey(_ name: String) -> Bool {
        name.hasPrefix("WINMAC_") && name.utf8.count > 7 && name.utf8.dropFirst(7).allSatisfy {
            (65...90).contains($0) || (48...57).contains($0) || $0 == 95
        }
    }

    func supportsOutput(_ size: String) -> Bool {
        ["series-x", "ps5-pro"].contains(values["WINMAC_CONSOLE"] ?? "") || !["2560x1440", "3440x1440", "3456x2160", "3840x2160"].contains(size)
    }

    var hardwareRays: Bool { values["RAYS"] == "1" }

    /// The Upscaler menu says what will run: without the optional FSR 4 component, MetalFX temporal upscales
    /// whatever FSR 4 choice is saved, so the default is named for it and the FSR 4 choices cannot be picked.
    func upscalerDefault(fsrInstalled: Bool) -> String {
        fsrInstalled ? upscaler.defaultLabel : "MetalFX temporal (default)"
    }

    func upscalerLabel(_ value: String, _ label: String, fsrInstalled: Bool, reducedGrid: Bool = true) -> String {
        guard value.hasPrefix("fsr4-") else { return label }
        if fsrInstalled && !reducedGrid && Self.needsReducedGrid(value) { return label + " (reinstall FSR 4)" }
        return fsrInstalled ? label : label + " (not installed)"
    }

    /// The reduced-grid choices came with the port's v4.7 release: an install of v3.2 from before keeps its own
    /// modes, and lists these as needing the FSR 4 step on the Setup page run again.
    static func needsReducedGrid(_ value: String) -> Bool { value.hasPrefix("fsr4-") && value.hasSuffix("-rg") }

    static func fsrReducedGrid(root: URL, runtime: URL? = nil) -> Bool {
        FileManager.default.fileExists(atPath: (runtime ?? fsrRuntime(root: root))
            .appendingPathComponent("src/fsr41x/fsr41x_reduced_grid.h").path)
    }

    func upscalerHint(fsrInstalled: Bool, fsrCost: String? = nil) -> String {
        let saved = values[upscaler.id]?.hasPrefix("fsr4-") == true
        if fsrInstalled { return upscaler.hint + (Self.fsrNative ? "" : fsrCost ?? Self.fsrSlowerHint) }
        return (saved ? "FSR 4 is not installed, so MetalFX temporal upscales instead of this choice. " : "MetalFX temporal upscales. ")
            + "To use FSR 4, which keeps thin details steady in motion, install it on Setup → FSR 4 upscaler."
    }

    /// Said on M1 to M4, where FSR 4 is the default as on M5 and costs more.
    static let fsrSlowerHint = " On M1 to M4 FSR 4 costs more GPU time than on M5: choose MetalFX temporal if the frame rate matters more."

    /// The same with this Mac's own numbers, where the FSR 4 install measured them (tools/macos/fsr4/tune.sh writes the
    /// file beside the bridge). Nil without them, or if they are from another chip.
    static func fsrCost(root: URL, chip: String? = nil) -> String? {
        var size = 0
        sysctlbyname("machdep.cpu.brand_string", nil, &size, nil, 0)
        var name = [CChar](repeating: 0, count: size + 1)
        sysctlbyname("machdep.cpu.brand_string", &name, &size, nil, 0)
        guard let data = try? Data(contentsOf: root.appendingPathComponent("target/metal-fsr4/fsr4-ways.json")),
              let result = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              result["chip"] as? String == chip ?? String(cString: name),
              let times = result["metalfx"] as? [String: Any],
              let fsr = times["fsr4_ms"] as? Double, let metalfx = times["metalfx_ms"] as? Double, fsr > metalfx else { return nil }
        return String(format: " Measured on this Mac from 1280 × 720 to 1920 × 1080: FSR 4 Lite takes %.1f ms of GPU time a frame, MetalFX temporal %.1f ms. Choose MetalFX temporal if the frame rate matters more.",
                      locale: Locale(identifier: "en_US_POSIX"), fsr, metalfx)
    }

    /// Native ARM64 Wine requires macOS 27 (for Apple's cross-architecture-support entitlement).
    /// A variable so that the launcher test covers both cases on any Mac.
    static var arm64Supported = ProcessInfo.processInfo.isOperatingSystemAtLeast(
        .init(majorVersion: 27, minorVersion: 0, patchVersion: 0))

    /// The Wine that runs the game when nobody chose: Native ARM64 where it is installed, nil for Rosetta 2. The session looks
    /// for it (`defaultRuntime`) at the start and after every setup.
    static var runtimeDefault: String?

    /// What is installed in `root`, with Apple's translator before FEX. A bridge that a new version of WinMac made out of date
    /// changes nothing here: Setup says so then, and nobody lands in the other Wine without a word.
    static func defaultRuntime(root: URL, cache: URL = arm64Cache, msc: URL = arm64MscLib) -> String? {
        guard arm64Here(root: root, cache: cache, msc: msc) else { return nil }
        return arm64CrossArchInstalled(root: root, cache: cache) ? "arm64-crossarch" : "arm64-fex"
    }

    /// The choice, or the default. A switch set by hand under All switches comes before the default, not before a choice.
    var runtime: String {
        guard Self.arm64Supported else { return "rosetta" }
        return values[wineRuntime.id] ?? (extra["WINMAC_WINE_ARM64"] == nil ? Self.runtimeDefault : nil) ?? "rosetta"
    }

    var wineArm64: Bool { runtime.hasPrefix("arm64-") }

    var arm64Translator: String? {
        switch runtime {
        case "arm64-crossarch": return "crossarch"
        case "arm64-fex": return "fex"
        default: return nil
        }
    }

    func runtimeLabel(_ value: String, _ label: String, arm64Installed: Bool, crossArch: Bool) -> String {
        // Short enough for its menu: which translator the default has is said beside it.
        if value == Self.runtimeDefault ?? "rosetta" { return (value == "rosetta" ? label : "Native ARM64") + " (default)" }
        switch value {
        case "arm64-crossarch": return (arm64Installed && crossArch) ? label : label + " (not installed)"
        case "arm64-fex": return arm64Installed ? label : label + " (not installed)"
        default: return label
        }
    }

    /// Under the runtime's picker, for a Wine that `arm64WineOutdated` finds; the Setup page has its own line.
    static let arm64OutdatedHint = "Your Native ARM64 Wine is out of date, and its sound can start to stutter while you play. Update it on Setup → Native ARM64 Wine."

    func runtimeHint(arm64Installed: Bool, crossArch: Bool, outdated: Bool = false) -> String {
        if arm64Installed && outdated { return Self.arm64OutdatedHint }
        if arm64Installed && crossArch {
            return "Native ARM64 is installed with Apple CrossArchitecture.framework and FEX-darwin, and is the default. Rosetta 2 can be chosen here at any time: saves and settings are the same."
        }
        if arm64Installed {
            return "Native ARM64 is installed with FEX-darwin, and is the default. Rosetta 2 can be chosen here at any time: saves and settings are the same. To enable CrossArchitecture, add GPTK 4.0 beta 4+ or CrossOver Preview on Setup → Native ARM64 Wine."
        }
        return "Rosetta 2 runs the game until Native ARM64 Wine is installed on Setup → Native ARM64 Wine (macOS 27+). From then on that is the default."
    }

    /// Whether the GPU runs FSR 4 on the port's tensor kernels (Apple GPU family 10, M5). M1 to M4 run its slower
    /// simdgroup kernels: FSR 4 Lite is the default there too once installed, and the launcher says that it costs
    /// more GPU time. A variable so that the launcher test covers both cases on any Mac.
    static var fsrNative = MTLCreateSystemDefaultDevice().map { device in
        MTLGPUFamily(rawValue: 1010).map(device.supportsFamily) ?? false
    } ?? false

    /// Whether the PS5 Pro look is offered: Macs with 24 GB of memory or more. A variable so that the launcher test covers
    /// both cases on any Mac.
    static var proLook = ProcessInfo.processInfo.physicalMemory >> 30 >= 24

    /// The Console profile choices listed.
    var consoleChoices: [(String, String)] {
        quick[0].choices.filter { $0.0 != "ps5-pro" || Self.proLook }
    }

    /// Under the Console profile's picker.
    var consoleHint: String {
        guard Self.proLook else { return quick[0].hint }
        return quick[0].hint + " PS5 Pro look is Series X with the game's own picture settings turned up: more distant objects, sharper shadows and, with ray tracing on, full detail reflections. It makes the game prettier, not faster, and needs the most memory. Any other choice puts it all back."
    }

    /// The Upscaler choices listed: the default is FSR 4 Lite already.
    var upscalerChoices: [(String, String)] {
        upscaler.choices.filter { $0.0 != "fsr4-lite" }
    }

    /// The FSR 4 model asked for (a `WINMAC_FSR4_MODE`), or nil for another upscaler. Unset is FSR 4 Lite.
    var fsrMode: String? {
        let choice = values[upscaler.id] ?? "fsr4-lite"
        return choice.hasPrefix("fsr4-") ? String(choice.dropFirst(5)) : nil
    }

    var lightingHint: String {
        switch values["RAYS"] {
        case "0": "Usually fastest overall. Even fill lighting without ray tracing."
        case "1": "Usually the fastest ray tracing on supported Macs. Uses Metal ray queries."
        case "compute": "Slower ray tracing without hardware ray queries. Try 1280 × 720 for better performance."
        case "hybrid": "Experimental. Needs your own shader folder (custom variable WINMAC_SHADERS_DIR); without one it runs as Hardware rays."
        default: "Normally uses fill lighting. Choose No rays for speed or Hardware rays for fast ray tracing."
        }
    }

    // Let rays.sh discover the full pack even when a saved override or a parent
    // shell specifies a partial list, an external folder or disabled tracing.
    var ignoredOverrides: [String] {
        hardwareRays ? ["WINMAC_SHADER_REPLACE", "WINMAC_SHADER_REPLACE_DIR", "WINMAC_METAL_RT",
                        "WINMAC_RAY_SKIP", "WINMAC_AMBIENT", "WINMAC_ALPHA_LIGHT"] : []
    }

    /// MetalFX frame generation needs macOS 26. A variable so that the launcher test covers both cases on any Mac.
    static var frameGeneration = ProcessInfo.processInfo.isOperatingSystemAtLeast(
        .init(majorVersion: 26, minorVersion: 0, patchVersion: 0))

    var xboxLayout: Bool { values["WINMAC_KEYMAP"] == "xbox" }
    /// The PC keyboard layout with the title's prompts fixed to PlayStation symbols (the runtime's
    /// WINMAC_PROMPTS=playstation hook). The runtime itself only knows pc, xbox and legacy.
    var playstationLayout: Bool { values["WINMAC_KEYMAP"] == "playstation" }

    var active: [Option] {
        var options = commonOptions
        if xboxLayout {
            options.removeAll { ["WINMAC_PROMPTS", "WINMAC_ONE_PAD"].contains($0.id) }
        }
        if playstationLayout { options.removeAll { $0.id == "WINMAC_PROMPTS" } }
        switch values["RAYS"] {
        case "compute": options += compute
        case "hybrid": options += hybrid
        default: break
        }
        if !Self.arm64Supported { options.removeAll { $0.id == wineRuntime.id } }
        if !Self.frameGeneration
            || (fsrMode == nil && values[upscaler.id] ?? "temporal" != "temporal") {
            options.removeAll { $0.id.hasPrefix("WINMAC_METALFX_FG") }
        }
        if values["WINMAC_METALFX_FG"] == "0" { options.removeAll { $0.id == "WINMAC_METALFX_FG_CLEAN" } }
        // The multiplier is MetalFX's: AMD Redstone has its own. The rate is for both.
        if values[generatedFrames.id] == "3" { options.removeAll { $0.id == "WINMAC_METALFX_FG_FACTOR" } }
        if values[generatedFrames.id] == "0" { options.removeAll { ["WINMAC_METALFX_FG_FACTOR", "WINMAC_METALFX_FG_TARGET"].contains($0.id) } }
        // Left to F10, AMD Redstone may still be chosen in the game, and the launch script allows the Neural Engine then too.
        if !options.contains(where: { $0.id == generatedFrames.id }) || !["3", nil].contains(values[generatedFrames.id]) || !neuralPossible {
            options.removeAll { $0.id == redstoneNeural.id }
        }
        if !options.contains(where: { $0.id == generatedFrames.id }) || !["3", nil].contains(values[generatedFrames.id]) {
            options.removeAll { $0.id == redstonePictures.id }
        }
        return options
    }

    /// Switches that the game takes as on whenever they are there, 0 included. Off means leaving them out.
    static let onWhenSet: Set<String> = ["WINMAC_METAL_CPU_TIMES", "WINMAC_METAL_NO_CACHE", "WINMAC_METAL_ZERO_SCAN"]

    /// Why an option of `allOptions` is not used now, or nil while it is. Said beside its dimmed menu.
    func inactiveReason(_ id: String) -> String? {
        guard !active.contains(where: { $0.id == id }) else { return nil }
        func name(_ key: String) -> String { allOptions.first { $0.id == key }?.name ?? key }
        if id == wineRuntime.id { return "Needs macOS 27 or later." }
        if id.hasPrefix("WINMAC_METALFX_FG") {
            if !Self.frameGeneration { return "Needs macOS 26 or later." }
            if fsrMode == nil && values[upscaler.id] ?? "temporal" != "temporal" {
                return "Needs FSR 4 or MetalFX temporal. Change \(upscaler.name) first."
            }
            return "Turn on \(name("WINMAC_METALFX_FG")) first."
        }
        if id == redstonePictures.id { return "Set \(generatedFrames.name) to AMD Redstone first." }
        if id == redstoneNeural.id {
            if !["3", nil].contains(values[generatedFrames.id]) || !active.contains(where: { $0.id == generatedFrames.id }) {
                return "Set \(generatedFrames.name) to AMD Redstone first."
            }
            return Self.neuralEngine ? "Needs Native ARM64 Wine. Change \(wineRuntime.name) first." : "Needs an M3 or newer."
        }
        if xboxLayout && ["WINMAC_PROMPTS", "WINMAC_ONE_PAD"].contains(id) { return "The Xbox control layout decides this one." }
        if compute.contains(where: { $0.id == id }) { return "Set \(name("RAYS")) to Compute rays first." }
        if hybrid.contains(where: { $0.id == id }) { return "Set \(name("RAYS")) to Hybrid first." }
        return "Not used with your other settings."
    }

    /// The option that decides a switch in place of a value set by hand under All switches, or nil when that value
    /// reaches the game. `environment` below leaves out or replaces exactly these.
    func decider(_ key: String) -> Option? {
        if ignoredOverrides.contains(key) { return allOptions.first { $0.id == "RAYS" } }
        if fsrMode != nil && ["WINMAC_FSR4", "WINMAC_FSR4_MODE"].contains(key) { return upscaler }
        if key == "WINMAC_REDSTONE_FG" { return generatedFrames }
        if (arm64Translator != nil || values[wineRuntime.id] != nil) && ["WINMAC_WINE_ARM64", "WINMAC_ARM64_TRANSLATOR"].contains(key) { return wineRuntime }
        return nil
    }

    var environment: [String: String] {
        let keys = Set(active.map(\.id))
        var result = values.filter { key, value in
            keys.contains(key) || (PadOptions.keys.contains(key) && PadOptions.valid(key, value) && padActive(key))
        }
        result.removeValue(forKey: wineRuntime.id)
        if !profile.isEmpty { result["WINMAC_TITLE_PROFILE"] = profile }
        if !folder.isEmpty { result["WINMAC_GAME_DIR"] = Self.winePath(folder) }
        if keepLog { result["WINMAC_METAL_HITCH_MS"] = "100" }
        for (key, value) in extra where key == "WINEMSYNC" || Self.validCustomKey(key) {
            if !PadOptions.keys.contains(key) { result[key] = value }
        }
        if !cacheDir.isEmpty { result["WINMAC_CACHE_DIR"] = Self.winePath(cacheDir) }
        for key in Self.onWhenSet where result[key] == "0" { result.removeValue(forKey: key) }
        if values[wineRuntime.id] == "rosetta" { for key in ["WINMAC_WINE_ARM64", "WINMAC_ARM64_TRANSLATOR"] { result.removeValue(forKey: key) } }
        if let translator = arm64Translator {
            result["WINMAC_WINE_ARM64"] = "1"
            result["WINMAC_ARM64_TRANSLATOR"] = translator
        } else if padActive("WINMAC_DUALSENSE_SPEAKER"), padValue("WINMAC_DUALSENSE_SPEAKER") == "1" {
            result["BRIDGE_DIR"] = "metal-speaker-trial"
        }
        // FSR 4 takes MetalFX temporal's place on the same inputs, and frame generation works from them as before.
        if let mode = fsrMode {
            result[upscaler.id] = "temporal"
            result["WINMAC_FSR4"] = "412"
            result["WINMAC_FSR4_MODE"] = mode
        }
        // AMD Redstone takes MetalFX's place in frame generation, and MetalFX steps in where it cannot.
        result.removeValue(forKey: "WINMAC_REDSTONE_FG")
        if result[generatedFrames.id] == "3" {
            result[generatedFrames.id] = "1"
            result["WINMAC_REDSTONE_FG"] = "1"
        }
        // A look saved on a bigger Mac runs as plain Series X where it isn't offered.
        if result["WINMAC_CONSOLE"] == "ps5-pro" {
            result["WINMAC_CONSOLE"] = "series-x"
            if Self.proLook && result["WINMAC_PRO_LOOK"] == nil { result["WINMAC_PRO_LOOK"] = "1" }
        }
        if xboxLayout {
            result["WINMAC_PROMPTS"] = "xbox"
            result["WINMAC_ONE_PAD"] = "0"
        }
        if playstationLayout {
            result["WINMAC_KEYMAP"] = "pc"
            result["WINMAC_PROMPTS"] = "playstation"
        }
        result["WINMAC_GPU"] = "metal"
        if hardwareRays {
            result["RAYS_PLUS"] = "1"
            for key in ignoredOverrides { result.removeValue(forKey: key) }
        }
        // Hybrid needs a shader folder of the player's own. Without one the game would not start, so a saved
        // Hybrid choice runs as hardware rays.
        if values["RAYS"] == "hybrid", (result["WINMAC_SHADERS_DIR"] ?? "").isEmpty,
           (result["WINMAC_SHADER_REPLACE_DIR"] ?? "").isEmpty {
            result["RAYS"] = "1"
            result.removeValue(forKey: "RAYS_PLUS")
        }
        return result
    }

    var arguments: [String] { ["tools/macos/repro-native.sh", exe] }

    var command: String {
        func quote(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }
        let unset = ignoredOverrides.isEmpty ? [] : ["env"] + ignoredOverrides.flatMap { ["-u", $0] }
        return (unset + environment.sorted { $0.key < $1.key }.map { $0.key + "=" + quote($0.value) }
            + arguments.map(quote)).joined(separator: " ")
    }

    static func isInsideRepo(_ path: String, root: URL) -> Bool {
        let fm = FileManager.default
        let base = root.resolvingSymlinksInPath().path.lowercased()
        let resolvedURL = URL(fileURLWithPath: path).resolvingSymlinksInPath()
        let resolved = resolvedURL.path.lowercased()
        if resolved == base || resolved.hasPrefix(base + "/") { return true }
        var cursor = resolvedURL
        while true {
            if fm.fileExists(atPath: cursor.appendingPathComponent(".winmac-root").path) { return true }
            // Ask for the root itself: on macOS 15 the step above "/" is "/..", then "/../..", without an end.
            if cursor.path == "/" { break }
            cursor = cursor.deletingLastPathComponent()
        }
        return false
    }

    private static func isCaseSensitive(_ url: URL) -> Bool {
        var cur = url.standardizedFileURL
        while !FileManager.default.fileExists(atPath: cur.path) {
            let parent = cur.deletingLastPathComponent()
            if parent.path == cur.path { break }
            cur = parent
        }
        return (try? cur.resolvingSymlinksInPath().resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey]))?
            .volumeSupportsCaseSensitiveNames ?? false
    }

    static func pathsOverlap(_ first: String, _ second: String, caseSensitive: Bool? = nil) -> Bool {
        let aURL = URL(fileURLWithPath: first).resolvingSymlinksInPath()
        let bURL = URL(fileURLWithPath: second).resolvingSymlinksInPath()
        let sensitive = caseSensitive ?? (isCaseSensitive(aURL) && isCaseSensitive(bURL))
        let a = sensitive ? aURL.path : aURL.path.lowercased()
        let b = sensitive ? bURL.path : bURL.path.lowercased()
        let aPrefix = a == "/" ? "/" : a + "/"
        let bPrefix = b == "/" ? "/" : b + "/"
        return a == b || a.hasPrefix(bPrefix) || b.hasPrefix(aPrefix)
    }

    func cacheProblem(root: URL, savesFolder: URL? = nil) -> String? {
        if let issue = Self.directoryProblem(cacheDir, root: root, savesFolder: savesFolder) { return issue }
        if cacheDir.isEmpty, let legacy = extra["WINMAC_CACHE_DIR"], !legacy.isEmpty {
            return "Saved WINMAC_CACHE_DIR override (\(legacy)) could not be mapped to a Mac folder. "
                + "Choose a Mac folder in Setup → Shader cache, or click Use default to clear it."
        }
        return nil
    }

    static func directoryProblem(_ path: String, root: URL, savesFolder: URL? = nil) -> String? {
        guard !path.isEmpty else { return nil }
        let fm = FileManager.default
        if isInsideRepo(path, root: root) {
            return "Keep game files, profiles, saves and caches outside the WinMac folder."
        }
        if let savesFolder, pathsOverlap(path, savesFolder.path) {
            return "Choose a cache folder separate from your saves folder."
        }
        var dir: ObjCBool = false
        if !fm.fileExists(atPath: path, isDirectory: &dir) || !fm.isReadableFile(atPath: path) || !dir.boolValue {
            return "Choose a readable folder for \(path)."
        }
        if !fm.isWritableFile(atPath: path) {
            return "Choose a writable folder for \(path)."
        }
        return nil
    }

    func problem(root: URL, savesFolder: URL? = nil) -> String? {
        if let padProblem { return padProblem }
        let fm = FileManager.default
        for (file, mustBeDir) in [(exe, false), (folder, true), (profile, false)] where !file.isEmpty {
            if Self.isInsideRepo(file, root: root) {
                return "Keep game files, profiles, saves and caches outside the WinMac folder."
            }
            var dir: ObjCBool = false
            if !fm.fileExists(atPath: file, isDirectory: &dir) || !fm.isReadableFile(atPath: file) || dir.boolValue != mustBeDir {
                return "Choose a readable path for \(file)."
            }
        }
        if let issue = cacheProblem(root: root, savesFolder: savesFolder) { return issue }
        if environment["BRIDGE_DIR"] == "metal-speaker-trial" {
            for file in ["x86_64-unix/winmac_metal.so", "x86_64-windows/winmac_metal.dll"] {
                if !fm.isReadableFile(atPath: root.appendingPathComponent("target/metal-speaker-trial/" + file).path) {
                    return "Wired speaker support is missing. Run setup from the Setup page or turn off USB speaker trial in Controls → DualSense → Advanced."
                }
            }
        }
        if !fm.isExecutableFile(atPath: root.appendingPathComponent(arguments[0]).path) {
            return "Keep WinMac.app in the main WinMac folder next to setup.sh."
        }
        if exe.isEmpty || !exe.lowercased().hasSuffix(".exe") { return "Choose your game’s .exe file." }
        if folder.isEmpty { return "Choose your game folder." }
        return executableProblem()
    }

    /// Quick header check before launch. The loader still validates the PE image.
    private func executableProblem() -> String? {
        let choose = "Choose the 64-bit x86 (AMD64 PE32+) .exe from your game dump."
        let malformed = "The selected .exe has a missing or damaged PE header. " + choose
        let unreadable = "Could not read the selected .exe. Check its permissions or choose another file."

        // Nonblocking open avoids waiting on a FIFO. Inspect the opened file so symlinks still work.
        let fd = open(exe, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return unreadable }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? file.close() }
        var info = stat()
        guard fstat(fd, &info) == 0 else { return unreadable }
        guard (info.st_mode & S_IFMT) == S_IFREG else {
            return "Choose a regular file for the game .exe."
        }

        let dosSize = 64
        let coffEnd = 24  // PE signature (4 bytes) and COFF header (20 bytes).
        let prefixSize = coffEnd + 2  // Include the optional header magic.
        func word(_ bytes: Data, at offset: Int) -> UInt16 {
            UInt16(bytes[offset]) | (UInt16(bytes[offset + 1]) << 8)
        }

        do {
            guard let dos = try file.read(upToCount: dosSize), dos.count == dosSize,
                  word(dos, at: 0) == 0x5a4d else { return malformed }
            // e_lfanew is a signed 32-bit offset. Widen before doing any offset arithmetic.
            let peOffset = Int64(word(dos, at: 0x3c)) | (Int64(word(dos, at: 0x3e)) << 16)
            guard peOffset >= Int64(dosSize), peOffset <= Int64(Int32.max),
                  peOffset + Int64(prefixSize) <= info.st_size else { return malformed }
            try file.seek(toOffset: UInt64(peOffset))
            guard let pe = try file.read(upToCount: prefixSize), pe.count == prefixSize,
                  pe.prefix(4).elementsEqual([0x50, 0x45, 0, 0]) else { return malformed }

            let optionalSize = Int64(word(pe, at: 20))
            guard optionalSize >= 2, peOffset + Int64(coffEnd) + optionalSize <= info.st_size else {
                return malformed
            }
            let magic = word(pe, at: coffEnd)
            if magic == 0x010b { return "This game .exe is 32-bit (PE32). " + choose }
            // The fixed PE32+ optional header is 112 bytes, before any data-directory entries.
            guard magic == 0x020b, optionalSize >= 112 else { return malformed }

            let machine = word(pe, at: 4)
            if machine == 0xaa64 { return "This game .exe uses ARM64. " + choose }
            guard machine == 0x8664 else {
                return String(format: "This game .exe uses an unsupported CPU architecture (0x%04X). ", machine) + choose
            }
            return nil
        } catch {
            return unreadable
        }
    }

    func process(root: URL, prepareRecent: Bool = false, prewarmMode: String? = nil) -> Process {
        let p = Process()
        p.currentDirectoryURL = root
        p.executableURL = root.appendingPathComponent(arguments[0])
        p.arguments = Array(arguments.dropFirst())
        var base = Self.baseEnvironment
        for key in ignoredOverrides { base.removeValue(forKey: key) }
        var launch = base.merging(environment) { _, new in new }
        if let mode = prewarmMode {
            launch["WINMAC_PREWARM"] = mode
        } else if prepareRecent {
            launch["WINMAC_PREWARM"] = "recent"
        }
        p.environment = launch
        return p
    }

    static var baseEnvironment: [String: String] {
        var env = ProcessInfo.processInfo.environment
        env.removeValue(forKey: "WM_LAUNCHER_PRESET")
        env["PATH"] = "/opt/homebrew/bin:/usr/local/bin:\(NSHomeDirectory())/.cargo/bin:" + (env["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin")
        return env
    }

    /// Where tools/macos/fsr4/install.sh downloads the FSR 4 runtime: WinMac's own folder, since the port's own
    /// app keeps another version in `fsr4-native-macos` beside it.
    static let fsrDownload = URL(fileURLWithPath: NSHomeDirectory())
        .appendingPathComponent("Library/Application Support/WinMac/fsr4-native-macos-v4.7")

    /// The runtime folder the FSR 4 bridge was built against: install.sh notes it beside the bridge. An install
    /// from before that used the port's folder.
    static func fsrRuntime(root: URL) -> URL {
        let noted = (try? String(contentsOf: root.appendingPathComponent("target/metal-fsr4/fsr4-root"), encoding: .utf8))?
            .split(separator: "\n").first.map(String.init) ?? ""
        return noted.hasPrefix("/") ? URL(fileURLWithPath: noted)
            : URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support/fsr4-native-macos")
    }

    /// Whether the optional FSR 4 upscaler is ready: its bridge in the checkout and its runtime folder.
    static func fsrInstalled(root: URL, runtime: URL? = nil, arm64: Bool = false) -> Bool {
        let fm = FileManager.default
        let runtime = runtime ?? fsrRuntime(root: root)
        let dir = arm64 ? "target/metal-arm64-fsr4" : "target/metal-fsr4"
        let win = arm64 ? "aarch64-windows" : "x86_64-windows"
        let unix = arm64 ? "aarch64-unix" : "x86_64-unix"
        // A bridge older than its sources is refused by repro-native.sh, so it does not count as installed.
        func modified(_ url: URL) -> Date? { (try? fm.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date }
        guard let dll = modified(root.appendingPathComponent("\(dir)/\(win)/winmac_metal.dll")),
              let so = modified(root.appendingPathComponent("\(dir)/\(unix)/winmac_metal.so")),
              fm.fileExists(atPath: runtime.appendingPathComponent("build/fsr412_native_1080").path) else { return false }
        let built = min(dll, so)
        for source in ["tools/macos/metal-bridge.sh", "tools/macos/fsr4/build.sh",
                       "tools/macos/fsr4/simd_kernels.py", "tools/macos/fsr4/ways.py", "tools/macos/fsr4/ways_text.py",
                       "tools/macos/fsr4/net.py", "tools/macos/fsr4/net_text.py", "tools/macos/fsr4/inline_steps.py",
                       "tools/metal/fsr4/simd_kernels.metal",
                       "tools/metal/fsr4/simd_epilogue.h", "tools/metal/fg-projection/projected.h"] {
            if let changed = modified(root.appendingPathComponent(source)), changed > built { return false }
        }
        for folder in ["bridge", "frame-replay"] {
            let dir = root.appendingPathComponent("tools/metal/" + folder)
            for file in (try? fm.contentsOfDirectory(atPath: dir.path)) ?? [] {
                let input = folder == "bridge"
                    ? file.hasSuffix(".h") || file == "msc-worker.c" || (file.hasPrefix("dualsense") && file.hasSuffix(".m"))
                    : file.hasSuffix("capture.h")
                if input, let changed = modified(dir.appendingPathComponent(file)), changed > built { return false }
            }
        }
        return true
    }

    /// The optional FSR 4 install (Setup page): downloads the port's release, compiles its graphs, builds its bridge.
    static func fsrProcess(root: URL) -> Process {
        let p = Process()
        p.currentDirectoryURL = root
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = [root.appendingPathComponent("tools/macos/fsr4/install.sh").path]
        var env = baseEnvironment
        env.removeValue(forKey: "WINMAC_FSR4_ROOT")
        p.environment = env
        return p
    }

    // MARK: AMD Redstone

    /// The optional part, as `tools/macos/redstone/install.sh --check` sees it.
    enum Redstone: Equatable {
        case missing, ready
        /// Made by another version of WinMac.
        case outdated
        /// Files are missing or changed, or it was not tested on this Mac.
        case broken
    }
    /// Its networks on the Neural Engine, for one output size (`--neural-ready`).
    enum RedstoneNeural: Equatable { case missing, ready, failed }

    /// The Neural Engine takes the networks from Apple family 9 (M3) on. A variable so that the launcher test covers both
    /// cases on any Mac.
    static var neuralEngine = MTLCreateSystemDefaultDevice()?.supportsFamily(.apple9) ?? false

    /// macOS gives the Neural Engine to no program under Rosetta.
    var neuralPossible: Bool { Self.neuralEngine && wineArm64 }

    /// Whether AMD Redstone makes the frames when nobody chose: where the Neural Engine can do its work. The launch script
    /// (play-main-mac.sh) decides the same way and asks for the files too; without them MetalFX makes the frames.
    var redstoneByDefault: Bool { neuralSize != nil && values[redstoneNeural.id] != "0" }

    /// The output sizes AMD Redstone makes frames for (tools/macos/redstone/layout.py).
    static let redstoneSizes: Set = ["1920x1080", "2560x1440", "3840x2160", "1920x1200", "2560x1600", "3456x2160", "2560x1080",
                                     "3440x1440", "3840x1600", "2304x1440", "1728x1080", "1664x936", "1280x720"]
    var outputSize: String { values["WINMAC_OUTPUT"] ?? "1920x1080" }
    /// The size to prepare the Neural Engine for, or nil where it would not be used.
    var neuralSize: String? { neuralPossible && Self.redstoneSizes.contains(outputSize) ? outputSize : nil }

    var redstoneSizeNote: String? {
        Self.redstoneSizes.contains(outputSize) ? nil : "At \(Self.sizeWords(outputSize)) MetalFX makes the frames, as AMD Redstone does not have this size."
    }

    static func sizeWords(_ size: String) -> String { size.replacingOccurrences(of: "x", with: " × ") }

    /// Where AMD Redstone's files are: the folder the launch script and install.sh use.
    var redstoneFolder: URL {
        let named = extra["WINMAC_REDSTONE_ROOT"] ?? ProcessInfo.processInfo.environment["WINMAC_REDSTONE_ROOT"] ?? ""
        return named.hasPrefix("/") ? URL(fileURLWithPath: named)
            : URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support/WinMac/redstone")
    }

    func frameGenerationLabel(_ value: String, _ label: String, redstone: Redstone) -> String {
        switch value {
        case "1" where !redstoneByDefault: label + " (default)"
        case "3" where redstoneByDefault && redstone == .ready: label + " (default)"
        case "3" where redstone == .missing: label + " (not installed)"
        case "3" where redstone == .outdated: label + " (update it)"
        case "3" where redstone == .broken: label + " (repair it)"
        default: label
        }
    }

    /// What stands between the choice of AMD Redstone and its frames, and the button that leads to it. Nil when nothing does.
    static func redstoneNote(_ state: Redstone) -> (text: String, button: String)? {
        switch state {
        case .ready: nil
        case .missing: ("AMD Redstone is not installed, so MetalFX makes the frames.", "Install…")
        case .outdated: ("AMD Redstone was prepared by another version of WinMac. Update it.", "Update…")
        case .broken: ("AMD Redstone is not ready on this Mac. MetalFX makes the frames where it cannot.", "Repair…")
        }
    }

    /// The same where nobody chose it: as the default it needs its networks for the Neural Engine at this output size.
    func defaultNote(_ state: Redstone, neural: RedstoneNeural?) -> (text: String, button: String)? {
        if let note = Self.redstoneNote(state) { return note }
        switch neural {
        case .missing: return ("AMD Redstone is not prepared for \(Self.sizeWords(outputSize)) yet, so MetalFX makes the frames.", "Prepare…")
        case .failed: return ("The Neural Engine did not pass its test at \(Self.sizeWords(outputSize)), so MetalFX makes the frames.", "Details…")
        case .ready, nil: return nil
        }
    }

    /// `chosen`: AMD Redstone is what the game will be asked for, by the launcher or by F10.
    func frameGenerationHint(redstone: Redstone, chosen: Bool) -> String {
        if chosen, let note = Self.redstoneNote(redstone) { return note.text + " " + generatedFrames.hint }
        if chosen, let note = redstoneSizeNote { return note + " " + generatedFrames.hint }
        return generatedFrames.hint + (redstone == .missing ? " To use AMD Redstone, install it on Setup → AMD Redstone." : "")
    }

    func neuralHint(_ state: RedstoneNeural?) -> String {
        guard let size = neuralSize else { return redstoneNeural.hint }
        switch state {
        case .missing: return "Not prepared for \(Self.sizeWords(size)) yet: Setup → AMD Redstone → Prepare. " + redstoneNeural.hint
        case .failed: return "It did not pass its test here at \(Self.sizeWords(size)), so the graphics chip does all of it. " + redstoneNeural.hint
        case .ready, nil: return redstoneNeural.hint
        }
    }

    /// Runs tools/macos/redstone/install.sh. The player was asked before, as nobody can answer its question there.
    /// With `neural` the networks are made for the Neural Engine as well, for that output size. If that does not work the
    /// graphics chip does all of it, so it does not count as a failure.
    func redstoneProcess(root: URL, _ arguments: [String], neural: String? = nil) -> Process {
        let tool = root.appendingPathComponent("tools/macos/redstone/install.sh").path
        let p = Process()
        p.currentDirectoryURL = root
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = neural.map {
            ["-c", #"tool=$1 size=$2; shift 2; sh "$tool" "$@" || exit; sh "$tool" --neural "$size" || :"#, "redstone", tool, $0] + arguments
        } ?? [tool] + arguments
        var env = Self.baseEnvironment
        env["WINMAC_REDSTONE_ROOT"] = redstoneFolder.path
        p.environment = env
        return p
    }

    /// To install, update or repair it; and to make it again out of what is there, which install.sh leaves alone when it is good.
    func redstoneInstall(root: URL, state: Redstone) -> Process {
        redstoneProcess(root: root, state == .ready ? ["--from", redstoneFolder.path, "--yes"] : ["--yes"],
                        neural: values[redstoneNeural.id] == "0" ? nil : neuralSize)
    }

    /// What the files say at a glance. `redstoneCheck` compares every file, which takes a moment.
    func redstoneGlance() -> Redstone {
        guard let data = try? Data(contentsOf: redstoneFolder.appendingPathComponent("redstone.json")) else {
            return FileManager.default.fileExists(atPath: redstoneFolder.appendingPathComponent("amd/model.bin").path) ? .broken : .missing
        }
        let note = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        return (note?["tested"] as? [String: Any])?["ok"] as? Bool == true ? .ready : .broken
    }

    /// Asks install.sh, which knows more than the files show: not on the main thread.
    func redstoneCheck(root: URL) -> (state: Redstone, neural: RedstoneNeural?) {
        let glance = redstoneGlance()
        guard glance != .missing else { return (.missing, nil) }
        func code(_ arguments: [String]) -> Int32? {
            let p = redstoneProcess(root: root, arguments)
            p.standardInput = FileHandle.nullDevice
            p.standardOutput = FileHandle.nullDevice
            p.standardError = FileHandle.nullDevice
            guard (try? p.run()) != nil else { return nil }
            p.waitUntilExit()
            return p.terminationStatus
        }
        let state: Redstone
        switch code(["--check"]) {
        case 0: state = .ready
        case 3: state = .outdated
        case 4: state = .broken
        default: state = glance // without the command line tools it cannot tell
        }
        guard state == .ready, let size = neuralSize else { return (state, nil) }
        switch code(["--neural-ready", size]) {
        case 0: return (state, .ready)
        case 2: return (state, .failed)
        default: return (state, .missing)
        }
    }

    /// The step install.sh is at, from the lines of its log. The launcher test holds the words on the left to setup.py.
    static let redstoneSteps = [
        ("loading AMD's file", "Downloading AMD’s file"), ("converting AMD's model", "Converting it for this Mac"),
        ("It is built from its source now", "Building SPIRV-Cross"), ("testing it on this graphics chip", "Testing it on the graphics chip"),
        ("making both networks for the Neural Engine", "Preparing the Neural Engine")
    ]
    static let redstoneFailures = [
        ("could not be loaded", "The download did not finish. Check your internet connection, then try again."),
        ("does not match its checksum", "The downloaded file is not the one WinMac expects, so it was not used. Try again later."),
        ("not enough free space", "There is not enough free space. About 400 MB are needed while it is set up."),
        ("another setup of AMD Redstone is running", "Another setup of AMD Redstone is running. Wait until it is done, then try again."),
        ("does not calculate as expected", "It did not pass its test on this Mac’s graphics chip. MetalFX goes on making the frames."),
        ("was not made by this tool", "The folder for AMD Redstone holds other files, so WinMac left it alone. The log says which folder."),
        ("spirv-cross could not be built", "SPIRV-Cross could not be built. Install Apple’s command line tools again, then try again."),
        ("command line tools are missing", "Apple’s command line tools are missing. Run xcode-select --install in Terminal, then try again.")
    ]
    private static func redstoneLines(_ log: String) -> [Substring] {
        log.split(whereSeparator: \.isNewline).filter { $0.hasPrefix("redstone: ") }
    }
    static func redstoneStep(log: String) -> String {
        for line in redstoneLines(log).reversed() {
            if let step = redstoneSteps.first(where: { line.contains($0.0) }) { return step.1 }
        }
        return "Starting"
    }
    /// Why a run stopped. A Neural Engine that fails its test is no failure: the panel says so for as long as it holds.
    static func redstoneFailure(log: String) -> String? {
        let last = redstoneLines(log).last ?? ""
        if last.contains("do not run on the Neural Engine") { return nil }
        return redstoneFailures.first { last.contains($0.0) }?.1 ?? "AMD Redstone could not be set up. The log says more."
    }

    static func setupProcess(root: URL, dmg: URL?) -> Process {
        let p = Process()
        p.currentDirectoryURL = root
        p.executableURL = URL(fileURLWithPath: "/bin/zsh")
        p.arguments = [root.appendingPathComponent("setup.sh").path]
        var env = baseEnvironment
        env["WINMAC_SKIP_LAUNCHER_BUILD"] = "1"
        if let dmg { env["GPTK_DMG"] = dmg.path }
        p.environment = env
        return p
    }

    /// Shared space-free alias used by tools/macos/setup-arm64.sh and winmac.sh.
    static let arm64Cache = URL(fileURLWithPath: NSHomeDirectory())
        .appendingPathComponent("Library/Caches/winmac-macos-arm64")

    /// Standalone universal Apple Metal Shader Converter required by native arm64 Wine.
    static let arm64MscLib = URL(fileURLWithPath: "/usr/local/lib/libmetalirconverter.dylib")

    /// Local CrossOver Preview installations whose GPTK 4.0 beta 4+ bundle includes a fat arm64 Metal Shader Converter.
    static let crossOverPreviewApps: [URL] = [
        URL(fileURLWithPath: "/Applications/CrossOver Preview.app"),
        URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Applications/CrossOver Preview.app"),
    ]

    static var crossOverPreviewMscPaths: [URL] {
        crossOverPreviewApps.map {
            $0.appendingPathComponent("Contents/SharedSupport/CrossOver/lib/apple_gptk/external/D3DMetal.framework/Versions/A/Resources/libmetalirconverter.dylib")
        }
    }

    static var crossOverPreviewLoaders: [URL] {
        crossOverPreviewApps.map {
            $0.appendingPathComponent("Contents/SharedSupport/CrossOver/lib/wine/aarch64-unix/wine.app")
        }
    }

    /// Locates the native ARM64 Wine prefix in this checkout first, then the shared alias cache.
    static func arm64WineDir(root: URL, cache: URL = arm64Cache) -> URL? {
        let fm = FileManager.default
        for dir in [root.appendingPathComponent("target/wine-arm64"),
                    cache.appendingPathComponent("target/wine-arm64")] {
            let bin = dir.appendingPathComponent("bin/wine").path
            let app = dir.appendingPathComponent("lib/wine/aarch64-unix/wine.app/Contents/MacOS/wine").path
            if fm.isExecutableFile(atPath: bin) && fm.isExecutableFile(atPath: app) { return dir }
        }
        return nil
    }

    /// Whether the optional Native ARM64 Wine runtime and its ARM64 Metal bridge are ready.
    static func arm64Installed(root: URL, cache: URL = arm64Cache, msc: URL = arm64MscLib) -> Bool {
        guard arm64Here(root: root, cache: cache, msc: msc) else { return false }
        func modified(_ path: String) -> Date? {
            (try? FileManager.default.attributesOfItem(atPath: root.appendingPathComponent(path).path))?[.modificationDate] as? Date
        }
        if let built = modified("target/metal-arm64/aarch64-windows/winmac_metal.dll"), let changed = modified("tools/macos/metal-bridge.sh") { return changed <= built }
        return true
    }

    /// Whether all of it is there, also when the bridge was built from older sources than those of this version.
    static func arm64Here(root: URL, cache: URL = arm64Cache, msc: URL = arm64MscLib) -> Bool {
        let fm = FileManager.default
        // The ready-built one brings the converter of the player's Game Porting Toolkit (install-arm64.sh).
        let hasMsc = fm.fileExists(atPath: msc.path)
            || fm.fileExists(atPath: root.appendingPathComponent("target/wine-arm64/lib/external/libmetalirconverter.dylib").path)
            || (msc == arm64MscLib && crossOverPreviewMscPaths.contains { fm.fileExists(atPath: $0.path) })
        guard arm64WineDir(root: root, cache: cache) != nil, hasMsc else { return false }
        let dll = root.appendingPathComponent("target/metal-arm64/aarch64-windows/winmac_metal.dll")
        let so = root.appendingPathComponent("target/metal-arm64/aarch64-unix/winmac_metal.so")
        return fm.fileExists(atPath: dll.path) && fm.fileExists(atPath: so.path)
    }

    /// Whether Apple CrossArchitecture.framework is staged into the installed Native ARM64 Wine prefix.
    static func arm64CrossArchInstalled(root: URL, cache: URL = arm64Cache) -> Bool {
        let fm = FileManager.default
        guard let dir = arm64WineDir(root: root, cache: cache) else { return false }
        return fm.fileExists(atPath: dir.appendingPathComponent("lib/external/CrossArchitecture.framework").path)
            && fm.fileExists(atPath: dir.appendingPathComponent("lib/wine/aarch64-unix/libcrossarchitecture.so").path)
            && fm.fileExists(atPath: dir.appendingPathComponent("lib/wine/aarch64-windows/libcrossarchitecture.dll").path)
    }

    /// Whether the installed Native ARM64 Wine is older than the fix for sound that stutters after a busy moment
    /// (patches-wine12/coreaudio-z-timer-and-level.patch), by its sound driver, as winmac.sh looks at it.
    static func arm64WineOutdated(root: URL, cache: URL = arm64Cache) -> Bool {
        guard let dir = arm64WineDir(root: root, cache: cache),
              let driver = try? Data(contentsOf: dir.appendingPathComponent("lib/wine/aarch64-unix/winecoreaudio.so"),
                                     options: .mappedIfSafe) else { return false }
        return driver.range(of: Data("WINMAC_AUDIO_LEVEL".utf8)) == nil
    }

    /// The optional Native ARM64 Wine install (Setup page): runs tools/macos/setup-arm64.sh.
    static func arm64SetupProcess(root: URL, dmg: URL?, signedLoader: URL?, profile: URL?) -> Process {
        let p = Process()
        p.currentDirectoryURL = root
        p.executableURL = URL(fileURLWithPath: "/bin/zsh")
        p.arguments = [root.appendingPathComponent("tools/macos/setup-arm64.sh").path]
        var env = baseEnvironment
        for key in ["GPTK_DMG", "WINE_SIGNED_LOADER", "WINE_PROVISIONING_PROFILE"] { env.removeValue(forKey: key) }
        if let dmg { env["GPTK_DMG"] = dmg.path }
        if let signedLoader { env["WINE_SIGNED_LOADER"] = signedLoader.path }
        if let profile { env["WINE_PROVISIONING_PROFILE"] = profile.path }
        p.environment = env
        return p
    }

    /// Validates a pre-signed ARM64 wine.app or .zip via tools/macos/build-wine-arm64.sh --check-loader.
    /// Returns nil when valid, or the script's stderr diagnostic on failure.
    static func arm64LoaderProblem(root: URL, loader: URL) -> String? {
        let script = root.appendingPathComponent("tools/macos/build-wine-arm64.sh")
        guard FileManager.default.fileExists(atPath: script.path) else { return nil }
        let p = Process()
        let err = Pipe()
        p.currentDirectoryURL = root
        p.executableURL = URL(fileURLWithPath: "/bin/zsh")
        p.arguments = [script.path, "--check-loader", loader.path]
        p.environment = baseEnvironment
        p.standardOutput = FileHandle.nullDevice
        p.standardError = err
        do { try p.run() } catch { return error.localizedDescription }
        let data = err.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        guard p.terminationStatus != 0 else { return nil }
        let msg = String(decoding: data, as: UTF8.self)
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .joined(separator: "\n")
        return msg.isEmpty ? "wine.app loader check failed (exit \(p.terminationStatus))" : msg
    }
}

// A trusted local wrapper can seed a separate set of launcher preferences.
// Only read settings. Wine and its sandbox stay in the parent's environment.
struct LaunchProfile {
    let key: String
    let seed: Settings
    var isolated: Bool { key != "settings" }

    init(path: String? = nil) throws {
        guard let path else {
            key = "settings"
            seed = Settings()
            return
        }
        guard path.hasPrefix("/") else { throw CocoaError(.fileReadInvalidFileName) }
        let url = URL(fileURLWithPath: path).standardizedFileURL
        key = "settings:" + url.path
        var saved = try JSONDecoder().decode(Settings.self, from: Data(contentsOf: url))
        saved.migrateCacheDirectory()
        saved.migrateFrameFactor() // reset() gives the seed back as it is
        saved.migratePad()
        guard saved.padProblem == nil else { throw CocoaError(.fileReadCorruptFile) }
        seed = saved
    }

    func restore(_ data: Data?) -> Settings {
        var saved = data.flatMap { try? JSONDecoder().decode(Settings.self, from: $0) } ?? seed
        saved.migrateAspectRatio()
        saved.migrateGameApp()
        saved.migrateRedstone()
        saved.migrateCacheDirectory()
        saved.migrateFrameFactor()
        saved.migratePad()
        if saved.values[renderQuality.id] == "balanced" { saved.values[renderQuality.id] = nil }
        return saved
    }

    func reset(_ current: Settings) -> Settings {
        var settings = seed
        settings.exe = current.exe
        settings.folder = current.folder
        settings.profile = current.profile
        settings.cacheDir = current.cacheDir
        settings.extra["WINMAC_CACHE_DIR"] = current.cacheDir.isEmpty ? current.extra["WINMAC_CACHE_DIR"] : nil
        return settings
    }
}
