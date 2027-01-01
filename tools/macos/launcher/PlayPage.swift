// WinMac by sahib453 and the WinMac contributors, https://github.com/sahib453/WinMac. GPL-3.0-or-later, credit required: see NOTICE.
import GameController
import SwiftUI

struct PlayPage: View {
    @ObservedObject var s: Session
    let open: (Page) -> Void
    @AppStorage("shaderAdviceSeen") private var adviceSeen = false
    @AppStorage("hdrAdviceSeen") private var hdrSeen = false
    @State private var hdrAdvice = false
    @State private var hdrScreen = false
    @State private var advice = false
    @AppStorage("tuneGoal") private var guide = TuneGoal.fps.rawValue
    @State private var apps: [OpenApp] = []
    @State private var showApps = false
    @State private var controllers = 0

    @State private var preview: Plan.Choice?

    private let ram = MacHardware.ramGB
    private let plan = Session.plan

    var body: some View {
        PageBody {
            hero.alert(HDRAdvice.title, isPresented: $hdrAdvice) {
                Button("Turn on HDR") { answerHDR(true, thenPlay: true) }
                Button("Play without HDR") { answerHDR(false, thenPlay: true) }
                Button("Cancel", role: .cancel) {}
            } message: { Text(HDRAdvice.text + "\n\n" + HDRAdvice.later) }
            if s.needsSetup || s.settings.exe.isEmpty {
                steps
            } else {
                checks
                if wantsHDR { hdrCard }
                UndoBar(s: s)
            }
            choices
            HStack(alignment: .top, spacing: 14) {
                questions
                tips
            }.fixedSize(horizontal: false, vertical: true)
        }
        .task {
            await look()
            // An update of WinMac can need AMD Redstone prepared anew, which only a closer look shows.
            if s.redstoneChosen { await s.checkRedstone() }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in Task { await look() } }
        .onReceive(NotificationCenter.default.publisher(for: .GCControllerDidConnect)) { _ in count() }
        .onReceive(NotificationCenter.default.publisher(for: .GCControllerDidDisconnect)) { _ in count() }
        .alert("Before the first start", isPresented: $advice) {
            Button("Cancel", role: .cancel) {}
            Button("Start game") { adviceSeen = true; s.start() }
        } message: { Text(shaderAdvice) }
        .sheet(item: $preview) { choice in PreviewSheet(s: s, choice: choice, backup: backup(choice)) }
        .sheet(isPresented: $showApps) { OpenAppsSheet(apps: apps) { Task { await look() } } }
    }

    private func count() { controllers = GCController.controllers().count }

    private func look() async {
        count()
        hdrScreen = NSScreen.screens.contains { $0.maximumPotentialExtendedDynamicRangeColorComponentValue > 1 }
        let list = OpenApps.running()
        apps = await Task.detached { OpenApps.large(list) }.value
    }

    private var game: String {
        s.settings.exe.isEmpty ? "Choose your game"
            : URL(fileURLWithPath: s.settings.exe).deletingPathExtension().lastPathComponent
    }

    private func play() {
        if s.running { open(.log) }
        else if s.needsSetup { open(.setup) }
        else if s.settings.exe.isEmpty { s.choose("exe") }
        else if let issue = s.settings.problem(root: root, savesFolder: s.activeSavesFolder) { s.error = issue }
        else if wantsHDR { hdrAdvice = true }
        else if adviceSeen { s.start() }
        else { advice = true }
    }

    /// HDR is offered until the player has answered, or has chosen about HDR in Settings or in the game.
    private var wantsHDR: Bool {
        !hdrSeen && !s.running && !s.needsSetup && !s.settings.exe.isEmpty
            && HDRAdvice.wanted(s.settings, f10: s.f10, chips: Catalogue.app.chips, family: MacHardware.familyNumber, screen: hdrScreen)
    }

    private func answerHDR(_ on: Bool, thenPlay: Bool = false) {
        hdrSeen = true
        if on { s.settings.choose("WINMAC_HDR", "1") }
        // The next question can only show once this one has closed.
        if thenPlay { DispatchQueue.main.async { play() } }
    }

