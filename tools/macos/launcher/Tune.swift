// WinMac by sahib453 and the WinMac contributors, https://github.com/sahib453/WinMac. GPL-3.0-or-later, credit required: see NOTICE.
import Foundation

// The tuning guide: the few settings that matter most, in the order to try them. CatalogueTests checks that each step
// names a setting and values that exist.

enum TuneGoal: String, CaseIterable, Identifiable {
    case fps, picture, smooth
    var id: String { rawValue }
    var name: String {
        switch self {
        case .fps: "More fps"
        case .picture: "Better picture"
        case .smooth: "Smoother motion"
        }
    }
    var intro: String {
        switch self {
        case .fps: "Start at the top and stop when it is fast enough. Change one thing, play for two minutes, and read the counter in the corner."
        case .picture: "Start at the top and stop when it gets too slow. Nearly every step costs frames."
        case .smooth: "These do not make the game draw more frames. They make the ones you have feel better."
        }
    }

    /// What a player would say, and the part of the guide that answers it.
    static let questions: [(text: String, goal: TuneGoal)] = [
        ("Too slow", .fps), ("Not sharp", .picture), ("It stutters", .smooth), ("It flickers", .smooth)
    ]
}

struct TuneStep: Identifiable {
    /// What a step does to the speed or to the picture: the words, and whether that is good (1), bad (-1) or neither.
    struct Effect {
        let text: String
        let sign: Int
        init(_ text: String, _ sign: Int) { self.text = text; self.sign = sign }
    }
    enum Action {
        /// The values of these switches from where a player may stand to where the step leads, nil being the default.
        /// Each press goes one further.
        case ladder(keys: [String], values: [String?])
        case closeApps, prepareShaders, upscaler
        /// Something that is set in the game.
        case inGame(String)
    }

    let id: String
    let name: String
    let text: String
    let speed: Effect
    let look: Effect
    let action: Action
    var minGB = 0
    var needsRays = false
    var needsSteady = false
    var needsHDR = false

    static func steps(_ goal: TuneGoal, plan: Plan, family: ChipFamily?, ram: Int, hdr: Bool) -> [TuneStep] {
        all(goal).filter {
            ram >= $0.minGB && (!$0.needsRays || family?.hardwareRays == true) && (!$0.needsSteady || plan.steady == true) && (!$0.needsHDR || hdr)
        }
    }

