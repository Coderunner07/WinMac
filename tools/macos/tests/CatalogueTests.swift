// WinMac by sahib453 and the WinMac contributors, https://github.com/sahib453/WinMac. GPL-3.0-or-later, credit required: see NOTICE.
// swiftc tools/macos/{launcher/{Launch,CommunityModel,Catalogue,ConfigFacts,Tune},tests/CatalogueTests}.swift -o target/test-catalogue && target/test-catalogue
import Foundation

@main
struct CatalogueTests {
    static func main() throws {
        let c = try Catalogue(folder: URL(fileURLWithPath: "tools/macos/launcher/data"))
        entries(c)
        chips(c)
        tabs(c)
        goals(c)
        plans(c)
        guide(c)
        facts(c)
        switchesReachTheGame(c)
        optionsReachTheGame()
        try everySwitchWorks(c)
        try choicesInTheGame(c)
        hdrAdvice(c)
        print("Catalogue: \(c.switches.count) switches, \(c.chips.chips.count) chips, settings tabs and goals passed")
    }

    /// All switches changes each switch right in its list: a value chosen there reaches the game, or the row says why not.
    static func everySwitchWorks(_ c: Catalogue) throws {
        // These become other switches on the way (Settings.environment), or are set by the launcher itself.
        let turnedInto = [upscaler.id: "WINMAC_FSR4", wineRuntime.id: "WINMAC_WINE_ARM64"]
        let automatic: Set = ["WINMAC_GAME_DIR", "WINMAC_TITLE_PROFILE", "WINMAC_CACHE_DIR", "WINMAC_GPU", "WINMAC_GAME_EXE", "WINMAC_WINE_ARM64",
                              "WINMAC_ARM64_TRANSLATOR", "WINMAC_FSR4", "WINMAC_FSR4_MODE", "BRIDGE_DIR"]
        var reasons = Set<String>()
        for rays in [nil, "0", "1", "compute", "hybrid"] as [String?] {
            for pad in [nil, "1"] as [String?] {
                var base = Settings()
                base.values["RAYS"] = rays
                base.values["WINMAC_DUALSENSE"] = pad
                for info in c.switches where !automatic.contains(info.key) && !["RAYS", "WINMAC_DUALSENSE"].contains(info.key) {
                    var s = base
                    let option = PadOptions.byKey[info.key] ?? allOptions.first { $0.id == info.key }
                    let value = info.key == PadOptions.rgb ? "2864FF" : option?.choices.first?.0 ?? info.choices?.last ?? "7"
                    let before = s.blocked(info.key)
                    s.choose(info.key, value)
                    precondition(s.chosen(info.key) != nil, "\(info.key) was not kept")
                    precondition((s.values[info.key] == nil) != (s.extra[info.key] == nil), "\(info.key) is kept in one place")
                    if let before {
                        precondition(!before.contains(" above") && !before.contains("under "), "\(info.key): \(before)")
                        reasons.insert(before)
                    } else {
                        let environment = s.environment
                        precondition(environment[info.key] ?? environment[turnedInto[info.key] ?? ""] != nil, "\(info.key) does not reach the game with RAYS \(rays ?? "unset")")
                    }
                    s.choose(info.key, nil)
                    precondition(s.chosen(info.key) == nil, "\(info.key) does not go back to its default")
                }
            }
        }
        precondition(reasons.contains("Works when Lighting is set to Compute rays.") && reasons.contains("Turn on Native DualSense input."), "\(reasons)")
        for size in ["2560x1440", "3440x1440", "3456x2160", "3840x2160"] {
            var s = Settings()
            s.choose("WINMAC_OUTPUT", size)
            precondition(s.chosen("WINMAC_OUTPUT") == nil, "Series S does not have this size")
            s.choose("WINMAC_CONSOLE", "series-x")
            s.choose("WINMAC_OUTPUT", size)
            precondition(s.chosen("WINMAC_OUTPUT") == size)
            s.choose("WINMAC_CONSOLE", nil)
            precondition(s.chosen("WINMAC_OUTPUT") == nil, "and it goes when Series X does")
            s.choose("WINMAC_CONSOLE", "ps5-pro")
            s.choose("WINMAC_OUTPUT", size)
            s.choose("WINMAC_CONSOLE", nil)
            precondition(s.chosen("WINMAC_OUTPUT") == nil, "the same with the PS5 Pro look")
        }
        var wide = Settings()
        wide.choose("WINMAC_CONSOLE", "series-x")
        wide.choose("WINMAC_OUTPUT", "2304x1440")
        wide.choose("WINMAC_CONSOLE", nil)
        precondition(wide.chosen("WINMAC_OUTPUT") == "2304x1440")

        // A custom Series S output can predate the launcher's Series X menu option.
        let legacy = ConfigMapping.apply(["WINMAC_OUTPUT": "3456x2160"], to: Settings())
        let saved = try JSONEncoder().encode(legacy)
        var imported = try LaunchProfile().restore(saved)
        imported.choose("RAYS", "1")
        precondition(imported.environment["RAYS"] == "1")
        precondition(imported.environment["WINMAC_OUTPUT"] == "3456x2160", "lighting edit cleared imported output")
        imported.choose("RAYS", nil)
        precondition(imported.environment["RAYS"] == nil)
        precondition(imported.environment["WINMAC_OUTPUT"] == "3456x2160")
        imported.choose("WINMAC_HDR", "1")
        imported.choose("WINMAC_DUALSENSE", "1")
        precondition(imported.environment["WINMAC_OUTPUT"] == "3456x2160")
        imported.choose("WINMAC_OUTPUT", nil)
        precondition(imported.environment["WINMAC_OUTPUT"] == nil)
    }

