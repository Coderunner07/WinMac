// swiftc tools/macos/launcher/{Launch,CommunityModel}.swift tools/macos/tests/CommunityTests.swift -o target/test-community && target/test-community
import Foundation

@main
struct CommunityTests {
    static func fileTests() throws {
        let frameGeneration = Settings.frameGeneration, proLook = Settings.proLook
        Settings.frameGeneration = true
        defer { Settings.frameGeneration = frameGeneration; Settings.proLook = proLook }
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }
        let file = dir.appendingPathComponent("graphics.json")
        let suite = "winmac.test." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let profile = try LaunchProfile()
        let output = "WINMAC_OUTPUT"
        let fg = "WINMAC_METALFX_FG"
        var local = Settings(exe: "/private/game.exe", folder: "/private", profile: "/private/game.toml", keepLog: true)
        local.values = [wineRuntime.id: "arm64-fex", "WINMAC_KEYMAP": "xbox", "WINMAC_MOUSE_SENS": "2",
                        "WINMAC_DUALSENSE": "1", "WINMAC_SETTINGS_MENU": "0", "WINMAC_PRIVATE": "secret", fg: "0"]
        local.extra = ["WINMAC_WINE_PATH": "/private/wine", "WINMAC_HOTKEY": "F2", "WINMAC_SECRET": "secret"]
        let original = try JSONEncoder().encode(local)
        defaults.set(original, forKey: profile.key)
        var source = Settings()
        source.values = [output: "1728x1080", upscaler.id: "fsr4-full", "RAYS": "compute", renderQuality.id: "55%"]
        var expected = local
        expected.values[fg] = nil
        expected.values.merge(source.values) { _, v in v }
        let supported = ConfigFile.Support(fsrInstalled: true, reducedGrid: true, hardwareRays: true)
        let unsupported = ConfigFile.Support(fsrInstalled: false, reducedGrid: false, hardwareRays: false)
        try ConfigFile.export(expected, support: supported, to: file)
        let data = try Data(contentsOf: file)
        try ConfigFile.export(source, support: supported, to: file)
        let clean = try Data(contentsOf: file)
        precondition(data == clean, "private settings leaked")
        let exported = try JSONSerialization.jsonObject(with: data) as! [String: Any]
        let fields = exported["values"] as! [String: Any]
        precondition(fields.count == 20 && fields[fg] is NSNull && fields["RAYS"] as? String == "compute")
        let doc = try ConfigFile.read(file)
        func preview(_ doc: ConfigFile, fsr: Bool = true, grid: Bool = true) throws -> ConfigFile.Preview {
            try doc.preview(local, support: .init(fsrInstalled: fsr, reducedGrid: grid, hardwareRays: true))
        }
        let plan = try preview(doc)
        precondition(Set(plan.changes.map(\.id)) == Set(source.values.keys).union([fg]))
        // Cancelling discards this value. Opening a file and computing the diff have no side effects.
        precondition(defaults.data(forKey: profile.key) == original)
        func fails(line: Int = #line, _ block: () throws -> Void) {
            do { try block(); preconditionFailure("unexpected success at line \(line)") } catch {}
        }
        fails { _ = try preview(doc, fsr: false) }
        func parse(_ json: String) throws -> ConfigFile {
            try Data(json.utf8).write(to: file)
            return try ConfigFile.read(file)
        }
        func patch(_ values: String) throws -> ConfigFile {
            try parse(#"{"version":1,"values":{\#(values)}}"#)
        }
        // Disabled choices can still have old values in Settings, but cannot be set by a file.
        var dormant = local
        dormant.values["WINMAC_METALFX_FG_CLEAN"] = "1"
        dormant.values[upscaler.id] = "fsr4-lite"
        try ConfigFile.export(dormant, support: supported, to: file)
        let active = try preview(ConfigFile.read(file))
        precondition(active.changes.isEmpty)

        // Reject non-files, invalid encodings, oversized documents and malformed objects.
        fails { _ = try ConfigFile.read(dir) }
        let pipe = dir.appendingPathComponent("pipe.json")
        precondition(mkfifo(pipe.path, 0o600) == 0)
        fails { _ = try ConfigFile.read(pipe) }
        let empty = #"{"version":1,"values":{}}"#
        let limit = empty + String(repeating: " ", count: 65536 - empty.utf8.count)
        let noChanges = try preview(parse(limit))
        precondition(noChanges.changes.isEmpty)
        fails { _ = try parse(limit + " ") }
        for bad in [Data([0xff]), empty.data(using: .utf16LittleEndian)!] {
            try bad.write(to: file)
            fails { _ = try ConfigFile.read(file) }
        }
        for bad in [#"{"version":1,"values":[]}"#, #"{"version":1,"values":null}"#,
                    #"{"version":1,"version":1,"values":{}}"#, #"{"version":1,"values":{},}"#,
                    #"{"version":1.0000000000000000000001,"values":{}}"#, "{", "[]", "{}", #"{"version":1}"#, #"{"values":{}}"#, #"{"version":2,"values":{}}"#,
                    #"{"version":true,"values":{}}"#, #"{"version":1,"values":{},"exe":"x"}"#] {
            fails { _ = try parse(bad) }
        }
        for key in ConfigMapping.personal.union(ConfigMapping.machine).union(local.extra.keys)
            .union(["WINMAC_APP", "WINMAC_SKIP_INTRO", "WINMAC_METAL_QUIT_KEY", "WINMAC_HDR", "WINMAC_PRO_LOOK",
                    "WINMAC_FSR4_MODE", "WINMAC_DIAGNOSTICS", "WINMAC_PRIVATE", "WINMAC_SETTINGS_MENU", "extra", "folder", "profile", "keepLog"]) {
            fails { _ = try patch("\"RAYS\":\"0\",\"\(key)\":null") }
        }
        for bad in [#""RAYS":false"#, #""RAYS":[] "#, #""RAYS":{}"#, #""RAYS":"0","R\u0041YS":"1""#,
                    #""WINMAC_UPSCALER_MODE":"43%""#, #""WINMAC_FIDELITYFX_METALFX":"fsr4-lite""#, #""RAYS":"0","RAYS":"1""#,
                    #""RAYS":"$(touch malicious)""#, #""RAYS":1"#, #""WINMAC_OUTPUT":"4000x1""#,
                    #""WINMAC_OUTPUT":"3840x2160""#, #""WINMAC_METALFX_FG_CLEAN":"1""#,
                    #""WINMAC_FIDELITYFX_METALFX":"fsr4-full-rg""#] {
            fails { _ = try preview(patch(bad), grid: false) }
        }

        // A partial file changes only the keys supplied, even when clearing an explicit default.
        let partial = try preview(patch(#""WINMAC_OUTPUT":"1280x720""#))
        precondition(partial.changes.map(\.id) == [output] && partial.settings.values[fg] == "0")
        let reset = try preview(patch(#""WINMAC_METALFX_FG":null"#))
        precondition(reset.changes.map(\.id) == [fg] && reset.settings.values[fg] == nil)
        var explicit = local
        explicit.values["RAYS"] = "0"
        let automatic = try patch(#""RAYS":null"#).preview(explicit, support: unsupported)
        precondition(automatic.changes.map(\.id) == ["RAYS"] && automatic.settings.values["RAYS"] == nil)

        // Match the current menu and check availability again after the preview.
        let wide = try preview(patch(#""WINMAC_OUTPUT":"2304x1440","WINMAC_UPSCALER_MODE":"44%""#))
        precondition(wide.settings.values[output] == "2304x1440")
        Settings.proLook = true
        let pro = try patch(#""WINMAC_CONSOLE":"ps5-pro","WINMAC_OUTPUT":"3840x2160""#)
        let look = try preview(pro)
        precondition(look.settings.environment["WINMAC_PRO_LOOK"] == "1")
        fails { _ = try patch(#""WINMAC_CONSOLE":null"#).preview(look.settings, support: supported) }
        Settings.proLook = false
        fails { _ = try preview(pro) }
        fails { _ = try look.confirmed(local, support: supported) }

        // Simulate a default export on macOS 26 and its import on macOS 15.
        let cleanup = "WINMAC_METALFX_FG_CLEAN"
        try ConfigFile.export(Settings(), support: supported, to: file)
        let modernDefaults = try ConfigFile.read(file)
        let enable = try preview(patch(#""WINMAC_METALFX_FG":"1""#))
        Settings.frameGeneration = false
        let cleared = try modernDefaults.preview(dormant, support: unsupported)
        precondition(Set(cleared.changes.map(\.id)) == [fg, cleanup, upscaler.id])
        let confirmed = try cleared.confirmed(dormant, support: unsupported)
        precondition(confirmed.settings.values[fg] == nil && confirmed.settings.values[cleanup] == nil)
        let omitted = try patch(#""RAYS":"compute""#).preview(dormant, support: unsupported)
        precondition(omitted.settings.values[fg] == "0" && omitted.settings.values[cleanup] == "1")
        for key in [fg, cleanup] {
            for value in ["\"0\"", "\"1\"", "false", "1"] {
                fails { _ = try preview(patch("\"\(key)\":\(value)")) }
            }
        }
        fails { _ = try enable.confirmed(local, support: supported) }
        let older = try preview(doc)
        precondition(older.settings.values == expected.values && older.changes.contains { $0.id == fg })
        Settings.frameGeneration = true
        fails { _ = try patch(#""RAYS":"1""#).preview(local, support: unsupported) }

        // Full models round-trip at 1080p. The next larger menu size is valid only with other upscalers.
        var boundary = source
        for model in ["fsr4-full", "fsr4-full-exact", "fsr4-full-lossy", "fsr4-full-rg"] {
            boundary.values[upscaler.id] = model
            boundary.values[output] = "1920x1080"
            try ConfigFile.export(boundary, support: supported, to: file)
            let imported = try ConfigFile.read(file).preview(Settings(), support: supported)
            precondition(imported.settings.values == boundary.values)
            let savedFile = try Data(contentsOf: file)
            boundary.values[output] = "2304x1440"
            fails { try ConfigFile.export(boundary, support: supported, to: file) }
            let afterFailure = try Data(contentsOf: file)
            precondition(savedFile == afterFailure)
            fails { _ = try preview(patch(#""WINMAC_OUTPUT":"2304x1440","WINMAC_FIDELITYFX_METALFX":"\#(model)""#)) }
        }
        boundary.values[upscaler.id] = "fsr4-lite-pixfix"
        try ConfigFile.export(boundary, support: supported, to: file)
        let lite = try ConfigFile.read(file).preview(Settings(), support: supported)
        precondition(lite.settings.values == boundary.values)
        fails { try ConfigFile.export(source, support: unsupported, to: file) }
        var newer = local
        newer.folder = "/new/location"
        newer.extra["WINMAC_PRIVATE"] = "new"
        let checked = try plan.confirmed(newer, support: supported)
        precondition(checked.settings.folder == newer.folder && checked.settings.extra == newer.extra)
        newer.values[output] = "1280x720"
        fails { _ = try plan.confirmed(newer, support: supported) }
        fails { _ = try plan.confirmed(local, support: unsupported) }

        // A failure must keep the previous data or the absence of a profile.
        defaults.set("unrecognized", forKey: "other")
        fails { try plan.save(to: defaults, key: "other") }
        precondition(defaults.string(forKey: "other") == "unrecognized")
        fails { try plan.save(to: defaults, key: profile.key, flush: { false }) }
        precondition(defaults.data(forKey: profile.key) == original)
        fails { try plan.save(to: defaults, key: "absent", flush: { false }) }
        precondition(defaults.object(forKey: "absent") == nil)
        fails {
            try plan.save(to: defaults, key: profile.key, flush: {
                defaults.removeObject(forKey: profile.key)
                return true
            })
        }
        precondition(defaults.data(forKey: profile.key) == original)

        try plan.save(to: defaults, key: profile.key)
        let restored = profile.restore(defaults.data(forKey: profile.key))
        precondition(restored.values == expected.values && restored.extra == local.extra)
        precondition(restored.exe == local.exe && restored.folder == local.folder && restored.profile == local.profile && restored.keepLog)
        try ConfigFile.export(restored, support: supported, to: file)
        let roundTrip = try Data(contentsOf: file)
        precondition(roundTrip == data)
        try fm.setAttributes([.posixPermissions: 0], ofItemAtPath: file.path)
        fails { _ = try ConfigFile.read(file) }
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        try fm.setAttributes([.posixPermissions: 0o500], ofItemAtPath: dir.path)
        defer { try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path) }
        fails { try ConfigFile.export(local, support: supported, to: file) }
        let unchanged = try Data(contentsOf: file)
        precondition(unchanged == data)
        print("Configuration file tests passed")
    }

    static func main() throws {
        try fileTests()
        // The built-in sets mirror tools/community/seed.sql: ids unique, every switch shareable and shell-safe.
        precondition(!builtinConfigs.isEmpty, "built-in configs are missing")
        precondition(Set(builtinConfigs.map(\.id)).count == builtinConfigs.count, "duplicate config id")
        for config in builtinConfigs {
            precondition(!config.name.isEmpty, "\(config.id) has no name")
            precondition(config.switches.count > 3, "\(config.id) lost its switches")
            for (key, value) in config.switches {
                precondition(SwitchLine.validKey(key), "\(config.id) has an invalid key \(key)")
                precondition(SwitchLine.safeValue(value), "\(config.id) has an unsafe value for \(key)")
                precondition(!ConfigMapping.personal.contains(key), "\(config.id) carries the player's control \(key)")
            }
            precondition(!config.line.contains(where: \.isNewline), "\(config.id) line is not one line")
        }

        // The line round-trips, and pasted text with export, double quotes and a script path still reads.
        let sample = ["RAYS": "1", "WINMAC_OUTPUT": "1920x1080", "WINMAC_UPSCALER_MODE": "55%", "WINMAC_KEYS": ""]
        precondition(SwitchLine.format(sample) == "RAYS='1' WINMAC_KEYS='' WINMAC_OUTPUT='1920x1080' WINMAC_UPSCALER_MODE='55%'")
        precondition(SwitchLine.parse(SwitchLine.format(sample)) == sample, "line does not round-trip")
        let pasted = SwitchLine.parse("export RAYS=1 \\\n WINMAC_OUTPUT=\"1280x720\"; FOO=bar tools/macos/repro-native.sh game.exe")
        precondition(pasted == ["RAYS": "1", "WINMAC_OUTPUT": "1280x720"], "pasted line: \(pasted)")
        precondition(!SwitchLine.safeValue("$(id)") && !SwitchLine.safeValue("a b") && !SwitchLine.safeValue("x'y"))
        precondition(SwitchLine.safeValue("0.5") && SwitchLine.safeValue("55%") && SwitchLine.safeValue("1920x1080"))

        // GPU families follow Apple's: M1 = 7, M2 = 8, M3/M4 = 9, M5 = 10.
        precondition(MacHardware.family(of: "M1 Max") == 7 && MacHardware.family(of: "M2") == 8)
        precondition(MacHardware.family(of: "M3 Pro") == 9 && MacHardware.family(of: "M4") == 9)
        precondition(MacHardware.family(of: "M5 Pro") == 10 && MacHardware.family(of: "Intel") == nil)

        // Matching: the same chip first, then the family, then sets for any Mac.
        let m5 = builtinConfigs.first { $0.id == "c_m5prorays1" }!
        let m1 = builtinConfigs.first { $0.id == "c_m1max32bal" }!
        let any16 = builtinConfigs.first { $0.id == "c_16gb1080bl" }!
        precondition(m5.fits(family: 10, ram: 24) && !m5.fits(family: 9, ram: 24) && !m5.fits(family: 10, ram: 16))
        precondition(any16.fits(family: 8, ram: 16) && !any16.fits(family: 8, ram: 32))
        let onM5 = builtinConfigs.sorted { $0.matchScore(chip: "M5 Pro", family: 10, ram: 24) > $1.matchScore(chip: "M5 Pro", family: 10, ram: 24) }
        precondition(onM5.first?.id == "c_m5prorays1")
        let onM1 = builtinConfigs.sorted { $0.matchScore(chip: "M1 Max", family: 7, ram: 32) > $1.matchScore(chip: "M1 Max", family: 7, ram: 32) }
        precondition(onM1.first?.id == "c_m1max32bal")
        precondition(m1.matchScore(chip: "M2", family: 8, ram: 16) < any16.matchScore(chip: "M2", family: 8, ram: 16))

        // Switches that name this Mac's folders and files stay when a config is applied, and are never shared.
        let local = ["WINMAC_DATA_DIR": "/Volumes/Games/saves", "WINMAC_SAVES_FOLDER": "0", "WINMAC_CONFIG": "mine.toml"]
        var tied = Settings()
        tied.extra = local
        let foreign = m5.switches.merging(["WINMAC_DATA_DIR": "x", "WINMAC_SAVES_FOLDER": "1", "WINMAC_CONFIG": "x.toml"]) { $1 }
        precondition(ConfigMapping.apply(foreign, to: tied).extra == local, "this Mac's folders must stay")
        precondition(SavedConfig(name: "Saved", switches: foreign).apply(to: tied).extra == local, "this Mac's folders must stay")
        precondition(ConfigMapping.switches(from: tied).keys.allSatisfy { local[$0] == nil }, "this Mac's folders must not be shared")

        // Applying the maintainer's set: FSR 4 Lite and Balanced are the launcher's defaults, so they stay unset.
        var mine = Settings()
        mine.exe = "/game.exe"
        mine.folder = "/games"
        mine.values["WINMAC_MOUSE_SENS"] = "2"
        mine.values["WINMAC_DEPTH_OF_FIELD"] = "0"
        mine.extra["WINMAC_SOMETHING_OLD"] = "1"
        let applied = ConfigMapping.apply(m5.switches, to: mine)
        precondition(applied.exe == "/game.exe" && applied.folder == "/games", "the game must stay")
        precondition(applied.values["WINMAC_MOUSE_SENS"] == "2", "the player's controls must stay")
        precondition(applied.values["WINMAC_DEPTH_OF_FIELD"] == nil && applied.extra["WINMAC_SOMETHING_OLD"] == nil,
                     "the old launch options must go")
        precondition(applied.values["RAYS"] == "1" && applied.values["WINMAC_OUTPUT"] == "1920x1080")
        precondition(applied.values[upscaler.id] == nil && applied.values[renderQuality.id] == nil, "defaults stay unset")
        precondition(applied.extra.isEmpty, "unexpected custom switches: \(applied.extra)")
        let env = applied.environment
        precondition(env["WINMAC_FSR4"] == "412" && env["WINMAC_FSR4_MODE"] == "lite" && env[upscaler.id] == "temporal")

        // FSR 4 off becomes MetalFX temporal; unknown switches become Advanced overrides; controls are ignored.
        let off = ConfigMapping.apply(any16.switches.merging(["WINMAC_PROMPTS": "xbox"]) { $1 }, to: Settings())
        precondition(off.values[upscaler.id] == "temporal" && off.environment["WINMAC_FSR4"] == nil)
        precondition(off.values["WINMAC_SET"] == "16gb" && off.extra["WINMAC_SHADOW_26"] == "1")
        precondition(off.values["WINMAC_PROMPTS"] == nil, "a shared config must not change controls")
        let full = ConfigMapping.apply(["WINMAC_FSR4": "1", "WINMAC_FSR4_MODE": "full"], to: Settings())
        precondition(full.values[upscaler.id] == "fsr4-full")

        // The PS5 Pro look is shared as Series X and its switch, and comes back as one choice, or as Series X on a Mac too small for it.
        let look = Settings.proLook
        Settings.proLook = true
        var pro = Settings()
        pro.values["WINMAC_CONSOLE"] = "ps5-pro"
        let sent = ConfigMapping.switches(from: pro)
        precondition(sent["WINMAC_CONSOLE"] == "series-x" && sent["WINMAC_PRO_LOOK"] == "1")
        for big in [true, false] {
            Settings.proLook = big
            let back = ConfigMapping.apply(sent, to: Settings())
            precondition(back.values["WINMAC_CONSOLE"] == (big ? "ps5-pro" : "series-x") && back.extra["WINMAC_PRO_LOOK"] == nil)
        }
        Settings.proLook = look

        // Sharing the current options leaves out the game folder, the controls and what the launcher adds itself.
        var current = applied
        current.profile = "x"
        current.keepLog = true
        current.extra["WINMAC_SHADERS_DIR"] = "/Users/me/shaders"
        let shared = ConfigMapping.switches(from: current)
        for key in ["WINMAC_GAME_DIR", "WINMAC_TITLE_PROFILE", "WINMAC_METAL_HITCH_MS", "WINMAC_GPU", "RAYS_PLUS",
                    "WINMAC_SHADERS_DIR", "WINMAC_MOUSE_SENS"] {
            precondition(shared[key] == nil, "\(key) must not be shared")
        }
        precondition(shared["RAYS"] == "1" && shared["WINMAC_OUTPUT"] == "1920x1080" && shared["WINMAC_FSR4"] == "412")
        // ...and applying what was shared gives the same launch options back.
        let again = ConfigMapping.apply(shared, to: mine)
        precondition(again.values.filter { $0.key != "WINMAC_MOUSE_SENS" } == applied.values.filter { $0.key != "WINMAC_MOUSE_SENS" })

        // Saved configs: several, one backup at a time, restored as saved.
        let suite = "winmac.community.tests.\(getpid())"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = SavedConfigs(defaults: defaults)
        store.add(SavedConfig(name: "Mine", from: applied))
        store.add(SavedConfig(name: "Before A", from: mine, backup: true))
        store.add(SavedConfig(name: "Before B", from: mine, backup: true))
        store.add(SavedConfig(name: "Imported", switches: any16.switches))
        let reloaded = SavedConfigs(defaults: defaults)
        precondition(reloaded.items.map(\.name) == ["Imported", "Before B", "Mine"], "\(reloaded.items.map(\.name))")
        precondition(reloaded.items[2].apply(to: mine).values == applied.values)
        // A config saved while WINMAC_APP was a custom value sets the option, so that its menu can turn it off.
        var byHand = Settings()
        byHand.extra = ["WINMAC_APP": "1"]
        // So does a config saved while the frame generation multiplier was a custom value.
        var oldFactor = Settings()
        oldFactor.extra = ["WINMAC_METALFX_FG_FACTOR": "3"]
        var factor = SavedConfig(name: "Factor", from: oldFactor).apply(to: Settings())
        precondition(factor.extra.isEmpty && factor.values["WINMAC_METALFX_FG_FACTOR"] == "3")
        factor.values["WINMAC_METALFX_FG_FACTOR"] = "4"
        if Settings.frameGeneration { precondition(factor.environment["WINMAC_METALFX_FG_FACTOR"] == "4") }
        var back = SavedConfig(name: "By hand", from: byHand).apply(to: Settings())
        precondition(back.extra["WINMAC_APP"] == nil && back.environment["WINMAC_APP"] == "1")
        back.values["WINMAC_APP"] = "0"
        precondition(back.environment["WINMAC_APP"] == "0")
        var legacyCache = mine
        legacyCache.extra["WINMAC_CACHE_DIR"] = "Z:\\Volumes\\Fast\\Cache"
        let migratedCache = SavedConfig(name: "Legacy Cache", from: legacyCache).apply(to: mine)
        precondition(migratedCache.cacheDir == "/Volumes/Fast/Cache" && migratedCache.extra["WINMAC_CACHE_DIR"] == nil)
        precondition(reloaded.items[0].switches["WINMAC_SET"] == "16gb")
        reloaded.remove(reloaded.items[1].id)
        precondition(SavedConfigs(defaults: defaults).items.count == 2)

        // The server's JSON decodes, with optional fields missing.
        let json = #"{"id":"c_abcdefghij","name":"x","hardware":{"chip":null,"ramGB":16},"switches":{"RAYS":"0"},"createdAt":"2026-12-19T10:00:00.000Z"}"#
        let decoded = try! JSONDecoder().decode(CommunityConfig.self, from: Data(json.utf8))
        precondition(decoded.chipTag == "All Macs" && decoded.ramTag == "16 GB" && decoded.prefers == 0)
        precondition(decoded.isNew(now: decoded.created!.addingTimeInterval(86400)))
        precondition(!decoded.isNew(now: decoded.created!.addingTimeInterval(5 * 86400)))

        lists()
        print("Community tests passed")
    }

    static func lists() {
        // Titles: the same cases the server is tested with.
        struct Case: Decodable { let title: String; let switches: [String: String] }
        let cases = try! JSONDecoder().decode([Case].self, from: Data(contentsOf: URL(fileURLWithPath: "tools/community/test/titles.json")))
        precondition(cases.count > 5)
        for c in cases { precondition(ConfigTitle.of(c.switches) == c.title, "\(ConfigTitle.of(c.switches)) != \(c.title)") }

        func config(_ id: String, _ chip: String?, _ ram: Int?, fps: Double? = nil, prefers: Int = 0, day: Int) -> CommunityConfig {
            CommunityConfig(id: id, name: id, hardware: .init(chip: chip, family: chip.flatMap(MacHardware.family), ramGB: ram), fps: fps,
                            switches: ["RAYS": "0"], prefers: prefers, createdAt: "2026-12-\(day)T10:00:00.000Z")
        }
        let list = [config("air", "M5", 16, fps: 30, prefers: 11, day: 20), config("pro", "M5 Pro", 24, prefers: 3, day: 19),
                    config("max", "M3 Max", 36, fps: 45, day: 23), config("any", nil, 16, prefers: 25, day: 21),
                    config("late", "M4", 32, fps: 30, prefers: 1, day: 24)]
        func order(_ sort: CommunitySort) -> [String] { sort.sorted(list, chip: "M5 Pro", family: 10, ram: 24).map(\.id) }
        precondition(order(.match).prefix(2) == ["pro", "air"], "\(order(.match))")
        precondition(order(.new) == ["late", "max", "any", "air", "pro"] && order(.old) == order(.new).reversed())
        precondition(order(.preferred) == ["any", "air", "pro", "late", "max"])
        precondition(order(.typed) == ["max", "air", "late", "any", "pro"], "no frame rate comes last: \(order(.typed))")
        var mixed = list
        mixed[0].fpsSource = "measured"
        let measured = CommunitySort.measured.sorted(mixed, chip: "M5 Pro", family: 10, ram: 24).map(\.id)
        let typed = CommunitySort.typed.sorted(mixed, chip: "M5 Pro", family: 10, ram: 24).map(\.id)
        precondition(measured == ["air", "max", "late", "any", "pro"], "measured first: \(measured)")
        precondition(typed == ["max", "late", "air", "any", "pro"], "typed first: \(typed)")

        func shown(_ filter: ConfigFilter) -> Set<String> { Set(list.filter(filter.holds).map(\.id)) }
        precondition(shown(ConfigFilter()).count == 5)
        precondition(shown(ConfigFilter(family: 10)) == ["air", "pro", "any"], "a config for any Mac fits every chip")
        precondition(shown(ConfigFilter(memory: .small)) == ["air", "any"] && shown(ConfigFilter(memory: .large)) == ["max", "late"])
        precondition(shown(ConfigFilter(family: 9, memory: .large, onlyWithFPS: true)) == ["max", "late"])
        for ram in [8, 16, 18, 24, 32, 36, 48, 64, 128, 512] {
            precondition(ConfigFilter.Memory.allCases.filter { $0 != .any && $0.holds(ram) }.count == 1, "\(ram) GB")
        }

        // The new fields decode, and a list saved by this Mac reads back.
        let json = #"{"id":"c_abcdefghij","name":"x","title":"t","hardware":{"chip":"M5","family":10,"ramGB":16,"macos":"27.2","model":"MacBook Air","fanless":true,"gpuCores":10},"fps":31,"fpsSource":"typed","appVersion":"0.1.17","switches":{"RAYS":"0"}}"#
        let air = try! JSONDecoder().decode(CommunityConfig.self, from: Data(json.utf8))
        precondition(air.hardware.model == "MacBook Air" && air.hardware.fanless == true && air.hardware.gpuCores == 10)
        precondition(air.fpsSource == "typed" && air.appVersion == "0.1.17" && air.title == "1080p, Balanced, no rays")
    }
}
