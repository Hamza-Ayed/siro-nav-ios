import Foundation
import AVFoundation

public struct VoicePrompt: Codable, Sendable {
    public let file: String
    public let text: String?
    public let category: String?
    public let priority: Int?
}

public struct VoiceManifest: Codable, Sendable {
    public let prompts: [String: VoicePrompt]
}

/// id -> clip map from `audio/<gender>/manifest.json` in the package bundle. The female pack falls
/// back to the male one for clips it lacks. Same packs as siro_nav for Flutter (247 clips each).
public final class NavVoiceCatalog: @unchecked Sendable {
    /// Male pack, kept for callers of 0.1.
    public static let shared = NavVoiceCatalog(gender: .male)

    public let gender: NavVoiceGender
    private let primary: [String: VoicePrompt]
    private let fallback: [String: VoicePrompt]

    public init(gender: NavVoiceGender = .female) {
        self.gender = gender
        primary = NavVoiceCatalog.load(gender)
        fallback = gender == .female ? NavVoiceCatalog.load(.male) : [:]
    }

    private static func load(_ g: NavVoiceGender) -> [String: VoicePrompt] {
        guard let url = Bundle.module.url(forResource: "manifest", withExtension: "json", subdirectory: "audio/\(g.rawValue)"),
              let data = try? Data(contentsOf: url),
              let manifest = try? JSONDecoder().decode(VoiceManifest.self, from: data) else { return [:] }
        return manifest.prompts
    }

    public func getPrompt(_ id: String) -> VoicePrompt? { primary[id] ?? fallback[id] }
    public func hasPrompt(_ id: String) -> Bool { getPrompt(id) != nil }
    public var count: Int { primary.count }

    /// File URL of the clip, or nil when neither pack has it.
    public func url(for id: String) -> URL? {
        if let p = primary[id] { return fileURL(p.file, gender) }
        if let p = fallback[id] { return fileURL(p.file, .male) }
        return nil
    }

    private func fileURL(_ file: String, _ g: NavVoiceGender) -> URL? {
        let name = (file as NSString).deletingPathExtension
        let ext = (file as NSString).pathExtension
        return Bundle.module.url(forResource: name, withExtension: ext.isEmpty ? "mp3" : ext, subdirectory: "audio/\(g.rawValue)")
    }
}

/// Speaks navigation events with the recorded Arabic clips.
///
/// Instructions use the same clip choice as siro_nav for Flutter (distance bins, tunnels and
/// bridges, roundabout exits, "ثم ..." chains). A more urgent announcement (lower priority number)
/// cuts a less urgent one; a less urgent one is dropped while a more urgent one plays.
///
/// Before 2026-12-04 several ids had no clip (start_route, slow_down, fixed_radar_warning,
/// arrived_destination, rerouting_notice), so cameras, overspeed, rerouting and arrival were silent,
/// and the packaged clips were flattened so only one voice could ship.
public final class NavVoiceEngine: NSObject, AVAudioPlayerDelegate, @unchecked Sendable {
    public var isMuted: Bool = false {
        didSet { if isMuted { stop() } }
    }
    public private(set) var catalog: NavVoiceCatalog

    private var player: AVAudioPlayer?
    private var queue: [URL] = []
    private var playingPriority = Int.max

    public init(gender: NavVoiceGender = .female) {
        catalog = NavVoiceCatalog(gender: gender)
        super.init()
    }

    public func setGender(_ gender: NavVoiceGender) {
        catalog = NavVoiceCatalog(gender: gender)
    }

    /// Clip ids for an instruction, lead clip first. Empty when nothing should be said.
    public func clips(for i: NavInstructionEvent) -> [String] {
        guard let lead = SiroNavVoiceClips.resolveClipId(
            maneuverSign: i.maneuverType, distanceMeters: i.distanceMeters, priority: i.priority,
            exitNumber: i.exitNumber, envNext: i.envNext, envVariant: i.envVariant) else { return [] }
        var ids = [lead]
        if let f = i.followUpManeuverType,
           let chain = SiroNavVoiceClips.chainClipId(
            maneuverSign: f, exitNumber: i.followUpExitNumber, envNext: i.followUpEnvNext,
            envVariant: i.followUpEnvVariant, hasClip: { self.catalog.hasPrompt($0) }) {
            ids.append(chain)
        }
        return ids
    }

    /// Clip ids and priority for any event, or nil when it is not spoken.
    public func clips(for event: NavEvent) -> (ids: [String], priority: Int)? {
        switch event {
        case .instruction(let i):
            let ids = clips(for: i)
            return ids.isEmpty ? nil : (ids, i.priority)
        case .cameraWarning(let cam, _):
            let limit = Int(cam.speedLimitKmh)
            let id = limit > 0 && catalog.hasPrompt("camera_speed_\(limit)") ? "camera_speed_\(limit)" : "camera_ahead"
            return ([id], 1)
        case .speedLimitExceeded: return (["speed_warning"], 1)
        case .rerouteTriggered: return (["rerouting"], 3)
        case .rerouteSuccess: return (["route_updated"], 3)
        case .arrival: return (["arrived_successfully"], 0)
        default: return nil
        }
    }

    public func handle(_ event: NavEvent) {
        guard let c = clips(for: event) else { return }
        play(c.ids, priority: c.priority)
    }

    /// Kept for callers of 0.1.
    public func handleInstruction(maneuverType: Int, distanceMeters: Double, priority: Int = 2, exitNumber: Int? = nil) {
        handle(.instruction(NavInstructionEvent(stepIndex: -1, instruction: "", maneuverType: maneuverType,
                                                exitNumber: exitNumber, distanceMeters: distanceMeters, priority: priority)))
    }

    /// Clip for a maneuver at a distance (0.1 API).
    public func resolvePromptId(maneuverType: Int, distanceMeters: Double, priority: Int = 2, exitNumber: Int? = nil) -> String? {
        SiroNavVoiceClips.resolveClipId(maneuverSign: maneuverType, distanceMeters: distanceMeters,
                                        priority: priority, exitNumber: exitNumber)
    }

    public func playPrompt(id: String) { play([id], priority: 2) }

    public func play(_ ids: [String], priority: Int) {
        guard !isMuted else { return }
        let urls = ids.compactMap { catalog.url(for: $0) }
        guard !urls.isEmpty else { return }
        if player?.isPlaying == true && priority > playingPriority { return }
        player?.stop()
        player = nil
        queue = urls
        playingPriority = priority
        #if os(iOS)
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .voicePrompt, options: [.duckOthers, .interruptSpokenAudioAndMixWithOthers])
        try? AVAudioSession.sharedInstance().setActive(true)
        #endif
        playNext()
    }

    private func playNext() {
        guard !queue.isEmpty else {
            playingPriority = Int.max
            #if os(iOS)
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
            #endif
            return
        }
        let url = queue.removeFirst()
        guard let p = try? AVAudioPlayer(contentsOf: url) else { return playNext() }
        p.delegate = self
        player = p
        p.play()
    }

    public func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        guard player === self.player else { return }
        playNext()
    }

    public func stop() {
        queue = []
        playingPriority = Int.max
        player?.stop()
        player = nil
    }
}
