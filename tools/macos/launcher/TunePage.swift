// WinMac by sahib453 and the WinMac contributors, https://github.com/sahib453/WinMac. GPL-3.0-or-later, credit required: see NOTICE.
import SwiftUI

/// The tuning guide: what to change for more fps, a better picture or smoother motion, one step at a time.
struct TunePage: View {
    @ObservedObject var s: Session
    let open: (Page) -> Void
    @AppStorage("tuneGoal") private var goal = TuneGoal.fps.rawValue
    @State private var apps: [OpenApp] = []
    @State private var showApps = false
    @State private var hdr = false

    private var chosen: TuneGoal { TuneGoal(rawValue: goal) ?? .fps }
    private var steps: [TuneStep] {
        TuneStep.steps(chosen, plan: Session.plan, family: Catalogue.app.chips.families.first { $0.family == MacHardware.familyNumber },
                       ram: MacHardware.ramGB, hdr: hdr)
    }

    var body: some View {
        PageBody {
            Text("What do you want more of?").font(.title.bold()).accessibilityAddTraits(.isHeader)
            Picker("Goal", selection: $goal) { ForEach(TuneGoal.allCases) { Text($0.name).tag($0.rawValue) } }
                .pickerStyle(.segmented).labelsHidden().controlSize(.large).fixedSize()
            Text(chosen.intro).foregroundStyle(.secondary).frame(maxWidth: 720, alignment: .leading).wraps()
            UndoBar(s: s)
            VStack(spacing: 0) {
                ForEach(Array(steps.enumerated()), id: \.element.id) { i, step in
                    if i > 0 { Divider().padding(.leading, 56) }
                    row(i + 1, step)
                }
            }.card()
            Text("“Much”, “some” and “a little” come from tests on an M5 Pro and from players’ reports. Your Mac can differ. Settings says for each option on which chips it was tested.")
                .font(.callout).foregroundStyle(.secondary).wraps()
        }
        .task { await look() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in Task { await look() } }
        .sheet(isPresented: $showApps) { OpenAppsSheet(apps: apps) { Task { await look() } } }
    }

    private func look() async {
        hdr = NSScreen.screens.contains { $0.maximumPotentialExtendedDynamicRangeColorComponentValue > 1 }
        let list = OpenApps.running()
        apps = await Task.detached { OpenApps.large(list) }.value
    }

    private func row(_ number: Int, _ step: TuneStep) -> some View {
        HStack(spacing: 16) {
            Text("\(number)").font(.callout.bold()).foregroundStyle(mint).frame(width: 28, height: 28)
                .background(mint.opacity(0.14), in: Circle()).accessibilityLabel("Step \(number)")
            VStack(alignment: .leading, spacing: 3) {
                Text(step.name).font(.headline)
                Text(step.text).font(.callout).foregroundStyle(.secondary).wraps()
            }.frame(maxWidth: .infinity, alignment: .leading)
            VStack(alignment: .leading, spacing: 3) {
                effect("Speed", step.speed)
                effect("Picture", step.look)
            }.frame(width: 210, alignment: .leading)
            control(step).frame(width: 170)
        }.padding(.horizontal, 14).padding(.vertical, 13)
    }

    private func effect(_ name: String, _ effect: TuneStep.Effect) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(name).foregroundStyle(.secondary).frame(width: 48, alignment: .leading)
            Text(effect.text).fontWeight(.semibold)
                .foregroundStyle(effect.sign > 0 ? AnyShapeStyle(mint) : effect.sign < 0 ? AnyShapeStyle(warning) : AnyShapeStyle(.secondary)).wraps()
        }.font(.callout).accessibilityElement(children: .combine)
    }

    @ViewBuilder private func control(_ step: TuneStep) -> some View {
        switch step.action {
        case let .ladder(keys, values):
            let now = s.settings.chosen(keys[0])
            if let next = TuneStep.next(keys, values, from: s.settings) {
                let word = ConfigFacts.words(next, for: keys[0], in: .app).replacingOccurrences(of: " (default)", with: "")
                button("Set to \(word)", "Now: \(ConfigFacts.words(now, for: keys[0], in: .app).replacingOccurrences(of: " (default)", with: ""))") {
                    s.change(to: TuneStep.take(keys, next, in: s.settings), title: "\(step.name): \(word).")
                }.disabled(s.running)
            } else {
                done("Done: \(ConfigFacts.words(now, for: keys[0], in: .app).replacingOccurrences(of: " (default)", with: ""))")
            }
        case .closeApps:
            if apps.isEmpty { done("No large apps are open") }
            else { button("Review apps…", apps.count == 1 ? "1 large app is open" : "\(apps.count) large apps are open") { showApps = true } }
        case .prepareShaders:
            button("Prepare recent", "Takes some minutes") {
                s.start(prepareRecent: true)
                if s.running { open(.log) }
            }.disabled(s.running || s.needsSetup || s.settings.exe.isEmpty)
        case .upscaler:
            let now = s.settings.values[upscaler.id]
            if !s.fsrInstalled { button("Install…", "FSR 4 is an optional part") { open(.setup) } }
            else if now == nil || now!.hasPrefix("fsr4-") { done("Done: FSR 4") }
            else {
                button("Set to FSR 4", "Now: \(ConfigFacts.words(now, for: upscaler.id, in: .app))") {
                    s.change(to: TuneStep.take([upscaler.id], nil, in: s.settings), title: "Upscaler: FSR 4.")
                }.disabled(s.running)
            }
        case let .inGame(text): Text(text).font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center).wraps()
        }
    }

    private func button(_ name: String, _ below: String, _ go: @escaping () -> Void) -> some View {
        VStack(spacing: 4) {
            Button(action: go) { Text(name).lineLimit(1).minimumScaleFactor(0.8).frame(maxWidth: .infinity) }.controlSize(.large)
            Text(below).font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center).lineLimit(2)
        }
    }

    private func done(_ text: String) -> some View {
        Label(text, systemImage: "checkmark").font(.callout).foregroundStyle(mint).multilineTextAlignment(.center)
    }
}