    /// What F10 saves in the game beats the launcher by the engine's rules, is named, and can be taken back.
    static func choicesInTheGame(_ c: Catalogue) throws {
        // On macOS 15 there is no frame generation, so a choice about it wins over nothing: the rules are tested as on macOS 26.
        let macOS26 = Settings.frameGeneration
        defer { Settings.frameGeneration = macOS26 }
        Settings.frameGeneration = true
        // The names and values are those of the engine's own table.
        let table = try String(contentsOfFile: "crates/winmac-hle/src/settings/options.rs", encoding: .utf8)
        func pairs(_ text: Substring) -> [String] {
            var found: [String] = [], rest = text
            while let start = rest.range(of: "c(\"") , let middle = rest[start.upperBound...].range(of: "\", "), let end = rest[middle.upperBound...].range(of: ")") {
                found.append("\(rest[start.upperBound..<middle.lowerBound])=\(Double(rest[middle.upperBound..<end.lowerBound])!)")
                rest = rest[end.upperBound...]
            }
            return found
        }
        func constant(_ name: String) -> [String] {
            let start = table.range(of: "const \(name): &[Choice] = &[")!
            return pairs(table[start.upperBound..<table[start.upperBound...].range(of: "];")!.lowerBound])
        }
        for choice in F10.choices {
            let start = table.range(of: "key: \"\(choice.key)\",")!, block = table[start.upperBound...]
            let line = block[block.range(of: "choices: ")!.upperBound..<block.range(of: "when: ")!.lowerBound]
            let engine = line.hasPrefix("SWITCH") ? constant("SWITCH") : line.hasPrefix("STRENGTH") ? constant("STRENGTH") : pairs(line)
            // Names of filters and scalers are switch values themselves; the engine numbers them.
            let ours = choice.values.enumerated().map { "\($1.word)=\(Double($1.value) ?? Double($0))" }
            precondition(engine == ours, "\(choice.key): engine \(engine), launcher \(ours)")
            precondition(c[choice.target] != nil, "\(choice.target) is not described")
        }

        let file = """
        ; Values: default, nearest, linear, metalfx. present_filter = linear is an example.
        [picture]
        resolution = 1920x1080
        present_filter = Nearest ; mine
        frame_counter = default
        frame_generation = off
        vignette = off
        detail_distance = 1.0
        taa = 0
        [controls]
        mouse_speed = 3x
        """
        for ends in ["\n", "\r\n"] {
            let text = file.replacingOccurrences(of: "\n", with: ends) + ends
            let saved = F10.read(text)
            precondition(saved == ["resolution": "1920x1080", "present_filter": "Nearest", "frame_generation": "off", "vignette": "off",
                                   "detail_distance": "1.0", "taa": "0", "mouse_speed": "3x"], "\(saved)")
            var s = Settings()
            func wins() -> Set<String> { Set(F10.wins(saved, over: s, in: c).map(\.key)) }
            // Old names such as resolution are not read by the game any more, so they beat nothing.
            precondition(wins() == ["present_filter", "frame_generation", "vignette", "detail_distance", "mouse_speed"], "\(wins())")
            // The launcher's own choice of these two beats F10; of the filter and the distance it does not.
            s.choose("WINMAC_METALFX_FG", "1"); s.choose("WINMAC_VIGNETTE", "1")
            s.choose("WINMAC_METAL_PRESENT_FILTER", "linear"); s.choose("WINMAC_DRAW_SCALE", "0.5")
            precondition(wins() == ["present_filter", "detail_distance", "mouse_speed"], "\(wins())")
            // AMD Redstone chosen in the launcher beats it as well.
            s.choose("WINMAC_METALFX_FG", "3")
            precondition(!wins().contains("frame_generation"))
            // The same value on both sides is no conflict.
            s.choose("WINMAC_METAL_PRESENT_FILTER", "nearest"); s.choose("WINMAC_DRAW_SCALE", "1.0"); s.choose("WINMAC_MOUSE_SENS", "3")
            precondition(wins().isEmpty, "\(wins())")

            let cleared = F10.setting(text, ["present_filter": "default", "mouse_speed": "default", "missing": "1"])
            precondition(cleared == text.replacingOccurrences(of: "present_filter = Nearest ;", with: "present_filter = default ;")
                .replacingOccurrences(of: "= 3x", with: "= default"), cleared)
            precondition(F10.setting(cleared, ["present_filter": "Nearest", "mouse_speed": "3x"]) == text, "Undo gives the same file")
        }
        // F10's maker of frames counts while the launcher's is at its default. "on" of an older file is MetalFX.
        for (word, chosen) in ["Redstone": "AMD Redstone", "off": "Off", "MetalFX": nil, "on": nil] as [String: String?] {
            let wins = F10.wins(F10.read("frame_generation = \(word)\n"), over: Settings(), in: c)
            precondition(wins.map(\.chosen) == (chosen.map { [$0] } ?? []) && wins.allSatisfy { $0.asked == "MetalFX (default)" }, "\(word): \(wins)")
        }
        // The multiplier saved in F10 is one for both makers of frames. AMD Redstone takes it over the launcher's own;
        // MetalFX takes the launcher's. With a steady frame rate it decides nothing.
        func multiplier(_ text: String, _ set: [String: String]) -> [String] {
            var s = Settings()
            for (key, value) in set { s.choose(key, value) }
            return F10.wins(F10.read(text), over: s, in: c).filter { $0.key == "frame_generation_factor" }.map { "\($0.id) \($0.chosen), \($0.asked)" }
        }
        let maker = generatedFrames.id, metal = "WINMAC_METALFX_FG_FACTOR", redstone = redstonePictures.id
        let two = "frame_generation_factor = 2x\n", three = "frame_generation_factor = 3x\n"
        precondition(multiplier(two, [maker: "3", redstone: "3"]).map { $0.hasPrefix(redstone) } == [true])
        precondition(multiplier(three, [maker: "3"]).map { $0.hasPrefix(redstone) } == [true])
        precondition(multiplier(three, [maker: "3", redstone: "3"]).isEmpty, "the same on both sides")
        precondition(multiplier("frame_generation_factor = default\n", [maker: "3", redstone: "3"]).isEmpty)
        precondition(multiplier(three, [maker: "1"]).map { $0.hasPrefix(metal) } == [true])
        precondition(multiplier(three, [maker: "1", metal: "2"]).isEmpty)
        precondition(multiplier("frame_generation = Redstone\n" + three, [:]).map { $0.hasPrefix(redstone) } == [true], "the maker saved in F10")
        precondition(multiplier(three, [maker: "0"]).isEmpty)
        for made in ["1", "3"] {
            precondition(multiplier(three, [maker: made, "WINMAC_METALFX_FG_TARGET": "60"]).isEmpty)
            precondition(multiplier(three + "frame_generation_target = 60\n", [maker: made]).isEmpty)
        }
        // The frame-rate limit is the title's own unless the launcher asks for one.
        var s = Settings()
        precondition(F10.wins(["frame_rate": "30"], over: s, in: c).isEmpty)
        s.choose("WINMAC_FRAME_RATE", "60")
        precondition(F10.wins(["frame_rate": "30"], over: s, in: c).map(\.chosen) == ["30"])
        precondition(F10.wins(["detail_distance": "1"], over: Settings(), in: c).map { $0.chosen + $0.asked } == ["100%70% (default)"])
        // FSR 4 runs on the temporal path.
        precondition(F10.wins(["upscaler": "temporal"], over: s, in: c).isEmpty)
        precondition(F10.wins(["upscaler": "spatial"], over: s, in: c).map(\.asked) == ["FSR 4 Lite (default)"])
        // A pad's choices count once native input is on.
        s.choose("WINMAC_DUALSENSE_GRIP", "5")
        precondition(F10.wins(["dualsense_grip": "off"], over: s, in: c).isEmpty)
        s.choose("WINMAC_DUALSENSE", "1")
        precondition(F10.wins(["dualsense_grip": "off"], over: s, in: c).map(\.id) == ["WINMAC_DUALSENSE_GRIP"])
    }

