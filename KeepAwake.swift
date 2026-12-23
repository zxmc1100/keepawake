// KeepAwake: menu bar app that keeps the Mac running with the lid closed, rejoins known Wi-Fi
// and shows what the charger delivers. macOS itself does the locking. Everything is event-driven;
// see README.md.
import AppKit
import CoreAudio
import CoreWLAN
import IOKit
import IOKit.ps
import Network
import ServiceManagement
import UserNotifications
import os

let guardLabel = "com.zxmc.keepawake.guard"
let resetLabel = "com.zxmc.keepawake.reset"
let socketPath = "/var/run/\(guardLabel).sock"
let log = Logger(subsystem: "com.zxmc.keepawake", category: "app")

// Root side. launchd starts it per connection with the socket as stdin; `cat` blocks until the
// app closes the socket or dies for any reason (SIGKILL included), so it uses no CPU while armed
// and sleep can never stay disabled behind a dead app. Input only ever goes to /dev/null.
// PIPE is ignored because the app may already be gone when the ack is written. `cat` runs in the
// background because sh only runs a trap once its foreground command ends, and `wait` can be interrupted.
// A closed lid sleeps straight away, because clearing disablesleep alone doesn't trigger clamshell
// sleep. CausesSleep is No when docked to an external display, which must keep running.
// shortcut: guards aren't serialized, so a re-arm within the ~100 ms of a restore could lose to it; reopening the menu takes longer, serialize if anything but the menu ever arms.
let guardScript = """
trap '' PIPE
trap '/usr/bin/pmset -a disablesleep 0; exit 0' HUP INT TERM
/usr/bin/pmset -a disablesleep 1 >/dev/null 2>&1 || exit 1
echo ok
exec >/dev/null 2>&1
exec 3<&0
/bin/cat <&3 &
wait $!
/usr/bin/pmset -a disablesleep 0
[ "$(/usr/sbin/ioreg -r -k AppleClamshellState -d 1 | /usr/bin/grep -c 'AppleClamshell.*= Yes')" = 2 ] && /usr/bin/pmset sleepnow
exit 0
"""

func daemonPlists(uid: Int) -> [(label: String, data: Data)] {
    let guardJob: [String: Any] = [
        "Label": guardLabel,
        "ProgramArguments": ["/bin/sh", "-c", guardScript],
        "inetdCompatibility": ["Wait": false],
        "Sockets": ["Listener": ["SockPathName": socketPath, "SockPathMode": 0o600, "SockPathOwner": uid]],
    ]
    // A power cut skips the guard's restore, and SleepDisabled survives a reboot.
    let resetJob: [String: Any] = [
        "Label": resetLabel,
        "ProgramArguments": ["/usr/bin/pmset", "-a", "disablesleep", "0"],
        "RunAtLoad": true,
    ]
    return [guardJob, resetJob].map {
        ($0["Label"] as! String, try! PropertyListSerialization.data(fromPropertyList: $0, format: .xml, options: 0))
    }
}

func daemonPath(_ label: String) -> String { "/Library/LaunchDaemons/\(label).plist" }

// Shows the macOS password dialog; only needed the first time or after a plist changes.
func installHelperIfNeeded() -> Bool {
    let plists = daemonPlists(uid: Int(getuid()))
    // launchd removes the socket when the job is unloaded, so this also repairs a booted-out guard.
    let current = plists.allSatisfy { FileManager.default.contents(atPath: daemonPath($0.label)) == $0.data }
    if current && FileManager.default.fileExists(atPath: socketPath) { return true }
    // base64 because the XML is full of quotes, and no temp file a root process would read back.
    let writes = plists.map { plist -> String in
        let path = daemonPath(plist.label)
        return "/bin/echo \(plist.data.base64EncodedString()) | /usr/bin/base64 -D > \(path); "
            + "/usr/sbin/chown root:wheel \(path); /bin/chmod 644 \(path)"
    }.joined(separator: "; ")
    // The reset job is left for launchd to load at boot: loading it now would race the guard's disablesleep 1.
    let commands = "/bin/launchctl bootout system/\(guardLabel) 2>/dev/null || true; \(writes); "
        + "/bin/launchctl bootstrap system \(daemonPath(guardLabel))"
    let source = "do shell script \"set -e; \(commands)\" with prompt \"KeepAwake needs to install a small helper to control lid-closed sleep. You will only be asked once.\" with administrator privileges"
    var error: NSDictionary?
    _ = NSAppleScript(source: source)?.executeAndReturnError(&error)
    if let error { log.error("helper install failed: \(error, privacy: .public)") }
    return error == nil
}

// Existence check that also sees minimized, tabbed and other-Space windows, which
// .optionIncludingWindow misses. Costs about 0.15 ms.
func windowExists(_ id: CGWindowID) -> Bool {
    let ids = [UnsafeRawPointer(bitPattern: UInt(id))]
    let array = ids.withUnsafeBufferPointer { CFArrayCreate(nil, UnsafeMutablePointer(mutating: $0.baseAddress), 1, nil) }
    if let found = CGWindowListCreateDescriptionFromArray(array) as? [Any], !found.isEmpty { return true }
    // No answer about any window means WindowServer can't tell, not that the window closed.
    return (CGWindowListCopyWindowInfo(.optionAll, kCGNullWindowID) as? [Any] ?? []).isEmpty
}

// Skips the invisible helper windows some apps keep at the normal window level.
func frontWindow(of pid: pid_t) -> CGWindowID? {
    let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
    return windows.first {
        guard $0[kCGWindowOwnerPID as String] as? pid_t == pid, $0[kCGWindowLayer as String] as? Int == 0,
              let bounds = $0[kCGWindowBounds as String] as! CFDictionary?,
              let rect = CGRect(dictionaryRepresentation: bounds) else { return false }
        return rect.width >= 100 && rect.height >= 100
    }?[kCGWindowNumber as String] as? CGWindowID
}

