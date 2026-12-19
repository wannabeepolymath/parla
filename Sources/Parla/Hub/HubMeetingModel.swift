import Foundation
import ParlaCore

/// Cached presentation only. Body never opens storage, authorization, devices or models.
struct HubMeetingModel {
    var state = MeetingSessionOwner.State.idle
    var metadata: MeetingSessionStore.Metadata?
    var captureAvailable = false, busy = false, captureOwned = false, recoveryDeleteAvailable = false
    var source = "Saved microphone", message: String?, text: String?
    var stoppingAvailable: Bool { captureOwned || state == .starting || state == .recording || state == .stopping }
    /// Each recording is its own note, so a saved one never blocks the next.
    var canStart: Bool { captureAvailable && !busy && !stoppingAvailable }
    var canTranscribe: Bool { !busy && state == .stopped && metadata?.expired == false && metadata?.unavailable == false && metadata?.chunks.contains { $0.stage == .sealed && !$0.audioRemoved && $0.accepted == nil } == true }
    var canRead: Bool { !busy && state == .stopped && metadata?.chunks.contains { $0.accepted != nil } == true && metadata?.expired == false }
}