    /// HDR is offered only where it helps generated frames, and only to a player who has not chosen about it.
    static func hdrAdvice(_ c: Catalogue) {
        func asked(_ change: (inout Settings) -> Void = { _ in }, f10: [String: String] = [:], family: Int? = 10, screen: Bool = true) -> Bool {
            var s = Settings()
            change(&s)
            return HDRAdvice.wanted(s, f10: f10, chips: c.chips, family: family, screen: screen)
        }
        let macOS26 = Settings.frameGeneration
        defer { Settings.frameGeneration = macOS26 }
        Settings.frameGeneration = true
        precondition(asked() && asked(family: 9), "frame generation is on by default")
        precondition(!asked(screen: false) && !asked(family: 8) && !asked(family: nil), "no HDR screen, or another way to make frames")
        for value in ["0", "1"] { precondition(!asked({ $0.choose("WINMAC_HDR", value) }), "chosen in Settings") }
        for value in ["off", "on"] { precondition(!asked(f10: ["hdr": value]), "chosen in the game") }
        precondition(!asked({ $0.choose("WINMAC_METALFX_FG", "0") }) && !asked(f10: ["frame_generation": "off"]), "no generated frames")
        for made in ["1", "3"] { precondition(asked({ $0.choose("WINMAC_METALFX_FG", made) }, f10: ["frame_generation": "off"]), "the launcher's choice wins") }
        precondition(!asked({ $0.choose("WINMAC_METALFX_FG_PROJECT", "0") }) && !asked({ $0.choose("WINMAC_METALFX_FG_SCENE", "0") }), "frames made without the projection")
        precondition(!asked({ $0.choose(upscaler.id, "spatial") }), "frame generation needs a temporal upscaler")
        Settings.frameGeneration = false
        precondition(!asked(), "nor before macOS 26")
    }

