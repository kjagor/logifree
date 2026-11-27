import ApplicationServices
import Foundation
import LogifreeCore

/// Applies `Settings` to every Logitech device as it connects, and turns gesture
/// button events into actions. Idle = parked in the run loop; nothing polls.
final class Daemon {
    // shortcut: fixed speed, make it a setting if it feels wrong
    private static let pixelsPerCount = 2 // 6 counts per native increment = 12 px

    /// A connected device plus the agent's bookkeeping for it.
    private final class Tracked {
        let device: Device
        /// Controls acting as gesture buttons: haptic panel and/or thumb button, or
        /// the middle button on mice without either (e.g. MX Anywhere).
        var gestureButtons: [[UInt8]] = []
        /// Which gesture button is down, if any.
        var gestureHeld: [UInt8]?
        var gestureDX = 0
        var gestureDY = 0
        /// Mouse answers for the wheel tilt controls.
        var hasTilt = false
        /// Tilt controls currently pushed, so a held tilt fires once.
        var tiltDown: [[UInt8]] = []
        var thumbwheel = ThumbwheelStepper()
        var configureGeneration = 0
        /// Configured and still on this Mac; only these are reported to the app.
        var configured = false
        var problem: String?
        var slots: [HostSlot] = []
        var canForget = false
        var switchedTo: UInt8?
        init(_ device: Device) { self.device = device }
    }

    private let monitor = HIDMonitor()
    private let scrollTap = ScrollTap()
    private var remapsApplied = false
    private var tracked: [Tracked] = []
    private var attached: [Transport] = []
    private var settings = Settings.load()
    private var failure: AgentStatus.Failure?

    private static let thumbButton: [UInt8] = [0x00, 0xC3]
    private static let hapticPanel: [UInt8] = [0x01, 0xA0] // MX Master 4 haptic panel (seen as cid 0x01A0, 2026-11-24)
    private static let middleButton: [UInt8] = [0x00, 0x52]
    private var tilts: [(control: [UInt8], action: Action?)] {
        [([0x00, 0x5B], settings.tiltLeft), ([0x00, 0x5D], settings.tiltRight)]
    }

    func run() -> Never {
        Log.info("logifree agent started")
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        if !AXIsProcessTrustedWithOptions(options) {
            Log.info("no Accessibility permission yet: gesture actions can't send shortcuts until it's granted")
        }
        scrollTap.minimumLines = settings.minimumLinesPerClick
        applyKeyRemaps()
        Settings.observeReload { [unowned self] in reload() }
        AgentStatus.observeQuit { [unowned self] in quit() }
        AgentCommand.observe { [unowned self] in if let command = AgentCommand.take() { perform(command) } }
        monitor.onAttach = { [unowned self] in attach($0) }
        monitor.onDetach = { [unowned self] transport in
            tracked.removeAll { $0.device.transport === transport }
            attached.removeAll { $0 === transport }
            Log.info("\(transport.productName) disconnected")
            writeStatus()
        }
        monitor.start()
        writeStatus()
        CFRunLoopRun()
        exit(0)
    }

    /// The app also posts a reload whenever its window becomes active, so only
    /// talk to devices when something they care about changed.
    private func reload() {
        let old = settings
        settings = Settings.load()
        scrollTap.minimumLines = settings.minimumLinesPerClick // also retries the tap once Accessibility is granted
        if settings.keyRemaps != old.keyRemaps { applyKeyRemaps() }
        if settings.invertWheel != old.invertWheel || settings.invertThumbwheel != old.invertThumbwheel
            || settings.thumbwheelAction != old.thumbwheelAction
            || divertsGesture(settings.gestures) != divertsGesture(old.gestures)
            || divertsGesture(settings.panelGestures) != divertsGesture(old.panelGestures)
            || isRealAction(settings.tiltLeft) != isRealAction(old.tiltLeft)
            || isRealAction(settings.tiltRight) != isRealAction(old.tiltRight) {
            Log.info("settings changed: reconfiguring devices")
            tracked.forEach { scheduleConfigure($0, after: 0) }
        }
        writeStatus()
    }

    /// Whether any gesture does something, so the button needs diverting.
    private func divertsGesture(_ gestures: [ThumbGesture: Action]) -> Bool {
        gestures.values.contains { isRealAction($0) }
    }

    /// An action that does something (not unset, not an empty shortcut or command).
    private func isRealAction(_ action: Action?) -> Bool {
        action != nil && action != .keystroke(.unset) && action != .shell("")
    }

