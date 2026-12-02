//
//  NotchIsland.swift
//  A lightweight Dynamic-Island-style app for the MacBook notch.
//  macOS 14+ (Liquid Glass on macOS 26+). Single file, no dependencies.
//
//  Features
//  - Notch-shaped island with concave "ears" that blends into the hardware notch
//  - Hover to expand (opens Media automatically while something is playing)
//  - Liquid Glass surface and glass controls, bouncy spring animations
//  - Live activities in the compact state (timer, stopwatch, album art + bars), up to two at once
//  - Transient "peeks": charging, unplugged, Low Power Mode, low battery, new song
//  - Home: clock, next calendar event, CPU / RAM / battery gauges
//  - Media: Apple Music + Spotify (instant play/pause via system notifications, artwork,
//    scrubbable progress, controls), YouTube / YouTube Music in Safari/Chrome
//  - Volume slider that stays in sync with the keyboard / Control Centre (CoreAudio listener, no polling)
//  - Timer + stopwatch
//  - Shelf: drop files in, drag them out later
//

import SwiftUI
import AppKit
import ApplicationServices
import Combine
import CoreAudio
import IOKit.ps
import ServiceManagement
import EventKit
import ImageIO
import UniformTypeIdentifiers

// MARK: - Small helpers

func clockString(_ interval: TimeInterval) -> String {
    let s = max(0, Int(interval.rounded(.down)))
    let h = s / 3600, m = (s % 3600) / 60, r = s % 60
    return h > 0 ? String(format: "%d:%02d:%02d", h, m, r) : String(format: "%d:%02d", m, r)
}

/// Decodes artwork straight to a small thumbnail so big album covers don't sit in memory.
func thumbnailImage(from data: Data, maxPixel: Int = 220) -> NSImage? {
    guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
    let options: [CFString: Any] = [
        kCGImageSourceCreateThumbnailFromImageAlways: true,
        kCGImageSourceCreateThumbnailWithTransform: true,
        kCGImageSourceShouldCacheImmediately: true,
        kCGImageSourceThumbnailMaxPixelSize: maxPixel
    ]
    guard let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
        return NSImage(data: data)
    }
    return NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
}

// MARK: - Shape (notch with concave top ears)

struct NotchShape: Shape {
    var topRadius: CGFloat
    var bottomRadius: CGFloat

    var animatableData: AnimatablePair<CGFloat, CGFloat> {
        get { AnimatablePair(topRadius, bottomRadius) }
        set { topRadius = newValue.first; bottomRadius = newValue.second }
    }

    func path(in r: CGRect) -> Path {
        let t = max(0, topRadius), b = max(0, bottomRadius)
        var p = Path()
        p.move(to: CGPoint(x: r.minX, y: r.minY))
        p.addQuadCurve(to: CGPoint(x: r.minX + t, y: r.minY + t),
                       control: CGPoint(x: r.minX + t, y: r.minY))
        p.addLine(to: CGPoint(x: r.minX + t, y: r.maxY - b))
        p.addQuadCurve(to: CGPoint(x: r.minX + t + b, y: r.maxY),
                       control: CGPoint(x: r.minX + t, y: r.maxY))
        p.addLine(to: CGPoint(x: r.maxX - t - b, y: r.maxY))
        p.addQuadCurve(to: CGPoint(x: r.maxX - t, y: r.maxY - b),
                       control: CGPoint(x: r.maxX - t, y: r.maxY))
        p.addLine(to: CGPoint(x: r.maxX - t, y: r.minY + t))
        p.addQuadCurve(to: CGPoint(x: r.maxX, y: r.minY),
                       control: CGPoint(x: r.maxX - t, y: r.minY))
        p.closeSubpath()
        return p
    }
}

// MARK: - Models

enum IslandTab: String, CaseIterable, Identifiable {
    case home, media, timer, shelf
    var id: String { rawValue }
    var symbol: String {
        switch self {
        case .home: return "house.fill"
        case .media: return "music.note"
        case .timer: return "timer"
        case .shelf: return "tray.full.fill"
        }
    }
    var title: String {
        switch self {
        case .home: return "Home"
        case .media: return "Media"
        case .timer: return "Timer"
        case .shelf: return "Shelf"
        }
    }
}

nonisolated struct MediaTrack: Equatable, Sendable {
    nonisolated enum Source: String, Sendable { case music, spotify, safari, chrome }
    var title: String
    var artist: String
    var source: Source
    var isPlaying: Bool
    var position: Double = 0
    var duration: Double = 0
    var jsBlocked = false

    var appName: String {
        switch source {
        case .music: return "Music"
        case .spotify: return "Spotify"
        case .safari: return "Safari"
        case .chrome: return "Chrome"
        }
    }
}

struct Activity: Identifiable, Equatable {
    let id: String
    let symbol: String
    let tint: Color
    var text: String? = nil
    var bars = false
}

struct Peek: Equatable {
    var symbol: String
    var title: String
    var subtitle: String
    var value: String
    var tint: Color
}

struct CalEvent: Identifiable, Equatable {
    let id: String
    let title: String
    let start: Date
    let end: Date
    let color: Color
}

enum CalendarState { case notDetermined, ready, denied, unavailable }

// MARK: - AppleScript (runs off the main thread)

nonisolated enum AppleScriptRunner {
    struct Output: Sendable {
        var string: String?
        var data: Data?
        var errorNumber: Int?
        var errorMessage: String?
    }

    private static let queue = DispatchQueue(label: "notchisland.applescript", qos: .userInitiated)

    static func run(_ source: String) async -> Output {
        await withCheckedContinuation { continuation in
            queue.async {
                var error: NSDictionary?
                let descriptor = NSAppleScript(source: source)?.executeAndReturnError(&error)
                continuation.resume(returning: Output(
                    string: descriptor?.stringValue,
                    data: descriptor?.data,
                    errorNumber: error?["NSAppleScriptErrorNumber"] as? Int,
                    errorMessage: error?["NSAppleScriptErrorMessage"] as? String
                ))
            }
        }
    }
}