    static func entries(_ c: Catalogue) {
        precondition(Set(c.switches.map(\.name)).count == c.switches.count, "two switches share a name")
        let families = Set(c.chips.families.map { String($0.family) })
        for s in c.switches {
            precondition(!s.name.isEmpty && s.name.count <= 44, "\(s.key): name")
            precondition(!s.summary.isEmpty && s.summary.count <= 240, "\(s.key): summary")
            precondition(Catalogue.groups.contains(s.group), "\(s.key): group \(s.group)")
            precondition(Set((s.families ?? [:]).keys).union((s.tested ?? [:]).keys).isSubset(of: families), "\(s.key): family")
            precondition((s.tested ?? [:]).values.allSatisfy { ["measured", "played"].contains($0) }, "\(s.key): tested")
        }
        // Every option of the launcher is explained, the DualSense dialog's included.
        for id in allOptions.map(\.id) + Array(PadOptions.keys) { precondition(c[id] != nil, "\(id) is not described") }

        let cones = c["WINMAC_CONES_SMOOTH"]!
        precondition(cones.choices == ["0", "1", "swap"] || cones.choices == ["1", "swap", "0"] || cones.choices == ["0", "swap", "1"])
        precondition(cones.matches("contact shadows") && cones.matches("CONES") && !cones.matches("contact zebra"))
        let filter = c["WINMAC_METAL_PRESENT_FILTER"]!
        precondition(filter.defaultValue(family: 10) == "metalfx" && filter.defaultValue(family: 7) == "linear" && filter.defaultValue(family: nil) == "linear")
        let toggle = c["WINMAC_METALFX_FG"]!
        precondition(toggle.isToggle && toggle.label("1") == "On" && toggle.label("0") == "Off" && toggle.label("unset") == "Not set")
        precondition(c["WINMAC_METAL_BUDGET_GB"]!.choices == nil)
        precondition(c["WINMAC_CONSOLE"]!.label("series-s") == "Series S" && c["WINMAC_OUTPUT"]!.label("1920x1080") == "1920 × 1080")
    }

    /// The table and the rule in MacHardware must agree, as the server uses the same families.
    static func chips(_ c: Catalogue) {
        for chip in c.chips.chips {
            precondition(MacHardware.family(of: chip.name) == chip.family, chip.name)
            precondition(chip.id == chip.name.lowercased().replacingOccurrences(of: " ", with: "-"), chip.id)
        }
        precondition(Set(c.chips.chips.map(\.family)) == Set(c.chips.families.map(\.family)))
        for family in c.chips.families {
            precondition(family.plans.last?.minGB == 0, "\(family.label): the last plan must fit every Mac")
        }
    }

