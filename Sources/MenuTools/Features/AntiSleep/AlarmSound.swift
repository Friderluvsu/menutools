import AVFoundation
import AppKit
import AudioToolbox
import CoreAudio

/// What the Wake-me-when-done alarm plays (Settings → General → Alarm): a system sound repeated
/// every `AfterDoneManager.alarmInterval`, or a music file looped. "Louder" raises the Mac's output
/// volume every `AlarmPlayer.rampStep` while it rings and puts it back afterwards.
@MainActor
final class AlarmSoundSettings: ObservableObject {
    static let shared = AlarmSoundSettings()

    static let systemSounds = [
        "Glass", "Basso", "Blow", "Bottle", "Frog", "Funk", "Hero", "Morse", "Ping", "Pop", "Purr", "Sosumi",
        "Submarine", "Tink",
    ]
    static let defaultSound = "Glass"
    /// `sound` value for the chosen music file.
    static let fileChoice = "file"

    /// A system sound name, or `fileChoice`.
    @Published var sound: String {
        didSet { UserDefaults.standard.set(sound, forKey: "AlarmSound") }
    }
    /// Our copy of the chosen file in Application Support (the original may sit in Downloads or
    /// Desktop, which macOS lets us read only right after the user picked it).
    @Published private(set) var filePath: String? {
        didSet { UserDefaults.standard.set(filePath, forKey: "AlarmSoundFile") }
    }
    /// The original file's name, for the picker.
    @Published private(set) var fileName: String? {
        didSet { UserDefaults.standard.set(fileName, forKey: "AlarmSoundFileName") }
    }
    @Published var louder: Bool {
        didSet { UserDefaults.standard.set(louder, forKey: "AlarmLouder") }
    }
    /// A preview is playing (Settings' play button).
    @Published private(set) var previewing = false

    private var previewPlayer: AVAudioPlayer?
    private var previewEnd: DispatchWorkItem?
    nonisolated static let previewLimit: TimeInterval = 10

    private init() {
        let defaults = UserDefaults.standard
        sound = defaults.string(forKey: "AlarmSound") ?? Self.defaultSound
        louder = defaults.object(forKey: "AlarmLouder") as? Bool ?? true
        let saved = defaults.string(forKey: "AlarmSoundFile")
        // A path outside our folder is a pick from the first build, which played it in place.
        if let saved, saved.hasPrefix(Self.folder.path) {
            filePath = saved
            fileName = defaults.string(forKey: "AlarmSoundFileName")
        } else {
            filePath = nil
            fileName = nil
            if sound == Self.fileChoice { sound = Self.defaultSound }
        }
    }