nonisolated enum MediaService {
    enum Command { case playPause, next, previous }
    struct Snapshot: Sendable { var track: MediaTrack?; var denied: Bool; var consent: [String] = []; var debug: String = "" }

    private static let notAuthorized = -1743

    // JS used for YouTube tabs (no double quotes, so it can live inside AppleScript strings)
    private static let jsState = "(function(){var v=document.querySelector('video');if(!v){return 'none;0;0'}var d=Number.isFinite(v.duration)?v.duration:0;return (v.paused?'paused':'playing')+';'+(v.currentTime||0)+';'+d})()"
    private static let jsIsPlaying = "(function(){var v=document.querySelector('video');return (v&&!v.paused&&!v.ended)?'1':'0'})()"

    private static func js(for command: Command) -> String {
        switch command {
        case .playPause: return "var v=document.querySelector('video');if(v){if(v.paused){v.play()}else{v.pause()}}"
        case .next: return "var b=document.querySelector('.ytp-next-button');if(b){b.click()}"
        case .previous: return "var v=document.querySelector('video');if(v){v.currentTime=0}"
        }
    }

    // MARK: Polling

    static func poll(running: Set<String>, includeBrowsers: Bool) async -> Snapshot {
        var fallback: MediaTrack?
        var denied = false
        var consent: [String] = []
        var notes: [String] = []

        func record(_ name: String, _ bundleID: String, _ out: AppleScriptRunner.Output) {
            guard let n = out.errorNumber else { return }
            notes.append("\(name) error \(n)" + (out.errorMessage.map { ": " + String($0.prefix(80)) } ?? ""))
            if n == notAuthorized { denied = true }
            if n == -1744 { consent.append(bundleID) }   // permission not decided yet
        }

        let natives: [(String, String, MediaTrack.Source)] = [
            ("com.apple.Music", "Music", .music),
            ("com.spotify.client", "Spotify", .spotify)
        ]
        for (bundleID, name, source) in natives where running.contains(bundleID) {
            let script = """
            tell application "\(name)"
                if player state is stopped then
                    return ""
                end if
                set theState to "paused"
                if player state is playing then
                    set theState to "playing"
                end if
                set theName to name of current track
                set theArtist to artist of current track
                set thePos to player position
                set theDur to duration of current track
                return theName & "@@" & theArtist & "@@" & theState & "@@" & (thePos as string) & "@@" & (theDur as string)
            end tell
            """
            let out = await AppleScriptRunner.run(script)
            record(name, bundleID, out)
            guard let text = out.string, !text.isEmpty else { continue }
            let f = text.components(separatedBy: "@@")
            guard f.count >= 5 else { notes.append("\(name) unexpected reply"); continue }
            let position = Double(f[3].replacingOccurrences(of: ",", with: ".")) ?? 0
            var duration = Double(f[4].replacingOccurrences(of: ",", with: ".")) ?? 0
            if source == .spotify { duration /= 1000 }   // Spotify reports milliseconds
            let track = MediaTrack(title: f[0], artist: f[1], source: source,
                                   isPlaying: f[2] == "playing", position: position, duration: duration)
            if track.isPlaying { return Snapshot(track: track, denied: false) }
            fallback = fallback ?? track
        }

        if includeBrowsers {
            let browsers: [(String, MediaTrack.Source)] = [
                ("com.apple.Safari", .safari),
                ("com.google.Chrome", .chrome)
            ]
            for (bundleID, source) in browsers where running.contains(bundleID) {
                let out = await AppleScriptRunner.run(browserPollScript(source))
                record(source == .safari ? "Safari" : "Chrome", bundleID, out)
                guard let text = out.string, !text.isEmpty else { continue }
                let f = text.components(separatedBy: "@@")
                guard f.count >= 2 else { continue }
                var title = f[0]
                for suffix in [" - YouTube Music", " - YouTube", " – YouTube Music", " – YouTube"] where title.hasSuffix(suffix) {
                    title = String(title.dropLast(suffix.count))
                }
                if title.hasPrefix("("), let close = title.firstIndex(of: ")") {
                    title = String(title[title.index(after: close)...]).trimmingCharacters(in: .whitespaces)
                }
                let state = f[1].components(separatedBy: ";")
                let track = MediaTrack(
                    title: title, artist: "YouTube", source: source,
                    isPlaying: state.first == "playing",
                    position: state.count > 1 ? Double(state[1]) ?? 0 : 0,
                    duration: state.count > 2 ? Double(state[2]) ?? 0 : 0,
                    jsBlocked: f[1].isEmpty || f[1].hasPrefix("none")
                )
                if track.isPlaying { return Snapshot(track: track, denied: false) }
                fallback = fallback ?? track
            }
        }

        if fallback == nil && notes.isEmpty { notes.append("Nothing playing in Music or Spotify") }
        return Snapshot(track: fallback, denied: denied && fallback == nil,
                        consent: consent, debug: notes.joined(separator: " · "))
    }

    /// Asks macOS to show the "wants to control <app>" prompt (runs off the main thread, it blocks while the dialog is up).
    static func requestPermission(bundleID: String) async -> Int {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let target = NSAppleEventDescriptor(bundleIdentifier: bundleID)
                let status = AEDeterminePermissionToAutomateTarget(
                    target.aeDesc, AEEventClass(typeWildCard), AEEventID(typeWildCard), true)
                continuation.resume(returning: Int(status))
            }
        }
    }

    private static func browserPollScript(_ source: MediaTrack.Source) -> String {
        let app = source == .safari ? "Safari" : "Google Chrome"
        let titleExpr = source == .safari ? "name of tabRef" : "title of tabRef"
        let runJS = source == .safari
            ? "do JavaScript \"\(jsState)\" in tabRef"
            : "execute tabRef javascript \"\(jsState)\""
        return """
        set theFallback to ""
        tell application "\(app)"
            repeat with winRef in windows
                repeat with tabRef in tabs of winRef
                    try
                        set tabURL to URL of tabRef
                        if tabURL contains "youtube.com" or tabURL contains "youtu.be/" then
                            set theState to ""
                            try
                                set theState to (\(runJS)) as string
                            end try
                            if theState is "" then
                                -- Keep the tab visible so the UI can explain the Safari/Chrome JS permission.
                                set theEntry to (\(titleExpr)) & "@@"
                                if theFallback is "" then set theFallback to theEntry
                            else if theState does not start with "none" then
                                set theEntry to (\(titleExpr)) & "@@" & theState
                                if theState starts with "playing" then return theEntry
                                if theFallback is "" then set theFallback to theEntry
                            end if
                        end if
                    end try
                end repeat
            end repeat
        end tell
        return theFallback
        """
    }

    // MARK: Control

    private static func runBrowserJS(_ code: String, source: MediaTrack.Source) async {
        let app = source == .safari ? "Safari" : "Google Chrome"
        let check = source == .safari
            ? "(do JavaScript \"\(jsIsPlaying)\" in tabRef)"
            : "(execute tabRef javascript \"\(jsIsPlaying)\")"
        let run = source == .safari
            ? "do JavaScript \"\(code)\" in targetTab"
            : "execute targetTab javascript \"\(code)\""
        let script = """
        tell application "\(app)"
            set targetTab to missing value
            repeat with winRef in windows
                repeat with tabRef in tabs of winRef
                    try
                        set tabURL to URL of tabRef
                        if tabURL contains "youtube.com" or tabURL contains "youtu.be/" then
                            if targetTab is missing value then set targetTab to tabRef
                            if \(check) is "1" then
                                set targetTab to tabRef
                            end if
                        end if
                    end try
                end repeat
            end repeat
            if targetTab is not missing value then \(run)
        end tell
        """
        _ = await AppleScriptRunner.run(script)
    }

    static func control(_ command: Command, source: MediaTrack.Source) async {
        switch source {
        case .music, .spotify:
            let app = source == .music ? "Music" : "Spotify"
            let verb: String
            switch command {
            case .playPause: verb = "playpause"
            case .next: verb = "next track"
            case .previous: verb = "previous track"
            }
            _ = await AppleScriptRunner.run("tell application \"\(app)\" to \(verb)")
        case .safari, .chrome:
            await runBrowserJS(js(for: command), source: source)
        }
    }

    static func seek(_ seconds: Double, source: MediaTrack.Source) async {
        let value = String(format: "%.2f", seconds)
        switch source {
        case .music, .spotify:
            let app = source == .music ? "Music" : "Spotify"
            _ = await AppleScriptRunner.run("tell application \"\(app)\" to set player position to \(value)")
        case .safari, .chrome:
            await runBrowserJS("var v=document.querySelector('video');if(v){v.currentTime=\(value)}", source: source)
        }
    }

    // MARK: Artwork

    static func artwork(for source: MediaTrack.Source) async -> Data? {
        switch source {
        case .music:
            let out = await AppleScriptRunner.run("tell application \"Music\" to return data of artwork 1 of current track")
            return out.data
        case .spotify:
            let out = await AppleScriptRunner.run("tell application \"Spotify\" to return artwork url of current track")
            guard let s = out.string, let url = URL(string: s) else { return nil }
            return try? await URLSession.shared.data(from: url).0
        default:
            return nil
        }
    }
}

// MARK: - System stats

nonisolated final class CPUSampler: @unchecked Sendable {
    private var previous: [UInt32]?

    func usage() -> Double {
        var count = mach_msg_type_number_t(MemoryLayout<host_cpu_load_info_data_t>.stride / MemoryLayout<integer_t>.stride)
        var info = host_cpu_load_info_data_t()
        let capacity = Int(count)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: capacity) {
                host_statistics(mach_host_self(), HOST_CPU_LOAD_INFO, $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return 0 }
        let current = [info.cpu_ticks.0, info.cpu_ticks.1, info.cpu_ticks.2, info.cpu_ticks.3]
        defer { previous = current }
        guard let p = previous else { return 0 }
        let d = (0..<4).map { Double(current[$0] &- p[$0]) }
        let total = d.reduce(0, +)
        return total > 0 ? (total - d[2]) / total : 0   // index 2 = idle
    }
}

nonisolated enum SystemStats {
    static func memoryUsage() -> Double {
        var stats = vm_statistics64_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64_data_t>.stride / MemoryLayout<integer_t>.stride)
        let capacity = Int(count)
        let result = withUnsafeMutablePointer(to: &stats) {
            $0.withMemoryRebound(to: integer_t.self, capacity: capacity) {
                host_statistics64(mach_host_self(), HOST_VM_INFO64, $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return 0 }
        let page = UInt64(getpagesize())
        let used = (UInt64(stats.active_count) + UInt64(stats.wire_count) + UInt64(stats.compressor_page_count)) * page
        return min(1, Double(used) / Double(ProcessInfo.processInfo.physicalMemory))
    }
}

// MARK: - Output volume (CoreAudio listener, zero polling)

/// Listens to the default output device's volume + mute, so keyboard keys,
/// Control Centre and other apps are reflected instantly.
@MainActor
final class VolumeMonitor {
    var onChange: ((Double, Bool) -> Void)?

    private static let unknown = AudioObjectID(kAudioObjectUnknown)
    private var device = AudioObjectID(kAudioObjectUnknown)
    private var deviceBlock: AudioObjectPropertyListenerBlock?
    private var systemBlock: AudioObjectPropertyListenerBlock?

    private static let virtualMainVolume = AudioObjectPropertySelector(0x766D7663)   // 'vmvc'
    private static let system = AudioObjectID(kAudioObjectSystemObject)

    private static func outputAddress(_ selector: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector,
                                   mScope: kAudioDevicePropertyScopeOutput,
                                   mElement: kAudioObjectPropertyElementMain)
    }

    func start() {
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice,
                                                 mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            MainActor.assumeIsolated { self?.attach() }
        }
        systemBlock = block
        AudioObjectAddPropertyListenerBlock(Self.system, &address, .main, block)
        attach()
    }

    func refresh() { publish() }

    private func detach() {
        guard device != Self.unknown, let block = deviceBlock else { return }
        for selector in [Self.virtualMainVolume, kAudioDevicePropertyMute] {
            var a = Self.outputAddress(selector)
            AudioObjectRemovePropertyListenerBlock(device, &a, .main, block)
        }
        deviceBlock = nil
    }

    private func attach() {
        detach()
        var id = Self.unknown
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice,
                                                 mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        guard AudioObjectGetPropertyData(Self.system, &address, 0, nil, &size, &id) == noErr,
              id != Self.unknown else { return }
        device = id
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            MainActor.assumeIsolated { self?.publish() }
        }
        deviceBlock = block
        for selector in [Self.virtualMainVolume, kAudioDevicePropertyMute] {
            var a = Self.outputAddress(selector)
            if AudioObjectHasProperty(id, &a) {
                AudioObjectAddPropertyListenerBlock(id, &a, .main, block)
            }
        }
        publish()
    }

    private func publish() {
        guard device != Self.unknown else { return }
        var volume = Float32(0)
        var size = UInt32(MemoryLayout<Float32>.size)
        var a = Self.outputAddress(Self.virtualMainVolume)
        guard AudioObjectHasProperty(device, &a),
              AudioObjectGetPropertyData(device, &a, 0, nil, &size, &volume) == noErr else { return }

        var muted = UInt32(0)
        var msize = UInt32(MemoryLayout<UInt32>.size)
        var m = Self.outputAddress(kAudioDevicePropertyMute)
        if AudioObjectHasProperty(device, &m) {
            _ = AudioObjectGetPropertyData(device, &m, 0, nil, &msize, &muted)
        }
        onChange?(Double(min(1, max(0, volume))), muted != 0)
    }

    /// Returns false when the device has no software volume (then the caller falls back to AppleScript).
    func set(_ value: Double) -> Bool {
        guard device != Self.unknown else { return false }
        var a = Self.outputAddress(Self.virtualMainVolume)
        var settable = DarwinBoolean(false)
        guard AudioObjectHasProperty(device, &a),
              AudioObjectIsPropertySettable(device, &a, &settable) == noErr,
              settable.boolValue else { return false }
        var v = Float32(min(1, max(0, value)))
        let status = AudioObjectSetPropertyData(device, &a, 0, nil, UInt32(MemoryLayout<Float32>.size), &v)

        if value > 0 {
            var m = Self.outputAddress(kAudioDevicePropertyMute)
            if AudioObjectHasProperty(device, &m) {
                var zero = UInt32(0)
                _ = AudioObjectSetPropertyData(device, &m, 0, nil, UInt32(MemoryLayout<UInt32>.size), &zero)
            }
        }
        return status == noErr
    }
}