    /// No option got lost: Settings and Controls hold each one exactly once.
    static func tabs(_ c: Catalogue) {
        let shown = SettingsTab.allCases.flatMap { $0.options.map(\.id) } + inputOptions.map(\.id)
        precondition(shown.count == Set(shown).count, "an option is on two tabs")
        precondition(Set(shown) == Set(allOptions.map(\.id)), "missing: \(Set(allOptions.map(\.id)).symmetricDifference(shown))")
        precondition(SettingsTab.holding("WINMAC_DRAW_SCALE") == .world && SettingsTab.holding("WINMAC_KEYMAP") == nil)
        let skipIntro = "WINMAC_SKIP_INTRO"
        precondition(SettingsTab.holding(skipIntro) == .game)
        precondition(c[skipIntro]?.default == "0" && Settings().environment[skipIntro] == nil)
    }

    /// Settings from a menu or a field, saved, read back at the next start, and turned into the game's environment.
    static func launch(_ s: Settings) throws -> [String: String] {
        try LaunchProfile().restore(JSONEncoder().encode(s)).environment
    }

    /// Every value that All switches offers arrives as it was chosen, or the page names the option that decides it.
    static func switchesReachTheGame(_ c: Catalogue) {
        let elsewhere = PadOptions.keys.union(allOptions.map(\.id))
            .union(["WINMAC_GAME_DIR", "WINMAC_TITLE_PROFILE", "WINMAC_CACHE_DIR", "WINMAC_GPU", "WINMAC_GAME_EXE"])
        let arm64 = Settings.arm64Supported
        defer { Settings.arm64Supported = arm64 }
        Settings.arm64Supported = true
        let around: [[String: String]] = [
            [:], ["RAYS": "0"], ["RAYS": "1"], ["RAYS": "compute"], ["RAYS": "hybrid"], ["WINMAC_KEYMAP": "xbox"],
            [upscaler.id: "temporal"], [upscaler.id: "fsr4-full"], [wineRuntime.id: "arm64-fex"], [wineRuntime.id: "arm64-crossarch"]
        ]
        for info in c.switches where !elsewhere.contains(info.key) {
            for values in around {
                for value in info.choices ?? ["", "0", "1.5,2"] {
                    var s = Settings()
                    s.values = values
                    s.extra[info.key] = value
                    let sent = try! launch(s)[info.key]
                    if let decider = s.decider(info.key) {
                        precondition(allOptions.contains { $0.id == decider.id }, info.key)
                    } else if Settings.onWhenSet.contains(info.key) && value == "0" {
                        precondition(sent == nil, "\(info.key): Off would turn it on")
                    } else {
                        precondition(sent == value, "\(info.key)=\(value) with \(values) became \(sent ?? "nothing")")
                    }
                    s.extra[info.key] = nil
                    let without = s
                    s.extra[info.key] = value
                    s.extra[info.key] = nil
                    precondition(s.environment == without.environment, "\(info.key) stays after the default is chosen again")
                }
            }
        }
        var own = Settings()
        own.extra["WINMAC_NOT_IN_THE_LIST"] = "7"
        precondition(try! launch(own)["WINMAC_NOT_IN_THE_LIST"] == "7")
        // The decided switches are named, and free again once the option that decides them changes.
        own.values = ["RAYS": "1"]
        precondition(own.decider("WINMAC_AMBIENT")?.id == "RAYS" && own.decider("WINMAC_FSR4")?.id == upscaler.id)
        precondition(own.decider("WINMAC_REDSTONE_FG")?.id == "WINMAC_METALFX_FG")
        own.values = [upscaler.id: "temporal"]
        precondition(own.decider("WINMAC_AMBIENT") == nil && own.decider("WINMAC_FSR4") == nil && own.decider("WINMAC_ARM64_TRANSLATOR") == nil)
    }

