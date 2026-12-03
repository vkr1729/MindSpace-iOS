import Foundation
import AVFoundation
import Observation
import SwiftUI

public enum PlaybackState: Sendable, Equatable {
    case idle
    case loading
    case readyToPlay
    case playing
    case paused
    case interrupted
    case completed
}

public enum PlaybackPhase: String, Sendable, Equatable {
    case video = "video"
    case audio = "audio"
}

public enum PlaybackSpeed: Float, CaseIterable, Sendable {
    case slow = 0.75
    case normal = 1.0
    case fast = 1.25
    
    public var label: String {
        switch self {
        case .slow: return "0.75x"
        case .normal: return "1.0x"
        case .fast: return "1.25x"
        }
    }
}

public struct PlayableTrack: Identifiable, Sendable, Equatable {
    public let id: String
    public let title: String
    public let courseName: String?
    public let relativePath: String
    public let duration: Double
    public let videoAttachmentPath: String?
    public let dayNumber: Int?
    public let videoDuration: Double?
    public let contentType: String // "meditation", "sleep", "video", "sos", "sensitive"
    
    public init(
        id: String,
        title: String,
        courseName: String? = nil,
        relativePath: String,
        duration: Double,
        videoAttachmentPath: String? = nil,
        dayNumber: Int? = nil,
        videoDuration: Double? = nil,
        contentType: String = "meditation"
    ) {
        self.id = id
        self.title = title
        self.courseName = courseName
        self.relativePath = relativePath
        self.duration = duration
        self.videoAttachmentPath = videoAttachmentPath
        self.dayNumber = dayNumber
        self.videoDuration = videoDuration
        self.contentType = contentType
    }
}

public struct PlaybackCompletionInfo: Sendable, Equatable, Identifiable {
    public var id: UUID { completionId }
    public let track: PlayableTrack
    public let actualMinutes: Int
    public let isQualifying: Bool
    public let completionId: UUID
    public let finalizedByStopOrSwitch: Bool
    public var isPersisted: Bool

    public init(
        track: PlayableTrack,
        actualMinutes: Int,
        isQualifying: Bool,
        completionId: UUID,
        finalizedByStopOrSwitch: Bool = false,
        isPersisted: Bool = false
    ) {
        self.track = track
        self.actualMinutes = actualMinutes
        self.isQualifying = isQualifying
        self.completionId = completionId
        self.finalizedByStopOrSwitch = finalizedByStopOrSwitch
        self.isPersisted = isPersisted
    }
}

/// Central audio and video playback engine for MindSpace.
///
/// `@Observable` (not `ObservableObject`) so SwiftUI tracks each property
/// separately: `currentTime` ticks 4x/s, and only views that actually read it
/// (the players) re-render, instead of every view holding the engine.
@MainActor
@Observable
public final class PlaybackEngine {
    public static let shared = PlaybackEngine()
    
    // MARK: - Observed State
    public private(set) var state: PlaybackState = .idle
    public private(set) var currentTrack: PlayableTrack?
    public private(set) var currentPhase: PlaybackPhase = .audio
    public private(set) var currentTime: Double = 0.0
    public private(set) var duration: Double = 0.0
    public private(set) var speed: PlaybackSpeed = .normal
    public var sleepTimerMinutesRemaining: Int?
    public var isMiniPlayerVisible: Bool = false
    public var isFullPlayerPresented: Bool = false
    public var hasCompletedCurrentSession: Bool = false
    public var playbackError: String?
    public var lastCompletionInfo: PlaybackCompletionInfo?
    public private(set) var isStreaming: Bool = false
    
    // MARK: - Internal AVFoundation & Components
    public var player: AVPlayer?
    @ObservationIgnored public var accumulator: ListeningAccumulator?
    
    @ObservationIgnored private var timeObserverToken: Any?
    @ObservationIgnored private var playerItemObserverTokens: [NSObjectProtocol] = []
    @ObservationIgnored private var statusObservation: NSKeyValueObservation?
    @ObservationIgnored private var observedItem: AVPlayerItem?
    @ObservationIgnored private var pendingInitialSeekSeconds: Double?
    @ObservationIgnored private var sleepTimerTask: Task<Void, Never>?
    @ObservationIgnored private var wasPlayingBeforeInterruption = false
    @ObservationIgnored private var wantsToPlay = false
    @ObservationIgnored private var lastSavedResumePosition: Double = 0.0
    @ObservationIgnored private var hasFinalizedCurrentSession = false
    @ObservationIgnored private var clearedResumeTrackIds = Set<String>()
    public static let sleepDeadlineKey = "mindspace.sleepTimerDeadline"
    