// MARK: - Island model

@MainActor
final class IslandModel: ObservableObject {
    static let expandedWidth: CGFloat = 460
    static let bodyHeight: CGFloat = 160   // area below the notch row
    static let peekWidth: CGFloat = expandedWidth
    static let peekBody: CGFloat = bodyHeight / 2

    @Published var notch: CGSize
    @Published var isExpanded = false { didSet { expandedChanged() } }
    @Published var tab: IslandTab = .home { didSet { updateStatsTask() } }
    @Published var peek: Peek?
    @Published var menuOpen = false      // status-bar menu is showing: keep everything quiet

    // Media
    @Published var track: MediaTrack?
    @Published var artwork: NSImage?
    @Published var mediaDenied = false
    @Published var mediaDebug = ""
    @Published var permissionNote = ""
    @Published var trackStamp = Date()
    @Published var outputVolume: Double = 0.5
    @Published var outputMuted = false

    // Battery
    @Published var batteryLevel = 100
    @Published var isCharging = false
    @Published var hasBattery = false
    @Published var lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
    @Published var minutesRemaining: Int?

    // Time, timer, stopwatch
    @Published var now = Date()
    @Published private(set) var timerEnd: Date?
    @Published private(set) var timerPaused: TimeInterval = 0
    @Published private(set) var timerDuration: TimeInterval = 0
    @Published private(set) var swStart: Date?
    @Published private(set) var swAccum: TimeInterval = 0

    // System, calendar, shelf
    @Published var cpu: Double = 0
    @Published var memory: Double = 0
    @Published var events: [CalEvent] = []
    @Published var calendarState: CalendarState = .notDetermined
    @Published var shelf: [URL] = []

    var onExpandedChange: ((Bool) -> Void)?

    private var tickTask: Task<Void, Never>?
    private var mediaTask: Task<Void, Never>?
    private var statsTask: Task<Void, Never>?
    private var peekTask: Task<Void, Never>?
    private var artworkKey = ""
    private var askedConsent = Set<String>()
    private let cpuSampler = CPUSampler()
    private let eventStore = EKEventStore()
    private let volume = VolumeMonitor()
    private var lastLocalVolumeChange = Date.distantPast
    /// Bumped whenever we learn the media state some other way (notification / user action),
    /// so an in-flight (now stale) poll can't overwrite fresher info.
    private var mediaEpoch = 0

    init(notch: CGSize) { self.notch = notch }

    // MARK: Derived state

    var timerRunning: Bool { timerEnd != nil }
    var timerActive: Bool { timerEnd != nil || timerPaused > 0 }
    var timerRemaining: TimeInterval {
        if let end = timerEnd { return max(0, end.timeIntervalSince(now)) }
        return timerPaused
    }
    var stopwatchRunning: Bool { swStart != nil }
    var stopwatchElapsed: TimeInterval {
        swAccum + (swStart.map { max(0, now.timeIntervalSince($0)) } ?? 0)
    }

    var batteryTint: Color {
        if batteryLevel <= 20 && !isCharging { return .red }
        if lowPower { return .yellow }
        return .green
    }

    var batterySymbol: String {
        if isCharging { return "battery.100percent.bolt" }
        switch batteryLevel {
        case 88...: return "battery.100percent"
        case 63...: return "battery.75percent"
        case 38...: return "battery.50percent"
        case 13...: return "battery.25percent"
        default: return "battery.0percent"
        }
    }

    var activities: [Activity] {
        var a: [Activity] = []
        if timerActive {
            a.append(Activity(id: "timer", symbol: "timer", tint: .orange, text: clockString(timerRemaining)))
        }
        if stopwatchRunning {
            a.append(Activity(id: "stopwatch", symbol: "stopwatch", tint: .cyan, text: clockString(stopwatchElapsed)))
        }
        if track?.isPlaying == true {
            a.append(Activity(id: "media", symbol: "music.note", tint: .pink, bars: true))
        }
        return a
    }

    var hasActivity: Bool { !activities.isEmpty }

    // MARK: Geometry

    var wing: CGFloat { 54 }

    var topRadius: CGFloat {
        if isExpanded { return 18 }
        if peek != nil { return 12 }
        return hasActivity ? 7 : 0
    }

    var bottomRadius: CGFloat {
        if isExpanded { return 30 }
        return peek != nil ? 26 : 12
    }

    var size: CGSize {
        if isExpanded {
            return CGSize(width: Self.expandedWidth, height: notch.height + Self.bodyHeight)
        }
        if peek != nil {
            return CGSize(width: Self.peekWidth, height: notch.height + Self.peekBody)
        }
        if hasActivity {
            return CGSize(width: notch.width + 2 * wing + 2 * topRadius, height: notch.height)
        }
        return CGSize(width: notch.width, height: notch.height)
    }

    // MARK: Lifecycle

    func start() {
        startBattery()
        startMedia()
        startMediaObservers()
        startVolume()
        setupCalendar()
    }

    /// Hover expansion: jump straight to Media while something is playing.
    func expandFromHover() {
        if track?.isPlaying == true {
            tab = .media
        } else if tab == .media {
            tab = .home
        }
        isExpanded = true
    }