    private static var folder: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("MenuTools", isDirectory: true)
    }

    /// Copies a picked file into Application Support and makes it the alarm. The copy is taken at
    /// once, while the open panel's access grant is fresh. A file AVAudioPlayer cannot open (an MP4
    /// or WebM saved as ".mp3", fragmented MP4 from downloaders) is converted with `ffmpeg` to AAC
    /// in an .m4a: a remux first, a re-encode if that is not enough. Nil on success, else a short
    /// reason (the error code is logged, never the path).
    func useFile(_ url: URL, ffmpeg: String?) async -> String? {
        let fm = FileManager.default
        let ext = url.pathExtension.isEmpty ? "audio" : url.pathExtension.lowercased()
        let staging = Self.folder.appendingPathComponent("alarm-sound-new.\(ext)")
        do {
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            try fm.createDirectory(at: Self.folder, withIntermediateDirectories: true)
            if fm.fileExists(atPath: staging.path) { try fm.removeItem(at: staging) }
            try fm.copyItem(at: url, to: staging)
        } catch {
            let ns = error as NSError
            NSLog("MenuTools alarm sound: copy failed %@ %ld", ns.domain, ns.code)
            let denied =
                (ns.domain == NSCocoaErrorDomain && ns.code == NSFileReadNoPermissionError)
                || (ns.underlyingErrors.first as NSError?).map { $0.domain == NSPOSIXErrorDomain && $0.code == 1 }
                    ?? false
            return denied ? "No access · move file" : "Can't read file"
        }
        defer { try? fm.removeItem(at: staging) }

        var playable = staging
        var converted: URL?
        if (try? AVAudioPlayer(contentsOf: staging)) == nil {
            guard let ffmpeg else { return "Not an audio file" }
            let out = Self.folder.appendingPathComponent("alarm-sound-new.m4a")
            let ok = await Task.detached(priority: .userInitiated) {
                Self.ffmpeg(ffmpeg, staging, out, ["-c:a", "copy"]) && (try? AVAudioPlayer(contentsOf: out)) != nil
                    || Self.ffmpeg(ffmpeg, staging, out, ["-c:a", "aac", "-b:a", "192k"])
                        && (try? AVAudioPlayer(contentsOf: out)) != nil
            }.value
            guard ok else {
                try? fm.removeItem(at: out)
                NSLog("MenuTools alarm sound: decode and ffmpeg conversion failed")
                return "Not an audio file"
            }
            playable = out
            converted = out
        }
        defer { if let converted { try? fm.removeItem(at: converted) } }

        let target = Self.folder.appendingPathComponent("alarm-sound.\(playable.pathExtension)")
        do {
            if let filePath, fm.fileExists(atPath: filePath) { try fm.removeItem(atPath: filePath) }
            if fm.fileExists(atPath: target.path) { try fm.removeItem(at: target) }
            try fm.moveItem(at: playable, to: target)
        } catch {
            return "Can't save file"
        }
        filePath = target.path
        fileName = url.deletingPathExtension().lastPathComponent
        sound = Self.fileChoice
        return nil
    }

    /// `ffmpeg -i input -vn <codec> -f ipod output`: audio only, into an .m4a. True on exit 0.
    nonisolated private static func ffmpeg(_ path: String, _ input: URL, _ output: URL, _ codec: [String]) -> Bool {
        try? FileManager.default.removeItem(at: output)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = ["-v", "error", "-nostdin", "-y", "-i", input.path, "-vn"] + codec + ["-f", "ipod", output.path]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return false }
        process.waitUntilExit()
        return process.terminationStatus == 0
    }

    /// Plays the current choice once (a music file: its first `previewLimit` seconds). Again stops it.
    func togglePreview() {
        if previewing {
            stopPreview()
            return
        }
        let url =
            fileURL
            ?? URL(fileURLWithPath: "/System/Library/Sounds/\(systemSound).aiff")
        guard let player = try? AVAudioPlayer(contentsOf: url) else { return }
        player.play()
        previewPlayer = player
        previewing = true
        let end = DispatchWorkItem { [weak self] in MainActor.assumeIsolated { self?.stopPreview() } }
        previewEnd = end
        DispatchQueue.main.asyncAfter(deadline: .now() + min(player.duration, Self.previewLimit), execute: end)
    }

    func stopPreview() {
        previewEnd?.cancel()
        previewEnd = nil
        previewPlayer?.stop()
        previewPlayer = nil
        if previewing { previewing = false }
    }

    /// The music file, when it is the choice and still exists.
    var fileURL: URL? {
        guard sound == Self.fileChoice, let filePath, FileManager.default.fileExists(atPath: filePath) else {
            return nil
        }
        return URL(fileURLWithPath: filePath)
    }

    /// The system sound to repeat: the chosen one, or Glass when the file is the choice (used if it
    /// is gone or cannot be decoded).
    var systemSound: String { sound == Self.fileChoice ? Self.defaultSound : sound }

}

/// Plays the alarm and ramps the volume. `start` once, `tick` on every alarm tick, `stop` always
/// (it restores the volume it changed).
@MainActor
final class AlarmPlayer {
    nonisolated static let rampStep: TimeInterval = 5
    nonisolated static let rampIncrement: Float32 = 0.1
    /// A muted or near-silent Mac starts here.
    nonisolated static let rampFloor: Float32 = 0.2

