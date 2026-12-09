// PomoGlass: a Pomodoro timer for the macOS menu bar, built on real Liquid Glass.
// Build: ./build.sh --install   (Xcode 26+ SDK; uses swiftc, no Xcode project)
//
// Layers, back to front:
//   • Under the panel: a fixed frost (behind-window blur), no hue. Under Reduce
//     Transparency / Increase Contrast it gets frostier and a neutral dimming is added.
//   • The panel: clear Liquid Glass (Glass.clear), no tint.
//   • On it: the timer, the round buttons and the tiles are frosted glass drops
//     (Glass.regular) in one GlassEffectContainer. That is glass on glass, which Apple
//     advises against; it is a deliberate choice for the look.
//   • Round buttons inside a tile and "on" states are white fills (dark glyph when on).
//     Nothing has a colour: elements differ only by white density.

import SwiftUI
import AppKit
import Combine
import UserNotifications
import ServiceManagement
import AVFoundation

// MARK: - Localization
// The English text is the key; translations live in <language>.lproj/Localizable.strings
// and macOS picks the user's system language (English + Turkish ship today).

func L(_ key: String) -> String {
    Bundle.main.localizedString(forKey: key, value: key, table: nil)
}

func L(_ key: String, _ args: CVarArg...) -> String {
    String(format: L(key), locale: Locale.current, arguments: args)
}

/// App language: follow the system, or pin one. Pinning writes AppleLanguages to the app's
/// own defaults (the same thing System Settings › Language & Region › Applications does)
/// and needs a relaunch.
enum AppLanguage: String, CaseIterable, Identifiable {
    case system, en, tr
    var id: String { rawValue }

    var title: String {
        switch self {
        case .system: L("System")
        case .en: "English"
        case .tr: "Türkçe"
        }
    }

    static var current: AppLanguage {
        guard let pinned = UserDefaults.standard.persistentDomain(forName: Bundle.main.bundleIdentifier ?? "")?["AppleLanguages"] as? [String],
              let first = pinned.first else { return .system }
        return first.hasPrefix("tr") ? .tr : .en
    }

    func apply() {
        let d = UserDefaults.standard
        if self == .system { d.removeObject(forKey: "AppleLanguages") } else { d.set([rawValue], forKey: "AppleLanguages") }
        d.synchronize()
        // Relaunch so every string is loaded in the new language.
        let path = Bundle.main.bundlePath
        let relaunch = Process()
        relaunch.executableURL = URL(fileURLWithPath: "/bin/sh")
        relaunch.arguments = ["-c", "sleep 0.6; /usr/bin/open \"$0\"", path]
        try? relaunch.run()
        NSApp.terminate(nil)
    }
}

// MARK: - Phases

enum Phase: String, CaseIterable, Identifiable {
    case focus, shortBreak, longBreak
    var id: String { rawValue }

    var title: String {
        switch self {
        case .focus: L("Focus")
        case .shortBreak: L("Short Break")
        case .longBreak: L("Long Break")
        }
    }

    var shortTitle: String {
        switch self {
        case .focus: L("Focus")
        case .shortBreak: L("Short")
        case .longBreak: L("Long")
        }
    }

    var symbol: String {
        switch self {
        case .focus: "brain.head.profile"
        case .shortBreak: "cup.and.saucer.fill"
        case .longBreak: "figure.walk"
        }
    }
}

// MARK: - Model

@MainActor
final class PomodoroModel: NSObject, ObservableObject, UNUserNotificationCenterDelegate {
    static let sessionRange = 2...7
    static let sounds = ["Glass", "Hero", "Ping", "Submarine", "Funk", "Purr", "Blow", "Bottle", "Morse", "Sosumi", "Tink"]

    private let defaults = UserDefaults.standard

    @Published private(set) var phase: Phase = .focus
    @Published private(set) var remaining: TimeInterval = 25 * 60
    @Published private(set) var isRunning = false
    @Published private(set) var hasStarted = false        // started at least once in this phase
    @Published private(set) var completed = 0             // focus sessions done in this cycle (0...4)
    @Published private(set) var alarmRinging = false
    @Published private(set) var lastFinished: Phase = .focus

    // Settings (persisted in UserDefaults)
    @Published var focusMinutes: Int { didSet { save(focusMinutes, "focusMinutes"); durationsChanged() } }
    @Published var shortMinutes: Int { didSet { save(shortMinutes, "shortMinutes"); durationsChanged() } }
    @Published var longMinutes: Int { didSet { save(longMinutes, "longMinutes"); durationsChanged() } }
    /// Focus sessions (circles) per cycle; the long break comes after the last one.
    @Published var sessionsPerCycle: Int {
        didSet {
            save(sessionsPerCycle, "sessionsPerCycle")
            if completed > sessionsPerCycle { completed = sessionsPerCycle }
        }
    }
    @Published var autoStart: Bool { didSet { save(autoStart, "autoStart") } }
    /// Glass UI sounds (GlassSounds reads the same key).
    @Published var uiSounds: Bool { didSet { save(uiSounds, "uiSounds") } }
    @Published var alarmSound: String { didSet { save(alarmSound, "alarmSound") } }
    /// Neutral black beneath the clear glass (panel only), 0 … 0.9. Not a tint: it has no hue.
    /// Changing it relaunches the app (see AppLanguage.apply).
    @Published var language: AppLanguage = AppLanguage.current {
        didSet { if language != oldValue { language.apply() } }
    }
    @Published var launchAtLogin: Bool = SMAppService.mainApp.status == .enabled {
        didSet {
            do {
                if launchAtLogin { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
            } catch {
                NSLog("PomoGlass: launch at login failed: \(error)")
            }
        }
    }

    /// Set by the app delegate: show the popup (e.g. when the notification is clicked).
    var onShowPanel: (() -> Void)?

    private var endDate: Date?
    private var ticker: Timer?
    private var alarmTimer: Timer?
    private var alarmCount = 0
    private let alarmInterval: TimeInterval = 1.1
    private let maxAlarmRings = 3                        // ding, ding, ding, then it stops itself

    override init() {
        let d = UserDefaults.standard
        focusMinutes = d.object(forKey: "focusMinutes") as? Int ?? 25
        shortMinutes = d.object(forKey: "shortMinutes") as? Int ?? 5
        longMinutes = d.object(forKey: "longMinutes") as? Int ?? 15
        let storedSessions = d.object(forKey: "sessionsPerCycle") as? Int ?? 4
        sessionsPerCycle = min(max(storedSessions, Self.sessionRange.lowerBound), Self.sessionRange.upperBound)
        autoStart = d.bool(forKey: "autoStart")
        uiSounds = d.object(forKey: "uiSounds") as? Bool ?? true
        alarmSound = d.string(forKey: "alarmSound") ?? "Glass"
        super.init()
        remaining = duration(for: .focus)
        setUpNotifications()
    }

    private func save(_ value: Any, _ key: String) { defaults.set(value, forKey: key) }

    // MARK: Derived

    func duration(for p: Phase) -> TimeInterval {
        switch p {
        case .focus: TimeInterval(focusMinutes * 60)
        case .shortBreak: TimeInterval(shortMinutes * 60)
        case .longBreak: TimeInterval(longMinutes * 60)
        }
    }

    var progress: Double {
        let total = duration(for: phase)
        guard total > 0 else { return 0 }
        return min(1, max(0, 1 - remaining / total))
    }

    var timeString: String {
        let s = Int(remaining.rounded(.up))
        return String(format: "%02d:%02d", s / 60, s % 60)
    }

    var nextActionTitle: String { phase == .focus ? L("Start focus") : L("Start break") }

    // MARK: Controls

    func toggle() { isRunning ? pause() : start() }

    func start() {
        stopAlarm()
        startTicking()
    }

    func pause() {
        guard isRunning else { return }
        tick()
        ticker?.invalidate(); ticker = nil
        endDate = nil
        isRunning = false
    }

    func reset() {
        pause()
        stopAlarm()
        remaining = duration(for: phase)
        hasStarted = false
    }

    /// Jump to the next phase without counting the current one.
    func skip() {
        pause()
        stopAlarm()
        switch phase {
        case .focus: setPhase(completed >= sessionsPerCycle ? .longBreak : .shortBreak)
        case .shortBreak: setPhase(.focus)
        case .longBreak: completed = 0; setPhase(.focus)
        }
    }

    func select(_ p: Phase) {
        guard p != phase else { return }
        pause()
        stopAlarm()
        setPhase(p)
    }

    /// Click circle `index` to correct the count: it fills up to that circle,
    /// or empties it if it was the last full one.
    func tapCircle(_ index: Int) {
        completed = (completed == index + 1) ? index : index + 1
    }

    func resetCycle() {
        pause()
        stopAlarm()
        completed = 0
        setPhase(.focus)
    }

    // MARK: Timer internals

    private func startTicking() {
        guard !isRunning, remaining > 0 else { return }
        endDate = Date().addingTimeInterval(remaining)
        isRunning = true
        hasStarted = true
        let t = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        RunLoop.main.add(t, forMode: .common)
        ticker = t
    }

    private func tick() {
        guard let endDate else { return }
        remaining = max(0, endDate.timeIntervalSinceNow)
        if remaining <= 0 { finish() }
    }

    private func finish() {
        ticker?.invalidate(); ticker = nil
        endDate = nil
        isRunning = false

        let finished = phase
        let next: Phase
        switch finished {
        case .focus:
            completed = min(completed + 1, sessionsPerCycle)
            next = completed >= sessionsPerCycle ? .longBreak : .shortBreak
        case .shortBreak:
            next = .focus
        case .longBreak:
            completed = 0                                 // cycle done: circles reset
            next = .focus
        }

        setPhase(next)
        ringAlarm(for: finished)
        notify(finished: finished, next: next)
        if autoStart { startTicking() }
    }

    private func setPhase(_ p: Phase) {
        phase = p
        remaining = duration(for: p)
        hasStarted = false
    }

    private func durationsChanged() {
        // A new length applies at once if the current phase hasn't started yet.
        if !hasStarted && !isRunning { remaining = duration(for: phase) }
    }

    // MARK: Alarm

    private func ringAlarm(for finished: Phase) {
        lastFinished = finished
        alarmRinging = true
        alarmCount = 0
        playSound(alarmSound)
        alarmTimer?.invalidate()
        let t = Timer(timeInterval: alarmInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.alarmCount += 1
                if self.alarmCount >= self.maxAlarmRings { self.stopAlarm() } else { self.playSound(self.alarmSound) }
            }
        }
        RunLoop.main.add(t, forMode: .common)
        alarmTimer = t
    }