// Private API, used on top of the public scan and skipped cleanly if Apple removes it.
enum AutoJoin {
    // static let so it only loads once needed; top-level globals in this file initialize at launch.
    static let client: NSObject? = {
        guard dlopen("/System/Library/PrivateFrameworks/CoreWiFi.framework/CoreWiFi", RTLD_LAZY) != nil,
              let type = NSClassFromString("CWFInterface") as? NSObject.Type else { return nil }
        let client = type.init()
        _ = client.perform(NSSelectorFromString("activate"))
        return client
    }()

    // CWFAutoJoinParameters.trigger values, read from the class's own description.
    static let retry = 4
    static let instantHotspot = 61

    static func request(trigger: Int) {
        let selector = NSSelectorFromString("performAutoJoinWithParameters:error:")
        guard let client, client.responds(to: selector),
              let type = NSClassFromString("CWFAutoJoinParameters") as? NSObject.Type else { return }
        let parameters = type.init()
        guard parameters.responds(to: NSSelectorFromString("setTrigger:")) else { return }
        parameters.setValue(trigger, forKey: "trigger")
        _ = client.perform(selector, with: parameters, with: nil)
    }
}

// Instant Hotspot finds the iPhone over Bluetooth, so with it off the phone can never be reached.
// Slow (a process spawn), so never call this on the main thread.
func bluetoothIsOff() -> Bool {
    let process = Process()
    let pipe = Pipe()
    process.executableURL = URL(fileURLWithPath: "/usr/sbin/system_profiler")
    process.arguments = ["SPBluetoothDataType", "-json"]
    process.standardOutput = pipe
    process.standardError = FileHandle.nullDevice
    guard (try? process.run()) != nil else { return false }
    let output = pipe.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    return isBluetoothOffReport(String(decoding: output, as: UTF8.self))
}

func isBluetoothOffReport(_ report: String) -> Bool { report.contains("\"controller_state\" : \"attrib_off\"") }

func retryDelay(attempt: Int) -> TimeInterval { min(300, 15 * pow(2, Double(attempt))) }

enum Tie {
    case window(CGWindowID, pid_t, String)
    case app(pid_t, String)

    var pid: pid_t {
        switch self {
        case .window(_, let pid, _), .app(let pid, _): return pid
        }
    }
    var summary: String {
        switch self {
        case .window(_, _, let name): return "until \(name) window closes"
        case .app(_, let name): return "until \(name) quits"
        }
    }
}

// MARK: Lid

func lidIsClosed() -> Bool {
    let root = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
    defer { IOObjectRelease(root) }
    return IORegistryEntryCreateCFProperty(root, "AppleClamshellState" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? Bool ?? false
}

// A closed lid with an external display is a desk setup: the Mac is in use.
func hasExternalDisplay() -> Bool {
    var ids = [CGDirectDisplayID](repeating: 0, count: 16)
    var count: UInt32 = 0
    CGGetOnlineDisplayList(16, &ids, &count)
    return ids.prefix(Int(count)).contains { CGDisplayIsBuiltin($0) == 0 }
}

func defaultOutputDevice() -> AudioDeviceID? {
    var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    var device = AudioDeviceID(0)
    var size = UInt32(MemoryLayout<AudioDeviceID>.size)
    let status = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &device)
    return status == noErr && device != 0 ? device : nil
}

// False if nothing changed: already in that state, or the device has no mute (some HDMI outputs).
func setMute(_ device: AudioDeviceID, _ mute: Bool) -> Bool {
    var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyMute, mScope: kAudioDevicePropertyScopeOutput, mElement: kAudioObjectPropertyElementMain)
    var value = UInt32(0)
    var size = UInt32(MemoryLayout<UInt32>.size)
    guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, &value) == noErr, (value != 0) != mute else { return false }
    value = mute ? 1 : 0
    return AudioObjectSetPropertyData(device, &address, 0, nil, size, &value) == noErr
}

// The apps' own processes plus their helpers. Safari's pages, for example, are not its child
// processes, so this asks macOS which app each process works for (private call, skipped if removed).
func processes(of apps: Set<pid_t>) -> [pid_t] {
    typealias Responsible = @convention(c) (pid_t) -> pid_t
    guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "responsibility_get_pid_responsible_for_pid") else { return Array(apps) }
    let responsible = unsafeBitCast(symbol, to: Responsible.self)
    var pids = [pid_t](repeating: 0, count: Int(proc_listallpids(nil, 0)) + 100)
    let count = proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.size))
    return pids.prefix(max(0, Int(count))).filter { $0 > 1 && $0 != getpid() && (apps.contains($0) || apps.contains(responsible($0))) }
}

// Pauses processes. A small shell resumes them once its input closes, which the kernel does
// however this app ends, so a crash can't leave apps frozen.
final class Freezer {
    private let input = Pipe(), output = Pipe()

    init?(_ pids: [pid_t]) {
        guard !pids.isEmpty else { return nil }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", "trap '' HUP INT TERM; /bin/cat >/dev/null; kill -CONT \"$@\" 2>/dev/null", "sh"] + pids.map(String.init)
        process.standardInput = input
        process.standardOutput = output
        do { try process.run() } catch {
            log.error("freeze: \(error, privacy: .public)")
            return nil
        }
        for pid in pids { kill(pid, SIGSTOP) }
    }

    // Returns once everything runs again, so a late resume can't undo the next freeze.
    func thaw() {
        try? input.fileHandleForWriting.close()
        _ = output.fileHandleForReading.readDataToEndOfFile()
    }
}

func timeLeft(_ seconds: TimeInterval) -> String {
    let minutes = Int((max(0, seconds) / 60).rounded(.up))
    return String(format: "%d:%02d", minutes / 60, minutes % 60)
}