    private var player: AVAudioPlayer?
    private var saved: SystemVolume.State?
    private var rampStart: Float32 = 0
    private var level: Float32?

    func start() {
        let settings = AlarmSoundSettings.shared
        if settings.louder, let state = SystemVolume.read() {
            saved = state
            rampStart = max(state.muted == true ? 0 : state.volume, Self.rampFloor)
            level = rampStart
            SystemVolume.set(state.device, volume: rampStart, muted: false)
        }
        if let url = settings.fileURL, let player = try? AVAudioPlayer(contentsOf: url) {
            player.numberOfLoops = -1
            player.volume = 0
            player.prepareToPlay()
            player.play()
            player.setVolume(1, fadeDuration: 3)
            self.player = player
        }
    }

    func tick(elapsed: TimeInterval) {
        if player == nil {
            NSSound(named: NSSound.Name(AlarmSoundSettings.shared.systemSound))?.play()
        }
        if let saved, let level {
            let next = min(1, rampStart + Self.rampIncrement * Float32(Int(elapsed / Self.rampStep)))
            if next != level {
                self.level = next
                SystemVolume.set(saved.device, volume: next)
            }
        }
    }

    func stop() {
        player?.stop()
        player = nil
        if let saved { SystemVolume.set(saved.device, volume: saved.volume, muted: saved.muted) }
        saved = nil
        level = nil
    }
}

/// The default output device's volume and mute, through CoreAudio. Devices without a main volume
/// (some HDMI and USB outputs) are left alone.
enum SystemVolume {
    struct State {
        var device: AudioDeviceID
        var volume: Float32
        var muted: Bool?
    }

    static func read() -> State? {
        guard let device = defaultOutput() else { return nil }
        var address = outputAddress(kAudioHardwareServiceDeviceProperty_VirtualMainVolume)
        var volume: Float32 = 0
        var size = UInt32(MemoryLayout<Float32>.size)
        guard AudioObjectHasProperty(device, &address),
            AudioObjectGetPropertyData(device, &address, 0, nil, &size, &volume) == noErr
        else { return nil }
        var muteAddress = outputAddress(kAudioDevicePropertyMute)
        var mute: UInt32 = 0
        size = UInt32(MemoryLayout<UInt32>.size)
        let muted: Bool? =
            AudioObjectHasProperty(device, &muteAddress)
                && AudioObjectGetPropertyData(device, &muteAddress, 0, nil, &size, &mute) == noErr
            ? mute != 0 : nil
        return State(device: device, volume: volume, muted: muted)
    }

    static func set(_ device: AudioDeviceID, volume: Float32? = nil, muted: Bool? = nil) {
        if let muted {
            var address = outputAddress(kAudioDevicePropertyMute)
            var value: UInt32 = muted ? 1 : 0
            if AudioObjectHasProperty(device, &address) {
                AudioObjectSetPropertyData(device, &address, 0, nil, UInt32(MemoryLayout<UInt32>.size), &value)
            }
        }
        if let volume {
            var address = outputAddress(kAudioHardwareServiceDeviceProperty_VirtualMainVolume)
            var value = min(max(volume, 0), 1)
            if AudioObjectHasProperty(device, &address) {
                AudioObjectSetPropertyData(device, &address, 0, nil, UInt32(MemoryLayout<Float32>.size), &value)
            }
        }
    }

    private static func defaultOutput() -> AudioDeviceID? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice, mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var device = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        guard
            AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &device)
                == noErr, device != 0
        else { return nil }
        return device
    }

    private static func outputAddress(_ selector: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(
            mSelector: selector, mScope: kAudioDevicePropertyScopeOutput, mElement: kAudioObjectPropertyElementMain)
    }
}
