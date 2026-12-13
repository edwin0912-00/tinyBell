#if canImport(CoreAudio)
import Foundation
import CoreAudio
import AudioToolbox
import TinyBellCore
#if canImport(AppKit)
import AppKit
#endif

/// System audio and media control for the child Mac. Volume and mute go
/// through CoreAudio on the default output device. Pause goes through the
/// private MediaRemote framework (loaded at run time). A ring plays an alert
/// file at full volume even when the Mac is muted, then restores the state.
///
/// The ring sound is a swappable file, so themed clips drop in without code
/// changes. No audio is ever recorded; this only plays and sets levels.
enum Media {

    // MARK: Volume

    static func setVolume(_ level: Double) {
        guard let device = defaultOutputDevice() else { return }
        let value = Float(clampUnit(level))
        // A ring is holding full volume: the new level applies when it ends,
        // instead of being undone by the restore.
        if let held = saved, held.device == device {
            saved = Saved(device: device, volume: value, mute: held.mute)
            return
        }
        setVolumeScalar(value, on: device)
    }

    static func setMuted(_ muted: Bool) {
        guard let device = defaultOutputDevice() else { return }
        if let held = saved, held.device == device {
            saved = Saved(device: device, volume: held.volume, mute: muted ? 1 : 0)
            return
        }
        setMute(muted ? 1 : 0, on: device)
    }

    // MARK: Pause

    /// Pause whatever is playing (Music, browser video, etc.) via MediaRemote.
    static func pause() {
        typealias SendFn = @convention(c) (UInt32, CFDictionary?) -> Bool
        let path = "/System/Library/PrivateFrameworks/MediaRemote.framework/MediaRemote"
        guard let handle = dlopen(path, RTLD_NOW) else { return }
        defer { dlclose(handle) }
        guard let sym = dlsym(handle, "MRMediaRemoteSendCommand") else { return }
        let send = unsafeBitCast(sym, to: SendFn.self)
        _ = send(kMRPause, nil)   // MRMediaRemoteCommandPause
    }
    private static let kMRPause: UInt32 = 1

    // MARK: Ring

    // The levels the Mac had before the first ring of a run of rings. A second
    // ring inside the window must not save the already-raised level as "prior",
    // or the Mac would be left at full volume.
    private struct Saved {
        let device: AudioObjectID
        let volume: Float?
        let mute: UInt32?
    }
    private static var saved: Saved?
    private static var restoreWork: DispatchWorkItem?
    #if canImport(AppKit)
    private static var playing: NSSound?
    #endif

    /// Play an alert at full volume even when muted, then restore the prior
    /// volume and mute. `soundURL` is the themed clip (the phone's ring sound
    /// picker); nil falls back to the system alert sound. Full volume is held
    /// for the whole clip (3 s at least, 20 s at most).
    static func ring(soundURL: URL?) {
        guard let device = defaultOutputDevice() else { playSound(soundURL); return }
        if let old = saved, old.device != device { restore() }   // output changed: put the old one back first
        if saved == nil {
            saved = Saved(device: device, volume: volumeScalar(of: device), mute: muteState(of: device))
        }
        setMute(0, on: device)
        setVolumeScalar(1.0, on: device)
        let length = playSound(soundURL)
        restoreWork?.cancel()
        let work = DispatchWorkItem { restore() }
        restoreWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + min(20, max(3, length + 0.5)), execute: work)
    }

    private static func restore() {
        restoreWork?.cancel()
        restoreWork = nil
        guard let s = saved else { return }
        saved = nil
        if let v = s.volume { setVolumeScalar(v, on: s.device) }
        if let m = s.mute { setMute(m, on: s.device) }
    }

    /// Starts the clip and returns its length in seconds (0 if unknown).
    @discardableResult
    private static func playSound(_ url: URL?) -> TimeInterval {
        #if canImport(AppKit)
        let sound = url.flatMap { NSSound(contentsOf: $0, byReference: true) } ?? NSSound(named: "Funk")
        playing?.stop()
        playing = sound   // an NSSound stops when it is released: keep it until the next ring
        sound?.play()
        return sound?.duration ?? 0
        #else
        return 0
        #endif
    }

    // MARK: CoreAudio plumbing

    private static func defaultOutputDevice() -> AudioObjectID? {
        var id = AudioObjectID(0)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &id)
        return status == noErr ? id : nil
    }

    // Built-in speakers often have no master (element 0) volume, only the
    // left and right channels (1, 2). Use master when present, else channels.
    private static func elements(_ selector: AudioObjectPropertySelector, on device: AudioObjectID) -> [AudioObjectPropertyElement] {
        let found = [kAudioObjectPropertyElementMain, 1, 2].filter { el in
            var addr = address(selector, el)
            var settable: DarwinBoolean = false
            return AudioObjectHasProperty(device, &addr)
                && AudioObjectIsPropertySettable(device, &addr, &settable) == noErr && settable.boolValue
        }
        return found.contains(kAudioObjectPropertyElementMain) ? [kAudioObjectPropertyElementMain] : found
    }

    private static func address(_ selector: AudioObjectPropertySelector, _ element: AudioObjectPropertyElement) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioDevicePropertyScopeOutput, mElement: element)
    }

    private static func set<T>(_ selector: AudioObjectPropertySelector, _ value: T, on device: AudioObjectID) {
        for el in elements(selector, on: device) {
            var v = value
            var addr = address(selector, el)
            _ = AudioObjectSetPropertyData(device, &addr, 0, nil, UInt32(MemoryLayout<T>.size), &v)
        }
    }

    private static func get<T>(_ selector: AudioObjectPropertySelector, _ zero: T, of device: AudioObjectID) -> T? {
        guard let el = elements(selector, on: device).first else { return nil }
        var v = zero
        var addr = address(selector, el)
        var size = UInt32(MemoryLayout<T>.size)
        return AudioObjectGetPropertyData(device, &addr, 0, nil, &size, &v) == noErr ? v : nil
    }

    private static func setVolumeScalar(_ value: Float, on device: AudioObjectID) {
        set(kAudioDevicePropertyVolumeScalar, value, on: device)
    }

    private static func volumeScalar(of device: AudioObjectID) -> Float? {
        get(kAudioDevicePropertyVolumeScalar, Float(0), of: device)
    }

    private static func setMute(_ value: UInt32, on device: AudioObjectID) {
        set(kAudioDevicePropertyMute, value, on: device)
    }

    private static func muteState(of device: AudioObjectID) -> UInt32? {
        get(kAudioDevicePropertyMute, UInt32(0), of: device)
    }
}
#endif