    func stopAlarm() {
        guard alarmRinging || alarmTimer != nil else { return }
        alarmTimer?.invalidate(); alarmTimer = nil
        alarmRinging = false
        if hasBundle { UNUserNotificationCenter.current().removeAllDeliveredNotifications() }
    }

    func playSound(_ name: String) { AlarmPlayer.shared.play(name) }

    // MARK: Notifications (with "Stop alarm" + "Start break/focus" actions)

    private var hasBundle: Bool { Bundle.main.bundleIdentifier != nil }

    private enum Note {
        static let stop = "stop-alarm"
        static let start = "start-next"
        static let focusDone = "focus-done"
        static let breakDone = "break-done"
    }

    private func setUpNotifications() {
        guard hasBundle else { return }                    // raw binary, no bundle
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        let stop = UNNotificationAction(identifier: Note.stop, title: L("Stop alarm"))
        let startBreak = UNNotificationAction(identifier: Note.start, title: L("Start break"))
        let startFocus = UNNotificationAction(identifier: Note.start, title: L("Start focus"))
        center.setNotificationCategories([
            UNNotificationCategory(identifier: Note.focusDone, actions: [stop, startBreak], intentIdentifiers: []),
            UNNotificationCategory(identifier: Note.breakDone, actions: [stop, startFocus], intentIdentifiers: []),
        ])
        center.requestAuthorization(options: [.alert]) { _, _ in }
    }

    private func notify(finished: Phase, next: Phase) {
        guard hasBundle else { return }
        let content = UNMutableNotificationContent()
        content.title = finished == .focus ? L("Focus session done") : L("Break's over")
        content.body = finished == .focus
            ? (next == .longBreak ? L("Time for a long break.") : L("Time for a short break."))
            : L("Back to focus.")
        content.categoryIdentifier = finished == .focus ? Note.focusDone : Note.breakDone
        let req = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(req)
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                            willPresent notification: UNNotification,
                                            withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .list])
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                            didReceive response: UNNotificationResponse,
                                            withCompletionHandler completionHandler: @escaping () -> Void) {
        let action = response.actionIdentifier
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                switch action {
                case Note.stop: self.stopAlarm()
                case Note.start: self.start()
                default: self.stopAlarm(); self.onShowPanel?()   // clicked the banner itself
                }
            }
            completionHandler()
        }
    }
}

// MARK: - Logo

/// The menu bar logo: the stopwatch from the app icon (not an SF Symbol: their licence
/// rules them out as an app's logo), about the size of the other menu bar icons.
enum PomoGlassLogo {
    /// The app icon's stopwatch, redrawn as a template image for the menu bar.
    /// Proportions are measured from the icon, in units of the ring's outer radius.
    static func menuBarImage() -> NSImage? {
        let height: CGFloat = 17
        let R = height / 2.3                                  // crown top to ring bottom = 2.3 R
        let size = NSSize(width: ceil(2 * R) + 1, height: height)
        let image = NSImage(size: size, flipped: true) { rect in
            NSColor.black.set()
            let c = NSPoint(x: rect.midX, y: rect.maxY - R)
            func point(_ degrees: CGFloat, _ r: CGFloat) -> NSPoint {   // 0° = 12 o'clock, clockwise
                let a = (degrees - 90) * .pi / 180
                return NSPoint(x: c.x + cos(a) * r * R, y: c.y + sin(a) * r * R)
            }
            func line(_ from: NSPoint, _ to: NSPoint, _ width: CGFloat) {
                let p = NSBezierPath(); p.move(to: from); p.line(to: to)
                p.lineWidth = width * R; p.lineCapStyle = .round; p.stroke()
            }
            // ring
            let ring = NSBezierPath(ovalIn: NSRect(x: c.x - 0.893 * R, y: c.y - 0.893 * R, width: 1.786 * R, height: 1.786 * R))
            ring.lineWidth = 0.213 * R; ring.stroke()
            // crown and neck
            let crown = NSRect(x: c.x - 0.279 * R, y: c.y - 1.3 * R, width: 0.558 * R, height: 0.19 * R)
            NSBezierPath(roundedRect: crown, xRadius: 0.095 * R, yRadius: 0.095 * R).fill()
            NSRect(x: c.x - 0.107 * R, y: crown.maxY - 0.02 * R, width: 0.213 * R, height: c.y - 0.85 * R - crown.maxY).fill()
            // side button at about half past one
            line(point(46, 0.95), point(46, 1.07), 0.165)
            // hand pointing to 2 o'clock, and the hub
            line(c, point(60, 0.59), 0.165)
            NSBezierPath(ovalIn: NSRect(x: c.x - 0.165 * R, y: c.y - 0.165 * R, width: 0.33 * R, height: 0.33 * R)).fill()
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = "PomoGlass"
        return image
    }
}

// MARK: - Glass sounds
// Every UI sound is synthesised at launch: a short, soft, low thud (a pure tone that
// fades quickly). No audio files.
// Muted when the user turns UI sounds off here or in macOS (Sound › "Play user
// interface sound effects").

@MainActor
/// Plays the alarm much louder than the UI ticks. The stock alert sounds peak well below
/// full scale (Glass at -14 dBFS, Hero at -5), so each is normalised to -1 dBFS once and
/// cached. Two player nodes alternate so a ring's tail isn't cut by the next ring.
final class AlarmPlayer {
    static let shared = AlarmPlayer()
    private let engine = AVAudioEngine()
    private let players = [AVAudioPlayerNode(), AVAudioPlayerNode()]
    private var next = 0
    private var cache: [String: AVAudioPCMBuffer] = [:]
    private var format: AVAudioFormat?
    private var idleStop: DispatchWorkItem?