    // MARK: - Persistence Callbacks
    // Always invoked from @MainActor context (this class is @MainActor).
    @ObservationIgnored public var onSessionCompleted: ((PlayableTrack, Double, Bool, UUID) -> Void)?
    @ObservationIgnored public var onSaveResume: ((PlayableTrack, Double, Double) -> Void)? // (track, position, accumulatedListenedSeconds)
    @ObservationIgnored public var onClearResume: ((String) -> Void)?

    public init() {
        setupAudioSessionCallbacks()
        setupNowPlayingCallbacks()
    }

    // MARK: - Playback Commands

    @discardableResult
    public func loadAndPlay(
        track: PlayableTrack,
        startPosition: Double = 0.0,
        accumulatedListenedSeconds: Double = 0.0,
        startInAudioPhase: Bool = false
    ) -> Bool {
        playbackError = nil
        clearedResumeTrackIds.remove(track.id)
        
        // 1. If previous track was running and has not finalized, evaluate completion or save resume
        if let previousTrack = currentTrack, previousTrack.id != track.id {
            if let acc = accumulator, acc.hasQualified && !hasFinalizedCurrentSession {
                finalizeCurrentSession(trigger: "track_switch")
            } else if !hasFinalizedCurrentSession && currentTime > 3.0 {
                saveCurrentResumePosition()
            }
        }
        
        // 2. Stop previous player and clean up before activating audio session
        stop(preserveMiniPlayer: true)
        
        // 3. Activate audio session for the new playback
        AudioSessionManager.shared.activateSession()
        NowPlayingCoordinator.shared.setupRemoteCommands()
        
        self.currentTrack = track
        self.hasCompletedCurrentSession = false
        self.hasFinalizedCurrentSession = false
        self.isMiniPlayerVisible = true

        #if DEBUG
        if UITestSupport.isEnabled {
            self.currentPhase = .audio
            self.duration = track.duration
            self.currentTime = startPosition
            self.accumulator = ListeningAccumulator(duration: track.duration, initialAccumulatedSeconds: accumulatedListenedSeconds)
            self.isStreaming = UITestSupport.scenario == "streaming"
            self.state = .playing
            return true
        }
        #endif
        // 4. Check if there is an attached day-video to play first
        if let videoRel = track.videoAttachmentPath,
           !startInAudioPhase && startPosition == 0.0 {
            if let videoURL = LibraryPathResolver.shared.resolveURL(for: videoRel) {
                // Play local video
                self.isStreaming = false
                playVideoItem(playerItem: AVPlayerItem(url: videoURL), track: track)
                return true
            } else if let (streamAsset, _) = LibraryPathResolver.shared.resolveRemoteStreamAsset(for: videoRel) {
                // Stream video from private GitHub
                self.isStreaming = true
                playVideoItem(playerItem: AVPlayerItem(asset: streamAsset), track: track)
                return true
            }
        }

        // 5. Play audio session
        return startAudioPhase(track: track, startPosition: startPosition, accumulatedSeconds: accumulatedListenedSeconds)
    }
    
    private func playVideoItem(playerItem: AVPlayerItem, track: PlayableTrack) {
        self.currentPhase = .video
        self.duration = track.videoDuration ?? 0.0
        self.currentTime = 0.0
        self.lastSavedResumePosition = 0.0
        self.state = .loading
        
        let avPlayer = AVPlayer(playerItem: playerItem)
        avPlayer.automaticallyWaitsToMinimizeStalling = false
        self.player = avPlayer
        
        setupTimeObserver()
        setupItemObservers(for: playerItem)

        avPlayer.playImmediately(atRate: speed.rawValue)
        wantsToPlay = true
        updateNowPlayingCenter()
    }