    /// Collapses with no animation. Used while the window is hidden (Space / full-screen swipes)
    /// so the glass layer is torn down cleanly before the window comes back.
    func collapseInstantly() {
        peekTask?.cancel()
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            peek = nil
            isExpanded = false
        }
    }

    /// Mac or display going to sleep: stop every timer/poll so the app uses effectively zero CPU.
    func suspendForSleep() {
        mediaTask?.cancel(); mediaTask = nil
        statsTask?.cancel(); statsTask = nil
        tickTask?.cancel(); tickTask = nil
        collapseInstantly()
    }

    /// Wake: restart only what is needed (timers are date-based, so they stay accurate across sleep).
    func resumeAfterWake() {
        now = Date()
        startMedia()
        ensureTicker()
        refreshBattery(initial: true)
        volume.refresh()
    }

    private func expandedChanged() {
        onExpandedChange?(isExpanded)
        if isExpanded {
            peekTask?.cancel()
            peek = nil
            now = Date()
            pruneShelf()
            loadEvents()
            startMedia()          // restart so the faster expanded poll rate applies
            volume.refresh()
        }
        ensureTicker()
        updateStatsTask()
    }

    // MARK: Ticker (1 Hz, only while something needs it)

    private var needsTick: Bool { timerRunning || stopwatchRunning || isExpanded }

    private func ensureTicker() {
        guard tickTask == nil, needsTick else { return }
        tickTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                self.now = Date()
                self.checkTimerFinished()
                if !self.needsTick { self.tickTask = nil; return }
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    private func checkTimerFinished() {
        guard let end = timerEnd, now >= end else { return }
        timerEnd = nil
        timerPaused = 0
        timerDuration = 0
        NSSound(named: "Glass")?.play()
        tab = .timer
        isExpanded = true
    }

    // MARK: Peeks

    func showPeek(_ symbol: String, _ title: String, _ subtitle: String, _ value: String, _ tint: Color, seconds: Double = 3.5) {
        guard !isExpanded else { return }
        peek = Peek(symbol: symbol, title: title, subtitle: subtitle, value: value, tint: tint)
        peekTask?.cancel()
        peekTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            guard !Task.isCancelled else { return }
            self?.peek = nil
        }
    }

    // MARK: Volume

    private func startVolume() {
        volume.onChange = { [weak self] level, muted in
            self?.volumeChanged(level, muted)
        }
        volume.start()
    }

    private func volumeChanged(_ level: Double, _ muted: Bool) {
        // Ignore the echo of our own slider drags so the thumb doesn't jitter.
        guard Date().timeIntervalSince(lastLocalVolumeChange) > 0.3 else { return }
        outputVolume = level
        outputMuted = muted
    }

    func setOutputVolume(_ value: Double) {
        let level = min(1, max(0, value))
        lastLocalVolumeChange = Date()
        outputVolume = level
        if level > 0 { outputMuted = false }
        if !volume.set(level) {
            let percent = Int((level * 100).rounded())
            Task { _ = await AppleScriptRunner.run("set volume output volume \(percent)") }
        }
    }

    // MARK: Media

    private func startMedia() {
        mediaTask?.cancel()
        mediaTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                await self.pollMedia()
                // Music/Spotify push their changes instantly via notifications, so native polling
                // is only a position resync. Browsers have no push, so they poll faster.
                let browsers = UserDefaults.standard.object(forKey: "browserMedia") as? Bool ?? true
                let t = self.track
                let delay: Double
                if self.isExpanded {
                    delay = 2
                } else if t?.isPlaying == true {
                    delay = (t?.source == .safari || t?.source == .chrome) ? 3 : 10
                } else {
                    delay = browsers ? 5 : 12
                }
                try? await Task.sleep(for: .seconds(delay))
            }
        }
    }

    /// Instant updates: Music and Spotify post a distributed notification the moment anything changes.
    private func startMediaObservers() {
        let center = DistributedNotificationCenter.default()
        center.addObserver(forName: Notification.Name("com.apple.Music.playerInfo"), object: nil, queue: .main) { [weak self] note in
            let info = note.userInfo as? [String: Any] ?? [:]
            MainActor.assumeIsolated { self?.handlePlayerNotification(info, source: .music) }
        }
        center.addObserver(forName: Notification.Name("com.spotify.client.PlaybackStateChanged"), object: nil, queue: .main) { [weak self] note in
            let info = note.userInfo as? [String: Any] ?? [:]
            MainActor.assumeIsolated { self?.handlePlayerNotification(info, source: .spotify) }
        }
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didTerminateApplicationNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                self?.mediaEpoch += 1
                await self?.pollMedia()
            }
        }
    }

    private func livePosition(_ t: MediaTrack) -> Double {
        t.position + (t.isPlaying ? max(0, Date().timeIntervalSince(trackStamp)) : 0)
    }

    private func handlePlayerNotification(_ info: [String: Any], source: MediaTrack.Source) {
        mediaEpoch += 1
        let state = (info["Player State"] as? String ?? "").lowercased()
        func number(_ key: String) -> Double? { (info[key] as? NSNumber)?.doubleValue }

        let current = track
        if (state == "playing" || state == "paused"),
           let title = info["Name"] as? String, !title.isEmpty {
            // A paused player must not steal the island from something that's actually playing.
            if state == "playing" || current == nil || current?.source == source {
                let same = current?.source == source && current?.title == title
                let position = number("Playback Position") ?? (same ? livePosition(current!) : 0)
                let duration = (number("Total Time") ?? number("Duration") ?? 0) / 1000
                apply(MediaTrack(title: title,
                                 artist: info["Artist"] as? String ?? "",
                                 source: source,
                                 isPlaying: state == "playing",
                                 position: position,
                                 duration: duration))
            }
        } else if current?.source == source {
            apply(nil)
        }

        // Confirm with the real player state (exact position, duration, etc.).
        Task { [weak self] in await self?.pollMedia() }
    }

    func refreshMedia() {
        Task { [weak self] in await self?.pollMedia() }
    }

    private func pollMedia() async {
        let epoch = mediaEpoch
        let running = Set(NSWorkspace.shared.runningApplications.compactMap(\.bundleIdentifier))
        let browsers = UserDefaults.standard.object(forKey: "browserMedia") as? Bool ?? true
        let snapshot = await MediaService.poll(running: running, includeBrowsers: browsers)
        guard epoch == mediaEpoch else { return }   // something fresher happened meanwhile
        mediaDenied = snapshot.denied
        mediaDebug = snapshot.debug
        apply(snapshot.track)
        for id in snapshot.consent where !askedConsent.contains(id) {
            askedConsent.insert(id)
            requestMediaPermission([id])
        }
    }

    func requestMediaPermission(_ ids: [String]? = nil) {
        let running = Set(NSWorkspace.shared.runningApplications.compactMap(\.bundleIdentifier))
        let all = ["com.apple.Music", "com.spotify.client", "com.apple.Safari", "com.google.Chrome"]
        let candidates = ids ?? all.filter { running.contains($0) }
        guard !candidates.isEmpty else {
            permissionNote = "Open Music or Spotify first, then tap Grant Access"
            return
        }
        NSApp.activate(ignoringOtherApps: true)
        Task { [weak self] in
            var results: [String] = []
            for id in candidates {
                let status = await MediaService.requestPermission(bundleID: id)
                results.append("\(id.split(separator: ".").last ?? ""): \(IslandModel.describe(status))")
            }
            self?.permissionNote = results.joined(separator: ", ")
            await self?.pollMedia()
        }
    }

    nonisolated static func describe(_ status: Int) -> String {
        switch status {
        case 0: return "allowed"
        case -1743: return "denied (enable it in Settings)"
        case -1744: return "prompt did not appear"
        case -600: return "app not running"
        default: return "code \(status)"
        }
    }

    private func apply(_ new: MediaTrack?) {
        let old = track
        guard new != old else { return }
        track = new
        trackStamp = Date()

        guard let t = new else { artwork = nil; artworkKey = ""; return }

        if let old, old.title != t.title, t.isPlaying {
            showPeek("music.note", t.title, t.artist.isEmpty ? t.appName : t.artist, "", .pink)
        }

        let key = "\(t.source.rawValue)|\(t.title)|\(t.artist)"
        if key != artworkKey {
            artworkKey = key
            artwork = nil
            Task { [weak self] in
                let data = await MediaService.artwork(for: t.source)
                guard let self, self.artworkKey == key else { return }
                self.artwork = data.flatMap { thumbnailImage(from: $0) }
            }
        }
    }

    func mediaControl(_ command: MediaService.Command) {
        guard let t = track else { return }
        if command == .playPause {
            mediaEpoch += 1
            track?.position = livePosition(t)
            track?.isPlaying.toggle()      // instant feedback
            trackStamp = Date()
        }
        Task { [weak self] in
            await MediaService.control(command, source: t.source)
            try? await Task.sleep(for: .milliseconds(300))
            await self?.pollMedia()
        }
    }

    func seek(to seconds: Double) {
        guard let t = track, t.duration > 0 else { return }
        let target = min(max(0, seconds), t.duration)
        mediaEpoch += 1
        track?.position = target
        trackStamp = Date()
        now = Date()
        Task { [weak self] in
            await MediaService.seek(target, source: t.source)
            try? await Task.sleep(for: .milliseconds(300))
            await self?.pollMedia()
        }
    }

    var displayPosition: Double {
        guard let t = track else { return 0 }
        let extra = t.isPlaying ? max(0, now.timeIntervalSince(trackStamp)) : 0
        return t.duration > 0 ? min(t.duration, t.position + extra) : 0
    }

    // MARK: Battery

    private func startBattery() {
        refreshBattery(initial: true)
        let context = Unmanaged.passUnretained(self).toOpaque()
        if let source = IOPSNotificationCreateRunLoopSource({ pointer in
            guard let pointer = pointer else { return }
            let model = Unmanaged<IslandModel>.fromOpaque(pointer).takeUnretainedValue()
            DispatchQueue.main.async { MainActor.assumeIsolated { model.refreshBattery(initial: false) } }
        }, context)?.takeRetainedValue() {
            CFRunLoopAddSource(CFRunLoopGetMain(), source, .defaultMode)
        }
        NotificationCenter.default.addObserver(forName: .NSProcessInfoPowerStateDidChange, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.lowPowerChanged() }
        }
    }

    private func lowPowerChanged() {
        let enabled = ProcessInfo.processInfo.isLowPowerModeEnabled
        guard enabled != lowPower else { return }
        lowPower = enabled
        showPeek("battery.50percent", "Low Power Mode", enabled ? "Saving battery" : "Back to normal", enabled ? "On" : "Off", .yellow)
    }

    func refreshBattery(initial: Bool) {
        guard let snapshot = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let list = IOPSCopyPowerSourcesList(snapshot)?.takeRetainedValue() as? [CFTypeRef] else { return }

        for source in list {
            guard let d = IOPSGetPowerSourceDescription(snapshot, source)?.takeUnretainedValue() as? [String: Any] else { continue }
            let wasCharging = isCharging
            let previousLevel = batteryLevel

            hasBattery = true
            batteryLevel = d[kIOPSCurrentCapacityKey] as? Int ?? batteryLevel
            let charging = d[kIOPSIsChargingKey] as? Bool ?? false
            let onAC = (d[kIOPSPowerSourceStateKey] as? String) == kIOPSACPowerValue
            isCharging = charging || onAC
            lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled

            let toEmpty = d[kIOPSTimeToEmptyKey] as? Int ?? -1
            let toFull = d[kIOPSTimeToFullChargeKey] as? Int ?? -1
            let minutes = isCharging ? toFull : toEmpty
            minutesRemaining = minutes > 0 ? minutes : nil

            guard !initial else { return }
            if isCharging != wasCharging {
                let detail: String = {
                    if let m = minutesRemaining { return "\(m / 60)h \(m % 60)m " + (isCharging ? "until full" : "remaining") }
                    return isCharging ? "Connected to power" : "Running on battery"
                }()
                showPeek(isCharging ? "battery.100percent.bolt" : "battery.50percent",
                         isCharging ? "Charging" : "On Battery",
                         detail, "\(batteryLevel)%",
                         isCharging ? .green : .white)
            } else if !isCharging {
                if previousLevel > 20, batteryLevel <= 20 {
                    showPeek("battery.25percent", "Low Battery", "Plug in soon", "\(batteryLevel)%", .red, seconds: 4.5)
                } else if previousLevel > 10, batteryLevel <= 10 {
                    showPeek("battery.0percent", "Very Low Battery", "Plug in now", "\(batteryLevel)%", .red, seconds: 5)
                }
            }
            return
        }
    }

    // MARK: Timer / stopwatch

    func startTimer(minutes: Int) {
        let d = TimeInterval(max(1, minutes) * 60)
        now = Date()
        timerDuration = d
        timerPaused = d
        timerEnd = now.addingTimeInterval(d)
        ensureTicker()
    }

    func pauseTimer() {
        timerPaused = timerRemaining
        timerEnd = nil
    }

    func resumeTimer() {
        guard timerPaused > 0 else { return }
        now = Date()
        timerEnd = now.addingTimeInterval(timerPaused)
        ensureTicker()
    }

    func stopTimer() {
        timerEnd = nil
        timerPaused = 0
        timerDuration = 0
    }

    func toggleStopwatch() {
        if let start = swStart {
            swAccum += Date().timeIntervalSince(start)
            swStart = nil
        } else {
            now = Date()
            swStart = now
            ensureTicker()
        }
    }

    func resetStopwatch() {
        swStart = nil
        swAccum = 0
    }

    // MARK: Stats (only while Home is visible)

    private func updateStatsTask() {
        statsTask?.cancel()
        statsTask = nil
        guard isExpanded, tab == .home else { return }
        statsTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                self.cpu = self.cpuSampler.usage()
                self.memory = SystemStats.memoryUsage()
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }

    // MARK: Calendar

    private func setupCalendar() {
        guard Bundle.main.object(forInfoDictionaryKey: "NSCalendarsFullAccessUsageDescription") != nil else {
            calendarState = .unavailable
            return
        }
        switch EKEventStore.authorizationStatus(for: .event) {
        case .fullAccess: calendarState = .ready; loadEvents()
        case .notDetermined: calendarState = .notDetermined
        default: calendarState = .denied
        }
        NotificationCenter.default.addObserver(forName: .EKEventStoreChanged, object: eventStore, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.loadEvents() }
        }
    }

    func requestCalendar() {
        Task { [weak self] in
            guard let self else { return }
            let granted = (try? await self.eventStore.requestFullAccessToEvents()) ?? false
            self.calendarState = granted ? .ready : .denied
            self.loadEvents()
        }
    }

    func loadEvents() {
        guard calendarState == .ready else { return }
        let start = Date()
        let predicate = eventStore.predicateForEvents(withStart: start, end: start.addingTimeInterval(36 * 3600), calendars: nil)
        events = eventStore.events(matching: predicate)
            .filter { !$0.isAllDay && $0.endDate > start }
            .sorted { $0.startDate < $1.startDate }
            .prefix(3)
            .map { CalEvent(id: $0.eventIdentifier ?? UUID().uuidString,
                            title: $0.title ?? "Event",
                            start: $0.startDate, end: $0.endDate,
                            color: Color(cgColor: $0.calendar.cgColor)) }
    }

    // MARK: Shelf

    func addToShelf(_ url: URL) {
        guard !shelf.contains(url) else { return }
        shelf.append(url)
        if shelf.count > 24 { shelf.removeFirst() }
    }

    func removeFromShelf(_ url: URL) { shelf.removeAll { $0 == url } }
    func clearShelf() { shelf.removeAll() }
    private func pruneShelf() { shelf = shelf.filter { FileManager.default.fileExists(atPath: $0.path) } }

    func handleDrop(_ providers: [NSItemProvider]) -> Bool {
        var handled = false
        for provider in providers where provider.canLoadObject(ofClass: URL.self) {
            handled = true
            _ = provider.loadObject(ofClass: URL.self) { url, _ in
                guard let url else { return }
                Task { @MainActor in self.addToShelf(url) }
            }
        }
        return handled
    }
}