    /// Puts devices back to how they'd be without Logifree, then exits cleanly so
    /// launchd leaves it stopped until the next login (or the app starts it).
    private func quit() {
        Log.info("quitting: restoring devices")
        settings.invertWheel = false
        settings.invertThumbwheel = false
        settings.thumbwheelAction = .horizontalScroll
        settings.gestures = [:]
        settings.panelGestures = [:]
        settings.tiltLeft = nil
        settings.tiltRight = nil
        settings.keyRemaps = []
        scrollTap.minimumLines = 1
        applyKeyRemaps()
        tracked.forEach { _ = configure($0) }
        exit(0)
    }

    private func writeStatus() {
        let devices = tracked.filter(\.configured).map { entry in
            AgentStatus.DeviceState(
                name: entry.device.name,
                isMouse: entry.device.isMouse,
                route: entry.device.transport.kind == .bluetooth ? "Bluetooth" : "Bolt receiver",
                problem: entry.problem,
                slots: entry.slots,
                canForget: entry.canForget,
                switchedTo: entry.switchedTo,
                hasTilt: entry.hasTilt
            )
        }
        AgentStatus(accessibility: AXIsProcessTrusted(), devices: devices, failure: failure).save()
    }

    /// Leaves the system's remaps alone unless we have some (or had, and need to clear them).
    private func applyKeyRemaps() {
        guard !settings.keyRemaps.isEmpty || remapsApplied else { return }
        let ok = KeyRemap.apply(settings.keyRemaps)
        remapsApplied = !settings.keyRemaps.isEmpty
        let summary = settings.keyRemaps.map { "\(KeyCatalog.name($0.from)) → \(KeyCatalog.name($0.to))" }
        Log.info(ok ? "key remaps: \(summary.isEmpty ? "cleared" : summary.joined(separator: ", "))" : "couldn't set key remaps")
    }

    private func attach(_ transport: Transport) {
        Log.info("found \(transport.productName) (\(transport.kind))")
        applyKeyRemaps() // a keyboard may have just (re)connected
        attached.append(transport)
        transport.onNotification = { [unowned self, unowned transport] in notification(transport, $0) }
        discover(transport)
    }