final class App: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let defaults = UserDefaults.standard

    private var guardFD: Int32 = -1
    private var guardSource: DispatchSourceRead?
    private var awakeSince: Date?
    private var tie: Tie?
    private var endsAt: Date?
    private var endTimer: Timer? // window check or time limit
    private var problem: String? { didSet { updateIcon() } }

    private var pathMonitor: NWPathMonitor?
    private var online = true
    private var wifiAttempt = 0
    private var wifiRetry: DispatchWorkItem?
    private var bluetoothOff = false

    private var activity: NSObjectProtocol?

    private var charger = ChargerReading(battery: [:], adapter: nil, thermal: .nominal)
    private var chargerAlerts = ChargerAlerts()
    private var chargerRecheck: DispatchWorkItem?
    private var batteryWatch: io_object_t = 0

    private var lidWatch: io_object_t = 0
    private var mutedDevices: Set<AudioDeviceID> = []
    private var freezer: Freezer?

    private var wifiEnabled: Bool { defaults.bool(forKey: "reconnectWiFi") }
    private var stayOnMinutes: Int { defaults.integer(forKey: "stayOnMinutes") } // 0: until turned off
    private var batteryFloor: Int { defaults.integer(forKey: "batteryFloor") } // 0: never
    private var muteEnabled: Bool { defaults.bool(forKey: "muteLidClosed") }
    private var freezeEnabled: Bool { defaults.bool(forKey: "freezeLidClosed") }
    private var keptApps: [String] { defaults.stringArray(forKey: "keepRunning") ?? [] }

    func applicationDidFinishLaunching(_ note: Notification) {
        let others = NSRunningApplication.runningApplications(withBundleIdentifier: Bundle.main.bundleIdentifier ?? "")
        if others.contains(where: { $0 != .current }) { NSApp.terminate(nil); return }

        defaults.register(defaults: [
            "reconnectWiFi": true,
            // Freezing a terminal or Claude would stop the very job the Mac is kept awake for.
            "keepRunning": ["com.apple.finder", "com.apple.Terminal", "com.googlecode.iterm2", "com.mitchellh.ghostty",
                            "dev.warp.Warp-Stable", "com.microsoft.VSCode", "com.anthropic.claudefordesktop"],
        ])
        // Wi-Fi reconnect only works while the app runs, so start at login by default.
        if !defaults.bool(forKey: "loginItemOffered") {
            defaults.set(true, forKey: "loginItemOffered")
            do { try SMAppService.mainApp.register() } catch { log.error("login item: \(error, privacy: .public)") }
        }

        // App Nap would stretch the tie timer to minutes. Holds no power assertion, so sleep still works.
        activity = ProcessInfo.processInfo.beginActivity(options: .userInitiatedAllowingIdleSystemSleep, reason: "React to window and Wi-Fi events")

        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu
        updateIcon()
        watchCharger()
        watchLid()

        if wifiEnabled {
            startWiFiMonitor()
            refreshBluetoothState()
        }
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(appTerminated), name: NSWorkspace.didTerminateApplicationNotification, object: nil)
    }

    func applicationWillTerminate(_ note: Notification) { lidOpened() }

    private func updateIcon() {
        let symbol = problem != nil ? "exclamationmark.triangle" : (awakeSince != nil ? "bolt.fill" : "bolt")
        let description = problem ?? (awakeSince != nil ? "KeepAwake: on" : "KeepAwake: off")
        statusItem.button?.image = NSImage(systemSymbolName: symbol, accessibilityDescription: description)?
            .withSymbolConfiguration(.init(pointSize: 11, weight: .regular))
        statusItem.button?.image?.isTemplate = true
        statusItem.button?.appearsDisabled = problem == nil && awakeSince == nil // stay quiet in the menu bar when off
        statusItem.button?.toolTip = description
    }

    // MARK: Menu (rebuilt on open, so nothing updates in the background)

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        func add(_ title: String, _ action: Selector? = nil, on: Bool = false, key: String = "", value: Any? = nil, to menu: NSMenu = menu) {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
            item.target = self
            item.state = on ? .on : .off
            item.isEnabled = action != nil
            item.representedObject = value
            menu.addItem(item)
        }
        func submenu(_ title: String) -> NSMenu {
            let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            let submenu = NSMenu()
            item.submenu = submenu
            menu.addItem(item)
            return submenu
        }

        chargerChanged() // fresh reading for the charger lines below
        if let problem { add("⚠︎ \(problem)") }
        for issue in chargerAlerts.active { add((issue.danger ? "⛔︎ " : "⚠︎ ") + issue.title) }
        if let awakeSince {
            let time = awakeSince.formatted(date: .omitted, time: .shortened)
            add("Awake since \(time)" + (tie.map { ", \($0.summary)" } ?? "")
                + (endsAt.map { ", \(timeLeft($0.timeIntervalSinceNow)) left" } ?? ""))
        }
        add("Keep Awake", #selector(toggleAwake), on: awakeSince != nil)
        let durations = submenu("How Long to Stay On")
        for (title, minutes) in [("30 Minutes", 30), ("1 Hour", 60), ("2 Hours", 120), ("4 Hours", 240), ("8 Hours", 480), ("Until I Turn It Off", 0)] {
            add(title, #selector(pickDuration), on: stayOnMinutes == minutes, value: minutes, to: durations)
        }

        // The status menu doesn't activate this app, so "frontmost" is still what the user was just using.
        let front = NSWorkspace.shared.frontmostApplication
        if let front, front != .current, let name = front.localizedName {
            let window = frontWindow(of: front.processIdentifier)
            var isTiedToWindow = false, isTiedToApp = false
            if let tie, tie.pid == front.processIdentifier {
                if case .window(let id, _, _) = tie { isTiedToWindow = id == window } else { isTiedToApp = true }
            }
            add("Until This \(name) Window Closes", window != nil ? #selector(tieToWindow) : nil, on: isTiedToWindow)
            add("Until \(name) Quits", #selector(tieToApp), on: isTiedToApp)
        }

        menu.addItem(.separator())
        let floors = submenu("Turn Off When Battery Is Below" + (batteryFloor > 0 ? " \(batteryFloor)%" : "…"))
        for floor in [0, 10, 20, 30, 40, 50] {
            add(floor == 0 ? "Never" : "\(floor)%", #selector(pickBatteryFloor), on: batteryFloor == floor, value: floor, to: floors)
        }
        add("Mute Sound With the Lid Closed", #selector(toggleMute), on: muteEnabled)
        add("Freeze Other Apps With the Lid Closed", #selector(toggleFreeze), on: freezeEnabled)
        if freezeEnabled {
            let kept = submenu("Keep Running")
            for app in dockApps() {
                guard let id = app.bundleIdentifier, let name = app.localizedName else { continue }
                add(name, #selector(toggleKept), on: keptApps.contains(id), value: id, to: kept)
            }
        }

        if charger.connected {
            menu.addItem(.separator())
            add("Charger: " + (charger.contractText.map { $0.replacingOccurrences(of: "W (", with: "W max (") } ?? "connected"))
            if let watts = charger.inWatts {
                let batt = charger.battWatts, mac = fmt(max(0, watts - batt), 1)
                add("Getting \(fmt(watts, 1))W: " + (abs(batt) < 0.1 ? "all for the Mac"
                    : batt > 0 ? "Mac \(mac)W, battery charging \(fmt(batt, 1))W"
                    : "Mac \(mac)W, battery helping \(fmt(-batt, 1))W"))
            } else {
                add("Getting: measuring…") // macOS refreshes this about once a minute
            }
        } else {
            menu.addItem(.separator())
            // Right after unplugging, macOS still reports the last charging value until its next refresh.
            add(charger.battWatts < 0 ? "On battery: Mac using \(fmt(-charger.battWatts, 1))W" : "On battery: measuring…")
        }

        menu.addItem(.separator())
        if wifiEnabled {
            add("Wi-Fi: " + wifiStatus())
            if bluetoothOff { add("⚠︎ Bluetooth is off: iPhone hotspot can't connect") }
            refreshBluetoothState() // shows on the next open; a process spawn must not delay this menu
        }
        add("Reconnect Wi-Fi Automatically", #selector(toggleWiFi), on: wifiEnabled)
        add("Launch at Login", #selector(toggleLogin), on: SMAppService.mainApp.status == .enabled)
        menu.addItem(.separator())
        add("Quit KeepAwake", #selector(NSApplication.terminate(_:)), key: "q")
        menu.items.last?.target = NSApp
    }

    // MARK: Keep awake

    @objc private func toggleAwake() {
        if guardFD >= 0 { disarm() } else { arm(minutes: stayOnMinutes) }
    }

    // Also turns Keep Awake on, or restarts the time if it's already on.
    @objc private func pickDuration(_ item: NSMenuItem) {
        defaults.set(item.representedObject as? Int ?? 0, forKey: "stayOnMinutes")
        arm(minutes: stayOnMinutes)
    }

    @objc private func tieToWindow() {
        guard let front = NSWorkspace.shared.frontmostApplication, let name = front.localizedName,
              let id = frontWindow(of: front.processIdentifier) else { return }
        arm(tie: .window(id, front.processIdentifier, name))
    }

    @objc private func tieToApp() {
        guard let front = NSWorkspace.shared.frontmostApplication, let name = front.localizedName else { return }
        arm(tie: .app(front.processIdentifier, name))
    }

    private func arm(tie newTie: Tie? = nil, minutes: Int = 0) {
        problem = nil
        setEnd(tie: newTie, minutes: minutes)
        if guardFD >= 0 { return }
        guard installHelperIfNeeded() else {
            setEnd()
            problem = "KeepAwake helper not installed"
            return
        }

        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        _ = withUnsafeMutableBytes(of: &address.sun_path) {
            strlcpy($0.baseAddress!.assumingMemoryBound(to: CChar.self), socketPath, $0.count)
        }
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard connected == 0 else {
            log.error("guard connect failed: \(errno, privacy: .public)")
            close(fd)
            setEnd()
            problem = "Could not reach KeepAwake helper"
            return
        }

        guardFD = fd
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: .main)
        source.setEventHandler { [weak self] in
            guard let self else { return }
            var buffer = [UInt8](repeating: 0, count: 8)
            if read(fd, &buffer, buffer.count) > 0 {
                self.awakeSince = Date()
                self.updateIcon()
                log.notice("keep awake on")
                self.chargerChanged() // the battery may already be below the limit
            } else {
                self.disarm()
                self.problem = "Keep Awake stopped: helper exited"
            }
        }
        source.setCancelHandler { close(fd) }
        source.resume()
        guardSource = source
    }

    // Closing the socket is the whole off switch: the root guard restores sleep on EOF.
    private func disarm() {
        guardSource?.cancel()
        guardSource = nil
        guardFD = -1
        awakeSince = nil
        problem = nil
        setEnd()
        updateIcon()
        log.notice("keep awake off")
    }

    private func setEnd(tie newTie: Tie? = nil, minutes: Int = 0) {
        tie = newTie
        endsAt = minutes > 0 ? Date(timeIntervalSinceNow: Double(minutes) * 60) : nil
        endTimer?.invalidate()
        endTimer = nil
        // shortcut: 10 s poll because window-closed events need the Accessibility permission; AXObserver is the upgrade if this delay ever matters.
        if case .window(let id, _, _) = newTie {
            let timer = Timer.scheduledTimer(withTimeInterval: 10, repeats: true) { [weak self] _ in
                if !windowExists(id) { self?.tieEnded() }
            }
            timer.tolerance = 5
            endTimer = timer
        } else if let endsAt {
            endTimer = Timer.scheduledTimer(withTimeInterval: endsAt.timeIntervalSinceNow, repeats: false) { [weak self] _ in
                log.notice("time is up, ending keep awake")
                self?.disarm()
            }
        }
    }

    private func tieEnded() {
        log.notice("tied target gone, ending keep awake")
        disarm()
    }

    @objc private func appTerminated(_ note: Notification) {
        let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
        if let tie, app?.processIdentifier == tie.pid { tieEnded() }
    }

    // MARK: Lid closed

    private func watchLid() {
        let context = Unmanaged.passUnretained(self).toOpaque()
        let port = IONotificationPortCreate(kIOMainPortDefault)
        IONotificationPortSetDispatchQueue(port, .main)
        let root = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        IOServiceAddInterestNotification(port, root, kIOGeneralInterest, { context, _, _, _ in
            Unmanaged<App>.fromOpaque(context!).takeUnretainedValue().lidChanged()
        }, context, &lidWatch)
        IOObjectRelease(root)
        // Docking or undocking with the lid closed.
        NotificationCenter.default.addObserver(self, selector: #selector(lidChanged), name: NSApplication.didChangeScreenParametersNotification, object: nil)
        // Headphones disconnecting must not send the sound to the speakers.
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, .main) { [weak self] _, _ in self?.lidChanged() }
    }

    // Once applied, both last until the lid opens, even if Keep Awake ends first: the Mac is going to sleep then.
    @objc private func lidChanged() {
        guard lidIsClosed(), !hasExternalDisplay() else { return lidOpened() }
        guard awakeSince != nil else { return }
        if muteEnabled, let device = defaultOutputDevice(), setMute(device, true) { mutedDevices.insert(device) }
        if freezeEnabled, freezer == nil {
            let inUse = tie?.pid ?? NSWorkspace.shared.frontmostApplication?.processIdentifier
            let apps = dockApps().filter { $0.processIdentifier != inUse && !keptApps.contains($0.bundleIdentifier ?? "") }
            freezer = Freezer(processes(of: Set(apps.map(\.processIdentifier))))
            log.notice("lid closed, froze \(apps.count, privacy: .public) apps")
        }
    }

    private func lidOpened() {
        for device in mutedDevices { _ = setMute(device, false) }
        mutedDevices = []
        freezer?.thaw()
        freezer = nil
    }

    // Menu bar and background apps (VPNs, sync) are never frozen.
    private func dockApps() -> [NSRunningApplication] {
        NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular && $0.processIdentifier > 0 && $0 != .current }
    }

    // MARK: Wi-Fi

    private func wifiStatus() -> String {
        if online { return "Connected" }
        return CWWiFiClient.shared().interface()?.powerOn() == false ? "Turned off" : "Searching for known networks…"
    }

    private func refreshBluetoothState() {
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let off = bluetoothIsOff()
            DispatchQueue.main.async { self?.bluetoothOff = off }
        }
    }

    private func startWiFiMonitor() {
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            // A VPN tunnel can report a route with no real network under it, so require a physical link.
            let physical = path.availableInterfaces.contains { [.wifi, .wiredEthernet, .cellular].contains($0.type) }
            self?.pathChanged(online: path.status == .satisfied && physical)
        }
        monitor.start(queue: .main)
        pathMonitor = monitor
    }

    private func stopWiFiMonitor() {
        pathMonitor?.cancel()
        pathMonitor = nil
        wifiRetry?.cancel()
    }

    private func pathChanged(online isOnline: Bool) {
        if isOnline != online { log.notice("online: \(isOnline, privacy: .public)") }
        online = isOnline
        wifiRetry?.cancel()
        wifiAttempt = 0
        if !isOnline { scheduleWiFiNudge() }
    }

    private func scheduleWiFiNudge() {
        let work = DispatchWorkItem { [weak self] in self?.nudgeWiFi() }
        wifiRetry = work
        DispatchQueue.main.asyncAfter(deadline: .now() + retryDelay(attempt: wifiAttempt), execute: work)
        wifiAttempt += 1
    }

    // macOS holds the Wi-Fi passwords and refuses joins without them (-3900), so it has to do the
    // joining itself. A scan makes it auto-join any known network found, in the user's priority order.
    // Known networks get the first try, because the hotspot uses the phone's cellular data.
    private func nudgeWiFi() {
        guard let wifi = CWWiFiClient.shared().interface(), wifi.powerOn() else {
            scheduleWiFiNudge() // Wi-Fi switched off by the user: respect that, look again later.
            return
        }
        let retry = wifiRetry
        let trigger = wifiAttempt <= 1 ? AutoJoin.retry : AutoJoin.instantHotspot
        log.notice("offline, scanning for known networks")
        DispatchQueue.global(qos: .utility).async { [weak self] in
            _ = try? wifi.scanForNetworks(withSSID: nil)
            AutoJoin.request(trigger: trigger)
            let off = bluetoothIsOff()
            DispatchQueue.main.async {
                self?.bluetoothOff = off
                guard let self, retry?.isCancelled == false, !self.online else { return }
                self.scheduleWiFiNudge()
            }
        }
    }

    // MARK: Settings

    @objc private func pickBatteryFloor(_ item: NSMenuItem) {
        defaults.set(item.representedObject as? Int ?? 0, forKey: "batteryFloor")
        chargerChanged()
    }

    @objc private func toggleMute() { defaults.set(!muteEnabled, forKey: "muteLidClosed") }

    @objc private func toggleFreeze() { defaults.set(!freezeEnabled, forKey: "freezeLidClosed") }

    @objc private func toggleKept(_ item: NSMenuItem) {
        guard let id = item.representedObject as? String else { return }
        defaults.set(keptApps.contains(id) ? keptApps.filter { $0 != id } : keptApps + [id], forKey: "keepRunning")
    }

    @objc private func toggleWiFi() {
        defaults.set(!wifiEnabled, forKey: "reconnectWiFi")
        if wifiEnabled { startWiFiMonitor() } else { stopWiFiMonitor() }
    }

    @objc private func toggleLogin() {
        problem = nil
        do {
            if SMAppService.mainApp.status == .enabled { try SMAppService.mainApp.unregister() } else { try SMAppService.mainApp.register() }
        } catch {
            problem = "Launch at Login failed: \(error.localizedDescription)"
        }
    }

    // MARK: Charger

    // Plug, unplug and charger changes, plus the battery update macOS publishes about once a minute.
    // Nothing polls: each event costs one registry read.
    private func watchCharger() {
        let context = Unmanaged.passUnretained(self).toOpaque()
        let powerSources = IOPSNotificationCreateRunLoopSource({ context in
            Unmanaged<App>.fromOpaque(context!).takeUnretainedValue().chargerChanged()
        }, context).takeRetainedValue()
        CFRunLoopAddSource(CFRunLoopGetMain(), powerSources, .defaultMode)

        let port = IONotificationPortCreate(kIOMainPortDefault)
        IONotificationPortSetDispatchQueue(port, .main)
        let battery = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSmartBattery"))
        IOServiceAddInterestNotification(port, battery, kIOGeneralInterest, { context, _, _, _ in
            Unmanaged<App>.fromOpaque(context!).takeUnretainedValue().chargerChanged()
        }, context, &batteryWatch)
        IOObjectRelease(battery)
        chargerChanged()
    }

    private func chargerChanged() {
        var reading = ChargerReading.read()
        for issue in chargerAlerts.update(&reading) { notify(issue) }
        charger = reading
        updateIcon()
        if awakeSince != nil, reading.isBelow(batteryFloor) {
            notify(ChargerIssue(id: "floor", danger: false, title: "Keep Awake turned off", tip: "Battery is below \(batteryFloor)%."))
            disarm()
        }
        // A warning is only confirmed once it has lasted 4 s, so look once more when one is waiting.
        chargerRecheck?.cancel()
        guard chargerAlerts.pending else { return }
        let work = DispatchWorkItem { [weak self] in self?.chargerChanged() }
        chargerRecheck = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 5, execute: work)
    }

    private func notify(_ issue: ChargerIssue) {
        let content = UNMutableNotificationContent()
        content.title = (issue.danger ? "⛔️ " : "⚠️ ") + issue.title
        content.body = issue.tip
        content.sound = .default
        let center = UNUserNotificationCenter.current()
        // Asks once, then answers at once; posting after the answer keeps the very first warning.
        center.requestAuthorization(options: [.alert, .sound]) { granted, _ in
            if granted { center.add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)) }
        }
    }
}

// MARK: Charger readings (info only)

// What the charger offers (its USB-PD contract, known the moment it's plugged in) and what it
// delivers (macOS telemetry, refreshed about once a minute), plus warnings when it's bad for the Mac.
// Units: volts, amps, watts, °C.
struct ChargerReading {
    var connected = false
    var percent: Double?
    var watts: Double?
    var volts: Double?
    var amps: Double?
    var inVolts: Double?
    var inAmps: Double?
    var battVolts = 0.0
    var battAmps = 0.0 // > 0 charging, < 0 draining
    var tempC: Double?
    var thermal: ProcessInfo.ThermalState = .nominal
    var updated: Date? // when macOS last refreshed the telemetry

    func isBelow(_ floor: Int) -> Bool { !connected && percent.map { $0 < Double(floor) } ?? false }
    var battWatts: Double { battVolts * battAmps }
    var inWatts: Double? {
        guard let v = inVolts, let a = inAmps, v > 0, a > 0 else { return nil }
        return v * a
    }
    var contractText: String? {
        guard let v = volts, let a = amps else { return watts.map { "\(fmt($0, 0))W" } }
        return "\(fmt(watts ?? v * a, 0))W (\(fmt(v, 1))V × \(fmt(a))A)"
    }

    static func read() -> ChargerReading {
        let battery = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSmartBattery"))
        defer { IOObjectRelease(battery) }
        var properties: Unmanaged<CFMutableDictionary>?
        IORegistryEntryCreateCFProperties(battery, &properties, kCFAllocatorDefault, 0)
        let adapter = IOPSCopyExternalPowerAdapterDetails()?.takeRetainedValue() as? [String: Any]
        return ChargerReading(battery: properties?.takeRetainedValue() as? [String: Any] ?? [:], adapter: adapter,
                              thermal: ProcessInfo.processInfo.thermalState)
    }

    // AppleSmartBattery properties and IOPS adapter details, in mV, mA and W.
    init(battery: [String: Any], adapter: [String: Any]?, thermal: ProcessInfo.ThermalState) {
        // IOKit reports signed values such as Amperage as unsigned 64-bit; int64Value restores the sign.
        func number(_ d: [String: Any]?, _ key: String) -> Double? { (d?[key] as? NSNumber).map { Double($0.int64Value) } }
        self.thermal = thermal
        connected = battery["ExternalConnected"] as? Bool ?? false
        // Already a percentage on Apple Silicon, mAh on Intel.
        if let now = number(battery, "CurrentCapacity"), let max = number(battery, "MaxCapacity"), max > 0 { percent = now / max * 100 }
        battVolts = (number(battery, "Voltage") ?? 0) / 1000
        battAmps = (number(battery, "Amperage") ?? 0) / 1000
        updated = number(battery, "UpdateTime").map { Date(timeIntervalSince1970: $0) }
        tempC = (number(battery, "Temperature") ?? number(battery, "VirtualTemperature")).map { $0 / 100 } // gone on macOS 27
        guard connected else { return }

        var details = battery["AdapterDetails"] as? [String: Any] ?? [:]
        details.merge(adapter ?? [:]) { $1 }
        watts = number(details, "Watts").flatMap { $0 > 0 ? $0 : nil }
        volts = (number(details, "AdapterVoltage") ?? number(details, "Voltage")).flatMap { $0 > 0 ? $0 / 1000 : nil }
        amps = number(details, "Current").flatMap { $0 > 0 ? $0 / 1000 : nil }
        let telemetry = battery["PowerTelemetryData"] as? [String: Any]
        inVolts = number(telemetry, "SystemVoltageIn").map { $0 / 1000 }
        inAmps = number(telemetry, "SystemCurrentIn").map { $0 / 1000 }
    }

    // Problems in this one reading, dangers first.
    var issues: [ChargerIssue] {
        guard connected else { return [] }
        var out: [ChargerIssue] = []
        if let v = volts, let measured = inVolts, measured > 0 {
            if measured > v * 1.1 {
                out.append(ChargerIssue(id: "overvolt", danger: true, title: "Voltage too high, unplug",
                                        tip: "\(fmt(measured, 1))V on a \(fmt(v, 1))V charger. It may be faulty."))
            } else if measured < v * 0.85, (inAmps ?? 0) > 0.5 {
                out.append(ChargerIssue(id: "sag", danger: false, title: "Voltage dropping",
                                        tip: "\(fmt(measured, 1))V of \(fmt(v, 1))V. Try another cable."))
            }
        }
        // A weak charger is fine while it still charges; it's a problem once the battery drains.
        // Only while power really flows in: right after plug-in macOS can wait about a minute before using it.
        if battAmps < -0.1, inWatts != nil {
            out.append(ChargerIssue(id: "drain", danger: false, title: "Charger too weak",
                                    tip: "Battery draining \(fmt(-battWatts, 1))W while plugged in."))
        }
        if let t = tempC, t >= 40 {
            out.append(ChargerIssue(id: "temp", danger: t >= 45, title: t >= 45 ? "Battery hot, unplug" : "Battery warm",
                                    tip: "\(fmt(t, 1))°C while charging. Let it cool."))
        }
        if thermal == .serious || thermal == .critical {
            out.append(ChargerIssue(id: "hot", danger: false, title: "Mac hot while charging", tip: "Unplug or give it airflow."))
        }
        return out.filter(\.danger) + out.filter { !$0.danger }
    }
}

struct ChargerIssue {
    let id: String
    let danger: Bool
    let title: String
    let tip: String
}

// Turns readings into warnings. Each must last 4 s, because a charger steps through 5V while it
// negotiates; readings taken before the current charger settled in are ignored, because they
// belong to the previous one; and each warning notifies once until it clears.
struct ChargerAlerts {
    private(set) var active: [ChargerIssue] = []
    private var since: [String: Date] = [:]
    private var notified: Set<String> = []
    private var connects: [Date] = []
    private var started = false
    private var wasConnected = false
    private var contract: String?
    private var contractSince = Date.distantPast

    var pending: Bool { since.count > active.count }

    // Returns the warnings to notify about, and blanks live readings in `reading` that predate the charger.
    mutating func update(_ reading: inout ChargerReading, now: Date = Date()) -> [ChargerIssue] {
        if reading.connected {
            if started && !wasConnected { connects.append(now) }
            if reading.contractText != contract {
                contract = reading.contractText
                contractSince = started ? now : .distantPast // already plugged in at launch: its readings are current
            }
        } else {
            contract = nil
        }
        started = true
        wasConnected = reading.connected
        connects.removeAll { now.timeIntervalSince($0) > 60 }
        if reading.connected, let updated = reading.updated, updated.timeIntervalSince(contractSince) < 20 {
            reading.inVolts = nil
            reading.inAmps = nil
        }

        var found = reading.issues
        if connects.count >= 3 {
            found.insert(ChargerIssue(id: "flapping", danger: true, title: "Charger keeps disconnecting",
                                      tip: "Check the cable and port, or try another charger."), at: 0)
        }
        let ids = Set(found.map(\.id))
        since = since.filter { ids.contains($0.key) }
        for id in ids where since[id] == nil { since[id] = now }
        active = found.filter { now.timeIntervalSince(since[$0.id]!) >= 4 }
        notified.formIntersection(active.map(\.id))
        return active.filter { notified.insert($0.id).inserted }
    }
}

// Locale-independent number: up to `digits` decimals, trailing zeros trimmed.
func fmt(_ x: Double, _ digits: Int = 2) -> String {
    var s = String(format: "%.\(digits)f", x)
    while s.contains("."), s.hasSuffix("0") || s.hasSuffix(".") { s.removeLast() }
    return s == "-0" ? "0" : s
}

// Run by install.sh before anything is installed.
func selfCheck() {
    precondition(retryDelay(attempt: 0) == 15 && retryDelay(attempt: 1) == 30 && retryDelay(attempt: 50) == 300, "Wi-Fi backoff")

    precondition(isBluetoothOffReport("\"controller_state\" : \"attrib_off\""), "Bluetooth off")
    precondition(!isBluetoothOffReport("\"controller_state\" : \"attrib_on\""), "Bluetooth on")

    precondition(timeLeft(7200) == "2:00" && timeLeft(7141) == "2:00" && timeLeft(7140) == "1:59" && timeLeft(-1) == "0:00", "time left")

    let plists = daemonPlists(uid: 501)
    precondition(plists.map(\.label) == [guardLabel, resetLabel], "daemon labels")
    let parsed = try! PropertyListSerialization.propertyList(from: plists[0].data, format: nil) as! [String: Any]
    let listener = (parsed["Sockets"] as! [String: Any])["Listener"] as! [String: Any]
    precondition(listener["SockPathMode"] as? Int == 0o600 && listener["SockPathOwner"] as? Int == 501, "socket restricted to the user")
    precondition(plists.map(\.data) == daemonPlists(uid: 501).map(\.data), "plist bytes stable, or every launch would re-prompt")

    chargerCheck()

    // A real window through the real checks, off screen.
    NSApplication.shared.setActivationPolicy(.prohibited)
    var window: NSWindow? = NSWindow(contentRect: NSRect(x: 40, y: 40, width: 200, height: 200), styleMask: .borderless, backing: .buffered, defer: false)
    window?.isReleasedWhenClosed = false
    window?.alphaValue = 0
    window?.orderFrontRegardless()
    let id = CGWindowID(window!.windowNumber)
    // Usually on screen within 0.2 s, but not always.
    for _ in 0..<20 where frontWindow(of: getpid()) != id { RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.1)) }
    precondition(windowExists(id), "open window is found")
    precondition(frontWindow(of: getpid()) == id, "front window of an app is found")
    window?.close()
    window = nil
    // A close only commits with a running event loop, so "closed" is proven by the live test in the README.
    precondition(!windowExists(99_999_999), "unknown window is gone")
    print("selfcheck ok")
}