    @discardableResult
    private func startAudioPhase(track: PlayableTrack, startPosition: Double, accumulatedSeconds: Double) -> Bool {
        self.currentPhase = .audio
        self.duration = track.duration
        self.currentTime = startPosition
        self.lastSavedResumePosition = startPosition
        self.state = .loading
        
        let acc = ListeningAccumulator(duration: track.duration, initialAccumulatedSeconds: accumulatedSeconds)
        self.accumulator = acc
        
        // 1. Priority 1: Check Local File (0ms latency, true offline)
        if let localURL = LibraryPathResolver.shared.resolveURL(for: track.relativePath) {
            self.isStreaming = false
            let playerItem = AVPlayerItem(url: localURL)
            setupAndStartPlayer(playerItem: playerItem, startPosition: startPosition)
            return true
        }

        // 2. Priority 2: Fallback to On-Demand Streaming from Private GitHub (only if configured)
        if GitHubSyncService.shared.isConfigured,
           let (streamAsset, _) = LibraryPathResolver.shared.resolveRemoteStreamAsset(for: track.relativePath) {
            self.isStreaming = true
            let playerItem = AVPlayerItem(asset: streamAsset)
            setupAndStartPlayer(playerItem: playerItem, startPosition: startPosition)
            return true
        }

        // 3. Fallback: Not downloaded & PAT not configured
        self.isStreaming = false
        self.state = .idle
        self.playbackError = "Media file not found: \(track.title). Please configure your GitHub Token or download your library in Settings."
        return false
    }
    
    private func setupAndStartPlayer(playerItem: AVPlayerItem, startPosition: Double) {
        let avPlayer = AVPlayer(playerItem: playerItem)
        avPlayer.automaticallyWaitsToMinimizeStalling = false
        self.player = avPlayer

        setupTimeObserver()
        setupItemObservers(for: playerItem)

        // Defer the initial seek until the item reports readyToPlay: a
        // pre-ready seek can be silently ignored and resume would start at 0.
        if startPosition > 0.0 {
            pendingInitialSeekSeconds = startPosition
        } else {
            pendingInitialSeekSeconds = nil
        }

        avPlayer.playImmediately(atRate: speed.rawValue)
        wantsToPlay = true
        updateNowPlayingCenter()
    }

    private func applyPendingInitialSeekIfNeeded() {
        guard let target = pendingInitialSeekSeconds else { return }
        pendingInitialSeekSeconds = nil
        let cmTime = CMTime(seconds: target, preferredTimescale: 600)
        player?.seek(to: cmTime, toleranceBefore: .zero, toleranceAfter: .zero)
        currentTime = target
        lastSavedResumePosition = target
        updateNowPlayingCenter()
    }

    public func skipVideoToAudio() {
        guard currentPhase == .video, let track = currentTrack else { return }
        cleanupObservers()
        player?.pause()
        player = nil
        _ = startAudioPhase(track: track, startPosition: 0.0, accumulatedSeconds: 0.0)
    }

    public func markLastCompletionPersisted(id: UUID) {
        guard lastCompletionInfo?.completionId == id else { return }
        lastCompletionInfo?.isPersisted = true
    }

    public func clearPlaybackError() {
        playbackError = nil
    }

    public func acknowledgeLastCompletion() {
        lastCompletionInfo = nil
        hasCompletedCurrentSession = false
    }
    
    public func togglePlayPause() {
        if state == .playing {
            pause()
        } else {
            play()
        }
    }
    
    public func play() {
        #if DEBUG
        if UITestSupport.isEnabled, currentTrack != nil {
            state = .playing
            return
        }
        #endif
        guard let player = player else { return }
        AudioSessionManager.shared.activateSession()

        if state == .completed {
            seek(to: 0.0)
            accumulator?.reset()
            hasCompletedCurrentSession = false
            hasFinalizedCurrentSession = false
        }

        wantsToPlay = true
        player.playImmediately(atRate: speed.rawValue)
        state = .playing
        updateNowPlayingCenter()
    }

    public func pause() {
        #if DEBUG
        if UITestSupport.isEnabled, currentTrack != nil {
            state = .paused
            return
        }
        #endif
        guard let player = player else { return }
        wantsToPlay = false
        player.pause()
        state = .paused
        accumulator?.tick(currentTime: currentTime, isPlaying: false, speed: Double(speed.rawValue))
        saveCurrentResumePosition()
        updateNowPlayingCenter()
    }
    