    /// A receiver we couldn't talk to (e.g. Secure Input) would otherwise stay untracked forever.
    private func discover(_ transport: Transport, attempt: Int = 1) {
        for device in transport.discoverDevices() where !tracked.contains(where: { $0.device.transport === transport && $0.device.index == device.index }) {
            let entry = Tracked(device)
            tracked.append(entry)
            scheduleConfigure(entry, after: 0)
        }
        guard transport.kind == .receiver, let error = transport.discoveryError,
              let delay = retryDelay(attempt: attempt, lastError: error) else { return }
        Log.info("\(transport.productName): couldn't reach receiver (\(error)), retrying in \(Int(delay)) s")
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self, weak transport] in
            guard let self, let transport, attached.contains(where: { $0 === transport }) else { return }
            discover(transport, attempt: attempt + 1)
        }
    }

    private func entry(_ transport: Transport, _ index: UInt8) -> Tracked? {
        tracked.first { $0.device.transport === transport && $0.device.index == index }
    }

    private func notification(_ transport: Transport, _ report: [UInt8]) {
        // Receiver: a device (re)connected, e.g. woke from sleep.
        if report[0] == 0x10 && report[2] == 0x41 && transport.kind == .receiver {
            if report[4] & 0x40 != 0 { // link lost: asleep, or switched to another computer
                if let entry = entry(transport, report[1]), entry.configured {
                    entry.configured = false
                    writeStatus()
                }
                return
            }
            let entry = entry(transport, report[1]) ?? {
                let entry = Tracked(Device(transport: transport, index: report[1]))
                tracked.append(entry)
                return entry
            }()
            scheduleConfigure(entry, after: 0.5)
            return
        }

        // HID++ 2.0 events from a device carry software ID 0.
        guard report[0] == 0x11, report[3] & 0x0F == 0, let entry = entry(transport, report[1]) else { return }
        let function = report[3] >> 4
        let params = Array(report.dropFirst(4))

        if report[2] == entry.device.cachedIndex(HIDPP.Feature.wirelessStatus) {
            // Device reconnected and forgot our settings.
            scheduleConfigure(entry, after: 0.5)
        } else if report[2] == entry.device.cachedIndex(HIDPP.Feature.changeHost), function == 0 {
            // Easy-Switch button pressed: [from, to], sent just before it leaves.
            entry.switchedTo = params[1]
            writeStatus()
        } else if report[2] == entry.device.cachedIndex(HIDPP.Feature.reprogControls) {
            if function == 0 { divertedButtons(entry, params) }
            if function == 1, entry.gestureHeld != nil {
                entry.gestureDX += Int(Int16(bitPattern: UInt16(params[0]) << 8 | UInt16(params[1])))
                entry.gestureDY += Int(Int16(bitPattern: UInt16(params[2]) << 8 | UInt16(params[3])))
            }
        } else if report[2] == entry.device.cachedIndex(HIDPP.Feature.thumbwheel), function == 0,
                  settings.thumbwheelAction != .horizontalScroll {
            // Diverted rotation: signed 16-bit big-endian. The device's own invert flag is off in this mode.
            let rotation = Int(Int16(bitPattern: UInt16(params[0]) << 8 | UInt16(params[1])))
            let signed = settings.invertThumbwheel ? -rotation : rotation
            if settings.thumbwheelAction == .smoothScroll {
                // Continuous pixel events: apps like draw.io pan on these but zoom on line-based wheel events.
                let pixels = signed * Self.pixelsPerCount
                if pixels != 0 {
                    CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2, wheel1: 0,
                            wheel2: Int32(pixels), wheel3: 0)?.post(tap: .cgSessionEventTap)
                }
                return
            }
            let steps = entry.thumbwheel.steps(
                rotation: signed,
                stepSize: settings.thumbwheelAction.stepSize, now: ProcessInfo.processInfo.systemUptime)
            for _ in 0..<abs(steps) { settings.thumbwheelAction.perform(forward: steps > 0) }
        }
    }

    private func divertedButtons(_ entry: Tracked, _ params: [UInt8]) {
        let down = stride(from: 0, to: 8, by: 2).map { Array(params[$0...$0 + 1]) }
        for (control, action) in tilts where entry.hasTilt {
            if !down.contains(control) {
                entry.tiltDown.removeAll { $0 == control }
            } else if !entry.tiltDown.contains(control) {
                entry.tiltDown.append(control)
                action?.perform()
            }
        }
        if entry.gestureHeld == nil, let button = entry.gestureButtons.first(where: down.contains) {
            entry.gestureHeld = button
            entry.gestureDX = 0
            entry.gestureDY = 0
        } else if let button = entry.gestureHeld, !down.contains(button) {
            entry.gestureHeld = nil
            let gesture = ThumbGesture.classify(dx: entry.gestureDX, dy: entry.gestureDY, threshold: settings.swipeThreshold)
            (button == Self.hapticPanel ? settings.panelGestures : settings.gestures)[gesture]?.perform()
        }
    }

    /// Debounced: reconnects tend to arrive as a burst of notifications.
    private func scheduleConfigure(_ entry: Tracked, after delay: TimeInterval, attempt: Int = 1) {
        entry.configureGeneration += 1
        let generation = entry.configureGeneration
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self, weak entry] in
            guard let self, let entry, entry.configureGeneration == generation else { return }
            if configure(entry) {
                writeStatus()
            } else if let delay = retryDelay(attempt: attempt, lastError: entry.device.lastPingError) {
                // Blocked (e.g. Secure Input, which sends no notification when it ends): keep polling until detach.
                scheduleConfigure(entry, after: delay, attempt: attempt + 1)
            }
        }
    }

    /// Returns false if the device didn't answer (asleep, mid-reconnect).
    private func configure(_ entry: Tracked) -> Bool {
        let device = entry.device
        device.resetFeatures()
        entry.gestureHeld = nil
        entry.tiltDown = []
        guard device.ping() else {
            entry.configured = false
            if case .sendFailed(kIOReturnNotPermitted)? = device.lastPingError, let pid = Transport.secureInputPID {
                entry.problem = "Can't reach the device: Secure Input is on (pid \(pid))"
            } else {
                entry.problem = "Can't reach the device" + (device.lastPingError.map { ": \($0)" } ?? " (asleep or reconnecting)")
            }
            writeStatus()
            return false
        }
        device.loadIdentity()
        // A timeout or send failure is not "unsupported": fail so the caller retries.
        func supports(_ feature: UInt16) -> Bool {
            do { return try device.featureIndex(feature) != nil } catch {
                device.lastPingError = error as? HIDPPError ?? .timeout
                return false
            }
        }
        _ = supports(HIDPP.Feature.wirelessStatus) // cache its index to spot reconnects
        let hasWheel = supports(HIDPP.Feature.hiresWheel)
        let hasThumbwheel = supports(HIDPP.Feature.thumbwheel)
        guard device.lastPingError == nil else { return false }

        var applied: [String] = []
        var problems: [String] = []
        func attempt(_ label: String, _ body: () throws -> Void) {
            do { try body(); applied.append(label) } catch HIDPPError.unsupported {
            } catch { problems.append("\(label) failed: \(error)") }
        }

        if hasWheel {
            attempt(settings.invertWheel ? "wheel inverted" : "wheel normal") {
                let mode = try device.call(HIDPP.Feature.hiresWheel, 1) // getWheelMode
                // Bit 0: report via HID++ (no, keep native). Bit 1: hi-res (no, native
                // macOS doesn't understand it). Bit 2: invert. Keep the other bits.
                let flags = mode[0] & ~0x07 | (settings.invertWheel ? 0x04 : 0)
                try device.call(HIDPP.Feature.hiresWheel, 2, [flags, mode[1], mode[2]])
            }
        }
        if hasThumbwheel {
            let divert = settings.thumbwheelAction != .horizontalScroll
            attempt("thumb wheel: \(settings.thumbwheelAction.rawValue)\(settings.invertThumbwheel ? ", inverted" : "")") {
                // setReporting [diverted, inverted]. Diverted, the inversion is done in software.
                try device.call(HIDPP.Feature.thumbwheel, 2, divert ? [1, 0] : [0, settings.invertThumbwheel ? 1 : 0])
            }
        }
        // getCidReporting fails for a control the mouse doesn't have.
        func answers(_ button: [UInt8]) -> Bool { (try? device.call(HIDPP.Feature.reprogControls, 2, button)) != nil }
        entry.gestureButtons = !device.isMouse ? [] : [Self.hapticPanel, Self.thumbButton].filter(answers)
        if entry.gestureButtons.isEmpty && device.isMouse && answers(Self.middleButton) {
            entry.gestureButtons = [Self.middleButton]
        }
        for button in entry.gestureButtons {
            let divert = divertsGesture(button == Self.hapticPanel ? settings.panelGestures : settings.gestures)
            let name = button == Self.hapticPanel ? "haptic panel" : button == Self.thumbButton ? "gesture button" : "middle button"
            attempt(divert ? "\(name) diverted" : "\(name) native") {
                // setCidReporting flags: divert (bit 0, valid bit 1), raw XY (bit 4, valid
                // bit 5) so swipes can be measured. Undiverting = valid bits, values 0.
                do {
                    try device.call(HIDPP.Feature.reprogControls, 3, button + [divert ? 0x33 : 0x22])
                } catch HIDPPError.hidpp20 where divert {
                    try device.call(HIDPP.Feature.reprogControls, 3, button + [0x03])
                    Log.info("\(device.name): no raw XY on the \(name), only clicks will work")
                }
            }
        }
        entry.hasTilt = false
        var tiltDiverted = false
        for (control, action) in tilts where answers(control) {
            entry.hasTilt = true
            let divert = isRealAction(action)
            do {
                // Divert only: no raw XY. Undiverting = valid bit, value 0.
                try device.call(HIDPP.Feature.reprogControls, 3, control + [divert ? 0x03 : 0x02])
                tiltDiverted = tiltDiverted || divert
            } catch { problems.append("wheel tilt failed: \(error)") }
        }
        if tiltDiverted { applied.append("wheel tilt diverted") }
        loadSlots(entry)
        entry.switchedTo = nil
        entry.configured = true
        entry.problem = problems.isEmpty ? nil : problems.joined(separator: "; ")
        let summary = (applied + problems).joined(separator: ", ")
        Log.info("\(device.name) (\(device.kindName), \(device.route)): \(summary.isEmpty ? "nothing to do" : summary)")
        return true
    }

    // MARK: Easy-Switch

    private func loadSlots(_ entry: Tracked) {
        let device = entry.device
        entry.slots = device.hasEasySwitch ? (try? device.hostSlots()) ?? [] : []
        entry.canForget = !entry.slots.isEmpty && device.canForgetHosts
    }

    /// Runs a change the app asked for, then reports the result.
    private func perform(_ command: AgentCommand) {
        guard let entry = tracked.first(where: { $0.configured && $0.device.name == command.device }) else {
            failure = .init(command: command.id, message: "\(command.device) isn't connected.")
            return writeStatus()
        }
        let device = entry.device
        do {
            switch command.action {
            case .switchHost(let slot):
                entry.switchedTo = slot
                try device.switchHost(to: slot) // it leaves without replying
            case .rename(let slot, let name):
                try device.renameHost(slot, to: name)
                loadSlots(entry)
            case .forget(let slot):
                try device.forgetHost(slot)
                loadSlots(entry)
            }
            failure = nil
        } catch {
            entry.switchedTo = nil
            failure = .init(command: command.id, message: "The device answered: \(error).")
        }
        writeStatus()
    }
}