// MARK: - Style helpers

struct IslandSurface<S: Shape>: View {
    let shape: S
    let expanded: Bool

    private var hasGlass: Bool {
        #if compiler(>=6.2)
        if #available(macOS 26, *) { return true }
        #endif
        return false
    }

    var body: some View {
        ZStack {
            if expanded {
                // Glass / translucent surface: fades in on open, vanishes instantly on close
                // (a slowly fading glass layer over a shrinking shape is what showed up as white).
                ZStack {
                    if hasGlass {
                        glassLayer
                        // Solid black at the notch edge, letting the glass show through lower down.
                        shape.fill(LinearGradient(colors: [.black, .black.opacity(0.62)],
                                                  startPoint: .top, endPoint: .bottom))
                    } else {
                        shape.fill(Color.black.opacity(0.9))
                    }
                    shape.stroke(
                        LinearGradient(colors: [.white.opacity(0), .white.opacity(0.26)], startPoint: .top, endPoint: .bottom),
                        lineWidth: 0.8
                    )
                }
                .transition(.asymmetric(insertion: .opacity, removal: .identity))
            } else {
                // Pure opaque black while compact / collapsing so it melts into the hardware notch.
                shape.fill(Color.black)
                    .transition(.asymmetric(insertion: .identity, removal: .opacity))
            }
        }
    }

    @ViewBuilder private var glassLayer: some View {
        #if compiler(>=6.2)
        if #available(macOS 26, *) {
            Color.clear.glassEffect(.regular.tint(Color.black.opacity(0.2)), in: shape)
        }
        #endif
    }
}

struct GlassGroup<Content: View>: View {
    @ViewBuilder var content: () -> Content
    var body: some View {
        #if compiler(>=6.2)
        if #available(macOS 26, *) {
            GlassEffectContainer(spacing: 10) { content() }
        } else {
            content()
        }
        #else
        content()
        #endif
    }
}

struct FallbackGlassButtonStyle: ButtonStyle {
    let circle: Bool
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background(Color.white.opacity(configuration.isPressed ? 0.28 : 0.14),
                        in: circle ? AnyShape(Circle()) : AnyShape(Capsule()))
            .scaleEffect(configuration.isPressed ? 0.9 : 1)
            .animation(.spring(duration: 0.28, bounce: 0.45), value: configuration.isPressed)
    }
}

struct GlassStyle: ViewModifier {
    let circle: Bool
    func body(content: Content) -> some View {
        #if compiler(>=6.2)
        if #available(macOS 26, *) {
            content.buttonStyle(.glass).buttonBorderShape(circle ? .circle : .capsule)
        } else {
            content.buttonStyle(FallbackGlassButtonStyle(circle: circle))
        }
        #else
        content.buttonStyle(FallbackGlassButtonStyle(circle: circle))
        #endif
    }
}

struct IconButton: View {
    let symbol: String
    var tint: Color = .white
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(tint)
                .contentTransition(.symbolEffect(.replace))
                .frame(width: 32, height: 32)
                .contentShape(Circle())
        }
        .modifier(GlassStyle(circle: true))
    }
}

struct PillButton: View {
    let title: String
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.white)
                .padding(.horizontal, 10)
                .frame(height: 28)
        }
        .modifier(GlassStyle(circle: false))
    }
}

struct AudioBars: View {
    @State private var on = false
    private let high: [CGFloat] = [12, 7, 14, 9]
    private let low: [CGFloat] = [5, 12, 6, 11]
    var body: some View {
        HStack(spacing: 2) {
            ForEach(0..<4, id: \.self) { i in
                Capsule()
                    .frame(width: 2.5, height: on ? high[i] : low[i])
                    .animation(.easeInOut(duration: 0.4 + 0.08 * Double(i)).repeatForever(autoreverses: true), value: on)
            }
        }
        .frame(height: 16)
        .onAppear { on = true }
    }
}

struct RingGauge: View {
    let value: Double
    let label: String
    let center: String
    var symbol: String? = nil
    let tint: Color

