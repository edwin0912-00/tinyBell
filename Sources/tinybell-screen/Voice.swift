#if canImport(AppKit)
import AppKit
import AVFoundation

// Sound that comes OUT of the Mac for the child: spoken text and the parent's
// voice notes. Both are plain playback through the speakers. Neither file
// opens an input device, and no audio is ever recorded or kept here.

/// Speaks the parent's text aloud (the phone's "say"). It uses an installed
/// Ukrainian voice when there is one, otherwise the system voice.
final class Speaker {
    static let maxCharacters = 400
    /// Most sentences waiting in one run of speech. A run ends when the synthesizer is idle.
    static let maxQueued = 4

    private let synthesizer = AVSpeechSynthesizer()
    private var queued = 0

    func say(_ text: String) {
        let clean = String(text.trimmingCharacters(in: .whitespacesAndNewlines).prefix(Speaker.maxCharacters))
        guard !clean.isEmpty else { return }
        // An idle synthesizer starts a new run, so "say" can never jam for good.
        if !synthesizer.isSpeaking { queued = 0 }
        guard queued < Speaker.maxQueued else {
            log("say: \(queued) already waiting, dropped")
            return
        }
        let utterance = AVSpeechUtterance(string: clean)
        let voice = Speaker.ukrainianVoice()
        utterance.voice = voice   // nil keeps the system voice
        utterance.volume = 1
        log("say: \(clean.count) characters, voice \(voice?.identifier ?? "system default")")
        queued += 1
        synthesizer.speak(utterance)
    }

    /// The best installed Ukrainian voice (enhanced beats default), or nil.
    static func ukrainianVoice() -> AVSpeechSynthesisVoice? {
        AVSpeechSynthesisVoice.speechVoices()
            .filter { $0.language.lowercased().hasPrefix("uk") }
            .max { $0.quality.rawValue < $1.quality.rawValue }
    }
}

/// Plays a voice note the parent recorded on the phone. The daemon saves the
/// upload as `<id>.m4a` under the tinybell home and queues the event; the note
/// plays once, at the volume the Mac has now.
final class VoiceNotes: NSObject, AVAudioPlayerDelegate {
    static let directory = "/Library/Application Support/tinybell/voice"

    private var playing: [AVAudioPlayer] = []

    /// An id is a plain token (the daemon uses a counter). Anything that could
    /// walk out of the folder is refused.
    static func isValid(id: String) -> Bool {
        !id.isEmpty && id.utf8.count <= 64 && id.utf8.allSatisfy {
            ($0 >= 48 && $0 <= 57) || ($0 >= 65 && $0 <= 90) || ($0 >= 97 && $0 <= 122) || $0 == 45 || $0 == 95
        }
    }

    func play(id: String) {
        guard VoiceNotes.isValid(id: id) else {
            log("voice: refused id with odd characters")
            return
        }
        let url = URL(fileURLWithPath: VoiceNotes.directory).appendingPathComponent("\(id).m4a")
        guard FileManager.default.fileExists(atPath: url.path) else {
            log("voice \(id): file is not there (the daemon removes notes after 10 minutes)")
            return
        }
        do {
            let player = try AVAudioPlayer(contentsOf: url)
            player.delegate = self
            player.prepareToPlay()
            guard player.play() else {
                log("voice \(id): the player did not start")
                return
            }
            playing.append(player)   // keep it alive until it ends
            log("voice \(id): playing \(String(format: "%.1f", player.duration)) s")
        } catch {
            log("voice \(id): cannot open (\((error as NSError).domain) \((error as NSError).code))")
        }
    }

    func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        playing.removeAll { $0 === player }
    }

    func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer, error: Error?) {
        playing.removeAll { $0 === player }
    }
}
#endif