    public func stop(preserveMiniPlayer: Bool = false) {
        cancelSleepTimer()
        cleanupObservers()
        wantsToPlay = false
        
        if currentTrack != nil && !hasFinalizedCurrentSession && currentPhase == .audio {
            if let acc = accumulator, acc.hasQualified {
                finalizeCurrentSession(trigger: "stop")
            } else if currentTime > 3.0 {
                saveCurrentResumePosition()
            }
        }
        
        player?.pause()
        player = nil
        // The accumulator belongs to the session that just ended. Keeping it
        // would let the next track's video phase inherit its qualification.
        accumulator = nil
        state = .idle
        currentTime = 0.0
        isStreaming = false
        if !preserveMiniPlayer {
            isMiniPlayerVisible = false
        }
        NowPlayingCoordinator.shared.clearNowPlaying()
        NowPlayingCoordinator.shared.unregisterRemoteCommands()
        AudioSessionManager.shared.deactivateSession()
    }
    
    public func seek(to targetSeconds: Double) {
        let effectiveDuration = duration > 0 ? duration : (currentTrack?.duration ?? 0.0)
        let clamped = max(0.0, min(effectiveDuration, targetSeconds))
        self.currentTime = clamped
        let cmTime = CMTime(seconds: clamped, preferredTimescale: 600)
        player?.seek(to: cmTime, toleranceBefore: .zero, toleranceAfter: .zero)
        if state == .completed && clamped < max(0, effectiveDuration - 1.0) {
            state = .paused
        }
        updateNowPlayingCenter()
    }
    
    public func skipForward(_ seconds: Double = 15.0) {
        seek(to: currentTime + seconds)
    }
    
    public func skipBackward(_ seconds: Double = 15.0) {
        seek(to: currentTime - seconds)
    }
    
    public func setSpeed(_ newSpeed: PlaybackSpeed) {
        self.speed = newSpeed
        if state == .playing {
            player?.rate = newSpeed.rawValue
        }
        updateNowPlayingCenter()
    }
    
    public func setSleepTimer(minutes: Int?) {
        cancelSleepTimer()
        sleepTimerMinutesRemaining = minutes

        guard let mins = minutes, mins > 0 else {
            UserDefaults.standard.removeObject(forKey: Self.sleepDeadlineKey)
            return
        }

        let deadline = Date().addingTimeInterval(Double(mins) * 60.0)
        UserDefaults.standard.set(deadline.timeIntervalSince1970, forKey: Self.sleepDeadlineKey)

        sleepTimerTask = Task { [weak self] in
            var remaining = mins
            while remaining > 0 {
                try? await Task.sleep(nanoseconds: 60 * 1_000_000_000)
                if Task.isCancelled { return }
                remaining -= 1
                self?.sleepTimerMinutesRemaining = remaining
            }
            self?.pause()
            self?.cancelSleepTimer()
        }
    }

    public func cancelSleepTimer() {
        sleepTimerTask?.cancel()
        sleepTimerTask = nil
        sleepTimerMinutesRemaining = nil
        UserDefaults.standard.removeObject(forKey: Self.sleepDeadlineKey)
    }

    public func restoreSleepTimerIfNeeded() {
        let stored = UserDefaults.standard.double(forKey: Self.sleepDeadlineKey)
        guard stored > 0 else { return }
        let deadline = Date(timeIntervalSince1970: stored)
        let remaining = Int(ceil(deadline.timeIntervalSinceNow / 60.0))
        guard remaining > 0 else {
            cancelSleepTimer()
            return
        }
        setSleepTimer(minutes: remaining)
    }

    public func saveCurrentResumePosition(expectedTrackId: String? = nil) {
        guard let track = currentTrack, currentTime > 0.0, !hasFinalizedCurrentSession else { return }
        if let expected = expectedTrackId, expected != track.id { return }
        if clearedResumeTrackIds.contains(track.id) { return }
        // Resume always restarts in the audio phase. Video progress says
        // nothing about the audio timeline, so a video-phase save points at
        // the start of the meditation audio with nothing listened yet.
        let isVideoPhase = currentPhase == .video
        let position = isVideoPhase ? 0.0 : currentTime
        lastSavedResumePosition = currentTime
        let accSeconds = isVideoPhase ? 0.0 : (accumulator?.accumulatedSeconds ?? 0.0)
        onSaveResume?(track, position, accSeconds)
    }