    var body: some View {
        VStack(spacing: 4) {
            ZStack {
                Circle().stroke(Color.white.opacity(0.14), lineWidth: 4.5)
                Circle()
                    .trim(from: 0, to: min(1, max(0.02, value)))
                    .stroke(tint, style: StrokeStyle(lineWidth: 4.5, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                if let symbol {
                    Image(systemName: symbol).font(.system(size: 12, weight: .bold)).foregroundStyle(tint)
                } else {
                    Text(center).font(.system(size: 11, weight: .bold, design: .rounded)).monospacedDigit()
                }
            }
            .frame(width: 42, height: 42)
            .animation(.smooth(duration: 0.6), value: value)
            Text(label).font(.system(size: 8, weight: .bold)).foregroundStyle(.white.opacity(0.5))
        }
    }
}

// MARK: - Root view

struct BlurScale: ViewModifier {
    var progress: Double
    func body(content: Content) -> some View {
        content
            .opacity(progress)
            .blur(radius: (1 - progress) * 12)
            .scaleEffect(0.9 + 0.1 * progress, anchor: .top)
            .offset(y: (1 - progress) * -6)
    }
}

extension AnyTransition {
    /// Content blooms in a beat after the shape starts growing, and leaves quickly before it shrinks.
    static var islandContent: AnyTransition {
        .asymmetric(
            insertion: AnyTransition
                .modifier(active: BlurScale(progress: 0), identity: BlurScale(progress: 1))
                .animation(.spring(response: 0.5, dampingFraction: 0.82).delay(0.06)),
            removal: AnyTransition
                .modifier(active: BlurScale(progress: 0), identity: BlurScale(progress: 1))
                .animation(.easeIn(duration: 0.14))
        )
    }
}

struct IslandView: View {
    @ObservedObject var model: IslandModel

    // Bouncy "water" spring on open, firm and almost critically damped on close.
    private static let openSpring = Animation.spring(response: 0.48, dampingFraction: 0.68)
    private static let closeSpring = Animation.spring(response: 0.4, dampingFraction: 0.9)
    private static let peekSpring = Animation.spring(response: 0.5, dampingFraction: 0.74)
    private static let activitySpring = Animation.spring(response: 0.42, dampingFraction: 0.78)

    var body: some View {
        let shape = NotchShape(topRadius: model.topRadius, bottomRadius: model.bottomRadius)
        ZStack(alignment: .top) {
            content
                .frame(width: model.size.width, height: model.size.height, alignment: .top)
                .background { IslandSurface(shape: shape, expanded: model.isExpanded) }
                .clipShape(shape)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .foregroundStyle(.white)
        .animation(model.isExpanded ? Self.openSpring : Self.closeSpring, value: model.isExpanded)
        .animation(Self.peekSpring, value: model.peek)
        .animation(Self.activitySpring, value: model.hasActivity)
        .environment(\.colorScheme, .dark)
        .ignoresSafeArea()
    }

    @ViewBuilder private var content: some View {
        if model.isExpanded {
            ExpandedView(model: model).transition(.islandContent)
        } else if let peek = model.peek {
            PeekView(model: model, peek: peek).transition(.islandContent)
        } else {
            CompactView(model: model).transition(.islandContent)
        }
    }
}

// MARK: Compact + peek

struct ActivityIcon: View {
    @ObservedObject var model: IslandModel
    let activity: Activity

    var body: some View {
        Group {
            if activity.id == "media", let image = model.artwork {
                Image(nsImage: image)
                    .resizable().scaledToFill()
                    .frame(width: 24, height: 24)
                    .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                    .transition(.scale(scale: 0.6).combined(with: .opacity))
            } else {
                Image(systemName: activity.symbol).foregroundStyle(activity.tint)
                    .transition(.scale(scale: 0.6).combined(with: .opacity))
            }
        }
        .animation(.spring(response: 0.4, dampingFraction: 0.75), value: model.artwork)
    }
}

struct CompactView: View {
    @ObservedObject var model: IslandModel

    var body: some View {
        let acts = model.activities
        HStack(spacing: 0) {
            leading(acts).frame(width: model.wing)
            Color.clear.frame(width: model.notch.width)
            trailing(acts).frame(width: model.wing)
        }
        .padding(.horizontal, model.topRadius)
        .frame(height: model.notch.height)
        .font(.system(size: 12, weight: .semibold))
    }

    @ViewBuilder private func leading(_ acts: [Activity]) -> some View {
        if let first = acts.first {
            ActivityIcon(model: model, activity: first)
        }
    }

    @ViewBuilder private func trailing(_ acts: [Activity]) -> some View {
        if acts.count > 1 {
            ActivityIcon(model: model, activity: acts[1])
        } else if let first = acts.first {
            if let text = first.text {
                Text(text).monospacedDigit().foregroundStyle(first.tint)
            } else if first.bars {
                if model.menuOpen {
                    Image(systemName: "waveform").foregroundStyle(first.tint)   // no looping animation while the menu is open
                } else {
                    AudioBars().foregroundStyle(first.tint)
                }
            }
        }
    }
}

struct PeekView: View {
    @ObservedObject var model: IslandModel
    let peek: Peek

    var body: some View {
        VStack(spacing: 0) {
            Color.clear.frame(height: model.notch.height)
            HStack(spacing: 14) {
                icon
                VStack(alignment: .leading, spacing: 4) {
                    Text(peek.title).font(.system(size: 14, weight: .semibold)).lineLimit(1)
                    Text(peek.subtitle).font(.system(size: 11)).foregroundStyle(.white.opacity(0.62)).lineLimit(2)
                }
                Spacer(minLength: 8)
                if !peek.value.isEmpty {
                    Text(peek.value)
                        .font(.system(size: 20, weight: .bold, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(peek.tint)
                }
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
        }
        .padding(.horizontal, 8)
        .frame(width: IslandModel.peekWidth, height: model.notch.height + IslandModel.peekBody, alignment: .top)
    }

    @ViewBuilder private var icon: some View {
        if peek.symbol == "music.note", let image = model.artwork {
            Image(nsImage: image)
                .resizable().scaledToFill()
                .frame(width: 44, height: 44)
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        } else {
            Image(systemName: peek.symbol)
                .font(.system(size: 19, weight: .semibold))
                .foregroundStyle(peek.tint)
                .frame(width: 44, height: 44)
                .background(peek.tint.opacity(0.16), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
    }
}

// MARK: Expanded

struct ExpandedView: View {
    @ObservedObject var model: IslandModel
    @Namespace private var tabNS
    @State private var shown = false

    var body: some View {
        VStack(spacing: 0) {
            Color.clear.frame(height: model.notch.height + 2)

            Group {
                switch model.tab {
                case .home: HomePanel(model: model)
                case .media: MediaPanel(model: model)
                case .timer: TimerPanel(model: model)
                case .shelf: ShelfPanel(model: model)
                }
            }
            .id(model.tab)
            .transition(.blurReplace)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .opacity(shown ? 1 : 0)
            .offset(y: shown ? 0 : -8)
            .animation(.spring(response: 0.5, dampingFraction: 0.78).delay(0.05), value: shown)

            tabBar
                .padding(.bottom, 12).padding(.top, 4)
                .opacity(shown ? 1 : 0)
                .offset(y: shown ? 0 : -10)
                .animation(.spring(response: 0.5, dampingFraction: 0.78).delay(0.11), value: shown)
        }
        .padding(.horizontal, 34)
        .frame(width: IslandModel.expandedWidth, height: model.notch.height + IslandModel.bodyHeight, alignment: .top)
        .onAppear { shown = true }
    }

    private var tabBar: some View {
        HStack(spacing: 6) {
            ForEach(IslandTab.allCases) { tab in
                Button {
                    withAnimation(.spring(response: 0.38, dampingFraction: 0.8)) { model.tab = tab }
                } label: {
                    Image(systemName: tab.symbol)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(model.tab == tab ? Color.white : Color.white.opacity(0.5))
                        .frame(width: 44, height: 26)
                        .background {
                            if model.tab == tab {
                                Capsule().fill(Color.white.opacity(0.2)).matchedGeometryEffect(id: "tabHighlight", in: tabNS)
                            }
                        }
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .help(tab.title)
            }
        }
    }
}

// MARK: Home

struct HomePanel: View {
    @ObservedObject var model: IslandModel

    var body: some View {
        HStack(alignment: .center, spacing: 14) {
            VStack(alignment: .leading, spacing: 3) {
                Text(model.now, format: .dateTime.hour().minute())
                    .font(.system(size: 36, weight: .bold, design: .rounded))
                    .monospacedDigit()
                Text(model.now, format: .dateTime.weekday(.wide).day().month(.abbreviated))
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.white.opacity(0.6))
                eventLine.padding(.top, 2)
            }
            Spacer(minLength: 0)
            HStack(spacing: 10) {
                RingGauge(value: model.cpu, label: "CPU", center: "\(Int(model.cpu * 100))", tint: .cyan)
                RingGauge(value: model.memory, label: "RAM", center: "\(Int(model.memory * 100))", tint: .purple)
                if model.hasBattery {
                    RingGauge(value: Double(model.batteryLevel) / 100, label: batteryLabel,
                              center: "\(model.batteryLevel)",
                              symbol: model.isCharging ? "bolt.fill" : nil,
                              tint: model.batteryTint)
                }
            }
        }
    }

    private var batteryLabel: String {
        if model.lowPower { return "LOW POWER" }
        if let m = model.minutesRemaining { return String(format: "%d:%02d", m / 60, m % 60) }
        return "BATTERY"
    }

    @ViewBuilder private var eventLine: some View {
        switch model.calendarState {
        case .ready:
            if let e = model.events.first {
                HStack(spacing: 6) {
                    Circle().fill(e.color).frame(width: 6, height: 6)
                    Text(e.title).lineLimit(1)
                    Text(e.start <= model.now ? "Now" : e.start.formatted(date: .omitted, time: .shortened))
                        .foregroundStyle(.white.opacity(0.55))
                }
                .font(.system(size: 11, weight: .medium))
                .frame(maxWidth: 190, alignment: .leading)
            } else {
                Label("No upcoming events", systemImage: "calendar")
                    .font(.system(size: 11)).foregroundStyle(.white.opacity(0.5))
            }
        case .notDetermined:
            PillButton(title: "Connect Calendar") { model.requestCalendar() }
        case .denied:
            Label("Calendar access denied", systemImage: "calendar.badge.exclamationmark")
                .font(.system(size: 10)).foregroundStyle(.white.opacity(0.5))
        case .unavailable:
            Label("Calendar key missing in Info", systemImage: "calendar")
                .font(.system(size: 10)).foregroundStyle(.white.opacity(0.4))
        }
    }
}

// MARK: Media

struct MediaPanel: View {
    @ObservedObject var model: IslandModel
    @State private var scrub: Double?

    var body: some View {
        VStack(spacing: 7) {
            if let t = model.track {
                player(t)
            } else {
                empty
            }
            volumeControl
        }
    }

    private var shownVolume: Double { model.outputMuted ? 0 : model.outputVolume }

    private var volumeControl: some View {
        HStack(spacing: 8) {
            Image(systemName: shownVolume == 0 ? "speaker.slash.fill" : (shownVolume < 0.34 ? "speaker.wave.1.fill" : (shownVolume < 0.67 ? "speaker.wave.2.fill" : "speaker.wave.3.fill")))
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(.white.opacity(0.55))
                .contentTransition(.symbolEffect(.replace))
                .frame(width: 14)
            Slider(value: Binding(get: { shownVolume }, set: { model.setOutputVolume($0) }), in: 0...1)
                .controlSize(.mini)
                .tint(.white.opacity(0.8))
            Text("\(Int((shownVolume * 100).rounded()))%")
                .font(.system(size: 9, weight: .medium, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(.white.opacity(0.5))
                .frame(width: 30, alignment: .trailing)
        }
        .padding(.horizontal, 2)
    }

    private func player(_ t: MediaTrack) -> some View {
        HStack(spacing: 12) {
            artwork(playing: t.isPlaying)
            VStack(alignment: .leading, spacing: 4) {
                Text(t.title).font(.system(size: 13, weight: .semibold)).lineLimit(1)
                Text(t.artist.isEmpty ? t.appName : "\(t.artist) · \(t.appName)")
                    .font(.system(size: 11)).foregroundStyle(.white.opacity(0.6)).lineLimit(1)
                if t.duration > 0 {
                    progress(t)
                } else if t.jsBlocked {
                    Text(t.source == .safari
                         ? "Safari: Develop ▸ Allow JavaScript from Apple Events"
                         : "Browser: enable JavaScript from Apple Events")
                        .font(.system(size: 9)).foregroundStyle(.white.opacity(0.48)).lineLimit(2)
                }
            }
            Spacer(minLength: 0)
            GlassGroup {
                HStack(spacing: 5) {
                    IconButton(symbol: "backward.fill") { model.mediaControl(.previous) }
                    IconButton(symbol: t.isPlaying ? "pause.fill" : "play.fill") { model.mediaControl(.playPause) }
                    IconButton(symbol: "forward.fill") { model.mediaControl(.next) }
                }
            }
        }
    }

    private func artwork(playing: Bool) -> some View {
        ZStack {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(LinearGradient(colors: [.pink, .purple, .blue.opacity(0.8)], startPoint: .topLeading, endPoint: .bottomTrailing))
            if let image = model.artwork {
                Image(nsImage: image).resizable().scaledToFill().transition(.opacity)
            } else {
                Image(systemName: "music.note").font(.system(size: 24)).foregroundStyle(.white)
            }
        }
        .frame(width: 66, height: 66)
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .scaleEffect(playing ? 1 : 0.92)
        .shadow(color: .black.opacity(0.35), radius: playing ? 8 : 3, y: 3)
        .animation(.spring(response: 0.45, dampingFraction: 0.65), value: playing)
        .animation(.easeOut(duration: 0.3), value: model.artwork)
    }

    private func progress(_ t: MediaTrack) -> some View {
        let pos = scrub.map { $0 * t.duration } ?? model.displayPosition
        let active = scrub != nil
        return VStack(spacing: 0) {
            GeometryReader { g in
                let w = max(1, g.size.width)
                let frac = CGFloat(t.duration > 0 ? min(1, pos / t.duration) : 0)
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.white.opacity(0.18)).frame(height: active ? 7 : 4)
                    Capsule().fill(Color.white.opacity(0.9)).frame(width: w * frac, height: active ? 7 : 4)
                }
                .frame(maxHeight: .infinity)
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { scrub = min(1, max(0, Double($0.location.x / w))) }
                        .onEnded { v in
                            let f = min(1, max(0, Double(v.location.x / w)))
                            model.seek(to: f * t.duration)
                            scrub = nil
                        }
                )
            }
            .frame(height: 14)
            .animation(active ? Animation?.none : Animation.linear(duration: 1), value: pos)
            .animation(.spring(response: 0.3, dampingFraction: 0.7), value: active)

            HStack {
                Text(clockString(pos))
                Spacer()
                Text("-" + clockString(max(0, t.duration - pos)))
            }
            .font(.system(size: 9, weight: .medium)).monospacedDigit()
            .foregroundStyle(.white.opacity(0.5))
        }
    }

    private var empty: some View {
        VStack(spacing: 7) {
            if model.mediaDenied {
                Label("Automation access is off", systemImage: "lock.shield")
                    .font(.system(size: 13, weight: .semibold))
                Text("System Settings ▸ Privacy & Security ▸ Automation ▸ NotchIsland")
                    .font(.system(size: 10)).foregroundStyle(.white.opacity(0.55)).multilineTextAlignment(.center)
            } else {
                if model.mediaDebug.isEmpty && model.permissionNote.isEmpty {
                    Image(systemName: "music.note.list").font(.system(size: 22)).foregroundStyle(.white.opacity(0.4))
                }
                Text("Nothing playing").font(.system(size: 13, weight: .semibold))
                Text("Play something in Music, Spotify, or YouTube (Safari / Chrome)")
                    .font(.system(size: 10)).foregroundStyle(.white.opacity(0.5))
            }
            if !model.permissionNote.isEmpty {
                Text("Access: " + model.permissionNote)
                    .font(.system(size: 9, weight: .medium)).foregroundStyle(.white.opacity(0.6)).lineLimit(1)
            }
            if !model.mediaDebug.isEmpty {
                Text(model.mediaDebug)
                    .font(.system(size: 9)).foregroundStyle(.white.opacity(0.4)).lineLimit(2).multilineTextAlignment(.center)
            }
            GlassGroup {
                HStack(spacing: 8) {
                    PillButton(title: "Refresh") { model.refreshMedia() }
                    PillButton(title: "Grant Access") { model.requestMediaPermission() }
                    PillButton(title: "Open Settings") {
                        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Automation") {
                            NSWorkspace.shared.open(url)
                        }
                    }
                }
            }
        }
        .frame(maxWidth: .infinity)
    }
}

// MARK: Timer

struct TimerPanel: View {
    @ObservedObject var model: IslandModel

    var body: some View {
        VStack(spacing: 8) {
            if model.timerActive {
                HStack(spacing: 12) {
                    ZStack {
                        Circle().stroke(Color.white.opacity(0.14), lineWidth: 5)
                        Circle()
                            .trim(from: 0, to: model.timerDuration > 0 ? model.timerRemaining / model.timerDuration : 0)
                            .stroke(Color.orange, style: StrokeStyle(lineWidth: 5, lineCap: .round))
                            .rotationEffect(.degrees(-90))
                    }
                    .frame(width: 44, height: 44)
                    .animation(.linear(duration: 0.5), value: model.timerRemaining)

                    VStack(alignment: .leading, spacing: 2) {
                        Text(clockString(model.timerRemaining))
                            .font(.system(size: 28, weight: .bold, design: .rounded)).monospacedDigit()
                        Text(model.timerRunning ? "Timer running" : "Paused")
                            .font(.system(size: 10)).foregroundStyle(.white.opacity(0.55))
                    }
                    Spacer(minLength: 0)
                    GlassGroup {
                        HStack(spacing: 6) {
                            IconButton(symbol: model.timerRunning ? "pause.fill" : "play.fill") {
                                model.timerRunning ? model.pauseTimer() : model.resumeTimer()
                            }
                            IconButton(symbol: "stop.fill", tint: .red) { model.stopTimer() }
                        }
                    }
                }
            } else {
                GlassGroup {
                    HStack(spacing: 8) {
                        ForEach([1, 5, 10, 15, 25], id: \.self) { m in
                            PillButton(title: "\(m)m") { model.startTimer(minutes: m) }
                        }
                    }
                }
                .frame(height: 44)
            }

            Divider().overlay(Color.white.opacity(0.1))

            HStack {
                VStack(alignment: .leading, spacing: 1) {
                    Text("STOPWATCH").font(.system(size: 9, weight: .bold)).foregroundStyle(.white.opacity(0.45))
                    Text(clockString(model.stopwatchElapsed))
                        .font(.system(size: 18, weight: .semibold, design: .rounded)).monospacedDigit()
                }
                Spacer()
                GlassGroup {
                    HStack(spacing: 6) {
                        IconButton(symbol: model.stopwatchRunning ? "pause.fill" : "play.fill") { model.toggleStopwatch() }
                        IconButton(symbol: "arrow.counterclockwise") { model.resetStopwatch() }
                    }
                }
            }
        }
    }
}

// MARK: Shelf

struct ShelfPanel: View {
    @ObservedObject var model: IslandModel
    @State private var targeted = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("SHELF").font(.system(size: 9, weight: .bold)).foregroundStyle(.white.opacity(0.45))
                Text(model.shelf.isEmpty ? "" : "\(model.shelf.count) item\(model.shelf.count == 1 ? "" : "s")")
                    .font(.system(size: 9)).foregroundStyle(.white.opacity(0.4))
                Spacer()
                if !model.shelf.isEmpty {
                    Button("Clear") { model.clearShelf() }
                        .buttonStyle(.plain).font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.6))
                }
            }
            ZStack {
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(style: StrokeStyle(lineWidth: 1.2, dash: [5, 4]))
                    .foregroundStyle(targeted ? Color.accentColor : Color.white.opacity(0.2))
                    .background(RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .fill(targeted ? Color.accentColor.opacity(0.12) : Color.clear))
                    .animation(.smooth(duration: 0.2), value: targeted)
                if model.shelf.isEmpty {
                    VStack(spacing: 4) {
                        Image(systemName: "square.and.arrow.down").font(.system(size: 18)).foregroundStyle(.white.opacity(0.45))
                        Text("Drop files here, drag them out when you need them")
                            .font(.system(size: 10)).foregroundStyle(.white.opacity(0.5))
                    }
                } else {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(model.shelf, id: \.self) { url in
                                ShelfTile(model: model, url: url)
                            }
                        }
                        .padding(8)
                    }
                }
            }
        }
        .onDrop(of: [UTType.fileURL], isTargeted: $targeted) { providers in
            model.handleDrop(providers)
        }
    }
}