    /// Every choice of Settings and Controls arrives, or the row says why the option is not used.
    static func optionsReachTheGame() {
        let before = (Settings.arm64Supported, Settings.frameGeneration, Settings.neuralEngine)
        defer { (Settings.arm64Supported, Settings.frameGeneration, Settings.neuralEngine) = before }
        let around: [[String: String]] = [
            [:], ["RAYS": "0"], ["RAYS": "1"], ["RAYS": "compute"], ["RAYS": "hybrid"], ["WINMAC_KEYMAP": "xbox"],
            [upscaler.id: "temporal"], [upscaler.id: "spatial"], ["WINMAC_METALFX_FG": "0"],
            ["WINMAC_METALFX_FG": "3"], ["WINMAC_METALFX_FG": "3", wineRuntime.id: "arm64-fex"]
        ]
        for new in [true, false] {
            (Settings.arm64Supported, Settings.frameGeneration, Settings.neuralEngine) = (new, new, new)
            for option in allOptions {
                for values in around where values[option.id] == nil {
                    for (value, _) in option.choices {
                        var s = Settings()
                        s.values = values
                        s.extra["WINMAC_SHADERS_DIR"] = "/shaders"
                        s.values[option.id] = value
                        let env = try! launch(s)
                        let reason = s.inactiveReason(option.id)
                        precondition((reason == nil) == s.active.contains { $0.id == option.id }, option.id)
                        precondition(reason?.contains("other settings") != true, "\(option.id): no reason of its own")
                        if reason != nil { continue }
                        switch option.id {
                        case upscaler.id where value.hasPrefix("fsr4-"):
                            precondition(env["WINMAC_FSR4_MODE"] == String(value.dropFirst(5)) && env[upscaler.id] == "temporal")
                        case "WINMAC_CONSOLE" where value == "ps5-pro":
                            precondition(env[option.id] == "series-x" && env["WINMAC_PRO_LOOK"] == (Settings.proLook ? "1" : nil))
                        case "WINMAC_METALFX_FG" where value == "3":
                            precondition(env[option.id] == "1" && env["WINMAC_REDSTONE_FG"] == "1")
                        case "WINMAC_KEYMAP" where value == "playstation":
                            precondition(env[option.id] == "pc" && env["WINMAC_PROMPTS"] == "playstation")
                        case wineRuntime.id where value == "rosetta":
                            precondition(env["WINMAC_WINE_ARM64"] == nil && env["WINMAC_ARM64_TRANSLATOR"] == nil)
                        case wineRuntime.id:
                            precondition(env["WINMAC_ARM64_TRANSLATOR"] == String(value.dropFirst(6)) && env["WINMAC_WINE_ARM64"] == "1")
                        case _ where Settings.onWhenSet.contains(option.id) && value == "0":
                            precondition(env[option.id] == nil, "\(option.id): Off would turn it on")
                        default:
                            precondition(env[option.id] == value, "\(option.id)=\(value) with \(values) became \(env[option.id] ?? "nothing")")
                        }
                    }
                }
            }
        }
    }

    static func facts(_ c: Catalogue) {
        var mine = Settings()
        mine.values = ["WINMAC_OUTPUT": "2304x1440", "RAYS": "1", "WINMAC_MOUSE_SENS": "2", "WINMAC_WINE_RUNTIME": "arm64-fex"]
        mine.extra = ["WINMAC_CONES_SMOOTH": "1"]
        let list = ConfigFacts.changes(applying: ["WINMAC_OUTPUT": "1280x720", "RAYS": "1", "WINMAC_CROWD_DENSITY": "0.2", "WINMAC_METALFX_FG": "1",
                                                  "WINMAC_F16_LEAN": "0"], to: mine, in: c)
        // Hardware rays stay, a value that is the default changes nothing, and controls and the runtime are the player's own.
        precondition(list.map(\.id) == ["WINMAC_OUTPUT", "WINMAC_CROWD_DENSITY", "WINMAC_F16_LEAN", "WINMAC_CONES_SMOOTH"], "\(list.map(\.id))")
        precondition(list[0].from == "2304 × 1440 (16:10)" && list[0].to == "1280 × 720" && list[1].to == "20%" && list[1].from == "50% (default)")
        precondition(list[2].to == "Off" && list[3].from == "On" && list[3].to == "Off (default)" && list[3].name == "Smoother contact shadows")
        precondition(ConfigFacts.difference(from: mine, to: mine, in: c).isEmpty)

        // AMD Redstone in a shared config is one choice, there and back.
        let macOS26 = Settings.frameGeneration
        Settings.frameGeneration = true
        var redstone = Settings()
        redstone.values["WINMAC_METALFX_FG"] = "3"
        let sent = ConfigMapping.switches(from: redstone)
        precondition(sent["WINMAC_METALFX_FG"] == "1" && sent["WINMAC_REDSTONE_FG"] == "1")
        let change = ConfigFacts.changes(applying: sent.merging(["WINMAC_REDSTONE_NEURAL": "1"]) { a, _ in a }, to: Settings(), in: c)
        precondition(change.map { "\($0.name): \($0.from) -> \($0.to)" } == ["Frame generation: MetalFX (default) -> AMD Redstone"], "\(change)")
        Settings.frameGeneration = macOS26

        // The Play page names what is the player's own, and leaves the controls out of it.
        let own = ConfigFacts.own(mine, in: c)
        precondition(own.goal.map(\.id) == ["WINMAC_OUTPUT", "RAYS"] && own.others.map(\.id) == ["WINMAC_CONES_SMOOTH"], "\(own)")
        precondition(ConfigFacts.own(Settings(), in: c).goal.isEmpty && ConfigFacts.own(Settings(), in: c).others.isEmpty)

        let shared = builtinConfigs
        let output = ConfigFacts.popular("WINMAC_OUTPUT", in: shared, catalogue: c)
        precondition(output.map(\.count).reduce(0, +) == shared.count && output.first!.value == "Default" && output.first!.count == 3, "\(output)")
        precondition(ConfigFacts.popular("WINMAC_MOUSE_SENS", in: shared, catalogue: c).isEmpty, "controls are not shared")
        precondition(ConfigFacts.popular("RAYS", in: [], catalogue: c).isEmpty)

        let file = FileManager.default.temporaryDirectory.appendingPathComponent("winmac-cache-\(getpid())/list.json")
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        precondition(ConfigCache.load(from: file).isEmpty)
        ConfigCache.save(shared, to: file)
        precondition(ConfigCache.load(from: file) == shared)
    }