    func play(_ name: String) {
        guard let buffer = buffer(for: name) else { NSSound(named: NSSound.Name(name))?.play(); return }
        if format != buffer.format {
            if engine.isRunning { engine.stop() }
            for p in players {
                if p.engine == nil { engine.attach(p) }
                engine.connect(p, to: engine.mainMixerNode, format: buffer.format)
            }
            format = buffer.format
        }
        if !engine.isRunning {
            do { try engine.start() } catch { NSSound(named: NSSound.Name(name))?.play(); return }
        }
        let p = players[next]; next = (next + 1) % players.count
        p.stop()
        p.scheduleBuffer(buffer, at: nil)
        p.play()
        // Stop the engine a moment after the last ring so it doesn't idle in the background.
        idleStop?.cancel()
        let w = DispatchWorkItem { [weak self] in self?.engine.stop() }
        idleStop = w
        DispatchQueue.main.asyncAfter(deadline: .now() + Double(buffer.frameLength) / buffer.format.sampleRate + 1, execute: w)
    }

    private func buffer(for name: String) -> AVAudioPCMBuffer? {
        if let b = cache[name] { return b }
        guard let f = try? AVAudioFile(forReading: URL(fileURLWithPath: "/System/Library/Sounds/\(name).aiff")),
              let b = AVAudioPCMBuffer(pcmFormat: f.processingFormat, frameCapacity: AVAudioFrameCount(f.length)),
              (try? f.read(into: b)) != nil,
              let data = b.floatChannelData else { return nil }
        let channels = Int(b.format.channelCount), frames = Int(b.frameLength)
        var peak: Float = 0
        for c in 0..<channels { for i in 0..<frames { peak = max(peak, abs(data[c][i])) } }
        if peak > 0 {
            let gain = 0.89 / peak                       // -1 dBFS
            for c in 0..<channels { for i in 0..<frames { data[c][i] *= gain } }
        }
        cache[name] = b
        return b
    }
}

final class GlassSounds {
    static let shared = GlassSounds()

    enum Cue: CaseIterable {
        case tap, start, pause, reset, skip, circleOn, circleOff, holdDone, holdCancel
    }

    /// One bottle "bloop": frequency it settles on (Hz), how long it rings (s), loudness, start offset (s).
    private struct Note {
        var freq: Double
        var ring: Double
        var gain: Double = 1
        var at: Double = 0
        var dull = false        // no pitch drop and no overtone: a muffled thud
    }

    /// Soft, low, closed thuds (165-220 Hz pure tones). The two-step "bl-oop" shape below is
    /// kept for non-dull notes but no cue uses it now: it sounded open and restless.
    private static func notes(for cue: Cue) -> [Note] {
        switch cue {
        // Every cue is the same soft, closed thud as a short press on the reset button: one
        // pure low tone, no sharp start. Cues differ only in pitch, and two-note cues step down.
        case .tap:        [Note(freq: 196, ring: 0.05, gain: 0.8, dull: true)]
        case .start:      [Note(freq: 220, ring: 0.05, gain: 0.85, dull: true)]
        case .pause:      [Note(freq: 185, ring: 0.05, gain: 0.85, dull: true)]
        case .reset:      [Note(freq: 165, ring: 0.05, gain: 0.85, dull: true)]
        case .skip:       [Note(freq: 220, ring: 0.045, gain: 0.75, dull: true), Note(freq: 185, ring: 0.05, gain: 0.8, at: 0.07, dull: true)]
        case .circleOn:   [Note(freq: 220, ring: 0.05, gain: 0.75, dull: true)]
        case .circleOff:  [Note(freq: 185, ring: 0.05, gain: 0.7, dull: true)]
        case .holdDone:   [Note(freq: 220, ring: 0.045, gain: 0.8, dull: true), Note(freq: 165, ring: 0.06, gain: 0.85, at: 0.08, dull: true)]
        case .holdCancel: [Note(freq: 165, ring: 0.05, gain: 0.8, dull: true)]      // the reference sound
        }
    }

    static let sampleRate = 44_100.0

    /// Renders a cue to mono samples (also used to check the sounds offline).
    static func render(_ cue: Cue) -> [Float] {
        let notes = notes(for: cue)
        let step = 0.022, glide = 0.006, hold = 0.015          // "bl" length, its slide down, "oop" hold (s)
        let length = notes.map { $0.at + step + hold + $0.ring * 7 }.max() ?? 0.3
        var out = [Float](repeating: 0, count: Int(length * sampleRate))
        for n in notes {
            let start = Int(n.at * sampleRate)
            var phase = 0.0
            for i in 0..<(out.count - start) {
                let t = Double(i) / sampleRate
                // 0 during "bl", 1 once on the note; a short smooth slide in between.
                let x = n.dull ? 1 : min(1, max(0, (t - step) / glide))
                let onNote = x * x * (3 - 2 * x)
                phase += 2 * .pi * n.freq * (1 + 0.22 * (1 - onNote)) / sampleRate
                let attack = sin(.pi / 2 * min(1, t / 0.004))
                let level = n.dull ? 1 : 0.55 + 0.45 * onNote          // the "oop" swells past the "bl"
                let tail = exp(-max(0, t - (n.dull ? 0 : step + hold)) / n.ring)
                let onset = n.dull ? 0 : 0.3 * sin(2 * phase) * exp(-t / 0.005)   // Bottle's bright first instant
                out[start + i] += Float((sin(phase) * level + onset) * attack * tail * n.gain * 0.16)
            }
        }
        return out
    }

    private let engine = AVAudioEngine()
    private var players: [AVAudioPlayerNode] = []
    private var buffers: [Cue: AVAudioPCMBuffer] = [:]
    private var nextPlayer = 0
    private var idleStop: DispatchWorkItem?

    private init() {
        guard let format = AVAudioFormat(standardFormatWithSampleRate: Self.sampleRate, channels: 1) else { return }
        for _ in 0..<4 {                                             // a few voices, so sounds can overlap
            let p = AVAudioPlayerNode()
            engine.attach(p)
            engine.connect(p, to: engine.mainMixerNode, format: format)
            players.append(p)
        }
        for cue in Cue.allCases {
            let samples = Self.render(cue)
            guard let buf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count)),
                  let channel = buf.floatChannelData?[0] else { continue }
            buf.frameLength = AVAudioFrameCount(samples.count)
            samples.withUnsafeBufferPointer { channel.update(from: $0.baseAddress!, count: samples.count) }
            buffers[cue] = buf
        }
    }

    /// The app's own switch (Settings › UI sounds) and macOS's UI sound effects setting.
    var isOn: Bool {
        let app = UserDefaults.standard.object(forKey: "uiSounds") as? Bool ?? true
        let system = (UserDefaults.standard.persistentDomain(forName: UserDefaults.globalDomain)?["com.apple.sound.uiaudio.enabled"] as? Int) ?? 1
        return app && system != 0
    }

    func play(_ cue: Cue) {
        guard isOn, let buffer = buffers[cue], !players.isEmpty else { return }
        if !engine.isRunning {
            do { try engine.start() } catch { return }
        }
        let player = players[nextPlayer]
        nextPlayer = (nextPlayer + 1) % players.count
        player.stop()
        player.scheduleBuffer(buffer, at: nil)
        player.play()
        // Let the audio hardware sleep again when nothing has played for a while.
        idleStop?.cancel()
        let stop = DispatchWorkItem { [weak self] in self?.engine.stop() }
        idleStop = stop
        DispatchQueue.main.asyncAfter(deadline: .now() + 3, execute: stop)
    }
}