    private var hdrCard: some View {
        HStack(alignment: .top, spacing: 14) {
            Image(systemName: "sun.max.fill").font(.title2).foregroundStyle(mint).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(HDRAdvice.title).font(.headline)
                Text(HDRAdvice.text).wraps()
                Text(HDRAdvice.later).font(.callout).foregroundStyle(.secondary).wraps()
            }
            Spacer(minLength: 8)
            VStack(alignment: .trailing, spacing: 8) {
                Button("Turn on HDR") { answerHDR(true) }.buttonStyle(.borderedProminent).tint(mint)
                Button("No, thanks") { answerHDR(false) }.buttonStyle(.link)
            }.fixedSize()
        }.padding(14).frame(maxWidth: .infinity, alignment: .leading)
            .background(mint.opacity(0.1), in: RoundedRectangle(cornerRadius: 12))
    }

    private var hero: some View {
        VStack(alignment: .leading, spacing: 10) {
            Spacer(minLength: 0)
            Text(game).font(.system(size: 34, weight: .bold)).lineLimit(1).truncationMode(.middle).foregroundStyle(.white)
            Text(s.running ? s.status : s.needsSetup ? "Finish the setup first. It is a one-time job."
                 : s.settings.exe.isEmpty ? "WinMac plays a copy of the game that you own." : PlainWords.of(s.settings, plan: plan))
                .foregroundStyle(.white.opacity(0.85)).frame(maxWidth: 520, alignment: .leading).wraps()
            HStack(spacing: 14) {
                Button(action: play) {
                    Label(s.running ? "View log" : s.needsSetup ? "Set up WinMac" : s.settings.exe.isEmpty ? "Choose .exe" : "Play",
                          systemImage: s.running ? "text.alignleft" : s.needsSetup ? "arrow.down.circle" : s.settings.exe.isEmpty ? "folder.fill" : "play.fill")
                }.buttonStyle(Primary()).keyboardShortcut(.return, modifiers: .command)
                if !s.settings.exe.isEmpty && !s.running {
                    Button("Change game…") { s.choose("exe") }.buttonStyle(.plain).foregroundStyle(.white.opacity(0.9))
                }
            }.padding(.top, 4)
        }
        .environment(\.colorScheme, .dark)
        .padding(24).frame(maxWidth: .infinity, minHeight: 200, alignment: .leading)
        .background(Skyline()).clipShape(RoundedRectangle(cornerRadius: 16))
    }

    /// The name of the copy of the player's own mix, when a choice would replace one.
    private func backup(_ choice: Plan.Choice) -> String? {
        Goal.current(s.settings) == nil && Goal.managed.contains { s.settings.values[$0] != nil } ? "Before \(choice.name)" : nil
    }

    private var choices: some View {
        let current = plan.choice(s.settings)
        var own = ConfigFacts.own(s.settings, in: .app)
        // The steady 60 came with the recommended choice, so it is none of the player's own.
        if plan.steady == true, current == plan.recommended, s.settings.values[Plan.steadyKey] == "60" {
            own.others.removeAll { $0.id == Plan.steadyKey }
        }
        return VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline) {
                Heading("How should it run?")
                Spacer()
                Button("Change single settings") { open(.settings) }.buttonStyle(.link)
            }
            if current == nil { ownCard(own) }
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 14, alignment: .top), count: 3), spacing: 14) {
                ForEach(Plan.Choice.allCases) { card($0, on: $0 == current) }
            }
            recommendation
            if MemoryTest.offered(family: MacHardware.familyNumber, ram: ram) { memoryTest }
            // A choice decides nine settings. What the player changed besides them stays, and is said here.
            if let current, !own.others.isEmpty {
                HStack(spacing: 8) {
                    Tag(own.others.count == 1 ? "1 setting of your own" : "\(own.others.count) settings of your own", color: mint)
                    Text("on top of \(current.name): \(Self.names(own.others))").font(.callout).lineLimit(1).truncationMode(.tail)
                }.help(own.others.map(\.name).joined(separator: ", "))
            }
            F10Note(s: s, wins: s.f10Wins().filter { !ConfigMapping.personal.contains($0.id) })
        }
    }

    private func card(_ choice: Plan.Choice, on: Bool) -> some View {
        let goal = plan.goal(choice)
        return Button { if !on { preview = choice } } label: {
            VStack(alignment: .leading, spacing: 9) {
                HStack {
                    Text(choice.name).font(.title3.bold())
                    Spacer(minLength: 4)
                    if on {
                        Text("In use").font(.caption.weight(.semibold)).foregroundStyle(onMint)
                            .padding(.horizontal, 7).padding(.vertical, 3).background(mint, in: RoundedRectangle(cornerRadius: 6))
                    } else if choice == plan.recommended { Tag("Recommended", color: mint) }
                }
                Text(ChoiceWords.line(choice, goal)).wraps()
                Steps(name: "Speed", count: choice.speed)
                Steps(name: "Picture", count: choice.look)
                Text(goal.sets).font(.callout).foregroundStyle(.secondary).wraps()
                Text("**You give up:** \(ChoiceWords.cost(choice, goal))").font(.callout).wraps()
                Spacer(minLength: 0)
            }
            .padding(16).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .contentShape(Rectangle()).card(selected: on)
        }
        .buttonStyle(.plain).disabled(s.running).accessibilityAddTraits(on ? .isSelected : [])
        .help(on ? "In use" : "Shows what changes before anything does")
    }

    private var recommendation: some View {
        let follows = plan.follows(s.settings, ram: ram)
        let after = plan.apply(plan.recommended, to: s.settings, ram: ram)
        let count = ConfigFacts.difference(from: s.settings, to: after, in: .app).count
        return HStack(spacing: 14) {
            Image(systemName: follows ? "checkmark.seal.fill" : "cpu").font(.title2).foregroundStyle(mint).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(follows ? "You use what is recommended for this Mac"
                     : "Recommended for this Mac: \(plan.recommended.name)\(plan.steady == true ? ", steady 60" : "")").font(.headline).wraps()
                Text(plan.proof + (follows ? "" : count == 1 ? " Changes 1 setting, and you can undo it." : " Changes \(count) settings, and you can undo it."))
                    .font(.callout).foregroundStyle(.secondary).wraps()
            }
            Spacer(minLength: 8)
            if !follows {
                Button("See what changes") { preview = plan.recommended }
                Button("Use it") {
                    s.change(to: after, title: "\(plan.recommended.name) is in use.", backup: backup(plan.recommended))
                }.buttonStyle(Primary())
            }
        }
        .controlSize(.large).disabled(s.running)
        .padding(14).frame(maxWidth: .infinity, alignment: .leading)
        .background(mint.opacity(0.1), in: RoundedRectangle(cornerRadius: 12))
    }

    private var memoryTest: some View {
        let on = MemoryTest.on(s.settings)
        return HStack(alignment: .top, spacing: 14) {
            Image(systemName: "memorychip").font(.title2).foregroundStyle(.secondary).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 8) {
                    Text("Memory test").font(.headline)
                    Tag("Unproven", color: warning)
                }
                Text("May free memory on Macs with 16 to 18 GB. One player reported it, and it gave nothing on a Mac with 24 GB. Try a benchmark with and without it.")
                    .font(.callout).foregroundStyle(.secondary).wraps()
            }
            Spacer(minLength: 8)
            Button("Benchmarks") { open(.benchmarks) }
            Toggle("Memory test", isOn: Binding(get: { on }, set: {
                s.change(to: MemoryTest.set($0, in: s.settings), title: $0 ? "The memory test is on." : "The memory test is off.")
            })).labelsHidden().toggleStyle(.switch)
        }
        .disabled(s.running).padding(14).frame(maxWidth: .infinity, alignment: .leading).card()
    }

    private static func names(_ list: [SettingChange]) -> String {
        list.prefix(3).map(\.name).joined(separator: ", ") + (list.count > 3 ? " and \(list.count - 3) more" : "")
    }

    /// Shown, as chosen, while the settings are none of the goals: else nothing here would say what the game runs with.
    private func ownCard(_ own: (goal: [SettingChange], others: [SettingChange])) -> some View {
        let all = own.goal + own.others
        return Button { open(.settings) } label: {
            HStack(spacing: 14) {
                Image(systemName: "checkmark.circle.fill").font(.title2).foregroundStyle(mint).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 8) {
                        Text("Your own settings").font(.headline)
                        Tag("In use", color: mint)
                    }
                    Text(ConfigTitle.of(ConfigMapping.switches(from: s.settings))).font(.callout)
                    if !all.isEmpty {
                        Text((all.count == 1 ? "1 setting is" : "\(all.count) settings are") + " not at the default: " + Self.names(all))
                            .font(.callout).foregroundStyle(.secondary).lineLimit(2)
                    }
                }
                Spacer(minLength: 8)
                Text("Change").foregroundStyle(mint)
                Image(systemName: "chevron.right").foregroundStyle(mint).accessibilityHidden(true)
            }
            .padding(14).frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle()).card(selected: true)
        }
        .buttonStyle(.plain).help(all.map { "\($0.name): \($0.to)" }.joined(separator: "\n")).accessibilityAddTraits(.isSelected)
    }

    private func check(_ text: String, good: Bool = true, symbol: String? = nil) -> some View {
        Label {
            Text(text).wraps()
        } icon: {
            Image(systemName: symbol ?? (good ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")).foregroundStyle(good ? mint : warning)
        }
    }

    /// What is ready, in one line. Only what needs the player stands out.
    private var checks: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 18) { ready.fixedSize(); Spacer(minLength: 0); crowded }
            VStack(alignment: .leading, spacing: 8) { ready; crowded }
        }.font(.callout)
    }

    @ViewBuilder private var ready: some View {
        HStack(spacing: 18) {
            check("Engine ready")
            check(s.fsrInstalled ? "FSR 4 ready" : "MetalFX upscales", symbol: s.fsrInstalled ? nil : "info.circle")
            check(controllers == 0 ? "Keyboard and mouse" : controllers == 1 ? "Controller connected" : "\(controllers) controllers connected",
                  symbol: controllers == 0 ? "keyboard" : nil)
            if let note = s.redstoneMissing { check(note.text, symbol: "info.circle") }
        }
    }

    @ViewBuilder private var crowded: some View {
        // While the game runs it is itself the largest of them.
        if !s.running, let largest = apps.first {
            HStack(spacing: 10) {
                check(apps.count == 1 ? "\(largest.name) uses \(largest.size) of memory"
                      : "\(apps.count) open apps use \(OpenApp(id: 0, name: "", bytes: apps.map(\.bytes).reduce(0, +)).size) of memory", good: false)
                Button("Review…") { showApps = true }
            }
            .padding(.leading, 12).padding(.trailing, 7).padding(.vertical, 6)
            .background(warning.opacity(0.12), in: RoundedRectangle(cornerRadius: 9))
        }
    }

    /// In place of the line above until the game can start.
    private var steps: some View {
        VStack(alignment: .leading, spacing: 10) {
            Heading("Before the first start")
            step("Engine and Apple’s toolkit", s.needsSetup ? "Setup shows what is missing and gets it. Apple’s part is free with an Apple account." : "Installed.",
                 done: !s.needsSetup, button: "Open Setup", next: true) { open(.setup) }
            step("Your game", s.settings.exe.isEmpty ? "A copy of the game that you own, in a folder on this Mac." : s.settings.exe,
                 done: !s.settings.exe.isEmpty, button: "Choose…", next: !s.needsSetup) { s.choose("exe") }
            Text("The first start is slow: a black screen for about a minute, then a low frame rate while the shaders are prepared. The counter in the corner shows how many are left. Later starts are normal.")
                .font(.callout).foregroundStyle(.secondary).wraps()
        }
    }

    private func step(_ name: String, _ text: String, done: Bool, button: String, next: Bool, _ go: @escaping () -> Void) -> some View {
        HStack(spacing: 14) {
            Image(systemName: done ? "checkmark.circle.fill" : "circle.dashed").font(.title2)
                .foregroundStyle(done || next ? AnyShapeStyle(mint) : AnyShapeStyle(.secondary)).accessibilityLabel(done ? "Done" : "Missing")
            VStack(alignment: .leading, spacing: 3) {
                Text(name).font(.headline)
                Text(text).font(.callout).foregroundStyle(.secondary).lineLimit(2).truncationMode(.middle)
            }
            Spacer(minLength: 8)
            if !done {
                if next { Button(button, action: go).buttonStyle(Primary()) }
                else { Button(button, action: go) }
            }
        }.controlSize(.large).padding(14).frame(maxWidth: .infinity, alignment: .leading).card(selected: next && !done)
    }

    private var questions: some View {
        Panel(spacing: 12) {
            Text("Not happy with how it runs?").font(.headline)
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 120), spacing: 8, alignment: .leading)], alignment: .leading, spacing: 8) {
                ForEach(TuneGoal.questions, id: \.text) { question in
                    Button(question.text) { guide = question.goal.rawValue; open(.tune) }.buttonStyle(.bordered).controlSize(.large)
                }
            }
            Text("Opens the tuning guide at the right place.").font(.callout).foregroundStyle(.secondary)
            Spacer(minLength: 0)
        }.frame(maxHeight: .infinity)
    }

    private var tips: some View {
        Panel(spacing: 10) {
            Text("In the game").font(.headline)
            if s.settings.values["WINMAC_SETTINGS_MENU"] != "0" { tip("F10", "Quick settings and the statistics panel. On a MacBook, fn + F10") }
            tip("F6", "Frees the mouse. Click the window to catch it again")
            tip("View + Menu", "Quick settings on a controller")
            Text("Quit from the game’s own menu, or close its window.").font(.callout).foregroundStyle(.secondary).wraps()
            Spacer(minLength: 0)
        }.frame(maxHeight: .infinity)
    }

    private func tip(_ key: String, _ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 9) {
            Tag(key, color: .primary)
            Text(text).font(.callout).wraps()
        }
    }
}