struct ShelfTile: View {
    @ObservedObject var model: IslandModel
    let url: URL
    @State private var hovering = false

    var body: some View {
        VStack(spacing: 3) {
            Image(nsImage: NSWorkspace.shared.icon(forFile: url.path))
                .resizable().frame(width: 38, height: 38)
            Text(url.lastPathComponent)
                .font(.system(size: 9)).lineLimit(1).truncationMode(.middle)
                .frame(width: 62)
        }
        .padding(5)
        .background(Color.white.opacity(hovering ? 0.12 : 0.05), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .scaleEffect(hovering ? 1.05 : 1)
        .animation(.spring(response: 0.3, dampingFraction: 0.7), value: hovering)
        .overlay(alignment: .topTrailing) {
            if hovering {
                Button { model.removeFromShelf(url) } label: {
                    Image(systemName: "xmark.circle.fill").font(.system(size: 13))
                        .foregroundStyle(.white, Color.black.opacity(0.6))
                }
                .buttonStyle(.plain)
                .offset(x: 4, y: -4)
            }
        }
        .onHover { hovering = $0 }
        .onDrag { NSItemProvider(contentsOf: url) ?? NSItemProvider(object: url as NSURL) }
        .onTapGesture(count: 2) { NSWorkspace.shared.open(url) }
        .contextMenu {
            Button("Open") { NSWorkspace.shared.open(url) }
            Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
            Button("Remove from Shelf") { model.removeFromShelf(url) }
        }
        .help(url.path)
    }
}

// MARK: - AppKit: panel, pointer tracking, menu bar

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    let model: IslandModel
    private var panel: NSPanel!
    private var statusItem: NSStatusItem!
    private var monitors: [Any] = []
    private var collapseTask: Task<Void, Never>?
    private var expandTask: Task<Void, Never>?
    private var browserItem: NSMenuItem?
    private var screen: NSScreen?          // cached, refreshed when displays change
    private var transitioning = false      // window is hidden by a Space / full-screen swipe
    private var wasExpandedBeforeHide = false
    private var revealTask: Task<Void, Never>?

    private static let panelWidth: CGFloat = 540

    static func targetScreen() -> NSScreen? {
        NSScreen.screens.first { $0.safeAreaInsets.top > 0 } ?? NSScreen.main
    }

    static func notchSize(for screen: NSScreen?) -> CGSize {
        guard let screen else { return CGSize(width: 180, height: 28) }
        if screen.safeAreaInsets.top > 0,
           let left = screen.auxiliaryTopLeftArea,
           let right = screen.auxiliaryTopRightArea {
            return CGSize(width: max(150, screen.frame.width - left.width - right.width),
                          height: screen.safeAreaInsets.top)
        }
        return CGSize(width: 180, height: max(24, NSStatusBar.system.thickness))   // Macs without a notch
    }

