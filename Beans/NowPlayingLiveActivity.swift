import ActivityKit
import Foundation

/// build69: the lock-screen Live Activity (black bar under the system
/// Now Playing card) is removed at the user's request — it duplicated the
/// system card. Never request a new activity; only end any leftover
/// activity started by an older build so it disappears after updating.
@MainActor
final class BeansNowPlayingLiveActivity {
    static let shared = BeansNowPlayingLiveActivity()
    private var didCleanUp = false

    func endExistingActivities() {
        guard !didCleanUp else { return }
        didCleanUp = true
        Task {
            for activity in Activity<BeansNowPlayingAttributes>.activities {
                await activity.end(nil, dismissalPolicy: .immediate)
            }
        }
    }

    func update(song: Song?, isPlaying: Bool) {
        endExistingActivities()
    }
}