    static func goals(_ c: Catalogue) {
        let options = Dictionary(uniqueKeysWithValues: allOptions.map { ($0.id, $0) })
        precondition(Goal.managed.allSatisfy { options[$0] != nil })
        for goal in Goal.all {
            for (key, value) in goal.values {
                precondition(Goal.managed.contains(key), "\(goal.id) sets \(key), which it would not put back")
                precondition(options[key]!.choices.contains { $0.0 == value }, "\(goal.id): \(key)=\(value) is not a choice")
            }
            var own = Settings()
            own.exe = "/games/game.exe"
            own.values = ["WINMAC_HDR": "1", "WINMAC_KEYMAP": "xbox", "WINMAC_CROWD_DENSITY": "1.5"]
            own.extra = ["WINMAC_KEPT_MIPS_MB": "512"]
            let after = goal.apply(to: own, ram: 24)
            precondition(Goal.current(after) == goal, goal.id)
            precondition(after.exe == own.exe && after.extra == own.extra)
            precondition(after.values["WINMAC_HDR"] == "1" && after.values["WINMAC_KEYMAP"] == "xbox")
            precondition(after.values["WINMAC_SET"] == nil && goal.apply(to: own, ram: 16).values["WINMAC_SET"] == "16gb")
            precondition(Goal.current(goal.apply(to: own, ram: 16)) == goal, "the memory preset must not hide the goal")
            if let size = after.values["WINMAC_OUTPUT"] { precondition(after.supportsOutput(size), goal.id) }
            precondition(goal.apply(to: after, ram: 24).values == after.values)
        }
        precondition(Goal.current(Settings())?.id == "smooth", "a fresh install plays at 1080p without rays")
        var own = Settings()
        own.values["WINMAC_DRAW_SCALE"] = "1.2"
        precondition(Goal.current(own) == nil)
    }