    override init() {
        model = IslandModel(notch: AppDelegate.notchSize(for: AppDelegate.targetScreen()))
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        createPanel()
        createStatusItem()
        installMonitors()
        installSpaceObservers()
        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification,
                                               object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.repositionPanel() }
        }
        let ws = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.willSleepNotification, NSWorkspace.screensDidSleepNotification] {
            ws.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.model.suspendForSleep() }
            }
        }
        for name in [NSWorkspace.didWakeNotification, NSWorkspace.screensDidWakeNotification] {
            ws.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.model.resumeAfterWake() }
            }
        }
        model.onExpandedChange = { [weak self] expanded in
            self?.panel.ignoresMouseEvents = !expanded
        }
        model.start()
    }

    func applicationWillTerminate(_ notification: Notification) {
        removeMonitors()
    }

    // MARK: Panel

    private func createPanel() {
        // Extra room around the island so the bouncy overshoot is never clipped by the window.
        panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: Self.panelWidth, height: 280),
                        styleMask: [.borderless, .nonactivatingPanel],
                        backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.level = .statusBar
        panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.ignoresMouseEvents = true
        panel.acceptsMouseMovedEvents = true

        let container = NSView(frame: NSRect(x: 0, y: 0, width: Self.panelWidth, height: 280))
        let host = NSHostingView(rootView: IslandView(model: model))
        host.sizingOptions = []
        host.safeAreaRegions = []                // stops SwiftUI pushing content below the notch
        host.wantsLayer = true
        host.layer?.backgroundColor = NSColor.clear.cgColor   // no opaque backing while the window re-renders
        container.wantsLayer = true
        container.layer?.backgroundColor = NSColor.clear.cgColor
        host.frame = container.bounds
        host.autoresizingMask = [.width, .height]
        container.addSubview(host)
        panel.contentView = container

        repositionPanel()
        panel.orderFrontRegardless()
    }

    private func repositionPanel() {
        screen = Self.targetScreen()
        guard let screen else { return }
        model.notch = Self.notchSize(for: screen)
        let width = Self.panelWidth
        let height: CGFloat = min(320, model.notch.height + IslandModel.bodyHeight + 60)
        panel.setFrame(NSRect(x: screen.frame.midX - width / 2,
                              y: screen.frame.maxY - height,
                              width: width, height: height), display: false)   // no forced layout pass
        panel.orderFrontRegardless()
    }

    // MARK: Space / full-screen swipes

    private func installSpaceObservers() {
        // macOS hides the panel while you swipe between Spaces / full-screen apps.
        // We use that moment to reset the island silently, then bring it back with the hover animation.
        NotificationCenter.default.addObserver(forName: NSWindow.didChangeOcclusionStateNotification,
                                               object: panel, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.occlusionChanged() }
        }
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.activeSpaceDidChangeNotification,
                                                          object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.spaceChanged() }
        }
    }

    private func occlusionChanged() {
        if panel.occlusionState.contains(.visible) {
            reveal()
        } else {
            hideForTransition()
        }
    }

    private func spaceChanged() {
        // Fallback in case the occlusion notification didn't fire.
        if !transitioning { hideForTransition() }
        reveal()
    }

    private func hideForTransition() {
        guard !transitioning else { return }
        transitioning = true
        wasExpandedBeforeHide = model.isExpanded
        revealTask?.cancel()
        expandTask?.cancel(); expandTask = nil
        collapseTask?.cancel(); collapseTask = nil
        panel.alphaValue = 0                 // nothing can flash while the window is rebuilt
        model.collapseInstantly()            // glass layer is removed while invisible
    }

    private func reveal() {
        guard transitioning else { return }
        revealTask?.cancel()
        revealTask = Task { [weak self] in
            // Let the new Space settle and the window re-render before showing anything.
            try? await Task.sleep(for: .milliseconds(160))
            guard let self, !Task.isCancelled else { return }
            self.repositionPanel()
            NSAnimationContext.beginGrouping()
            NSAnimationContext.current.duration = 0.22
            NSAnimationContext.current.timingFunction = CAMediaTimingFunction(name: .easeOut)
            self.panel.animator().alphaValue = 1
            NSAnimationContext.endGrouping()
            self.transitioning = false

            // If you're still hovering the notch, open it again with the normal bouncy animation.
            let shouldReopen = self.wasExpandedBeforeHide
            self.wasExpandedBeforeHide = false
            guard shouldReopen else { return }
            try? await Task.sleep(for: .milliseconds(120))
            guard !Task.isCancelled, let s = self.screen ?? Self.targetScreen(),
                  self.hoverRect(on: s, dragging: false).contains(NSEvent.mouseLocation) else { return }
            self.model.expandFromHover()
        }
    }

    // MARK: Pointer tracking

    private func installMonitors() {
        // Handlers are delivered on the main thread, so we evaluate synchronously (no Task per mouse move).
        if let m = NSEvent.addGlobalMonitorForEvents(matching: .mouseMoved, handler: { [weak self] _ in
            MainActor.assumeIsolated { self?.evaluatePointer(dragging: false) }
        }) { monitors.append(m) }

        if let m = NSEvent.addGlobalMonitorForEvents(matching: .leftMouseDragged, handler: { [weak self] _ in
            MainActor.assumeIsolated { self?.evaluatePointer(dragging: true) }
        }) { monitors.append(m) }

        if let m = NSEvent.addLocalMonitorForEvents(matching: .mouseMoved, handler: { [weak self] event in
            MainActor.assumeIsolated { self?.evaluatePointer(dragging: false) }
            return event
        }) { monitors.append(m) }
    }

    private func hoverRect(on screen: NSScreen, dragging: Bool) -> CGRect {
        let size = model.size
        let pad: CGFloat = model.isExpanded ? 18 : (dragging ? 44 : 8)
        return CGRect(x: screen.frame.midX - size.width / 2 - pad,
                      y: screen.frame.maxY - size.height - pad,
                      width: size.width + 2 * pad,
                      height: size.height + pad + 4)
    }

    private func dragHasFiles() -> Bool {
        NSPasteboard(name: .drag).types?.contains(.fileURL) ?? false
    }

    private func evaluatePointer(dragging: Bool) {
        guard !transitioning, let screen = screen ?? Self.targetScreen() else { return }
        let mouse = NSEvent.mouseLocation

        // Cheap early-out: far from the top of the screen and nothing pending.
        if !model.isExpanded, expandTask == nil, mouse.y < screen.frame.maxY - 120 { return }

        let inside = hoverRect(on: screen, dragging: dragging).contains(mouse)

        if inside {
            collapseTask?.cancel(); collapseTask = nil
            guard !model.isExpanded else { return }
            if dragging {
                guard dragHasFiles() else { return }
                model.tab = .shelf
                model.isExpanded = true
            } else if expandTask == nil {
                // Short intent delay so cursors passing by don't pop the island open.
                expandTask = Task { [weak self] in
                    try? await Task.sleep(for: .milliseconds(80))
                    guard let self, !Task.isCancelled else { return }
                    self.expandTask = nil
                    if let s = self.screen ?? Self.targetScreen(),
                       self.hoverRect(on: s, dragging: false).contains(NSEvent.mouseLocation) {
                        self.model.expandFromHover()
                    }
                }
            }
        } else {
            expandTask?.cancel(); expandTask = nil
            if model.isExpanded { scheduleCollapse() }
        }
    }

    private func scheduleCollapse() {
        guard collapseTask == nil else { return }
        collapseTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(280))
            guard let self, !Task.isCancelled else { return }
            self.collapseTask = nil
            if let s = self.screen ?? Self.targetScreen(),
               !self.hoverRect(on: s, dragging: false).contains(NSEvent.mouseLocation) {
                self.model.isExpanded = false
            }
        }
    }

    // MARK: Menu bar

    private func createStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        statusItem.button?.image = NSImage(systemSymbolName: "capsule.fill", accessibilityDescription: "Notch Island")

        let menu = NSMenu()
        func add(_ title: String, _ action: Selector, key: String = "") -> NSMenuItem {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
            item.target = self
            menu.addItem(item)
            return item
        }

        _ = add("Show Island", #selector(showIsland))
        _ = add("Start 5-Minute Timer", #selector(startQuickTimer))
        _ = add("Refresh Media", #selector(refreshMedia))
        menu.addItem(.separator())

        let browser = add("Detect YouTube in Safari / Chrome", #selector(toggleBrowserMedia(_:)))
        browser.state = (UserDefaults.standard.object(forKey: "browserMedia") as? Bool ?? true) ? .on : .off
        browserItem = browser

        _ = add("Open Automation Settings…", #selector(openAutomationSettings))
        let login = add("Launch at Login", #selector(toggleLogin(_:)))
        login.state = SMAppService.mainApp.status == .enabled ? .on : .off

        menu.addItem(.separator())
        _ = add("Quit Notch Island", #selector(quitApp), key: "q")
        menu.delegate = self
        statusItem.menu = menu
    }

    func menuWillOpen(_ menu: NSMenu) {
        model.menuOpen = true
        expandTask?.cancel(); expandTask = nil
        collapseTask?.cancel(); collapseTask = nil
        removeMonitors()                     // zero pointer-tracking cost while the menu is up
        model.suspendForSleep()              // stop polling / ticker / stats so the main thread is free for the menu
    }

    func menuDidClose(_ menu: NSMenu) {
        model.menuOpen = false
        installMonitors()
        model.resumeAfterWake()
    }

    private func removeMonitors() {
        monitors.forEach { NSEvent.removeMonitor($0) }
        monitors.removeAll()
    }

    @objc private func showIsland() {
        model.tab = .home
        model.isExpanded = true
    }

    @objc private func startQuickTimer() {
        model.startTimer(minutes: 5)
        model.tab = .timer
        model.isExpanded = true
    }

    @objc private func refreshMedia() { model.refreshMedia() }

    @objc private func toggleBrowserMedia(_ sender: NSMenuItem) {
        let enabled = !(UserDefaults.standard.object(forKey: "browserMedia") as? Bool ?? true)
        UserDefaults.standard.set(enabled, forKey: "browserMedia")
        sender.state = enabled ? .on : .off
        model.refreshMedia()
    }

    @objc private func openAutomationSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Automation") {
            NSWorkspace.shared.open(url)
        }
    }

    @objc private func toggleLogin(_ sender: NSMenuItem) {
        let service = SMAppService.mainApp
        do {
            if service.status == .enabled { try service.unregister() } else { try service.register() }
        } catch { NSSound.beep() }
        sender.state = service.status == .enabled ? .on : .off
    }

    @objc private func quitApp() { NSApp.terminate(nil) }
}

// MARK: - Entry point

@main
struct NotchIslandApp {
    @MainActor
    static func main() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        app.run()
    }
}