// MARK: - Panel frost

/// Blurs what's behind the window: the adjustable frost under the panel's clear glass.
/// Its opacity sets the amount; the mask keeps it inside the panel's rounded corners.
struct BackdropFrost: NSViewRepresentable {
    var radius: CGFloat
    var amount: Double

    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = .hudWindow
        view.blendingMode = .behindWindow
        view.state = .active
        view.maskImage = Self.mask(radius)
        return view
    }

    func updateNSView(_ view: NSVisualEffectView, context: Context) {
        view.alphaValue = amount
    }

    private static func mask(_ r: CGFloat) -> NSImage {
        let edge = 2 * r + 1
        let image = NSImage(size: NSSize(width: edge, height: edge), flipped: false) { rect in
            NSColor.black.setFill()
            NSBezierPath(roundedRect: rect, xRadius: r, yRadius: r).fill()
            return true
        }
        image.capInsets = NSEdgeInsets(top: r, left: r, bottom: r, right: r)
        image.resizingMode = .stretch
        return image
    }
}

// MARK: - Control Center–style platters
// Layering (Apple: "avoid glass on glass"): the panel is ONE clear-glass surface. Everything
// on it is a fill, not glass: Control Center–like platters that differ only by white
// density, with a thin bright rim so they read as part of the material.

enum Density {
    static let off = 0.16        // round buttons, off state
    static let track = 0.16      // ring track
    static let on = 1.0          // on state / done / primary: solid white, dark glyph
}

/// Dark glyph on a solid white platter (like an "on" toggle in Control Center).
let onGlyph = Color.black.opacity(0.85)

struct Platter<S: Shape>: ViewModifier {
    let shape: S
    let density: Double
    @Environment(\.accessibilityShowBorders) private var showBorders
    @Environment(\.colorSchemeContrast) private var contrast

    func body(content: Content) -> some View {
        let strong = showBorders || contrast == .increased       // HIG: draw custom controls with visible edges
        content
            .background(shape.fill(Color.white.opacity(density)))
            .overlay {
                shape.stroke(
                    strong
                        ? AnyShapeStyle(Color.white.opacity(0.75))
                        : AnyShapeStyle(LinearGradient(colors: [.white.opacity(0.55), .white.opacity(0.12), .white.opacity(0.32)],
                                                       startPoint: .topLeading, endPoint: .bottomTrailing)),
                    lineWidth: 1)
            }
            .contentShape(shape)
    }
}

extension View {
    func platter<S: Shape>(_ shape: S, _ density: Double) -> some View {
        modifier(Platter(shape: shape, density: density))
    }
}

/// A frosted glass drop (Glass.regular): it diffuses what's behind it and bends the light
/// along its rim. `white` adds a little density on top (hover / press). Under Show Borders
/// or Increase Contrast it gets a visible edge.
struct FrostedDrop<S: Shape>: ViewModifier {
    let shape: S
    var white: Double = 0
    var interactive = true
    @Environment(\.accessibilityShowBorders) private var showBorders
    @Environment(\.colorSchemeContrast) private var contrast

    func body(content: Content) -> some View {
        content
            .background { if white > 0 { shape.fill(Color.white.opacity(white)) } }
            .overlay {
                if showBorders || contrast == .increased {
                    shape.stroke(Color.white.opacity(0.75), lineWidth: 1)
                }
            }
            .contentShape(shape)
            .glassEffect(interactive ? Glass.regular.interactive() : .regular, in: shape)
    }
}

extension View {
    func frostedDrop<S: Shape>(_ shape: S, white: Double = 0, interactive: Bool = true) -> some View {
        modifier(FrostedDrop(shape: shape, white: white, interactive: interactive))
    }
}

/// Off: a frosted glass drop. On: solid white with a dark glyph, like Control Center.
private struct RoundSurface: ViewModifier {
    let isOn: Bool
    let onGlass: Bool
    let shift: Double
    func body(content: Content) -> some View {
        if isOn {
            content.platter(Circle(), Density.on - shift)
        } else if onGlass {
            content.platter(Circle(), Density.off + shift)
        } else {
            content.frostedDrop(Circle(), white: shift)
        }
    }
}

/// Round Control Center button: off = frosted glass drop, on = solid white + dark glyph.
/// Hover/press only shift the density a little.
struct RoundButtonStyle: ButtonStyle {
    var size: CGFloat
    var isOn = false
    /// Inside a glass tile: a white fill instead of another glass drop (glass shapes that
    /// overlap in one container merge into one, so the button would vanish into the tile).
    var onGlass = false
    func makeBody(configuration: Configuration) -> some View {
        RoundButtonBody(configuration: configuration, size: size, isOn: isOn, onGlass: onGlass)
    }
}

private struct RoundButtonBody: View {
    let configuration: ButtonStyleConfiguration
    let size: CGFloat
    let isOn: Bool
    let onGlass: Bool
    @State private var hover = false

    var body: some View {
        let shift = (hover ? 0.05 : 0) + (configuration.isPressed ? 0.10 : 0)
        configuration.label
            .font(.system(size: size * 0.36, weight: .semibold))
            .foregroundStyle(isOn ? onGlyph : Color.primary)
            .frame(width: size, height: size)
            .modifier(RoundSurface(isOn: isOn, onGlass: onGlass, shift: shift))
            .onHover { hover = $0 }
            .animation(.easeOut(duration: 0.12), value: hover)
            .animation(.easeOut(duration: 0.1), value: configuration.isPressed)
    }
}

/// A round frosted button that only fires when held. While held, a ring fills around it
/// and the glass reacts to the press; let go early and the ring drains back and the button gives a
/// small shake ("keep holding"). When the ring closes: a haptic tick, then the action.
struct HoldToConfirmButton: View {
    let symbol: String
    let size: CGFloat
    let label: String
    let hint: String
    var duration: Double = 0.9
    let action: () -> Void

    @State private var progress: CGFloat = 0
    @State private var holding = false
    @State private var fired = false
    @State private var shakes = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: size * 0.36, weight: .semibold))
            .frame(width: size, height: size)
            .frame(width: size, height: size, alignment: .center)
            // Interactive glass gives the press feedback; no extra scale on top of it, which
            // fought the glass's own bounce and pushed the symbol off centre.
            .frostedDrop(Circle(), white: holding ? 0.12 : 0)
            .overlay {
                Circle()
                    .trim(from: 0, to: progress)
                    .stroke(Color.white, style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                    .padding(-3.5)                           // just outside the drop
                    .allowsHitTesting(false)
            }
            .modifier(Shake(travel: reduceMotion ? 0 : 3, shakes: CGFloat(shakes)))
            .animation(.easeOut(duration: 0.15), value: holding)
            .onLongPressGesture(minimumDuration: duration, maximumDistance: 24) {
                fired = true
                GlassSounds.shared.play(.holdDone)
                NSHapticFeedbackManager.defaultPerformer.perform(.levelChange, performanceTime: .now)
                action()
                withAnimation(.easeOut(duration: 0.3).delay(0.15)) { progress = 0 }
            } onPressingChanged: { pressing in
                holding = pressing
                if pressing {
                    fired = false
                    withAnimation(.linear(duration: duration)) { progress = 1 }
                } else if !fired {
                    GlassSounds.shared.play(.holdCancel)
                    withAnimation(.easeOut(duration: 0.25)) { progress = 0 }
                    withAnimation(.linear(duration: 0.35)) { shakes += 1 }
                }
            }
            .help(hint)
            .accessibilityElement()
            .accessibilityLabel(label)
            .accessibilityHint(hint)
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { action() }
    }
}