// MARK: - Words

/// The settings in one sentence.
enum PlainWords {
    static func of(_ s: Settings, plan: Plan) -> String {
        let size = (s.values["WINMAC_OUTPUT"] ?? "1920x1080").replacingOccurrences(of: "x", with: " × ")
        let light = switch s.values["RAYS"] ?? "0" {
        case "0": "no ray tracing"
        default: "ray tracing"
        }
        let rate = s.values[Plan.steadyKey] ?? "0"
        let motion = s.values[generatedFrames.id] == "0" ? "only the frames the game draws"
            : rate != "0" ? "shown at a steady \(rate)" : "shown at a multiple of the frame rate"
        return "\(plan.choice(s)?.name ?? "Your own settings"): \(size), \(light), \(motion)."
    }
}

/// What a choice is for and what it costs. It follows what the choice sets on this Mac.
enum ChoiceWords {
    static func line(_ choice: Plan.Choice, _ goal: Goal) -> String {
        switch choice {
        case .fps: goal.id == "cool" ? "The most frames and the least heat." : "The most frames for driving and action."
        case .balanced: goal.rays ? "Ray-traced light at a size your Mac can hold." : "A sharp picture that stays quick."
        case .picture: goal.rays ? "The best light and the sharpest picture for your Mac." : "The sharpest picture for your Mac."
        }
    }

