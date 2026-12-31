//
//  PlayerManager.swift
//  TruWord Music
//
//  Created by Dillon Davis on 9/7/25.
//

import SwiftUI
import MusicKit
import AVFoundation
import FirebaseAnalytics

enum PlaybackSource {
    case none
    case home
    case album
    case favorites
    case search
    case artist
}

enum RepeatMode: String {
    case off
    case all
    case one
}

struct RecentlyPlayedAlbumItem: Codable, Identifiable, Equatable {
    let id: String
    let artistID: String?
    let title: String
    let artistName: String
}

@MainActor
final class PlaybackProgress: ObservableObject {
    @Published var playbackTime: TimeInterval = 0
    @Published var trackDuration: TimeInterval = 0
}


@MainActor
class PlayerManager: ObservableObject {
    // MARK: - Published Properties
    let networkMonitor: NetworkMonitor
    @Published var currentlyPlayingSong: Song? = nil
    @Published var isPlaying: Bool = false
    @Published var playerIsReady: Bool = true
    @Published var isPlayingFromAlbum: Bool = false
    @Published var albumWithTracks: AlbumWithTracks?
    @Published var appleMusicSubscription: Bool = false
    @Published var showTrackDetail: Bool = false
    @Published var selectedAlbum: Album? = nil
    @Published var songs: [Song] = []
    @Published var lastPlayedSongs: [Song] = []
    @Published var lastAlbumWithTracks: AlbumWithTracks? = nil
    @Published var lastPlayFromAlbum: Bool = false
    @Published var playbackSource: PlaybackSource = .none
    @Published var recentlyPlayedAlbums: [RecentlyPlayedAlbumItem] = []
    @Published var userSkippedSong: Bool = false
    @Published var albumPlayCounts: [String: Int] = [:]
    @Published var artistPlayCounts: [String: Int] = [:]
    
    @Published var repeatMode: RepeatMode = .off {
        didSet {
            UserDefaults.standard.set(repeatMode.rawValue, forKey: "repeatMode")
        }
    }
    
    // MARK: - Private
    private var audioPlayer: AVPlayer?
    private var previewDidEnd: Bool = false
    private var playbackObservationTask: Task<Void, Never>?
    private var playerStateTask: Task<Void, Never>?
    private var playerPreparationTask: Task<Void, Never>?
    private var playbackTimer: Timer?
    private var queueWasExplicitlySet = false
    private var didAutoAdvance = false
    private var didLogSongCompleted = false
    private var subscriptionPlayedSeconds: TimeInterval = 0
    private var subscriptionTrackingSongID: MusicItemID?
    private var subscriptionTrackingLastDate: Date?
    private var didRecordSubscription30Seconds = false
    private var subscriptionTrackingLastPlaybackTime: TimeInterval = 0
    private var isFavoritesShuffle = false
    
    private var playbackSourceName: String {
        switch playbackSource {
        case .none:
            return "none"
        case .home:
            return "home"
        case .album:
            return "album"
        case .favorites:
            return "favorites"
        case .search:
            return "search"
        case .artist:
            return "artist"
        }
    }
    
    private let recentlyPlayedKey = "recentlyPlayedAlbums"
    private let maxRecentlyPlayed = 40
    private let albumPlayCountsKey = "albumPlayCounts"
    private let artistPlayCountsKey = "artistPlayCounts"
    
    let playbackProgress = PlaybackProgress()
    
    private weak var favoritesManager: FavoritesManager?
    
    var favoritesShuffleActive: Bool {
        isFavoritesShuffle
    }
    