    static func all(_ goal: TuneGoal) -> [TuneStep] {
        switch goal {
        case .fps: [
            TuneStep(id: "apps", name: "Close large apps",
                     text: "The game needs most of the memory. A browser with many tabs can cost more than any setting.",
                     speed: .init("Steadier", 1), look: .init("Same", 0), action: .closeApps),
            TuneStep(id: "render", name: "Render quality",
                     text: "How much of the picture the game draws itself. The upscaler fills in the rest. This gives the most for the least.",
                     speed: .init("Much faster", 1), look: .init("A little softer", -1),
                     action: .ladder(keys: ["WINMAC_UPSCALER_MODE"], values: ["quality", nil, "50%", "44%"])),
            TuneStep(id: "light", name: "Lighting", text: "Without ray tracing the graphics chip has far less to do.",
                     speed: .init("Much faster", 1), look: .init("Simpler light", -1), action: .ladder(keys: ["RAYS"], values: ["1", "0"])),
            TuneStep(id: "size", name: "Output size", text: "A smaller finished picture. The window stays as large as it is.",
                     speed: .init("Much faster", 1), look: .init("Softer", -1),
                     action: .ladder(keys: ["WINMAC_OUTPUT"], values: ["3840x2160", "2304x1440", "1920x1080", "1280x720"])),
            TuneStep(id: "console", name: "Console profile", text: "Series S has plainer surfaces and shorter views than Series X, and needs less memory.",
                     speed: .init("Faster", 1), look: .init("Plainer", -1), action: .ladder(keys: ["WINMAC_CONSOLE"], values: ["series-x", nil])),
            TuneStep(id: "crowds", name: "Crowds and traffic",
                     text: "Helps when the processor is the limit. The full statistics panel in the game says which one it is.",
                     speed: .init("Some, in busy places", 1), look: .init("Emptier", -1),
                     action: .ladder(keys: ["WINMAC_CROWD_DENSITY", "WINMAC_TRAFFIC_DENSITY"], values: [nil, "0.2"])),
            TuneStep(id: "distance", name: "Draw distance", text: "Things keep their detail for a shorter way.",
                     speed: .init("A little faster", 1), look: .init("Far things come later", -1),
                     action: .ladder(keys: ["WINMAC_DRAW_SCALE"], values: [nil, "0.5"]))
        ]
        case .picture: [
            TuneStep(id: "light", name: "Lighting", text: "Lamps, signs and headlights light the scene and cast shadows. The largest change you can see.",
                     speed: .init("Much slower", -1), look: .init("Much better", 1), action: .ladder(keys: ["RAYS"], values: ["0", "1"]), needsRays: true),
            TuneStep(id: "upscaler", name: "Upscaler", text: "FSR 4 keeps thin things such as wires whole while you move. On M1 to M4 it costs more than on M5.",
                     speed: .init("A little slower", -1), look: .init("Calmer and cleaner", 1), action: .upscaler),
            TuneStep(id: "render", name: "Render quality", text: "The game draws more of the picture itself, and the upscaler less.",
                     speed: .init("Slower", -1), look: .init("Sharper", 1),
                     action: .ladder(keys: ["WINMAC_UPSCALER_MODE"], values: ["44%", "50%", nil, "quality"])),
            TuneStep(id: "size", name: "Output size", text: "2304 × 1440 fills a MacBook screen without black bars.",
                     speed: .init("Much slower", -1), look: .init("Much sharper", 1),
                     action: .ladder(keys: ["WINMAC_OUTPUT"], values: ["1280x720", "1920x1080", "2304x1440"]), minGB: 24),
            TuneStep(id: "console", name: "Console profile", text: "Series X has finer surfaces and longer views. It needs 24 GB.",
                     speed: .init("Slower", -1), look: .init("Finer", 1), action: .ladder(keys: ["WINMAC_CONSOLE"], values: [nil, "series-x"]), minGB: 24),
            TuneStep(id: "hdr", name: "HDR", text: "Brighter lights and sky on your HDR screen.",
                     speed: .init("About the same", 0), look: .init("Brighter lights", 1), action: .ladder(keys: ["WINMAC_HDR"], values: ["0", "1"]), needsHDR: true)
        ]
        case .smooth: [
            TuneStep(id: "steady", name: "Steady 60",
                     text: "Frame generation fills up to 60 pictures a second, evenly, while the real rate goes up and down. With AMD Redstone it adds some delay.",
                     speed: .init("A little slower", -1), look: .init("Much smoother", 1), action: .ladder(keys: [Plan.steadyKey], values: ["0", "60"]), needsSteady: true),
            TuneStep(id: "limit", name: "Frame-rate limit",
                     text: "An even 30 feels smoother than a rate that jumps between 28 and 40. Set it as high as your Mac holds.",
                     speed: .init("Even", 1), look: .init("Same", 0), action: .inGame("In the game: F10, Speed page")),
            TuneStep(id: "shaders", name: "Prepare shaders", text: "Makes the shaders of places you have been before you play, so that they do not stutter later.",
                     speed: .init("Fewer stutters", 1), look: .init("Same", 0), action: .prepareShaders),
            TuneStep(id: "lag", name: "Anti-lag", text: "What you press is on the screen sooner.",
                     speed: .init("A little slower", -1), look: .init("Same", 0), action: .ladder(keys: ["WINMAC_ANTI_LAG"], values: ["0", nil])),
            TuneStep(id: "flicker", name: "Something flickers?",
                     text: "Turn frame generation off for a while. If the flicker stops, try the other maker of pictures under Settings: MetalFX or AMD Redstone.",
                     speed: .init("Same", 0), look: .init("Shows the cause", 1), action: .ladder(keys: [generatedFrames.id], values: [nil, "0"]))
        ]
        }
    }

    // MARK: Ladders

    /// The values a switch counts as where it is not set or spells out its default.
    private static func plain(_ key: String, _ value: String?) -> String? {
        switch (key, value) {
        case ("RAYS", nil), ("WINMAC_HDR", nil), (Plan.steadyKey, nil): "0"
        case ("WINMAC_OUTPUT", nil): "1920x1080"
        case ("WINMAC_UPSCALER_MODE", "balanced"), ("WINMAC_UPSCALER_MODE", "58%"), ("WINMAC_ANTI_LAG", "1"), ("WINMAC_CONSOLE", "series-s"): nil
        default: value
        }
    }

    /// A value as a number that can be compared with its neighbours: pixels, or a percentage.
    private static func size(_ key: String, _ value: String?) -> Double? {
        if key == "WINMAC_UPSCALER_MODE" { return value == nil ? 58 : value == "quality" ? 67 : value.flatMap { Double($0.dropLast()) } }
        let parts = (value ?? "").split(separator: "x").compactMap { Double($0) }
        return parts.count == 2 ? parts[0] * parts[1] : nil
    }

    /// Where a press of the step's button leads: nil at the end of the ladder, else the value (nil inside: the default).
    static func next(_ keys: [String], _ values: [String?], from settings: Settings) -> String?? {
        let now = plain(keys[0], settings.chosen(keys[0]))
        if let at = values.firstIndex(of: now) { return at + 1 < values.count ? .some(values[at + 1]) : nil }
        // A value of the player's own between two steps goes to the next one in the same direction.
        if let own = size(keys[0], now), let first = size(keys[0], values[0]), let last = values.last.flatMap({ size(keys[0], $0) }) {
            return values.first { value in size(keys[0], value).map { last < first ? $0 < own : $0 > own } ?? false }.map { .some($0) } ?? nil
        }
        return .some(values[values.count - 1])
    }

    static func take(_ keys: [String], _ value: String?, in settings: Settings) -> Settings {
        var out = settings
        for key in keys { out.choose(key, value) }
        return out
    }
}