/// Horizontal shake, driven by an increasing counter.
struct Shake: GeometryEffect {
    var travel: CGFloat
    var shakes: CGFloat
    var animatableData: CGFloat {
        get { shakes }
        set { shakes = newValue }
    }
    func effectValue(size: CGSize) -> ProjectionTransform {
        ProjectionTransform(CGAffineTransform(translationX: travel * sin(shakes * .pi * 4), y: 0))
    }
}

/// A pop-up menu drawn at a fixed width: the value on the left, the arrows on the right,
/// on a white-density capsule. (A system menu picker sizes itself to its text, so two of
/// them never line up.) The list itself is the system menu, with a check on the value.
struct MenuBox<Value: Hashable>: View {
    @Binding var selection: Value
    let options: [Value]
    let width: CGFloat
    let title: (Value) -> String
    @State private var frame: CGRect = .zero          // in window coordinates, to place the menu

    init(selection: Binding<Value>, options: [Value], width: CGFloat, title: @escaping (Value) -> String) {
        _selection = selection
        self.options = options
        self.width = width
        self.title = title
    }

    // A plain button that pops up a native NSMenu. SwiftUI's Menu only reacted to clicks on
    // its text and chevron, not on the rest of the capsule.
    var body: some View {
        Button(action: showMenu) {
            HStack(spacing: 4) {
                Text(title(selection)).lineLimit(1)
                Spacer(minLength: 4)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 8, weight: .bold))
            }
            .padding(.horizontal, 10)
            .frame(width: width, height: 22)
            .platter(Capsule(), Density.off)
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .fixedSize()
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { frame = $0 }
        .accessibilityAddTraits(.isButton)
        .accessibilityValue(title(selection))
    }

    private func showMenu() {
        let menu = NSMenu()
        for option in options {
            let item = NSMenuItem(title: title(option), action: #selector(MenuAction.fire), keyEquivalent: "")
            let action = MenuAction { selection = option }
            item.target = action
            item.representedObject = action                 // keeps the target alive while the menu is open
            item.state = option == selection ? .on : .off
            menu.addItem(item)
        }
        let selected = menu.items.first { $0.state == .on }
        // Put the selected item over the capsule, as a native pop-up button does.
        var point = NSEvent.mouseLocation
        if let window = NSApp.keyWindow, let content = window.contentView, frame != .zero {
            let local = NSPoint(x: frame.minX, y: content.bounds.height - frame.maxY)
            point = window.convertPoint(toScreen: local)
            point.y += frame.height - 2
        }
        menu.popUp(positioning: selected, at: point, in: nil)
    }
}

/// Target for an NSMenuItem that runs a closure.
final class MenuAction: NSObject {
    private let run: () -> Void
    init(_ run: @escaping () -> Void) { self.run = run }
    @objc func fire() { run() }
}

/// Capsule tile button (alarm actions, settings rows).
struct TileButtonStyle: ButtonStyle {
    var isOn = false
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 13, weight: .bold, design: .rounded))
            .foregroundStyle(isOn ? onGlyph : Color.primary)
            .padding(.horizontal, 16)
            .frame(maxWidth: .infinity, minHeight: 44)
            .modifier(TileSurface(isOn: isOn, pressed: configuration.isPressed))
    }
}

/// Off: frosted glass capsule. On: solid white with a dark label.
private struct TileSurface: ViewModifier {
    let isOn: Bool
    let pressed: Bool
    func body(content: Content) -> some View {
        if isOn {
            content.platter(Capsule(), Density.on - (pressed ? 0.1 : 0))
        } else {
            content.frostedDrop(Capsule(), white: pressed ? 0.1 : 0)
        }
    }
}

// MARK: - Popup

struct PopoverView: View {
    @ObservedObject var model: PomodoroModel
    /// Layout-only copy: always the tallest state (settings open, no alarm). Used hidden
    /// to give the window a fixed size, so it never resizes while the panel animates.
    var reserveLayout = false
    @State private var showSettings = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast

    static let width: CGFloat = 300
    static let radius: CGFloat = 30
    static let padding: CGFloat = 12
    static let gap: CGFloat = 10
    static let controlSize: CGFloat = 42   // reset · play · skip
    static let modeSize: CGFloat = 32      // focus / short / long
    static let sessionSize: CGFloat = 26   // session circles
    /// Inset of the mode and session tiles: the same on every side, so the first circle
    /// sits as far from the tile's rounded end as from its top and bottom.
    static let tileInset: CGFloat = 9
    /// Every menu in Settings has the same width, so they line up as one column.
    static let menuWidth: CGFloat = 112
    static let cornerSize: CGFloat = 30    // quit, settings

    /// The look is fixed: this much frost under the clear panel, no dimming.
    static let frost = 0.59
    /// Custom backgrounds get more opaque under Reduce Transparency / Increase Contrast.
    private var frostAmount: Double { reduceTransparency ? 0.85 : Self.frost }
    private var dim: Double { reduceTransparency || contrast == .increased ? 0.45 : 0 }

    private var motion: Animation {
        reduceMotion ? .easeInOut(duration: 0.2) : .spring(duration: 0.35, bounce: 0.2)
    }

    /// Settings tiles slide down from under the control row and fade; on the way out
    /// they slide back up. Reduce Motion: fade only.
    private var settingsTransition: AnyTransition {
        reduceMotion ? .opacity
            : .asymmetric(insertion: .opacity.combined(with: .offset(y: -12)).combined(with: .scale(scale: 0.97, anchor: .top)),
                          removal: .opacity.combined(with: .offset(y: -8)))
    }

    var body: some View {
        // One container for all the frosted drops: they share a sampling region and render
        // together. Spacing 0, so separate drops never merge.
        GlassEffectContainer(spacing: 0) {
            VStack(spacing: Self.gap) {
                timerBubble
                    .padding(.vertical, 6)
                    .frame(maxWidth: .infinity)
                    .overlay(alignment: .topTrailing) { cornerButtons }
                phaseTile
                sessionTile
                if model.alarmRinging && !reserveLayout { alarmRow } else { controlRow }
                if showSettings || reserveLayout { settingsTiles }
            }
        }
        .background {
            // ⌘Q quits from anywhere in the panel (the visible Quit row is in Settings).
            Button("") { NSApp.terminate(nil) }
                .keyboardShortcut("q")
                .opacity(0)
                .frame(width: 0, height: 0)
                .accessibilityHidden(true)
        }
        .padding(Self.padding)
        .frame(width: Self.width)
        .containerShape(.rect(cornerRadius: Self.radius))               // inner tiles resolve concentric
        .glassEffect(.clear, in: .rect(cornerRadius: Self.radius))      // the panel: clear glass
        .background {
            ZStack {                                                    // beneath the glass:
                if frostAmount > 0 {                                    // fixed frost
                    BackdropFrost(radius: Self.radius, amount: frostAmount)
                }
                if dim > 0 {                                            // and neutral dimming
                    RoundedRectangle(cornerRadius: Self.radius, style: .continuous).fill(Color.black.opacity(dim))
                }
            }
        }
        .environment(\.colorScheme, .dark)     // `.primary` = white: bold, bright content on clear glass
        .animation(motion, value: model.phase)
        .animation(motion, value: model.alarmRinging)
        .animation(motion, value: model.completed)
        .animation(motion, value: showSettings)
    }