    init(networkMonitor: NetworkMonitor, favoritesManager: FavoritesManager) {
        self.networkMonitor = networkMonitor
        self.favoritesManager = favoritesManager
        
        if let savedRepeatMode = UserDefaults.standard.string(forKey: "repeatMode"),
           let mode = RepeatMode(rawValue: savedRepeatMode) {
            self.repeatMode = mode
        }
        
        applySavedRepeatMode()
        
        loadRecentlyPlayedAlbums()
        loadAlbumPlayCounts()
        loadArtistPlayCounts()
        
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleAudioInterruption),
            name: AVAudioSession.interruptionNotification,
            object: AVAudioSession.sharedInstance()
        )
        
        favoritesManager.onFavoritesChanged = { [weak self] updatedSongs in
            guard let self else { return }
            
            if self.playbackSource == .favorites &&
                !self.isFavoritesShuffle {
                self.lastPlayedSongs = updatedSongs
            }
        }
    }
    
    deinit {
        NotificationCenter.default.removeObserver(self)
    }
    
    // MARK: - Background / Foreground
    
    func onAppBackground() {
        if !appleMusicSubscription {
            audioPlayer?.pause()
            isPlaying = false
        }
    }
    
    func onAppForeground() {
        Task {
            let previousStatus = appleMusicSubscription
            await checkAppleMusicStatus()
            refreshCurrentSong()
            await waitForAppleMusicStatusUpdate(previousStatus: previousStatus)
            ReviewManager.showPendingReviewIfNeeded()
        }
    }
    
    @MainActor
    private func waitForAppleMusicStatusUpdate(previousStatus: Bool, maxRetries: Int = 14) async {
        for _ in 0..<maxRetries {
            await checkAppleMusicStatus()
            
            // If the status changed compared to before, stop waiting
            if appleMusicSubscription != previousStatus {
                if appleMusicSubscription {
                    UserDefaults.standard.set(false, forKey: "reviewPending")
                    stopAndReplaceAVPlayer()
                } else {
                    stopApplicationMusicPlayer()
                }
                break
            }
            
            // Wait 1 second before retrying
            try? await Task.sleep(nanoseconds: 1_000_000_000)
        }
    }
    
    // MARK: - Public API
    
    func playSong(
        _ song: Song,
        from songs: [Song],
        albumWithTracks: AlbumWithTracks? = nil,
        playFromAlbum: Bool = false,
        networkMonitor: NetworkMonitor? = nil
    ) {
        Task {
            await checkAppleMusicStatus()
            
            var validSongs = songs
            if !playFromAlbum && validSongs.isEmpty {
                validSongs = [song]
            }
            
            if appleMusicSubscription {
                playWithApplicationMusicPlayer(
                    song,
                    songs: validSongs,
                    albumWithTracks: albumWithTracks,
                    playFromAlbum: playFromAlbum
                )
            } else {
                playWithPreview(song,
                                songs: validSongs,
                                albumWithTracks: albumWithTracks,
                                networkMonitor: networkMonitor)
            }
        }
    }
    
    func togglePlayPause() {
        if appleMusicSubscription {
            Task {
                let player = ApplicationMusicPlayer.shared
                let state = player.state.playbackStatus
                
                if state == .playing {
                    player.pause()
                    await MainActor.run { self.isPlaying = false }
                    Analytics.logEvent("playback_paused", parameters: [
                        "song_id": self.currentlyPlayingSong?.id.rawValue ?? ""
                    ])
                } else {
                    do {
                        try await player.play()
                        await MainActor.run { self.isPlaying = true }
                        Analytics.logEvent("playback_started", parameters: [
                            "song_id": self.currentlyPlayingSong?.id.rawValue ?? "",
                            "source": self.isPlayingFromAlbum ? "album" : "list"
                        ])
                    } catch {
                        print("Failed to play: \(error)")
                        await MainActor.run { self.isPlaying = false }
                        Analytics.logEvent("playback_failed", parameters: [
                            "song_id": self.currentlyPlayingSong?.id.rawValue ?? ""
                        ])
                    }
                }
            }
        } else {
            guard let audioPlayer else { return }
            
            if audioPlayer.timeControlStatus == .playing {
                audioPlayer.pause()
                isPlaying = false
            } else {
                audioPlayer.play()
                isPlaying = true
                Analytics.logEvent("playback_started", parameters: [
                    "song_id": self.currentlyPlayingSong?.id.rawValue ?? "",
                    "source": "preview"
                ])
            }
        }
    }
    
    func stopApplicationMusicPlayer() {
        currentlyPlayingSong = nil
        clearApplicationMusicPlayer()
        playbackTimer?.invalidate()
        playbackTimer = nil
    }
    
    
    func stopAndReplaceAVPlayer() {
        audioPlayer?.pause()
        audioPlayer = nil
        
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        
        previewDidEnd = false
        didLogSongCompleted = false
        
        // Reset subscription tracking for a new subscription playback session.
        subscriptionTrackingSongID = nil
        subscriptionPlayedSeconds = 0
        subscriptionTrackingLastDate = nil
        subscriptionTrackingLastPlaybackTime = 0
        didRecordSubscription30Seconds = false
        
        guard let currentSong = currentlyPlayingSong else { return }
        
        Task { @MainActor in
            await ensurePlayerIsReady(
                song: currentSong,
                songs: lastPlayedSongs,
                albumWithTracks: lastAlbumWithTracks,
                playFromAlbum: lastPlayFromAlbum
            )
        }
    }
    
    func monitorMusicPlayerState() {
        playerStateTask?.cancel()
        
        playerStateTask = Task { @MainActor in
            let player = ApplicationMusicPlayer.shared
            var lastPlaybackStatus = player.state.playbackStatus
            
            while true {
                if Task.isCancelled { break }
                
                let status = player.state.playbackStatus
                
                if status != lastPlaybackStatus {
                    lastPlaybackStatus = status
                    
                    let newIsPlaying = status == .playing
                    
                    if self.isPlaying != newIsPlaying {
                        self.isPlaying = newIsPlaying
                    }
                }
                
                try? await Task.sleep(nanoseconds: 500_000_000)
            }
        }
    }
    
    func refreshCurrentSong() {
        if appleMusicSubscription {
            if let item = ApplicationMusicPlayer.shared.queue.currentEntry?.item {
                switch item {
                case .song(let song):
                    currentlyPlayingSong = song
                default: break
                }
            }
        }
    }
    
    // MARK: - MusicKit Playback
    
   private func playWithApplicationMusicPlayer(
        _ song: Song,
        songs: [Song],
        albumWithTracks: AlbumWithTracks?,
        playFromAlbum: Bool
    ) {
        let player = ApplicationMusicPlayer.shared

        let queueSongs: [Song]

        if let albumWithTracks,
           albumWithTracks.tracks.contains(song),
           playFromAlbum {
            queueSongs = albumWithTracks.tracks
        } else {
            queueSongs = songs
        }

        // Update the selected song immediately.
        currentlyPlayingSong = song
        lastPlayedSongs = songs
        lastAlbumWithTracks = albumWithTracks
        lastPlayFromAlbum = playFromAlbum

        if playFromAlbum, let albumWithTracks {
            Task {
                await addRecentlyPlayedAlbum(albumWithTracks.album)
            }
        }

        guard let startIndex = queueSongs.firstIndex(where: {
            $0.id == song.id
        }) else {
            print("ERROR: Song not found in queueSongs! Falling back to single song.")

            player.queue = ApplicationMusicPlayer.Queue(for: [song])
            startPlayback()
            return
        }

        let queue = ApplicationMusicPlayer.Queue(
            for: queueSongs,
            startingAt: queueSongs[startIndex]
        )

        player.queue = queue

        queueWasExplicitlySet = true

        observePlaybackState(
            songs: queueSongs,
            albumWithTracks: albumWithTracks,
            playFromAlbum: playFromAlbum,
            expectedStartingSongID: song.id
        )

        startPlayback()
        startPlaybackTimer()
    }
    
    private func startPlayback() {
        if !previewDidEnd {
            playerPreparationTask?.cancel()
            playerPreparationTask = Task {
                await ensurePlayerIsReadyAndPlays(
                    song: currentlyPlayingSong,
                    songs: lastPlayedSongs,
                    albumWithTracks: lastAlbumWithTracks,
                    playFromAlbum: lastPlayFromAlbum,
                    forcePlay: true
                )
            }
        }
    }
    
    func playWithPreview(
        _ song: Song,
        songs: [Song],
        albumWithTracks: AlbumWithTracks?,
        networkMonitor: NetworkMonitor?
    ) {
        guard let previewURL = song.previewAssets?.first?.url else {
            print("No preview available for song: \(song.title)")
            clearApplicationMusicPlayer()
            return
        }
        
        didLogSongCompleted = false
        
        previewDidEnd = false
        audioPlayer?.pause()
        
        self.lastPlayedSongs = songs
        self.lastPlayFromAlbum = albumWithTracks?.tracks.contains(song) == true
        self.lastAlbumWithTracks = albumWithTracks
        
        if let currentItem = audioPlayer?.currentItem {
            NotificationCenter.default.removeObserver(
                self,
                name: .AVPlayerItemDidPlayToEndTime,
                object: currentItem
            )
        }
        
        do {
            try AVAudioSession.sharedInstance().setCategory(.playback, mode: .default)
            try AVAudioSession.sharedInstance().setActive(true)
        } catch {
            print("Failed to activate audio session:", error)
        }
        
        audioPlayer = AVPlayer(url: previewURL)
        guard let audioPlayer = audioPlayer else {
            print("Error: AVPlayer failed to initialize.")
            return
        }
        
        if let playerItem = audioPlayer.currentItem {
            NotificationCenter.default.addObserver(
                forName: .AVPlayerItemDidPlayToEndTime,
                object: playerItem,
                queue: .main
            ) { [weak self] _ in
                guard let self else { return }
                Task { @MainActor in
                    self.previewDidEnd(player: audioPlayer)
                }
            }
        }
        
        DispatchQueue.main.async {
            audioPlayer.play()
            ReviewManager.recordSongPlayed()
            
            Analytics.logEvent("song_started", parameters: [
                "song_id": song.id.rawValue,
                "subscription": false
            ])
        }
        
        startPlaybackTimer()
        
        Task { @MainActor in
            self.currentlyPlayingSong = song
            self.isPlaying = true
            
            if let albumWithTracks {
                Task {
                    await addRecentlyPlayedAlbum(albumWithTracks.album)
                }
            }
        }
        
        clearApplicationMusicPlayer()
    }
    
    private func previewDidEnd(player: AVPlayer) {
        guard networkMonitor.isConnected else {
            isPlaying = false
            player.seek(to: .zero)
            didLogSongCompleted = false
            return
        }
        
        if ReviewManager.shouldShowReviewPrompt() {
            ReviewManager.requestReview()
        }
        
        guard let currentSong = currentlyPlayingSong else { return }
        
        previewDidEnd = true
        
        if !didLogSongCompleted {
            
            didLogSongCompleted = true
            
            Task { @MainActor in
                await self.recordAlbumPlay(for: currentSong)
            }
            
            Analytics.logEvent("song_completed", parameters: [
                "song_id": currentlyPlayingSong?.id.rawValue ?? "",
                "subscription": false,
                "source": playbackSourceName
            ])
            
        }
        
        // ✅ Determine correct list (album OR last played list like favorites)
        let currentList: [Song] = {
            if isPlayingFromAlbum,
               let albumWithTracks,
               albumWithTracks.tracks.contains(currentSong) {
                return albumWithTracks.tracks
            } else {
                return lastPlayedSongs
            }
        }()
        
        if repeatMode == .one {
            playSong(
                currentSong,
                from: currentList,
                albumWithTracks: isPlayingFromAlbum ? albumWithTracks : nil,
                playFromAlbum: isPlayingFromAlbum
            )
            return
        }
        
        // ✅ Find next playable song
        var nextSong: Song? = nil
        
        if let currentIndex = currentList.firstIndex(of: currentSong),
           currentIndex < currentList.count - 1 {
            
            let remainingSongs = currentList[(currentIndex + 1)...]
            
            nextSong = remainingSongs.first {
                ($0.releaseDate == nil || $0.releaseDate! <= Date())
                && $0.playParameters != nil
            }
        }
        
        // ✅ Play next or stop
        if let nextSongToPlay = nextSong {
            playSong(
                nextSongToPlay,
                from: currentList,
                albumWithTracks: isPlayingFromAlbum ? albumWithTracks : nil,
                playFromAlbum: isPlayingFromAlbum
            )
        } else {
            
            if repeatMode == .all {
                
                if let firstPlayableSong = currentList.first(where: {
                    ($0.releaseDate == nil || $0.releaseDate! <= Date())
                    && $0.playParameters != nil
                }) {
                    
                    playSong(
                        firstPlayableSong,
                        from: currentList,
                        albumWithTracks: isPlayingFromAlbum ? albumWithTracks : nil,
                        playFromAlbum: isPlayingFromAlbum
                    )
                    
                } else {
                    isPlaying = false
                    player.seek(to: .zero)
                    didLogSongCompleted = false
                }
                
            } else {
                isPlaying = false
                player.seek(to: .zero)
                didLogSongCompleted = false
            }
        }
    }
    
    
    @MainActor
    private func ensurePlayerIsReadyAndPlays(
        song: Song?,
        songs: [Song] = [],
        albumWithTracks: AlbumWithTracks? = nil,
        playFromAlbum: Bool = false,
        forcePlay: Bool = false
    ) async {
        let player = ApplicationMusicPlayer.shared
        self.playerIsReady = false
        
        if !queueWasExplicitlySet {
            
            guard let song = song else {
                print("⚠️ No song provided and queue is empty.")
                self.playerIsReady = true
                return
            }
            
            let queueSongs: [Song]
            if let albumWithTracks,
               albumWithTracks.tracks.contains(song),
               playFromAlbum {
                queueSongs = albumWithTracks.tracks
            } else if !songs.isEmpty {
                queueSongs = songs
            } else {
                queueSongs = [song]
            }
            
            guard let startIndex = queueSongs.firstIndex(of: song) else {
                print("ERROR: Song not found in queueSongs! Falling back to single song.")
                player.queue = ApplicationMusicPlayer.Queue(for: [song])
                return await startPlaybackAndMarkReady()
            }
            
            player.queue = ApplicationMusicPlayer.Queue(
                for: queueSongs,
                startingAt: queueSongs[startIndex]
            )
            
            observePlaybackState(
                songs: queueSongs,
                albumWithTracks: albumWithTracks,
                playFromAlbum: playFromAlbum
            )
        }
        
        await startPlaybackAndMarkReady(forcePlay: forcePlay)
        
        monitorMusicPlayerState()
    }
    
    @MainActor
    private func ensurePlayerIsReady(
        song: Song?,
        songs: [Song] = [],
        albumWithTracks: AlbumWithTracks? = nil,
        playFromAlbum: Bool = false
    ) async {
        
        let player = ApplicationMusicPlayer.shared
        self.playerIsReady = false
        
        if player.queue.currentEntry == nil {
            guard let song = song else {
                self.playerIsReady = true
                return
            }
            
            let queueSongs: [Song]
            if let albumWithTracks,
               albumWithTracks.tracks.contains(song),
               playFromAlbum {
                queueSongs = albumWithTracks.tracks
            } else if !songs.isEmpty {
                queueSongs = songs
            } else {
                queueSongs = [song]
            }
            
            guard let startIndex = queueSongs.firstIndex(of: song) else {
                player.queue = ApplicationMusicPlayer.Queue(for: [song])
                self.playerIsReady = true
                return
            }
            
            player.queue = ApplicationMusicPlayer.Queue(
                for: queueSongs,
                startingAt: queueSongs[startIndex]
            )
            
            observePlaybackState(
                songs: queueSongs,
                albumWithTracks: albumWithTracks,
                playFromAlbum: playFromAlbum
            )
        }
        
        do {
            try await player.prepareToPlay()
        } catch {
            print("prepare failed: \(error)")
        }
        
        self.playerIsReady = true
    }
    
    @MainActor
    private func startPlaybackAndMarkReady(forcePlay: Bool = false) async {
        let player = ApplicationMusicPlayer.shared
        do {
            try await player.prepareToPlay()
            
            // Play if either:
            // 1. It was playing before backgrounding
            // 2. User just clicked play (forcePlay)
            if forcePlay {
                try await player.play()
                ReviewManager.recordSongPlayed()
            }
            
        } catch {
            print("⚠️ Player start failed: \(error)")
            self.playerIsReady = true
            return
        }
        
        // Poll until status is ready
        Task {
            for _ in 0..<10 {
                let status = player.state.playbackStatus
                if status == .playing || status == .paused || status == .stopped {
                    await MainActor.run { self.playerIsReady = true }
                    return
                }
                try? await Task.sleep(nanoseconds: 200_000_000)
            }
            await MainActor.run { self.playerIsReady = true } // failsafe
        }
    }
    
    
    private func clearApplicationMusicPlayer() {
        if !appleMusicSubscription {
            let player = ApplicationMusicPlayer.shared
            player.stop()
            player.queue = .init()
            player.queue.entries.removeAll()
            
            playbackObservationTask?.cancel()
            playerStateTask?.cancel()
            
            queueWasExplicitlySet = false
        }
    }
    
    private func observePlaybackState(
        songs: [Song],
        albumWithTracks: AlbumWithTracks?,
        playFromAlbum: Bool,
        expectedStartingSongID: MusicItemID? = nil
    ) {
        playbackObservationTask?.cancel()

        playbackObservationTask = Task {
            let player = ApplicationMusicPlayer.shared

            var previousSong: Song? = currentlyPlayingSong

            // Wait for MusicKit to report the song the user selected.
            var hasConfirmedInitialEntry = expectedStartingSongID == nil

            // Track end detection
            var didFireEndForCurrentSong: Bool = false
            var previousTime: TimeInterval = 0

            while true {
                if Task.isCancelled { break }

                try? await Task.sleep(nanoseconds: 1_000_000_000)

                if Task.isCancelled { break }

                // Confirm the initial queue entry before processing it.
                if !hasConfirmedInitialEntry {
                    guard let currentEntry = player.queue.currentEntry,
                          case .song(let queuedSong) = currentEntry.item,
                          queuedSong.id == expectedStartingSongID else {
                        continue
                    }

                    hasConfirmedInitialEntry = true
                }

                await trackSubscriptionPlayback()

                // MARK: - END DETECTION

                let currentTime = player.playbackTime
                let duration = self.currentlyPlayingSong?.duration ?? 0

                if duration > 0 {
                    // Song restarted (repeat one / restarted from beginning)
                    let didRestart = currentTime < previousTime

                    if didRestart && !didFireEndForCurrentSong {
                        didFireEndForCurrentSong = true

                        let wasSkip = userSkippedSong
                        userSkippedSong = false

                        if !wasSkip {
                            if ReviewManager.shouldShowReviewPrompt() {
                                if UIApplication.shared.applicationState == .active {
                                    ReviewManager.requestReview()
                                } else {
                                    ReviewManager.markReviewPending()
                                }
                            }
                        }
                    }

                    // Reset once playback has progressed again
                    if currentTime > 1.0 {
                        didFireEndForCurrentSong = false
                    }
                }

                previousTime = currentTime

                // MARK: - EXISTING QUEUE TRACKING

                if let currentEntry = player.queue.currentEntry {
                    switch currentEntry.item {

                    case .song(let song):

                        let matchedSong: Song?

                        if playFromAlbum, let albumWithTracks {
                            matchedSong = albumWithTracks.tracks.first(
                                where: { $0.id == song.id }
                            )
                        } else {
                            matchedSong = songs.first(
                                where: { $0.id == song.id }
                            )
                        }

                        if let matchedSong, matchedSong != previousSong {
                            let wasSkip = userSkippedSong
                            userSkippedSong = false

                            if !wasSkip {
                                if ReviewManager.shouldShowReviewPrompt() {
                                    if UIApplication.shared.applicationState == .active {
                                        ReviewManager.requestReview()
                                    } else {
                                        ReviewManager.markReviewPending()
                                    }
                                }
                            }

                            previousSong = matchedSong
                            currentlyPlayingSong = matchedSong
                            isPlaying = (player.state.playbackStatus == .playing)
                        }

                    default:
                        break
                    }

                } else {
                    isPlaying = false
                }
            }
        }
    }
    
    func checkAppleMusicStatus() async {
        do {
            let subscription = try await MusicSubscription.current
            let newStatus = subscription.canPlayCatalogContent

            if appleMusicSubscription != newStatus {
                appleMusicSubscription = newStatus
            }
        } catch {
            print("Error checking Apple Music subscription: \(error)")
            appleMusicSubscription = false
        }
    }
    
    
    @MainActor
    func handleCurrentFavoriteRemoved(
        removedSong: Song,
        removedIndex: Int?,
        favoritesManager: FavoritesManager,
        networkMonitor: NetworkMonitor
    ) {

        // MARK: - REGULAR FAVORITES + SUBSCRIPTION
        if playbackSource == .favorites &&
            appleMusicSubscription {

            let player = ApplicationMusicPlayer.shared

            // MARK: - FAVORITES SHUFFLE
            if isFavoritesShuffle {

                // Remove the song from the stored playback list,
                // even if it has already played.
                lastPlayedSongs.removeAll {
                    $0.id == removedSong.id
                }

                // If this is not the currently playing song,
                // simply remove it from the shuffle queue.
                guard currentlyPlayingSong?.id == removedSong.id else {
                    player.queue.entries.removeAll { entry in
                        if case .song(let queueSong) = entry.item {
                            return queueSong.id == removedSong.id
                        }
                        return false
                    }
                    return
                }
            }

            // Only handle the currently playing song in regular Favorites.
            guard currentlyPlayingSong?.id == removedSong.id else {
                return
            }

            // No favorites left
            guard !favoritesManager.favoriteSongs.isEmpty else {
                player.stop()
                currentlyPlayingSong = nil
                isPlaying = false
                return
            }

            // Skip first, while the current song is still the
            // current queue entry.
            Task {
                try? await player.skipToNextEntry()

                // Then remove the unfavorited song.
                player.queue.entries.removeAll { entry in
                    if case .song(let queueSong) = entry.item {
                        return queueSong.id == removedSong.id
                    }
                    return false
                }
            }

            return
        }

        // MARK: - PREVIEW MODE / SHUFFLE
        if playbackSource == .favorites &&
            isFavoritesShuffle &&
            currentlyPlayingSong?.id != removedSong.id {

            // Keep the remaining shuffled playback list updated.
            lastPlayedSongs.removeAll {
                $0.id == removedSong.id
            }

            return
        }
        
        // Only advance playback if the song being removed
        // is the song currently playing.
        guard currentlyPlayingSong?.id == removedSong.id else {
            return
        }

        // MARK: - PREVIEW MODE / EXISTING BEHAVIOR
        let updatedFavorites = favoritesManager.favoriteSongs

        guard !updatedFavorites.isEmpty else {
            currentlyPlayingSong = nil
            isPlaying = false

            if appleMusicSubscription {
                ApplicationMusicPlayer.shared.stop()
            } else {
                audioPlayer?.pause()
            }

            return
        }

        var nextSong: Song?

        if let index = removedIndex {
            let safeIndex = min(index, updatedFavorites.count - 1)
            nextSong = updatedFavorites[safeIndex]
        } else {
            nextSong = updatedFavorites.first
        }

        guard let nextSong else { return }

        playSong(
            nextSong,
            from: updatedFavorites,
            albumWithTracks: nil,
            playFromAlbum: false,
            networkMonitor: networkMonitor
        )
    }

    
    func toggleRepeatMode() {
        switch repeatMode {
        case .off:
            repeatMode = .all
            
        case .all:
            repeatMode = .one
            
        case .one:
            repeatMode = .off
        }
        
        let player = ApplicationMusicPlayer.shared
        
        switch repeatMode {
        case .off:
            player.state.repeatMode = MusicPlayer.RepeatMode.none
            
        case .all:
            player.state.repeatMode = MusicPlayer.RepeatMode.all
            
        case .one:
            player.state.repeatMode = MusicPlayer.RepeatMode.one
        }
    }
    
    private func applySavedRepeatMode() {
        let player = ApplicationMusicPlayer.shared
        
        switch repeatMode {
        case .off:
            player.state.repeatMode = MusicPlayer.RepeatMode.none
            
        case .all:
            player.state.repeatMode = MusicPlayer.RepeatMode.all
            
        case .one:
            player.state.repeatMode = MusicPlayer.RepeatMode.one
        }
    }
    
    @objc private func handleAudioInterruption(_ notification: Notification) {
        guard let userInfo = notification.userInfo,
              let typeValue = userInfo[AVAudioSessionInterruptionTypeKey] as? UInt,
              let type = AVAudioSession.InterruptionType(rawValue: typeValue)
        else {
            return
        }
        
        switch type {
        case .began:
            isPlaying = false
            
            if appleMusicSubscription {
                ApplicationMusicPlayer.shared.pause()
            } else {
                audioPlayer?.pause()
            }
            
        case .ended:
            break
            
        @unknown default:
            break
        }
    }
    
    private func addRecentlyPlayedAlbum(_ album: Album) async {
        do {
            var request = MusicCatalogResourceRequest<Album>(
                matching: \.id,
                equalTo: album.id
            )
            
            request.properties = [.artists]
            request.limit = 1
            
            guard let fullAlbum = try await request.response().items.first,
                  let artist = fullAlbum.artists?.first else {
                print("⚠️ Could not resolve artist for album: \(album.title)")
                return
            }
            
            let item = RecentlyPlayedAlbumItem(
                id: album.id.rawValue,
                artistID: artist.id.rawValue,
                title: album.title,
                artistName: artist.name
            )
            
            recentlyPlayedAlbums.removeAll { $0.id == item.id }
            recentlyPlayedAlbums.insert(item, at: 0)
            
            if recentlyPlayedAlbums.count > maxRecentlyPlayed {
                recentlyPlayedAlbums = Array(recentlyPlayedAlbums.prefix(maxRecentlyPlayed))
            }
            
            saveRecentlyPlayedAlbums()
            
        } catch {
            print("Failed to resolve artist for recently played album: \(error)")
        }
    }
    
    private func saveRecentlyPlayedAlbums() {
        let data = try? JSONEncoder().encode(recentlyPlayedAlbums)
        UserDefaults.standard.set(data, forKey: recentlyPlayedKey)
    }
    
    private func loadRecentlyPlayedAlbums() {
        guard let data = UserDefaults.standard.data(forKey: recentlyPlayedKey),
              let decoded = try? JSONDecoder().decode([RecentlyPlayedAlbumItem].self, from: data)
        else { return }
        
        self.recentlyPlayedAlbums = decoded
    }
    
    func startPlaybackTimer() {
        playbackTimer?.invalidate()
        
        playbackTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            guard let self else { return }
            
            Task { @MainActor in
                if self.appleMusicSubscription {
                    let player = ApplicationMusicPlayer.shared
                    
                    self.playbackProgress.playbackTime = player.playbackTime
                    
                    let newDuration = self.currentlyPlayingSong?.duration ?? 0
                    if self.playbackProgress.trackDuration != newDuration {
                        self.playbackProgress.trackDuration = newDuration
                    }
                    
                } else if let audioPlayer = self.audioPlayer {
                    self.playbackProgress.playbackTime = audioPlayer.currentTime().seconds
                    
                    let newDuration = audioPlayer.currentItem?.duration.seconds ?? 30
                    if self.playbackProgress.trackDuration != newDuration {
                        self.playbackProgress.trackDuration = newDuration
                    }
                }
            }
        }
    }
    
    private func loadAlbumPlayCounts() {
        guard let data = UserDefaults.standard.data(forKey: albumPlayCountsKey),
              let decoded = try? JSONDecoder().decode([String: Int].self, from: data)
        else { return }
        
        albumPlayCounts = decoded
    }
    
    private func saveAlbumPlayCounts() {
        guard let data = try? JSONEncoder().encode(albumPlayCounts) else { return }
        UserDefaults.standard.set(data, forKey: albumPlayCountsKey)
    }
    
    func mostPlayedAlbumID() -> MusicItemID? {
        guard let id = albumPlayCounts.max(by: { $0.value < $1.value })?.key else {
            return nil
        }
        
        return MusicItemID(id)
    }
    
    private func recordAlbumPlay(for song: Song) async {
        do {
            var request = MusicCatalogResourceRequest<Song>(
                matching: \.id,
                equalTo: song.id
            )
            
            request.properties = [.albums, .artists]
            request.limit = 1
            
            let response = try await request.response()
            
            guard let fullSong = response.items.first,
                  let albums = fullSong.albums,
                  let album = albums.first else {
                print("⚠️ Could not find album for \(song.title)")
                return
            }
            
            let albumID = album.id.rawValue
            
            // Record album play
            albumPlayCounts[albumID, default: 0] += 1
            saveAlbumPlayCounts()
            
            // Record artist play
            if let artist = fullSong.artists?.first {
                let artistID = artist.id.rawValue
                
                artistPlayCounts[artistID, default: 0] += 1
                saveArtistPlayCounts()
            }
            
        } catch {
            print("❌ Failed to find album for \(song.title): \(error)")
        }
    }
    
    @MainActor
    private func trackSubscriptionPlayback() async {
        guard appleMusicSubscription else { return }
        
        let player = ApplicationMusicPlayer.shared
        
        guard let currentEntry = player.queue.currentEntry else {
            subscriptionTrackingLastDate = nil
            return
        }
        
        guard case .song(let song) = currentEntry.item else {
            subscriptionTrackingLastDate = nil
            return
        }
        
        let currentTime = player.playbackTime
        let duration = song.duration ?? currentlyPlayingSong?.duration ?? 0
        
        // MARK: - New song
        if subscriptionTrackingSongID != song.id {
            subscriptionTrackingSongID = song.id
            subscriptionPlayedSeconds = 0
            subscriptionTrackingLastDate = nil
            didRecordSubscription30Seconds = false
        }
        
        // MARK: - Detect song restart
        //
        // If playback jumps backward significantly, treat it as a
        // new playback cycle. This handles:
        // - Repeat One
        // - Repeat All
        // - Manually replaying a song
        // - Restarting before 3 seconds
        //
        if duration > 0,
           subscriptionTrackingLastPlaybackTime > 3.0,
           currentTime < subscriptionTrackingLastPlaybackTime - 1.0 {
            
            subscriptionPlayedSeconds = 0
            subscriptionTrackingLastDate = nil
            didRecordSubscription30Seconds = false
        }
        
        subscriptionTrackingLastPlaybackTime = currentTime
        
        // Only count actual playing time.
        guard player.state.playbackStatus == .playing else {
            subscriptionTrackingLastDate = nil
            return
        }
        
        let now = Date()
        
        if let lastDate = subscriptionTrackingLastDate {
            let elapsed = now.timeIntervalSince(lastDate)
            
            if elapsed <= 2.0 {
                subscriptionPlayedSeconds += elapsed
            }
        }
        
        subscriptionTrackingLastDate = now
        
        // MARK: - 30 seconds reached
        if subscriptionPlayedSeconds >= 30,
           !didRecordSubscription30Seconds {
            
            didRecordSubscription30Seconds = true
            
            await recordAlbumPlay(for: song)
            
            Analytics.logEvent("song_30_seconds_played", parameters: [
                "song_id": song.id.rawValue,
                "subscription": true,
                "source": playbackSourceName
            ])
        }
    }
    
    private func saveArtistPlayCounts() {
        guard let data = try? JSONEncoder().encode(artistPlayCounts) else { return }
        UserDefaults.standard.set(data, forKey: artistPlayCountsKey)
    }
    
    private func loadArtistPlayCounts() {
        guard let data = UserDefaults.standard.data(forKey: artistPlayCountsKey),
              let decoded = try? JSONDecoder().decode([String: Int].self, from: data)
        else { return }
        
        artistPlayCounts = decoded
    }
    
    func startFavoritesShuffle() {
        isFavoritesShuffle = true
    }
    
    func stopFavoritesShuffle() {
        isFavoritesShuffle = false
    }
}
