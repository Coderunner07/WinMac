// swiftc tools/macos/{launcher/{Launch,CommunityModel,Catalogue},tests/CatalogueTests}.swift -o target/test-catalogue && target/test-catalogue
import Foundation

@main
struct CatalogueTests {
    static func main() throws {
        let c = try Catalogue(folder: URL(fileURLWithPath: "tools/macos/launcher/data"))
        entries(c)
        chips(c)
        tabs(c)
        goals(c)
        print("Catalogue: \(c.switches.count) switches, \(c.chips.chips.count) chips, settings tabs and goals passed")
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
    }

    /// The table and the rule in MacHardware must agree, as the server uses the same families.
    static func chips(_ c: Catalogue) {
        for chip in c.chips.chips {
            precondition(MacHardware.family(of: chip.name) == chip.family, chip.name)
            precondition(chip.id == chip.name.lowercased().replacingOccurrences(of: " ", with: "-"), chip.id)
        }
        precondition(Set(c.chips.chips.map(\.family)) == Set(c.chips.families.map(\.family)))
        for family in c.chips.families {
            precondition(family.goals.last?.minGB == 0, "\(family.label): the last rule must fit every Mac")
            precondition(family.goals.allSatisfy { rule in Goal.all.contains { $0.id == rule.goal } })
        }
    }

    /// No option got lost: Settings and Controls hold each one exactly once.
    static func tabs(_ c: Catalogue) {
        let shown = SettingsTab.allCases.flatMap { $0.options.map(\.id) } + inputOptions.map(\.id)
        precondition(shown.count == Set(shown).count, "an option is on two tabs")
        precondition(Set(shown) == Set(allOptions.map(\.id)), "missing: \(Set(allOptions.map(\.id)).symmetricDifference(shown))")
        precondition(SettingsTab.holding("WINMAC_DRAW_SCALE") == .world && SettingsTab.holding("WINMAC_KEYMAP") == nil)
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

        func pick(_ family: Int?, _ ram: Int, fanless: Bool = false) -> String {
            Goal.recommended(chips: c.chips, family: family, ram: ram, fanless: fanless).goal.id
        }
        precondition(pick(10, 24) == "balanced" && pick(10, 32, fanless: true) == "cool" && pick(10, 16) == "cool")
        precondition(pick(9, 36) == "smooth" && pick(9, 18) == "cool" && pick(7, 32) == "smooth" && pick(nil, 64) == "smooth")
        for family in c.chips.families {
            for ram in [8, 16, 18, 24, 32, 48, 128] {
                let goal = Goal.recommended(chips: c.chips, family: family.family, ram: ram, fanless: false).goal
                precondition(ram >= goal.minGB, "\(family.label) \(ram) GB")
            }
        }
    }
}