    static func cost(_ choice: Plan.Choice, _ goal: Goal) -> String {
        switch choice {
        case .fps: goal.id == "cool" ? "sharpness, and people on the streets." : "ray-traced light and shadows."
        case .balanced: goal.rays ? "some fps, and some sharpness." : "some fps, and ray-traced light."
        case .picture: "the most fps. More heat and memory."
        }
    }
}

/// Five short bars.
private struct Steps: View {
    let name: String
    let count: Int
    var body: some View {
        HStack(spacing: 10) {
            Text(name).font(.callout).foregroundStyle(.secondary).frame(width: 50, alignment: .leading)
            HStack(spacing: 4) {
                ForEach(1...5, id: \.self) { i in
                    Capsule().fill(i <= count ? AnyShapeStyle(mint) : AnyShapeStyle(Color.primary.opacity(0.14))).frame(height: 6)
                }
            }
        }.accessibilityElement(children: .ignore).accessibilityLabel("\(name): \(count) of 5")
    }
}

/// What was changed last, with the way back.
struct UndoBar: View {
    @ObservedObject var s: Session
    var body: some View {
        if let undo = s.undo {
            HStack(spacing: 12) {
                Image(systemName: "checkmark.circle.fill").font(.title3).foregroundStyle(mint).accessibilityHidden(true)
                (Text(undo.title).fontWeight(.semibold) + Text(undo.kept.map { " Your own mix is in Configs as “\($0)”." } ?? " Used from the next start.")).wraps()
                Spacer(minLength: 8)
                Button { s.undoChange() } label: { Label("Undo", systemImage: "arrow.uturn.backward") }.controlSize(.large).disabled(s.running)
            }.padding(12).frame(maxWidth: .infinity, alignment: .leading)
                .background(mint.opacity(0.1), in: RoundedRectangle(cornerRadius: 12))
        }
    }
}