    // MARK: The big round timer

    /// A frosted drop with the time inside; the progress ring wraps around it, outside.
    private var timerBubble: some View {
        ZStack {
            Circle().stroke(Color.white.opacity(Density.track), lineWidth: 5)
            Circle()
                .trim(from: 0, to: model.progress)
                .stroke(Color.white, style: StrokeStyle(lineWidth: 5, lineCap: .round))
                .rotationEffect(.degrees(-90))
                .animation(.linear(duration: 0.25), value: model.progress)
            VStack(spacing: 2) {
                Text(model.timeString)
                    .font(.system(size: 42, weight: .semibold, design: .rounded))
                    .monospacedDigit()
                    .contentTransition(.numericText(countsDown: true))
                if model.alarmRinging {
                    Label(model.lastFinished == .focus ? L("Break time!") : L("Focus time!"),
                          systemImage: "bell.and.waves.left.and.right.fill")
                        .font(.system(size: 13, weight: .bold, design: .rounded))
                        .symbolEffect(.bounce, options: .repeating, isActive: !reduceMotion)
                } else {
                    Text(model.isRunning ? L("Running") : (model.hasStarted ? L("Paused") : L("Ready")))
                        .font(.system(size: 13, weight: .semibold, design: .rounded))
                }
            }
            .frame(width: 158, height: 158)
            .frostedDrop(Circle(), interactive: false)   // frosted glass, bends light at the rim
        }
        .padding(2.5)                                         // keep the ring's stroke inside the frame
        .frame(width: 192, height: 192)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(L("%@, %@ remaining", model.phase.title, model.timeString))
    }

    // MARK: Mode tile: three round buttons, the selected mode's name and its length

    /// The selected phase's length, edited right in the mode tile.
    private var phaseMinutes: Binding<Int> {
        switch model.phase {
        case .focus: $model.focusMinutes
        case .shortBreak: $model.shortMinutes
        case .longBreak: $model.longMinutes
        }
    }

    private var phaseRange: ClosedRange<Int> {
        switch model.phase {
        case .focus: 1...120
        case .shortBreak: 1...60
        case .longBreak: 1...90
        }
    }

    private func changeLength(by delta: Int) {
        let new = phaseMinutes.wrappedValue + delta
        if phaseRange.contains(new) { phaseMinutes.wrappedValue = new }
    }

    /// Small up / down arrows, stacked to the height of the text beside them so the pair
    /// is centred on the same line. Hold one to keep changing. Used in the mode tile and in
    /// Settings, so every number in the panel is changed the same way.
    private func stepArrows(_ value: Binding<Int>, in range: ClosedRange<Int>) -> some View {
        VStack(spacing: 0) {
            stepArrow("chevron.up", value, range, +1)
            stepArrow("chevron.down", value, range, -1)
        }
        .frame(height: 16)
    }

