import LogifreeCore
import ServiceManagement
import SwiftUI

struct ContentView: View {
    @State private var model = AppModel()
    @State private var showAdvanced = false

    var body: some View {
        Form {
            agentSection
            devicesSection
            scrollingSection
            tiltSection
            gestureSection
            panelGestureSection
            advancedSection
        }
        .formStyle(.grouped)
        .frame(width: 540, height: 760)
        .alert(model.error?.title ?? "", isPresented: isPresent($model.error)) {} message: {
            Text(model.error?.detail ?? "")
        }
    }

    // MARK: Agent

    private var agentSection: some View {
        Section {
            HStack(spacing: 10) {
                Circle()
                    .fill(model.agentRunning ? Color.green : Color.secondary.opacity(0.4))
                    .frame(width: 8, height: 8)
                Text(agentHeadline)
                    .layoutPriority(1)
                if model.agentRunning {
                    Button("Restart") { model.restartAgent() }
                        .controlSize(.small)
                        .help("Restart the agent; use when mouse buttons or gestures stop working.")
                    Button("Quit") { AppModel.quitCompletely() }
                        .controlSize(.small)
                        .help("Stop Logifree, put your devices back to normal, and close this window. It starts again at login.")
                } else if model.agentEnabled {
                    Button("Start") { model.startAgent() }
                        .controlSize(.small)
                }
                Spacer()
                Text("Start at login")
                    .foregroundStyle(.secondary)
                Toggle("Start at login", isOn: Binding(
                    get: { model.agentService == .enabled || model.agentService == .requiresApproval },
                    set: { model.setAgentEnabled($0) }
                ))
                .toggleStyle(.switch)
                .controlSize(.small)
                .labelsHidden()
            }
            if model.agentService == .requiresApproval {
                notice("Approve Logifree in Login Items to start it.", button: "Open Login Items") {
                    SMAppService.openSystemSettingsLoginItems()
                }
            }
            if model.agentRunning, model.agentStatus?.accessibility == false {
                notice("Gesture actions and scroll distance need Accessibility access for Logifree Agent.", button: "Grant Access…") {
                    model.grantAccessibility()
                }
            }
        } footer: {
            if !model.agentRunning {
                Text("Your settings only take effect while Logifree runs in the background.")
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var agentHeadline: String {
        if model.agentRunning { return "Running in the background" }
        if model.agentService == .requiresApproval { return "Waiting for approval" }
        return "Not running"
    }

    private func notice(_ text: String, button: String, action: @escaping () -> Void) -> some View {
        HStack {
            Label(text, systemImage: "exclamationmark.triangle.fill")
                .symbolRenderingMode(.multicolor)
            Spacer()
            Button(button, action: action)
        }
    }

    // MARK: Devices

    private var devicesSection: some View {
        Section {
            if model.devices.isEmpty {
                Text(model.agentRunning
                     ? "No devices found. Move your mouse or press a key to wake them."
                     : "Your devices show up here while Logifree runs in the background.")
                    .foregroundStyle(.secondary)
            }
            ForEach(model.devices) { row in
                DeviceTile(model: model, row: row)
            }
        } header: {
            Text("Devices")
        }
    }

    // MARK: Mouse settings

    private var scrollingSection: some View {
        Section {
            Toggle("Reverse scroll wheel", isOn: $model.settings.invertWheel)
            Toggle("Reverse thumb wheel", isOn: $model.settings.invertThumbwheel)
            Picker("Thumb wheel", selection: $model.settings.thumbwheelAction) {
                Text("Horizontal scroll").tag(ThumbwheelAction.horizontalScroll)
                Text("Smooth horizontal scroll").tag(ThumbwheelAction.smoothScroll)
                Text("Volume").tag(ThumbwheelAction.volume)
                Text("Zoom").tag(ThumbwheelAction.zoom)
                Text("Switch tabs").tag(ThumbwheelAction.tabs)
                Text("Switch desktops").tag(ThumbwheelAction.desktops)
            }
            Picker("Distance per click", selection: $model.settings.minimumLinesPerClick) {
                Text("macOS default").tag(1)
                Text("2 lines").tag(2)
                Text("3 lines").tag(3)
            }
            .pickerStyle(.segmented)
        } header: {
            Text("Scrolling")
        } footer: {
            Text("A slow click scrolls at least this far. Faster scrolling keeps macOS's own acceleration. Your trackpad isn't affected.")
                .foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private var tiltSection: some View {
        if model.agentStatus?.devices.contains(where: \.hasTilt) == true {
            Section {
                HStack(spacing: 10) {
                    GestureCell(title: "Left", symbol: "arrow.left.to.line", noneTitle: "Horizontal scroll",
                                action: $model.settings.tiltLeft)
                    GestureCell(title: "Right", symbol: "arrow.right.to.line", noneTitle: "Horizontal scroll",
                                action: $model.settings.tiltRight)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 8)
            } header: {
                Text("Wheel tilt")
            } footer: {
                Text("Push the scroll wheel sideways, on mice with a tilt wheel such as the MX Anywhere 2S.")
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var gestureSection: some View {
        Section {
            GesturePad(gestures: $model.settings.gestures)
            LabeledContent("Swipe distance") {
                Slider(
                    value: Binding(
                        get: { Double(model.settings.swipeThreshold) },
                        set: { model.settings.swipeThreshold = Int($0) }
                    ),
                    in: 20...200
                ) {} minimumValueLabel: {
                    Text("Short").font(.caption)
                } maximumValueLabel: {
                    Text("Long").font(.caption)
                }
                .frame(width: 240)
            }
        } header: {
            Text("Gesture button")
        } footer: {
            Text("Click the thumb button, or hold it and move the mouse in a direction. On mice without one, such as the MX Anywhere, the middle button takes its place.")
                .foregroundStyle(.secondary)
        }
    }

    private var panelGestureSection: some View {
        Section {
            GesturePad(gestures: $model.settings.panelGestures)
        } header: {
            Text("Haptic panel")
        } footer: {
            Text("Click the thumb-rest panel on mice that have one, such as the MX Master 4, or hold it and move the mouse.")
                .foregroundStyle(.secondary)
        }
    }

    // MARK: Advanced

    private var advancedSection: some View {
        Section(isExpanded: $showAdvanced) {
            ForEach(model.settings.keyRemaps.indices, id: \.self) { i in
                HStack {
                    keyPicker("From", $model.settings.keyRemaps[i].from)
                    Image(systemName: "arrow.right").foregroundStyle(.secondary)
                    keyPicker("To", $model.settings.keyRemaps[i].to)
                    Spacer()
                    Button { model.settings.keyRemaps.remove(at: i) } label: {
                        Image(systemName: "minus.circle")
                    }
                    .buttonStyle(.borderless)
                    .help("Remove this remap")
                }
            }
            HStack(alignment: .firstTextBaseline) {
                Text("Remaps keys on every keyboard, including the built-in one. F13–F20 make good global shortcuts, since no key sends them.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Add key remap") {
                    model.settings.keyRemaps.append(KeyRemap(from: 0x64, to: 0x6D)) // § → F18
                }
            }
        } header: {
            Text("Advanced")
        }
    }

    private func keyPicker(_ label: String, _ usage: Binding<UInt16>) -> some View {
        Picker(label, selection: usage) {
            ForEach(KeyCatalog.groups, id: \.title) { group in
                Section(group.title) {
                    ForEach(group.keys, id: \.usage) { Text($0.name).tag($0.usage) }
                }
            }
        }
        .labelsHidden()
        .fixedSize()
    }
}

func isPresent<T>(_ binding: Binding<T?>) -> Binding<Bool> {
    Binding(get: { binding.wrappedValue != nil }, set: { if !$0 { binding.wrappedValue = nil } })
}