/// Every setting a choice would change, before it does.
private struct PreviewSheet: View {
    @ObservedObject var s: Session
    let choice: Plan.Choice
    let backup: String?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let plan = Session.plan
        let after = plan.apply(choice, to: s.settings, ram: MacHardware.ramGB)
        let list = ConfigFacts.difference(from: s.settings, to: after, in: .app)
        let wins = s.f10Wins(over: after).filter { !ConfigMapping.personal.contains($0.id) }
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 3) {
                Text("Change to \(choice.name)?").font(.title2.bold())
                Text(list.count == 1 ? "1 setting changes." : "\(list.count) settings change.").foregroundStyle(.secondary)
            }
            ScrollView {
                VStack(spacing: 0) {
                    ForEach(list) { change in
                        if change.id != list.first?.id { Divider() }
                        HStack(spacing: 14) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(change.name).fontWeight(.semibold)
                                if let gist = Catalogue.app[change.id]?.gist { Text(gist).font(.callout).foregroundStyle(.secondary).wraps() }
                            }.frame(maxWidth: .infinity, alignment: .leading)
                            HStack(spacing: 8) {
                                Text(change.from).foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .trailing)
                                Image(systemName: "arrow.right").foregroundStyle(.secondary).accessibilityLabel("becomes")
                                Text(change.to).fontWeight(.semibold).frame(maxWidth: .infinity, alignment: .leading)
                            }.frame(width: 270)
                        }.padding(12).accessibilityElement(children: .combine)
                    }
                }.card()
            }.frame(maxHeight: 340).fixedSize(horizontal: false, vertical: list.count < 6)
            VStack(alignment: .leading, spacing: 8) {
                Label("Controls, HDR, sound and your other switches stay as they are.", systemImage: "checkmark.circle")
                Label(choice == plan.recommended ? plan.proof : "Picked for this kind of Mac. \(plan.sure == .untested ? plan.proof : "")", systemImage: "cpu")
                Label("The next start can be slower: shaders are prepared for the new settings.", systemImage: "hourglass")
                Label(backup.map { "Your own mix is kept in Configs as “\($0)”." } ?? "Undo on Play brings your settings back.", systemImage: "arrow.uturn.backward")
                if !wins.isEmpty {
                    Label("What you chose in the game still wins: \(wins.map(\.name).joined(separator: ", ")).", systemImage: "exclamationmark.triangle")
                        .foregroundStyle(warning)
                }
            }.font(.callout)
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Use these settings") {
                    s.change(to: after, title: "\(choice.name) is in use.", backup: backup)
                    dismiss()
                }.keyboardShortcut(.defaultAction).disabled(s.running)
            }.controlSize(.large)
        }.padding(22).frame(width: 640)
    }
}

struct OpenAppsSheet: View {
    let apps: [OpenApp]
    let refresh: () -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Make room for the game").font(.title2.bold())
            Text(MacHardware.ramGB <= 16
                 ? "The game needs most of this Mac’s \(MacHardware.ramGB) GB. Quit what you do not need. Each app can still ask you to save."
                 : "These apps use more than 1 GB each. Quit what you do not need. Each app can still ask you to save.")
                .foregroundStyle(.secondary).wraps()
            if apps.isEmpty { Text("No large apps are open now.") }
            ForEach(apps) { app in
                HStack {
                    Text(app.name)
                    Spacer()
                    Text(app.size).monospacedDigit().foregroundStyle(.secondary)
                    Button("Quit") {
                        OpenApps.quit(app)
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5, execute: refresh)
                    }.accessibilityLabel("Quit \(app.name)")
                }
            }
            HStack {
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }.padding(22).frame(width: 440)
    }
}