    public func armResumeGuard() {
        if let id = currentTrack?.id {
            clearedResumeTrackIds.insert(id)
        }
    }

    public func resignResumeGuard() {
        if let id = currentTrack?.id {
            clearedResumeTrackIds.remove(id)
        }
    }
    
    // MARK: - Time & Item Observers
    
    private func setupTimeObserver() {
        guard let player = player else { return }
        if let token = timeObserverToken {
            player.removeTimeObserver(token)
            timeObserverToken = nil
        }
        
        let interval = CMTime(seconds: 0.25, preferredTimescale: 600)
        
        timeObserverToken = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] time in
            MainActor.assumeIsolated {
                guard let self = self else { return }
                let secs = time.seconds
                if !secs.isNaN && !secs.isInfinite {
                    self.currentTime = secs
                    let isPlaying = (self.state == .playing)
                    if self.currentPhase == .audio {
                        self.accumulator?.tick(currentTime: secs, isPlaying: isPlaying, speed: Double(self.speed.rawValue))
                        if isPlaying && abs(secs - self.lastSavedResumePosition) >= 10.0 {
                            self.saveCurrentResumePosition()
                        }
                    }
                }
            }
        }
    }
    
    private func setupItemObservers(for item: AVPlayerItem) {
        removePlayerItemObservers()
        observedItem = item
        statusObservation = item.observe(\.status, options: [.initial, .new]) { [weak self] observed, _ in
            Task { @MainActor [weak self] in
                guard let self = self, self.observedItem === observed else { return }
                switch observed.status {
                case .readyToPlay:
                    guard self.player?.currentItem === observed else { return }
                    // Callers don't always know the media length (e.g. day videos
                    // launched without `videoDuration`); take it from the item.
                    if self.duration <= 0 {
                        let itemSeconds = observed.duration.seconds
                        if itemSeconds.isFinite, itemSeconds > 0 {
                            self.duration = itemSeconds
                        }
                    }
                    if self.wantsToPlay {
                        self.applyPendingInitialSeekIfNeeded()
                        self.state = .playing
                    }
                    self.updateNowPlayingCenter()
                case .failed:
                    self.state = .idle
                    let err = observed.error?.localizedDescription ?? "Corrupt or unreadable media stream"
                    self.playbackError = "Playback error: \(err). Please rescan library in Settings."
                case .unknown:
                    self.state = .loading
                @unknown default:
                    break
                }
            }
        }

        let endToken = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: item,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.handleTrackEnded()
            }
        }
        playerItemObserverTokens.append(endToken)
        
        let failToken = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemFailedToPlayToEndTime,
            object: item,
            queue: .main
        ) { [weak self] notification in
            MainActor.assumeIsolated {
                guard let self = self else { return }
                self.state = .idle
                let err = (notification.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? Error)?.localizedDescription ?? "Corrupt or unreadable media stream"
                self.playbackError = "Playback error: \(err). Please rescan library in Settings."
            }
        }
        playerItemObserverTokens.append(failToken)
    }
    
    private func removePlayerItemObservers() {
        statusObservation?.invalidate()
        statusObservation = nil
        observedItem = nil
        pendingInitialSeekSeconds = nil
        for token in playerItemObserverTokens {
            NotificationCenter.default.removeObserver(token)
        }
        playerItemObserverTokens.removeAll()
    }
    
    public func cleanupObservers() {
        if let token = timeObserverToken {
            player?.removeTimeObserver(token)
            timeObserverToken = nil
        }
        removePlayerItemObservers()
    }
    
    private func handleTrackEnded() {
        if currentPhase == .video, let track = currentTrack, track.videoAttachmentPath != nil && track.relativePath != track.videoAttachmentPath {
            // Attached day video completed -> smoothly transition to associated audio session
            saveCurrentResumePosition(expectedTrackId: track.id)
            cleanupObservers()
            player?.pause()
            player = nil
            _ = startAudioPhase(track: track, startPosition: 0.0, accumulatedSeconds: 0.0)
            return
        }
        
        state = .completed
        finalizeCurrentSession(trigger: "track_ended")
        updateNowPlayingCenter()
    }
    
    private func finalizeCurrentSession(trigger: String) {
        guard let track = currentTrack, !hasFinalizedCurrentSession else { return }
        hasFinalizedCurrentSession = true
        clearedResumeTrackIds.insert(track.id)

        let acc = accumulator
        let isQualifying = acc?.hasQualified ?? false
        let listenedSeconds = acc?.actualPlayedSeconds ?? (acc?.accumulatedSeconds ?? currentTime)
        let actualMinutes = max(1, Int(round(listenedSeconds / 60.0)))
        let completionId = UUID()
        let finalizedByStopOrSwitch = trigger == "stop" || trigger == "track_switch"

        lastCompletionInfo = PlaybackCompletionInfo(
            track: track,
            actualMinutes: actualMinutes,
            isQualifying: isQualifying,
            completionId: completionId,
            finalizedByStopOrSwitch: finalizedByStopOrSwitch,
            isPersisted: false
        )
        
        hasCompletedCurrentSession = true
        onSessionCompleted?(track, listenedSeconds, isQualifying, completionId)

        if isQualifying {
            onClearResume?(track.id)
        }
    }

    #if DEBUG
    public func completeCurrentSessionForUITest() {
        guard UITestSupport.isEnabled, let track = currentTrack, !hasFinalizedCurrentSession else { return }
        hasFinalizedCurrentSession = true
        clearedResumeTrackIds.insert(track.id)
        state = .completed
        currentTime = duration
        let completionId = UUID()
        lastCompletionInfo = PlaybackCompletionInfo(
            track: track,
            actualMinutes: max(1, Int(round(track.duration / 60))),
            isQualifying: true,
            completionId: completionId
        )
        hasCompletedCurrentSession = true
        onSessionCompleted?(track, track.duration, true, completionId)
        onClearResume?(track.id)
    }
    #endif

    // MARK: - Callbacks Setup
    
    private func setupAudioSessionCallbacks() {
        let asm = AudioSessionManager.shared
        asm.onInterruptionBegan = { [weak self] in
            guard let self = self else { return }
            self.wasPlayingBeforeInterruption = (self.state == .playing)
            self.pause()
            self.state = .interrupted
        }

        asm.onInterruptionEnded = { [weak self] in
            guard let self = self else { return }
            if self.state == .interrupted {
                self.state = .paused
            }
        }

        asm.onInterruptionEndedShouldResume = { [weak self] in
            guard let self = self else { return }
            if self.wasPlayingBeforeInterruption {
                self.play()
            } else if self.state == .interrupted {
                self.state = .paused
            }
        }

        asm.onMediaServicesReset = { [weak self] in
            guard let self = self else { return }
            guard let track = self.currentTrack, self.player != nil else { return }
            let position = self.currentTime
            let accumulated = self.accumulator?.accumulatedSeconds ?? 0.0
            let resumePlayback = self.wantsToPlay
            self.stop(preserveMiniPlayer: true)
            _ = self.loadAndPlay(
                track: track,
                startPosition: position,
                accumulatedListenedSeconds: accumulated,
                startInAudioPhase: true
            )
            if !resumePlayback {
                self.pause()
            }
        }

        asm.onHeadphonesDisconnected = { [weak self] in
            self?.pause()
        }
    }
    
    private func setupNowPlayingCallbacks() {
        let npc = NowPlayingCoordinator.shared
        npc.onPlayCommand = { [weak self] in self?.play() }
        npc.onPauseCommand = { [weak self] in self?.pause() }
        npc.onTogglePlayPauseCommand = { [weak self] in self?.togglePlayPause() }
        npc.onSkipForwardCommand = { [weak self] interval in self?.skipForward(interval) }
        npc.onSkipBackwardCommand = { [weak self] interval in self?.skipBackward(interval) }
        npc.onSeekCommand = { [weak self] pos in self?.seek(to: pos) }
    }
    
    private func updateNowPlayingCenter() {
        guard let track = currentTrack else { return }
        let rate: Float = (state == .playing) ? speed.rawValue : 0.0
        let displayTitle = (currentPhase == .video) ? "\(track.title) (Video)" : track.title
        NowPlayingCoordinator.shared.updateNowPlaying(
            title: displayTitle,
            albumTitle: track.courseName,
            duration: duration > 0 ? duration : track.duration,
            currentTime: currentTime,
            playbackRate: rate
        )
    }
}