    private func stepArrow(_ symbol: String, _ value: Binding<Int>, _ range: ClosedRange<Int>, _ delta: Int) -> some View {
        Button {
            let new = value.wrappedValue + delta
            if range.contains(new) { value.wrappedValue = new }
        } label: {
            Image(systemName: symbol)
                .font(.system(size: 7, weight: .heavy))
                .frame(width: 14, height: 8)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .buttonRepeatBehavior(.enabled)
        .disabled(!range.contains(value.wrappedValue + delta))
    }

    private var phaseTile: some View {
        HStack(spacing: 8) {
            ForEach(Phase.allCases) { p in
                let selected = model.phase == p
                Button { if !selected { GlassSounds.shared.play(.tap) }; model.select(p) } label: { Image(systemName: p.symbol) }
                    .buttonStyle(RoundButtonStyle(size: Self.modeSize, isOn: selected, onGlass: true))
                    .help(p.title)
                    .accessibilityLabel(p.title)
                    .accessibilityAddTraits(selected ? .isSelected : [])
            }
            VStack(alignment: .leading, spacing: 0) {
                Text(model.phase.title)
                    .font(.system(size: 13, weight: .bold, design: .rounded))
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                HStack(alignment: .center, spacing: 3) {
                    Text(L("%ld min", phaseMinutes.wrappedValue))
                        .font(.system(size: 12, weight: .semibold, design: .rounded))
                        .monospacedDigit()
                        .fixedSize()
                    stepArrows(phaseMinutes, in: phaseRange)
                }
                .help(L("Length of this phase"))
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(L("%@ length", model.phase.title))
                .accessibilityValue(L("%ld min", phaseMinutes.wrappedValue))
                .accessibilityAdjustableAction { direction in
                    switch direction {
                    case .increment: changeLength(by: 1)
                    case .decrement: changeLength(by: -1)
                    @unknown default: break
                    }
                }
            }
            .padding(.leading, 4)
            Spacer(minLength: 0)
        }
        .padding(Self.tileInset)
        .frostedDrop(Capsule(), interactive: false)          // same frosted glass as the settings tiles
        .onChange(of: [model.focusMinutes, model.shortMinutes, model.longMinutes]) {
            if !reserveLayout { GlassSounds.shared.play(.tap) }
        }
    }

    // MARK: Session tile: circles only. Their number is how many focus sessions until the
    // long break; full = done, empty = not done. Click to correct.

    private var sessionTile: some View {
        HStack(spacing: 10) {
            ForEach(0..<model.sessionsPerCycle, id: \.self) { i in
                let done = i < model.completed
                let next = i == model.completed && model.phase == .focus
                Button {
                    let before = model.completed
                    model.tapCircle(i)
                    GlassSounds.shared.play(model.completed > before ? .circleOn : .circleOff)
                } label: {
                    // Same look as the mode buttons above, a little smaller.
                    Color.clear
                        .frame(width: Self.sessionSize, height: Self.sessionSize)
                        .platter(Circle(), done ? Density.on : Density.off)
                        .overlay {
                            if next { Circle().strokeBorder(Color.white, lineWidth: 2) }
                        }
                }
                .buttonStyle(.plain)
                .help(L("Click to correct the count"))
                .accessibilityLabel(L("Session %ld of %ld", i + 1, model.sessionsPerCycle))
                .accessibilityValue(done ? L("done") : L("not done"))
            }
        }
        .frame(maxWidth: .infinity)
        // Same height as the mode tile: its 32 pt buttons + insets.
        .padding(.vertical, Self.tileInset + (Self.modeSize - Self.sessionSize) / 2)
        .padding(.horizontal, Self.tileInset)
        .frostedDrop(Capsule(), interactive: false)
    }

    // MARK: Reset · start/pause · skip

    /// Reset · start/pause · skip, all the same size.
    private var controlRow: some View {
        let running = model.isRunning
        return HStack(spacing: 10) {
            Button { GlassSounds.shared.play(.reset); model.reset() } label: { Image(systemName: "stop.fill") }
                .buttonStyle(RoundButtonStyle(size: Self.controlSize))
                .help(L("Reset timer"))
                .accessibilityLabel(L("Reset timer"))
            // The one prominent action: solid white while idle, translucent while running.
            Button { GlassSounds.shared.play(running ? .pause : .start); model.toggle() } label: {
                Image(systemName: running ? "pause.fill" : "play.fill")
                    .contentTransition(.symbolEffect(.replace))
            }
            .buttonStyle(RoundButtonStyle(size: Self.controlSize, isOn: !running))
            .keyboardShortcut(.space, modifiers: [])
            .help(running ? L("Pause (Space)") : L("Start (Space)"))
            .accessibilityLabel(running ? L("Pause") : L("Start"))
            Button { GlassSounds.shared.play(.skip); model.skip() } label: { Image(systemName: "forward.frame.fill") }
                .buttonStyle(RoundButtonStyle(size: Self.controlSize))
                .help(L("Skip to next phase"))
                .accessibilityLabel(L("Skip to next phase"))
        }
        .frame(maxWidth: .infinity)
    }

    /// Top-right corner: hold-to-reset the cycle, and settings under it.
    private var cornerButtons: some View {
        VStack(spacing: 8) {
            HoldToConfirmButton(symbol: "clock.arrow.circlepath", size: Self.cornerSize,
                                label: L("Reset cycle"), hint: L("Hold to reset the cycle (empties the circles)")) {
                withAnimation(motion) { model.resetCycle() }
            }
            Button { GlassSounds.shared.play(.tap); withAnimation(motion) { showSettings.toggle() } } label: { Image(systemName: "gearshape.fill") }
                .buttonStyle(RoundButtonStyle(size: Self.cornerSize, isOn: showSettings))
                .help(L("Settings"))
                .accessibilityLabel(L("Settings"))
                .accessibilityAddTraits(showSettings ? .isSelected : [])
        }
    }

    // MARK: Alarm: two capsule tiles

    private var alarmRow: some View {
        HStack(spacing: Self.gap) {
            Button(L("Stop alarm")) { GlassSounds.shared.play(.tap); model.stopAlarm() }
                .buttonStyle(TileButtonStyle())
                .keyboardShortcut(.cancelAction)
            if !model.isRunning {
                Button(model.nextActionTitle) { GlassSounds.shared.play(.start); model.start() }
                    .buttonStyle(TileButtonStyle(isOn: true))
                    .keyboardShortcut(.defaultAction)
            }
        }
        .transition(.opacity)
    }

    // MARK: Settings tiles

    /// A settings line: label on the left, its control right-aligned, so all controls
    /// line up in one column.
    private func settingsRow<Control: View>(_ title: String, @ViewBuilder control: () -> Control) -> some View {
        HStack(spacing: 8) {
            Text(title)
                .lineLimit(1)
                .accessibilityHidden(true)
            Spacer(minLength: 8)
            control()
                .accessibilityLabel(title)
        }
        .frame(minHeight: 24)
    }

    /// A number with the same small arrows as the mode tile.
    private func numberControl(_ text: String, _ value: Binding<Int>, _ range: ClosedRange<Int>) -> some View {
        HStack(spacing: 3) {
            Text(text).monospacedDigit()
            stepArrows(value, in: range)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityValue(text)
        .accessibilityAdjustableAction { direction in
            let delta = direction == .increment ? 1 : -1
            if range.contains(value.wrappedValue + delta) { value.wrappedValue += delta }
        }
    }

    private func tileTitle(_ title: String) -> some View {
        Text(title)
            .font(.system(size: 13, weight: .bold, design: .rounded))
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.bottom, 2)
    }

    /// Two settings tiles, then Quit. Phase lengths are set with the arrows in the mode tile. Phase lengths live in the mode tile.
    private var settingsTiles: some View {
        VStack(spacing: Self.gap) {
            VStack(spacing: 6) {
                tileTitle(L("Timer"))
                settingsRow(L("Circles per cycle")) {
                    numberControl("\(model.sessionsPerCycle)", $model.sessionsPerCycle, PomodoroModel.sessionRange)
                }
                .help(L("Number of focus sessions before the long break"))
                settingsRow(L("Auto-start next phase")) { Toggle("", isOn: $model.autoStart).labelsHidden() }
            }
            .settingsTile()

            VStack(spacing: 6) {
                tileTitle(L("Alarm & look"))
                settingsRow(L("Sound")) {
                    MenuBox(selection: $model.alarmSound, options: PomodoroModel.sounds, width: Self.menuWidth) { $0 }
                }
                .onChange(of: model.alarmSound) { _, new in if !reserveLayout { model.playSound(new) } }   // the hidden copy must not play it a second time
                settingsRow(L("Language")) {
                    MenuBox(selection: $model.language, options: AppLanguage.allCases, width: Self.menuWidth) { $0.title }
                }
                .help(L("Changing the language restarts PomoGlass"))
                settingsRow(L("UI sounds")) { Toggle("", isOn: $model.uiSounds).labelsHidden() }
                    .help(L("Soft sounds for buttons. Follows macOS's UI sound effects setting."))
                settingsRow(L("Open at login")) { Toggle("", isOn: $model.launchAtLogin).labelsHidden() }
            }
            .settingsTile()

            Button(L("Quit PomoGlass")) { NSApp.terminate(nil) }
                .buttonStyle(TileButtonStyle())
        }
        .onChange(of: model.sessionsPerCycle) {
            if !reserveLayout { GlassSounds.shared.play(.tap) }
        }
        .onChange(of: [model.autoStart, model.uiSounds, model.launchAtLogin]) {
            if !reserveLayout { GlassSounds.shared.play(.tap) }
        }
        .transition(settingsTransition)
    }
}

private extension View {
    func settingsTile() -> some View {
        self
            .font(.system(size: 12, weight: .medium, design: .rounded))
            .toggleStyle(.switch)
            .controlSize(.small)
            .tint(Color(white: 0.75))                  // neutral; no system accent colour
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            // Frosted glass, so text and controls stay readable over any background.
            .frostedDrop(ConcentricRectangle(corners: .concentric(minimum: 18), isUniform: true), interactive: false)
            .glassEffectTransition(.materialize)
    }
}

/// Window root: a transparent margin around the panel so the glass's own shadow and
/// highlights aren't clipped by the window edge. Reports its size to the delegate.
///
/// The window is always as tall as the panel with settings open: a hidden layout copy
/// reserves that room. The visible panel is pinned to the top and grows or shrinks inside
/// it, so the window never resizes mid-animation (resizing made the content jump, because
/// AppKit draws one frame at the old position). The room below is fully transparent.
/// Whether the panel is on screen, for the open/close animation.
final class PanelPresence: ObservableObject {
    @Published var shown = false
}

struct PanelRoot: View {
    @ObservedObject var model: PomodoroModel
    @ObservedObject var presence: PanelPresence
    var onSize: (CGSize) -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    static let margin: CGFloat = 14

    var body: some View {
        ZStack(alignment: .top) {
            PopoverView(model: model, reserveLayout: true)
                .hidden()
                .disabled(true)                 // no keyboard shortcuts from the copy
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            // Opens like a menu bar extra: drops in from just under the icon, slightly
            // smaller, while the window fades in. Reduce Motion keeps only the fade.
            PopoverView(model: model)
                .scaleEffect(presence.shown || reduceMotion ? 1 : 0.94, anchor: .top)
        }
            .padding(Self.margin)
            .fixedSize()
            .onGeometryChange(for: CGSize.self) { $0.size } action: { onSize($0) }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }
}

// MARK: - App (status item + transparent panel)

final class GlassPanel: NSPanel {
    var onEscape: (() -> Void)?
    override var canBecomeKey: Bool { true }
    override func cancelOperation(_ sender: Any?) { onEscape?() }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let model = PomodoroModel()
    private var statusItem: NSStatusItem!
    private var panel: GlassPanel!
    private var outsideClickMonitor: Any?
    private var lastHide = Date.distantPast
    private let presence = PanelPresence()
    private var isHiding = false
    private var showCount = 0              // a newer show cancels a running hide
    private var cancellable: AnyCancellable?

    func applicationDidFinishLaunching(_ notification: Notification) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.autosaveName = "PomoGlassStatusItem"
        statusItem.isVisible = true
        if let button = statusItem.button {
            button.target = self
            button.action = #selector(togglePanel)
            button.imagePosition = .imageLeading
            button.font = .monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
            button.setAccessibilityLabel("PomoGlass")
        }
        updateStatusItem()
        cancellable = model.objectWillChange.sink { [weak self] _ in
            DispatchQueue.main.async { self?.updateStatusItem() }
        }
        model.onShowPanel = { [weak self] in self?.showPanel() }