    /// The three choices of Play on every kind of Mac.
    static func plans(_ c: Catalogue) {
        func plan(_ family: Int?, _ ram: Int, fanless: Bool = false) -> Plan { .of(c.chips, family: family, ram: ram, fanless: fanless) }
        for family in c.chips.families {
            for ram in [8, 16, 18, 24, 32, 48, 128] {
                for fanless in [false, true] {
                    let p = plan(family.family, ram, fanless: fanless)
                    let goals = Plan.Choice.allCases.map(p.goal)
                    precondition(Set([p.fps, p.balanced, p.picture]) == Set(goals.map(\.id)), "\(family.label): a plan names a goal that is not there")
                    precondition(Set(goals.map(\.id)).count == 3, "\(family.label) \(ram) GB: two choices do the same")
                    precondition(goals.allSatisfy { ram >= $0.minGB || fanless }, "\(family.label) \(ram) GB")
                    precondition(family.hardwareRays || !goals.contains(where: \.rays), "\(family.label) has no hardware rays")
                    precondition((p.sure == .measured) == (p.on != nil), "a measured plan says on which Mac")
                    for choice in Plan.Choice.allCases {
                        let after = p.apply(choice, to: Settings(), ram: ram)
                        precondition(p.choice(after) == choice)
                        precondition((after.values[Plan.steadyKey] == "60") == (p.steady == true && choice == p.recommended))
                        precondition(p.follows(after, ram: ram) == (choice == p.recommended))
                        let set = after.values.merging(after.extra) { a, _ in a }
                        precondition(c.chips.harmful(set, family: family.family).isEmpty, "\(family.label): a recommended switch did harm there")
                    }
                }
            }
            precondition(c.chips.harmful(MemoryTest.switches, family: family.family).isEmpty)
            for item in (family.avoid ?? []) + (c.chips.avoid ?? []) {
                precondition(c[item.key] != nil && !item.values.isEmpty && !item.why.isEmpty, item.key)
                precondition(!item.values.contains(c[item.key]!.defaultValue(family: family.family)), "\(item.key) is the default on \(family.label)")
            }
        }
        precondition(plan(10, 24).recommended == .balanced && plan(10, 24).goal(.balanced).id == "balanced")
        precondition(plan(10, 32, fanless: true).recommended == .fps && plan(10, 16).goal(.fps).id == "cool")
        precondition(plan(9, 36).goal(plan(9, 36).recommended).id == "smooth" && plan(9, 18).goal(.fps).id == "cool")
        precondition(plan(7, 32).goal(plan(7, 32).recommended).id == "smooth" && plan(nil, 64).goal(.balanced).id == "smooth")

        // A player's own frame generation stays.
        var own = Settings()
        own.values[generatedFrames.id] = "0"
        precondition(plan(10, 24).apply(.balanced, to: own, ram: 24).values[Plan.steadyKey] == nil)
        own.values = [Plan.steadyKey: "120"]
        precondition(plan(10, 24).apply(.balanced, to: own, ram: 24).values[Plan.steadyKey] == "120")

        precondition(c.chips.harmful(["WINMAC_MTL4_ALIAS_VISIBILITY": "1", "WINMAC_METAL_DEFER_LAZY": "1"], family: 9).count == 2)
        precondition(c.chips.harmful(["WINMAC_MTL4_ALIAS_VISIBILITY": "1", "WINMAC_MTL4_ALIAS_BEFORE": "encoder"], family: 10).isEmpty)

        // The memory test: on, off, and the settings are as before. It is offered on small Macs only, and never on by itself.
        precondition(MemoryTest.switches.allSatisfy { c[$0.key] != nil })
        for set in [nil, "16gb"] as [String?] {
            var s = Settings()
            s.values["WINMAC_SET"] = set
            let on = MemoryTest.set(true, in: s), off = MemoryTest.set(false, in: on)
            precondition(MemoryTest.on(on) && !MemoryTest.on(s) && off.values == s.values && off.extra == s.extra)
            precondition((on.chosen("WINMAC_METAL_GOVERNOR") == "1") == (set == nil))
        }
        precondition(MemoryTest.offered(family: 9, ram: 18) && !MemoryTest.offered(family: 9, ram: 24) && !MemoryTest.offered(family: 7, ram: 16))
    }

    /// The tuning guide names settings and values that exist, and its buttons come to an end.
    static func guide(_ c: Catalogue) {
        let options = Dictionary(uniqueKeysWithValues: allOptions.map { ($0.id, $0) })
        for goal in TuneGoal.allCases {
            let steps = TuneStep.all(goal)
            precondition(Set(steps.map(\.id)).count == steps.count)
            for step in steps {
                guard case let .ladder(keys, values) = step.action else { continue }
                for key in keys {
                    precondition(c[key] != nil, key)
                    for case let value? in values where value != "0" || options[key]?.choices.contains(where: { $0.0 == "0" }) == true {
                        precondition(options[key]?.choices.contains { $0.0 == value } ?? (c[key]!.choices?.contains(value) ?? true), "\(key)=\(value)")
                    }
                }
                var s = Settings()
                s.values["WINMAC_CONSOLE"] = "series-x"
                s = TuneStep.take(keys, values[0], in: s)
                var presses = 0
                while let next = TuneStep.next(keys, values, from: s) {
                    s = TuneStep.take(keys, next, in: s)
                    presses += 1
                    precondition(presses < values.count, "\(step.name) has no end")
                }
                precondition(presses == values.count - 1, "\(goal.name), \(step.name): \(presses) presses")
            }
        }
        // A value of the player's own goes to the next step in the same direction.
        var s = Settings()
        s.values["WINMAC_UPSCALER_MODE"] = "52%"
        precondition(TuneStep.next(["WINMAC_UPSCALER_MODE"], ["quality", nil, "50%", "44%"], from: s) == .some("50%"))
        precondition(TuneStep.next(["WINMAC_UPSCALER_MODE"], ["44%", "50%", nil, "quality"], from: s) == .some(nil))
        s.values["WINMAC_OUTPUT"] = "1728x1080"
        precondition(TuneStep.next(["WINMAC_OUTPUT"], ["3840x2160", "2304x1440", "1920x1080", "1280x720"], from: s) == .some("1280x720"))
        let small = TuneStep.steps(.picture, plan: plan16, family: c.chips.families.first { $0.family == 8 }, ram: 16, hdr: false)
        precondition(small.map(\.id) == ["upscaler", "render"])
    }

    private static let plan16 = Plan(minGB: 0, recommended: .fps, fps: "cool", balanced: "smooth", picture: "clear", sure: .untested)
}