// Real readings from a MacBook Pro (Mac16,1), in IOKit's own units and encodings.
func chargerCheck() {
    func battery(amps: Int, vin: Int = 0, iin: Int = 0, adapter: [String: Any], connected: Bool = true, updated: Int? = nil) -> [String: Any] {
        var b: [String: Any] = [
            "ExternalConnected": connected, "Voltage": 11888,
            "Amperage": NSNumber(value: UInt64(bitPattern: Int64(amps))), // negative mA arrive as unsigned 64-bit
            "PowerTelemetryData": ["SystemVoltageIn": vin, "SystemCurrentIn": iin],
            "AdapterDetails": adapter,
        ]
        b["UpdateTime"] = updated
        return b
    }
    func reading(_ b: [String: Any], thermal: ProcessInfo.ThermalState = .nominal) -> ChargerReading {
        ChargerReading(battery: b, adapter: nil, thermal: thermal)
    }
    let ugreen30: [String: Any] = ["AdapterVoltage": 20000, "Watts": 30, "Current": 1500, "Description": "pd charger"]
    let generic18: [String: Any] = ["AdapterVoltage": 12000, "Watts": 18, "Current": 1500]
    let phone15: [String: Any] = ["Voltage": 5000, "Watts": 15, "Current": 3000] // older macOS name for the voltage

    // Ugreen right after plug-in: macOS hasn't started using it, so the draining battery isn't its fault.
    let waiting = reading(battery(amps: -515, adapter: ugreen30))
    precondition(waiting.contractText == "30W (20V × 1.5A)", "contract")
    precondition(waiting.battAmps == -0.515 && waiting.issues.isEmpty, "signed amps, no drain warning before power flows")
    let charging = reading(battery(amps: 1572, vin: 19530, iin: 1443, adapter: ugreen30))
    precondition(abs(charging.inWatts! - 28.18) < 0.01 && charging.issues.isEmpty, "30W charging is fine")

    precondition(reading(battery(amps: 426, vin: 11526, iin: 1427, adapter: generic18)).issues.isEmpty, "weak but still charging: fine")
    precondition(reading(battery(amps: -506, vin: 5000, iin: 2000, adapter: phone15)).issues.map(\.id) == ["drain"], "too weak: draining")
    precondition(reading(battery(amps: 1000, vin: 22600, iin: 1000, adapter: ugreen30)).issues.first?.id == "overvolt", "overvoltage")
    precondition(reading(battery(amps: 1000, vin: 16000, iin: 2000, adapter: ugreen30)).issues.map(\.id) == ["sag"], "voltage sag")
    precondition(reading(battery(amps: 1000, adapter: ugreen30), thermal: .serious).issues.map(\.id) == ["hot"], "hot")
    precondition(reading(battery(amps: -800, adapter: ["FamilyCode": 0], connected: false)).issues.isEmpty, "on battery: no charger rules")

    func level(_ now: Int, of max: Int, connected: Bool = false) -> ChargerReading {
        reading(["ExternalConnected": connected, "CurrentCapacity": now, "MaxCapacity": max])
    }
    precondition(level(19, of: 100).isBelow(20) && level(900, of: 5000).isBelow(20), "battery below the limit, in % or mAh")
    precondition(!level(20, of: 100).isBelow(20) && !level(1, of: 100).isBelow(0), "at the limit, or no limit")
    precondition(!level(5, of: 100, connected: true).isBelow(20) && !reading([:]).isBelow(20), "plugged in, or no battery")

    // A warning is confirmed after 4 s and notified once.
    var alerts = ChargerAlerts()
    let t0 = Date(timeIntervalSince1970: 1000)
    var r = reading(battery(amps: -506, vin: 5000, iin: 2000, adapter: phone15))
    precondition(alerts.update(&r, now: t0).isEmpty && alerts.pending, "waits before warning")
    precondition(alerts.update(&r, now: t0 + 5).map(\.id) == ["drain"] && !alerts.pending, "warns once confirmed")
    precondition(alerts.update(&r, now: t0 + 10).isEmpty && alerts.active.map(\.id) == ["drain"], "no repeat")

    // Swapping to a 5V charger while macOS still reports the old 20V reading must not look like overvoltage.
    alerts = ChargerAlerts()
    r = reading(battery(amps: 1000, vin: 19900, iin: 1000, adapter: ugreen30, updated: 990))
    _ = alerts.update(&r, now: t0)
    precondition(r.inWatts != nil, "plugged in at launch: reading is current")
    for i in 1...3 {
        r = reading(battery(amps: 1000, vin: 19900, iin: 1000, adapter: phone15, updated: 990))
        _ = alerts.update(&r, now: t0 + Double(i) * 5)
        precondition(r.inWatts == nil && !alerts.active.contains { $0.id == "overvolt" }, "stale reading ignored")
    }
    r = reading(battery(amps: 1000, vin: 5100, iin: 2900, adapter: phone15, updated: 1030))
    _ = alerts.update(&r, now: t0 + 35)
    precondition(abs(r.inWatts! - 14.79) < 0.01, "fresh reading used")

    // Three plug-ins within a minute.
    alerts = ChargerAlerts()
    let on = reading(battery(amps: 1000, adapter: ugreen30)), off = reading(battery(amps: -500, adapter: [:], connected: false))
    var warned: [String] = []
    for i in 0..<10 {
        r = i % 2 == 0 ? on : off
        warned += alerts.update(&r, now: t0 + Double(i) * 3).map(\.id)
    }
    precondition(warned == ["flapping"], "flapping charger")

    precondition(fmt(20) == "20" && fmt(3.25) == "3.25" && fmt(0.5) == "0.5" && fmt(19.85, 1) == "19.9" && fmt(-0.001, 1) == "0", "fmt")
}

switch CommandLine.arguments.dropFirst().first {
case "--selfcheck":
    selfCheck()
case "--guard-plist": // for test_guard.sh
    FileHandle.standardOutput.write(daemonPlists(uid: Int(getuid()))[0].data)
case "--freeze": // for test_guard.sh: freezes one process until this one ends
    let freezer = Freezer([pid_t(CommandLine.arguments[2])!])
    print("frozen")
    fflush(stdout)
    if readLine() != nil { freezer?.thaw() }
    withExtendedLifetime(freezer) { _ = readLine() }
default:
    let delegate = App()
    NSApplication.shared.delegate = delegate
    NSApplication.shared.run()
}