        panel = GlassPanel(contentRect: NSRect(x: 0, y: 0, width: 330, height: 520),
                           styleMask: [.borderless, .nonactivatingPanel],
                           backing: .buffered, defer: true)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false                         // the glass draws its own shadow
        panel.level = .popUpMenu
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        panel.isMovable = false
        panel.hidesOnDeactivate = false
        panel.animationBehavior = .none                 // our own fade and scale below
        panel.appearance = NSAppearance(named: .darkAqua)
        panel.onEscape = { [weak self] in self?.hidePanel() }

        let hosting = NSHostingView(rootView: PanelRoot(model: model, presence: presence) { [weak self] size in
            self?.resizePanel(to: size)
        })
        hosting.sizingOptions = []
        panel.contentView = hosting
        panel.setContentSize(hosting.fittingSize)

        // Diagnostics: a zero-height frame means macOS is hiding the icon.
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
            let f = self?.statusItem.button?.window?.frame ?? .zero
            NSLog("PomoGlass: status item frame %@, visible %d, length %.1f, image %@",
                  NSStringFromRect(f), (self?.statusItem.isVisible ?? false) ? 1 : 0,
                  self?.statusItem.length ?? 0, NSStringFromSize(self?.statusItem.button?.image?.size ?? .zero))
        }

        if CommandLine.arguments.contains("--show") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { self.showPanel() }
        }
    }

    /// Opening the app again (Finder, Spotlight, `open`) shows the panel, which also
    /// covers the case where macOS hides the menu bar icon.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showPanel()
        return false
    }

    /// Menu bar: the PomoGlass logo while idle; once a phase has started, only the
    /// remaining time (dimmed while paused).
    private func updateStatusItem() {
        guard let button = statusItem.button else { return }
        let font = NSFont.monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
        // Both states are template images, so macOS tints them like every other menu bar
        // item: dimmed on a display whose menu bar isn't active, adapted to the wallpaper.
        // (A coloured attributed title would skip that.)
        if model.hasStarted {
            let key = "\(model.timeString)|\(model.isRunning)"
            if key != shownTimeKey {
                shownTimeKey = key
                button.image = Self.timeImage(model.timeString, font: font, alpha: model.isRunning ? 1 : 0.45)
            }
        } else if shownTimeKey != "logo" {
            shownTimeKey = "logo"
            button.image = PomoGlassLogo.menuBarImage()
        }
        if !button.title.isEmpty { button.title = "" }
        button.imagePosition = .imageOnly
        setStatusLength((button.image?.size.width ?? 18) + Self.sidePadding * 2)
        let state = model.isRunning ? model.phase.title : L("Paused")
        button.toolTip = model.hasStarted ? "\(state) · \(model.timeString)" : "PomoGlass"
    }

    private var shownTimeKey = ""

    /// The remaining time as a template image (dimmed while paused), as wide as "00:00" so
    /// the item never jitters, with the digits centred on the menu bar's middle.
    private static func timeImage(_ text: String, font: NSFont, alpha: CGFloat) -> NSImage {
        let string = NSAttributedString(string: text, attributes: [
            .font: font, .foregroundColor: NSColor.black.withAlphaComponent(alpha),
        ])
        let width = ceil(NSAttributedString(string: "00:00", attributes: [.font: font]).size().width)
        let height = NSStatusBar.system.thickness
        let image = NSImage(size: NSSize(width: width, height: height), flipped: false) { rect in
            let size = string.size()
            // Line box origin = baseline - |descender|; centre the cap height (digit height).
            let baseline = ((rect.height - font.capHeight) / 2).rounded()
            string.draw(at: NSPoint(x: (rect.width - size.width) / 2, y: baseline + font.descender))
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = text
        return image
    }

    /// Extra space left and right of the menu bar item's content. macOS 26+ already adds
    /// its own spacing around every item, so none is added here: the item is as narrow
    /// as the system allows.
    private static let sidePadding: CGFloat = 0

    private func setStatusLength(_ length: CGFloat) {
        let rounded = ceil(length)
        if statusItem.length != rounded { statusItem.length = rounded }
    }

    @objc private func togglePanel() {
        if panel.isVisible && !isHiding { hidePanel(); return }
        if Date().timeIntervalSince(lastHide) < 0.4 { return }
        showPanel()
    }

    private var statusButtonScreenRect: NSRect? {
        guard let button = statusItem.button, let window = button.window, window.frame.height > 0 else { return nil }
        return window.convertToScreen(button.convert(button.bounds, to: nil))
    }

    private func showPanel() {
        let size = panel.frame.size
        let margin = PanelRoot.margin
        let buttonWindow = statusItem.button?.window
        let anchor = buttonWindow?.frame ?? .zero
        let screen = buttonWindow?.screen ?? NSScreen.main
        let vf = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let x: CGFloat
        let top: CGFloat
        if anchor.height > 0 {
            // Normal case: hang under the menu bar icon.
            x = min(max(anchor.midX - size.width / 2, vf.minX), vf.maxX - size.width)
            top = anchor.minY - 6 + margin
        } else {
            // macOS hid the icon (frame comes back as 0 high): use the top-right corner.
            NSLog("PomoGlass: menu bar icon is hidden; showing panel top-right")
            x = vf.maxX - size.width + margin - 10
            top = vf.maxY - 6 + margin
        }
        panel.setFrame(NSRect(x: x, y: top - size.height, width: size.width, height: size.height), display: true)
        let alreadyOpen = panel.isVisible && !isHiding
        showCount += 1
        isHiding = false
        if !panel.isVisible { panel.alphaValue = 0 }
        panel.makeKeyAndOrderFront(nil)
        if !alreadyOpen {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.2
                ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                panel.animator().alphaValue = 1
            }
            withAnimation(.spring(duration: 0.32, bounce: 0.12)) { presence.shown = true }
        }
        if outsideClickMonitor == nil {
            outsideClickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    // A click on our own menu bar icon is handled by togglePanel.
                    if let r = self.statusButtonScreenRect, r.contains(NSEvent.mouseLocation) { return }
                    self.hidePanel()
                }
            }
        }
    }

    private func hidePanel() {
        guard panel.isVisible else { return }
        guard !isHiding else { return }
        isHiding = true
        lastHide = Date()
        if let m = outsideClickMonitor { NSEvent.removeMonitor(m); outsideClickMonitor = nil }
        let count = showCount
        withAnimation(.easeIn(duration: 0.16)) { presence.shown = false }
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.16
            ctx.timingFunction = CAMediaTimingFunction(name: .easeIn)
            panel.animator().alphaValue = 0
        }, completionHandler: { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.showCount == count else { return }   // reopened meanwhile
                self.panel.orderOut(nil)
                self.panel.alphaValue = 1
                self.isHiding = false
            }
        })
    }

    /// Keep the top edge pinned under the menu bar while the content grows or shrinks.
    private func resizePanel(to size: CGSize) {
        guard size.width > 0, size.height > 0 else { return }
        let f = panel.frame
        guard abs(f.height - size.height) > 0.5 || abs(f.width - size.width) > 0.5 else { return }
        applyPanelSize(size)
    }

    private func applyPanelSize(_ size: CGSize) {
        var f = panel.frame
        let top = f.maxY
        f.size = size
        f.origin.y = top - size.height
        panel.setFrame(f, display: true)
    }
}

@main
struct AppMain {
    @MainActor static func main() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        withExtendedLifetime(delegate) { app.run() }
    }
}
