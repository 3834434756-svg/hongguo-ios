import Foundation
import AVFoundation
import Combine

@MainActor
final class PlayerSession: ObservableObject {
    let detail: DramaDetail
    let app: AppModel
    let recordsLocalHistory: Bool
    @Published private(set) var index: Int
    @Published private(set) var playID = UUID()
    private(set) var switchedEpisode = false
    @Published private(set) var player: AVPlayer?
    @Published private(set) var preparing = false
    @Published private(set) var stage = ""
    @Published private(set) var progress: Double = 0
    @Published private(set) var error: String?
    @Published private(set) var isPlaying = false
    @Published private(set) var buffering = false
    @Published private(set) var position: Double = 0
    @Published private(set) var duration: Double = 0
    @Published private(set) var rendered = false
    /// True during seamless auto-next or quality switch while keeping the previous frame visible.
    @Published private(set) var seamlessTransition = false
    @Published private(set) var holding = false
    @Published private(set) var endMessage: String?
    /// Transient notice shown once when a manually selected quality fell back to the closest available track.
    @Published private(set) var qualityNotice: String?
    /// The picture's display size; zero until the first video format is known.
    @Published private(set) var videoSize: CGSize = .zero
    private var finished = false
    @Published var scrubbing = false
    @Published var previewPosition: Double = 0
    private var queuePlayer: AVQueuePlayer?
    private var activeItem: AVPlayerItem?
    private var surfaceDisplayed = false
    private var desiredAutoPlay = true
    private var requestTask: Task<Void, Never>?
    private var qualityNoticeTask: Task<Void, Never>?
    private var warmSource: Task<VideoTrack, Error>?
    private var warmTask: Task<Void, Never>?
    private var warmURL: URL?
    private var warmDefinition = ""
    private var warmEpisodeID: String?
    private var warmQuality = ""
    private var queuedItem: AVPlayerItem?
    private var queuedURL: URL?
    private var queuedDefinition = ""
    private var queuedEpisodeID: String?
    private var queuedQuality = ""
    private var currentURL: URL?
    private var currentStream: ProgressivePlayback?
    private var periodic: Any?
    private var playerObservations: [NSKeyValueObservation] = []
    private var itemObservations: [NSKeyValueObservation] = []
    private var itemNotifications: [NSObjectProtocol] = []
    private var interruptionObserver: NSObjectProtocol?
    private var prefetchStarted = false
    private var stopped = false
    private var lastSave = Date.distantPast
    private var resumeAfterGesture = false
    /// Set by the player screen: manual episode changes slide like a page instead of cutting. Cleared on stop to break the cycle.
    var onSlide: (@MainActor (Int) -> Void)?
    private let initialPosition: Double
    private let accountToken: UUID
    private let historyOwner: String?
    private var historyStore: LibraryStore? {
        guard historyOwner == AccountService.shared.historyOwner,
              historyOwner == nil || accountToken == AccountService.shared.playbackToken,
              recordsLocalHistory || historyOwner != nil else { return nil }
        return app.library.historyStore(for: historyOwner)
    }
    var episode: Episode { detail.episodes[index] }
    var holdSpeed: Float { PlaybackSpeed.holdRate(for: app.speed) }

    init(request: PlaybackRequest, app: AppModel) {
        detail = request.detail; index = request.index; initialPosition = request.position
        recordsLocalHistory = request.recordsLocalHistory; self.app = app
        accountToken = AccountService.shared.playbackToken
        historyOwner = AccountService.shared.historyOwner
    }

    func start() { stopped = false; load(index: index, startAt: initialPosition) }

    func surfaceDisplayChanged(_ ready: Bool) {
        surfaceDisplayed = ready
        if ready, activeItem != nil {
            firstFrame(ticket: playID)
        }
    }

    func load(index target: Int, startAt: Double? = nil, autoPlay: Bool = true, seamless: Bool = false, checkQualityFallback: String? = nil) {
        guard detail.episodes.indices.contains(target), !stopped else { return }
        saveProgress(flush: true)
        requestTask?.cancel()
        let nextEpisode = detail.episodes[target]
        let seriesID = detail.drama.id
        let requestedQuality = app.playbackQuality

        // Transfer a matching preloaded item/source (either already queued or still warming) when quality matches.
        var preparedURL: URL?
        var preparedDefinition = ""
        var source: Task<VideoTrack, Error>?
        if queuedEpisodeID == nextEpisode.id, queuedQuality == requestedQuality, let url = queuedURL {
            if let queued = queuedItem { queuePlayer?.remove(queued) }
            queuePlayer?.actionAtItemEnd = .pause
            preparedURL = url
            preparedDefinition = queuedDefinition
            queuedItem = nil; queuedURL = nil; queuedDefinition = ""; queuedEpisodeID = nil; queuedQuality = ""
        } else if warmEpisodeID == nextEpisode.id, warmQuality == requestedQuality {
            preparedURL = warmURL
            preparedDefinition = warmDefinition
            source = warmSource
            warmURL = nil; warmDefinition = ""; warmSource = nil
        }
        cancelWarm()

        let keepVisibleFrame = seamless && queuePlayer != nil && surfaceDisplayed
        detachActiveItemObservers()
        if keepVisibleFrame {
            queuePlayer?.pause()
            currentStream?.pause()
            isPlaying = false
        } else {
            releaseActiveMedia(clearPlayerItem: true)
        }

        let sameEpisode = target == index
        switchedEpisode = !sameEpisode
        seamlessTransition = keepVisibleFrame
        desiredAutoPlay = autoPlay
        index = target; playID = UUID(); resumeAfterGesture = false
        let ticket = playID
        let saved = startAt ?? historyStore?.progress(for: seriesID).flatMap { !$0.completed && $0.episodeID == nextEpisode.id ? $0.position : nil } ?? 0
        position = saved; previewPosition = saved
        if !(keepVisibleFrame && sameEpisode) { duration = 0 }
        preparing = true; stage = "正在获取播放地址"; progress = 0; error = nil
        rendered = false; endMessage = nil; holding = false; scrubbing = false; prefetchStarted = false; finished = false
        if !keepVisibleFrame { videoSize = .zero }

        let prepared = preparedURL
        requestTask = Task { [weak self] in
            do {
                let item: AVPlayerItem
                var newURL: URL?
                var newStream: ProgressivePlayback?
                let actualDefinition: String
                if let prepared {
                    guard let self, self.playID == ticket, !self.stopped, !Task.isCancelled else { await MediaPreparer.shared.unpin(prepared); return }
                    newURL = prepared
                    actualDefinition = preparedDefinition
                    self.progress = 1
                    item = AVPlayerItem(url: prepared)
                } else {
                    let track: VideoTrack
                    if let source, let preloaded = await withTaskCancellationHandler(operation: {
                        try? await source.value
                    }, onCancel: { source.cancel() }) {
                        track = preloaded
                    } else {
                        try Task.checkCancellation()
                        track = try await DramaAPI.shared.track(episodeID: nextEpisode.id, seriesID: seriesID, quality: requestedQuality)
                    }
                    try Task.checkCancellation()
                    actualDefinition = track.definition
                    if let url = try await MediaPreparer.shared.cachedPlayback(track: track, episodeID: nextEpisode.id) {
                        await MediaPreparer.shared.pin(url)
                        guard let self, self.playID == ticket, !self.stopped, !Task.isCancelled else { await MediaPreparer.shared.unpin(url); return }
                        newURL = url
                        self.progress = 1
                        item = AVPlayerItem(url: url)
                    } else {
                        let stream = try await ProgressivePlayback.open(track: track, episodeID: nextEpisode.id) { [weak self] name, fraction in
                            Task { @MainActor in guard let self, self.playID == ticket, !self.stopped else { return }; self.stage = name; self.progress = fraction.isFinite ? min(max(fraction, 0), 1) : 0 }
                        }
                        guard let self, self.playID == ticket, !self.stopped, !Task.isCancelled else { stream.close(); return }
                        newStream = stream
                        item = AVPlayerItem(asset: stream.asset)
                        item.preferredForwardBufferDuration = 3
                    }
                }
                guard let self, self.playID == ticket, !self.stopped, !Task.isCancelled else {
                    newStream?.close()
                    if let newURL { await MediaPreparer.shared.unpin(newURL) }
                    return
                }
                if let requested = checkQualityFallback,
                   let notice = PlaybackQuality.fallbackNotice(requested: requested, actualDefinition: actualDefinition) {
                    self.showQualityNotice(notice)
                }
                self.install(item: item, startAt: saved, autoPlay: autoPlay, ticket: ticket, newStream: newStream, newURL: newURL)
            } catch is CancellationError {
                if let prepared { await MediaPreparer.shared.unpin(prepared) }
            } catch {
                guard let self, self.playID == ticket, !self.stopped else { return }
                self.seamlessTransition = false
                self.preparing = false; self.error = friendlyError(error); self.stage = "准备失败"
            }
        }
    }

    private func ensureQueuePlayer() -> AVQueuePlayer {
        if let queuePlayer { return queuePlayer }
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
        try? AVAudioSession.sharedInstance().setActive(true)
        let next = AVQueuePlayer()
        next.actionAtItemEnd = .pause
        queuePlayer = next
        player = next
        playerObservations = [
            next.observe(\.timeControlStatus, options: [.initial, .new]) { [weak self] player, _ in
                let status = player.timeControlStatus
                Task { @MainActor in
                    guard let self, self.queuePlayer != nil else { return }
                    self.isPlaying = status == .playing
                    self.buffering = status == .waitingToPlayAtSpecifiedRate
                    if !self.isPlaying { self.endHold() }
                    if self.isPlaying, self.surfaceDisplayed, self.activeItem?.status == .readyToPlay {
                        self.firstFrame(ticket: self.playID)
                    }
                }
            },
            next.observe(\.currentItem, options: [.new]) { [weak self] _, _ in
                Task { @MainActor in
                    guard let self, let qp = self.queuePlayer, let queued = self.queuedItem,
                          qp.currentItem === queued, self.activeItem !== queued else { return }
                    self.adoptQueuedNext()
                }
            },
        ]
        periodic = next.addPeriodicTimeObserver(forInterval: CMTime(seconds: 0.5, preferredTimescale: 600), queue: .main) { [weak self] time in
            Task { @MainActor in
                guard let self, self.activeItem != nil, !self.preparing else { return }
                let now = time.seconds
                if now.isFinite { self.position = max(0, now) }
                let total = self.queuePlayer?.currentItem?.duration.seconds ?? 0
                if total.isFinite && total > 0 { self.duration = total }
                if self.surfaceDisplayed, self.activeItem?.status == .readyToPlay, (self.isPlaying || !self.desiredAutoPlay) {
                    self.firstFrame(ticket: self.playID)
                }
                if Date().timeIntervalSince(self.lastSave) > 5 { self.saveProgress() }
                self.prefetchIfReady()
            }
        }
        interruptionObserver = NotificationCenter.default.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.pause(); self?.saveProgress(flush: true) }
        }
        return next
    }

    private func install(item: AVPlayerItem, startAt: Double, autoPlay: Bool, ticket: UUID,
                         newStream: ProgressivePlayback?, newURL: URL?) {
        let qp = ensureQueuePlayer()
        releaseActiveMedia(clearPlayerItem: false)
        currentStream = newStream
        currentURL = newURL
        activeItem = item
        qp.automaticallyWaitsToMinimizeStalling = currentStream == nil
        qp.actionAtItemEnd = .pause
        preparing = false; buffering = autoPlay
        attachObservers(to: item, ticket: ticket)
        // Clear any leftover items in the queue before replacing current item.
        for existing in qp.items() where existing !== qp.currentItem { qp.remove(existing) }
        qp.replaceCurrentItem(with: item)
        if startAt > 0.01 {
            let target = CMTime(seconds: startAt, preferredTimescale: 600)
            qp.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
                Task { @MainActor in
                    guard let self, self.playID == ticket, !self.stopped else { return }
                    if autoPlay { self.queuePlayer?.playImmediately(atRate: self.app.speed) }
                    else { self.queuePlayer?.pause(); self.buffering = false; if self.surfaceDisplayed, self.activeItem?.status == .readyToPlay { self.firstFrame(ticket: ticket) } }
                }
            }
        } else if autoPlay {
            qp.playImmediately(atRate: app.speed)
        } else {
            qp.pause()
            buffering = false
        }
    }

    private func attachObservers(to item: AVPlayerItem, ticket: UUID) {
        detachActiveItemObservers()
        itemObservations = [
            item.observe(\.status, options: [.initial, .new]) { [weak self] item, _ in
                let status = item.status
                let length = item.duration.seconds
                Task { @MainActor in
                    guard let self, self.playID == ticket else { return }
                    if status == .failed {
                        self.seamlessTransition = false
                        self.error = "视频播放失败，请重试或选择其他集。"
                        self.buffering = false; self.isPlaying = false
                        return
                    }
                    if length.isFinite && length > 0 { self.duration = length }
                    if status == .readyToPlay, self.surfaceDisplayed, (self.isPlaying || !self.desiredAutoPlay) {
                        self.firstFrame(ticket: ticket)
                    }
                }
            },
            item.observe(\.presentationSize, options: [.initial, .new]) { [weak self] item, _ in
                let size = item.presentationSize
                Task { @MainActor in
                    guard let self, self.playID == ticket, size.width > 0, size.height > 0 else { return }
                    self.videoSize = size
                }
            },
        ]
        itemNotifications = [
            NotificationCenter.default.addObserver(forName: .AVPlayerItemDidPlayToEndTime, object: item, queue: .main) { [weak self] _ in
                Task { @MainActor in
                    guard let self, self.playID == ticket else { return }
                    self.ended()
                }
            },
            NotificationCenter.default.addObserver(forName: .AVPlayerItemFailedToPlayToEndTime, object: item, queue: .main) { [weak self] _ in
                Task { @MainActor in
                    guard let self, self.playID == ticket else { return }
                    self.seamlessTransition = false
                    self.error = "视频播放中断，请重试或选择其他集。"
                    self.pause()
                }
            },
        ]
    }

    func firstFrame(ticket: UUID) {
        guard ticket == playID, !rendered, let player, !stopped else { return }
        rendered = true; seamlessTransition = false; buffering = false
        recordHistoryStart(using: player)
    }

    private func recordHistoryStart(using player: AVPlayer) {
        if let historyStore {
            let value = player.currentTime().seconds
            historyStore.record(drama: detail.drama, episode: episode, position: value.isFinite ? max(0, value) : position)
            historyStore.flush()
        }
    }

    func toggle() {
        if finished { load(index: index, startAt: 0, autoPlay: true, seamless: true) }
        else if isPlaying || (player?.rate ?? 0) > 0 { pause() }
        else { endHold(); endMessage = nil; desiredAutoPlay = true; currentStream?.resume(); player?.playImmediately(atRate: app.speed) }
    }
    func pause() { endHold(); desiredAutoPlay = false; player?.pause(); currentStream?.pause(); isPlaying = false; saveProgress(flush: true) }
    /// A drag across the full width moves through the whole episode, or through this much of a longer one.
    nonisolated static let dragSeekSpan: Double = 180
    /// Where a sideways drag of `fraction` of the width (negative to the left) lands from `start`, held a second short of the end.
    nonisolated static func dragSeekTarget(start: Double, duration: Double, fraction: Double) -> Double {
        guard duration > 0 else { return start }
        return min(max(0, start + min(duration, dragSeekSpan) * fraction), max(0, duration - 1))
    }
    /// A sideways drag across the picture previews like the slider; releasing seeks only when the position really moved.
    func beginDragSeek() -> Bool {
        // A seek starts from a hold, so a hold speed in progress is ended (by setSeeking) rather than refused.
        guard player != nil, rendered, !scrubbing, duration > 0, error == nil else { return false }
        setSeeking(true); return true
    }
    func endDragSeek(from start: Double, commit: Bool) {
        guard scrubbing else { return }
        if commit, abs(previewPosition - start) > 0.2 { setSeeking(false) } else { scrubbing = false }
    }
    func setSpeed(_ speed: Float) {
        let normalized = PlaybackSpeed.normalize(speed)
        app.speed = normalized; holding = false
        if isPlaying { player?.rate = normalized }
    }
    func setQuality(_ quality: String) {
        let normalized = PlaybackQuality.normalize(quality)
        guard app.playbackQuality != normalized else { return }
        let currentPos: Double
        if finished {
            currentPos = 0
        } else if let seconds = player?.currentTime().seconds, seconds.isFinite {
            currentPos = max(0, seconds)
        } else {
            currentPos = position
        }
        let shouldAutoPlay = finished || isPlaying || (player?.rate ?? 0) > 0 || preparing
        app.playbackQuality = normalized
        cancelWarm()
        prefetchStarted = false
        load(index: index, startAt: currentPos, autoPlay: shouldAutoPlay, seamless: true, checkQualityFallback: normalized)
    }
    func beginHold() { guard isPlaying, rendered, !scrubbing, !holding else { return }; holding = true; player?.rate = holdSpeed; Haptics.holdSpeedBegan() }
    func endHold() { guard holding else { return }; holding = false; if (player?.rate ?? 0) > 0 { player?.rate = app.speed } }
    func setSeeking(_ editing: Bool) {
        endHold()
        if editing { previewPosition = position; scrubbing = true }
        else { scrubbing = false; finished = false; endMessage = nil; player?.seek(to: CMTime(seconds: max(0, previewPosition), preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero); position = previewPosition; saveProgress() }
    }
    func next() { guard index + 1 < detail.episodes.count else { endMessage = "已到最后一集"; return }; go(to: index + 1) }
    func previous() { guard index > 0 else { endMessage = "已经是第一集"; return }; go(to: index - 1) }
    /// Manual buttons, swipe and the episode sheet switch through here, sliding like a user swipe when a screen is attached.
    func go(to target: Int) {
        guard detail.episodes.indices.contains(target), target != index, !stopped else { return }
        if let onSlide { onSlide(target) } else { load(index: target, startAt: 0) }
    }
    /// A page drag or slide pauses the picture without changing the user's pause intent; coming back to the same episode resumes it.
    func holdForGesture() {
        endHold()
        if !resumeAfterGesture { resumeAfterGesture = isPlaying || (player?.rate ?? 0) > 0 }
        player?.pause()
    }
    func releaseGesture() {
        let resume = resumeAfterGesture; resumeAfterGesture = false
        guard resume, !stopped, !finished, error == nil, let player else { return }
        endMessage = nil; player.playImmediately(atRate: app.speed)
    }
    func retry() { load(index: index, startAt: finished ? 0 : position, autoPlay: true, seamless: false) }
    func suspend() {
        resumeAfterGesture = false; pause(); saveProgress(flush: true); cancelWarm()
        if preparing { requestTask?.cancel(); playID = UUID(); preparing = false; seamlessTransition = false; error = "播放准备已暂停，回到前台后可重试。" }
    }
    func preferencesChanged() {
        if !app.preloadNext {
            cancelWarm()
            prefetchStarted = false
        } else {
            syncQueuedNextItem()
        }
    }

    private func showQualityNotice(_ text: String) {
        qualityNoticeTask?.cancel()
        qualityNotice = text
        qualityNoticeTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2.6))
            guard !Task.isCancelled else { return }
            self?.qualityNotice = nil
        }
    }

    private func recordEpisodeCompletion() {
        if rendered {
            AccountService.shared.observePlayback(drama: detail.drama, episode: episode, position: duration, duration: duration, token: accountToken, force: true)
            if let historyStore {
                historyStore.updatePosition(dramaID: detail.drama.id, episodeID: episode.id, position: 0, completed: true)
                historyStore.flush()
            }
        }
    }

    private func adoptQueuedNext() {
        guard !stopped, app.autoNext, let qp = queuePlayer, let nextItem = queuedItem,
              index + 1 < detail.episodes.count,
              queuedEpisodeID == detail.episodes[index + 1].id else { return }
        recordEpisodeCompletion()
        endHold()
        let nextURL = queuedURL
        queuedItem = nil; queuedURL = nil; queuedDefinition = ""; queuedEpisodeID = nil; queuedQuality = ""
        cancelWarm()
        releaseActiveMedia(clearPlayerItem: false)

        currentURL = nextURL
        activeItem = nextItem
        switchedEpisode = true
        seamlessTransition = false
        index += 1
        playID = UUID()
        let ticket = playID
        position = 0
        let length = nextItem.duration.seconds
        duration = (length.isFinite && length > 0) ? length : 0
        previewPosition = 0
        preparing = false; buffering = false; error = nil
        rendered = true; endMessage = nil; holding = false; scrubbing = false; prefetchStarted = false; finished = false
        desiredAutoPlay = true
        let size = nextItem.presentationSize
        if size.width > 0, size.height > 0 { videoSize = size }
        qp.automaticallyWaitsToMinimizeStalling = true
        qp.actionAtItemEnd = .pause
        attachObservers(to: nextItem, ticket: ticket)
        if qp.rate != app.speed { qp.playImmediately(atRate: app.speed) }
        recordHistoryStart(using: qp)
    }

    private func ended() {
        // If AVQueuePlayer already advanced to the preloaded next item, adopt it seamlessly without black frames.
        if let qp = queuePlayer, let queued = queuedItem, qp.currentItem === queued {
            adoptQueuedNext()
            return
        }
        recordEpisodeCompletion()
        endHold(); isPlaying = false; position = 0; finished = true
        if index + 1 < detail.episodes.count {
            if app.autoNext {
                // Seamless auto-next: reuse the player and hold the last frame instead of sliding to a placeholder.
                load(index: index + 1, startAt: 0, autoPlay: true, seamless: true)
            } else {
                endMessage = "本集已播完，上滑观看下一集"
            }
        } else {
            endMessage = "已播完最后一集"
            Task { await advanceSeason() }
        }
    }

    /// After the last episode, continues with the next season when it is on line and autoplay is on.
    private func advanceSeason() async {
        guard let works = try? await DramaAPI.shared.related(id: detail.drama.id), let next = RelatedWorks.nextSeason(works), !stopped, finished else { return }
        if next.upcoming {
            let release = (try? await DramaAPI.shared.upcomingRelease(id: next.id, title: next.drama.title)) ?? ""
            guard !stopped, finished else { return }
            endMessage = "已播完最后一集，\(next.season)\(release.isEmpty ? "待上线" : release)，可在详情页预约"
        }
        else if app.autoNext { app.play(next.drama) }
        else { endMessage = "已播完最后一集，\(next.season)可在详情页观看" }
    }

    private func prefetchIfReady() {
        guard app.preloadNext, rendered, isPlaying, !prefetchStarted, index + 1 < detail.episodes.count,
              currentStream == nil || progress >= 0.999 else { return }
        prefetchStarted = true
        let next = detail.episodes[index + 1], ticket = playID, quality = app.playbackQuality
        let source = Task { [seriesID = detail.drama.id] in
            try await DramaAPI.shared.track(episodeID: next.id, seriesID: seriesID, quality: quality)
        }
        warmEpisodeID = next.id
        warmQuality = quality
        warmSource = source
        warmTask = Task { [weak self] in
            do {
                let track = try await source.value
                try Task.checkCancellation()
                let url = try await MediaPreparer.shared.prepare(track: track, episodeID: next.id) { _, _ in }
                try Task.checkCancellation()
                await MediaPreparer.shared.pin(url)
                guard let self, self.playID == ticket, !self.stopped, !Task.isCancelled,
                      self.app.preloadNext, self.app.playbackQuality == quality else {
                    await MediaPreparer.shared.unpin(url); return
                }
                self.warmURL = url
                self.warmDefinition = track.definition
                self.syncQueuedNextItem()
            } catch { }
        }
    }

    /// Enqueues the prepared next episode directly into AVQueuePlayer when autoNext is on, or removes it when turned off.
    private func syncQueuedNextItem() {
        guard let qp = queuePlayer else { return }
        if !app.autoNext {
            if let queued = queuedItem {
                qp.remove(queued)
                qp.actionAtItemEnd = .pause
                if app.preloadNext, let url = queuedURL, queuedQuality == app.playbackQuality {
                    warmURL = url; warmDefinition = queuedDefinition; warmEpisodeID = queuedEpisodeID; warmQuality = queuedQuality
                } else if let url = queuedURL {
                    Task { await MediaPreparer.shared.unpin(url) }
                }
                queuedItem = nil; queuedURL = nil; queuedDefinition = ""; queuedEpisodeID = nil; queuedQuality = ""
            }
            return
        }
        guard queuedItem == nil, index + 1 < detail.episodes.count,
              let current = activeItem, qp.currentItem === current,
              let url = warmURL, warmEpisodeID == detail.episodes[index + 1].id,
              warmQuality == app.playbackQuality else { return }
        let nextItem = AVPlayerItem(url: url)
        guard qp.canInsert(nextItem, after: current) else { return }
        qp.insert(nextItem, after: current)
        qp.actionAtItemEnd = .advance
        queuedItem = nextItem
        queuedURL = url
        queuedDefinition = warmDefinition
        queuedEpisodeID = warmEpisodeID
        queuedQuality = warmQuality
        warmURL = nil
        warmDefinition = ""
    }

    private func cancelWarm() {
        warmSource?.cancel(); warmSource = nil
        warmTask?.cancel(); warmTask = nil
        if let url = warmURL { Task { await MediaPreparer.shared.unpin(url) } }
        warmURL = nil; warmDefinition = ""; warmEpisodeID = nil; warmQuality = ""
        if let queued = queuedItem { queuePlayer?.remove(queued) }
        queuePlayer?.actionAtItemEnd = .pause
        if let url = queuedURL { Task { await MediaPreparer.shared.unpin(url) } }
        queuedItem = nil; queuedURL = nil; queuedDefinition = ""; queuedEpisodeID = nil; queuedQuality = ""
    }

    private func saveProgress(flush: Bool = false) {
        guard rendered, !finished else { return }
        let value = player?.currentTime().seconds ?? position
        let current = value.isFinite ? max(0, value) : position
        if let historyStore {
            historyStore.updatePosition(dramaID: detail.drama.id, episodeID: episode.id, position: current)
            if flush { historyStore.flush() }
        }
        AccountService.shared.observePlayback(drama: detail.drama, episode: episode, position: current, duration: duration, token: accountToken, force: flush)
        lastSave = Date()
    }

    private func detachActiveItemObservers() {
        itemObservations.removeAll()
        itemNotifications.forEach { NotificationCenter.default.removeObserver($0) }
        itemNotifications.removeAll()
    }

    private func releaseActiveMedia(clearPlayerItem: Bool) {
        endHold()
        detachActiveItemObservers()
        activeItem = nil
        if clearPlayerItem {
            queuePlayer?.pause()
            queuePlayer?.removeAllItems()
            isPlaying = false; buffering = false
        }
        currentStream?.close(); currentStream = nil
        if let url = currentURL { Task { await MediaPreparer.shared.unpin(url) } }
        currentURL = nil
    }

    private func releasePlayer() {
        releaseActiveMedia(clearPlayerItem: true)
        if let periodic, let queuePlayer { queuePlayer.removeTimeObserver(periodic) }; periodic = nil
        playerObservations.removeAll()
        if let interruptionObserver { NotificationCenter.default.removeObserver(interruptionObserver) }; interruptionObserver = nil
        queuePlayer?.replaceCurrentItem(with: nil)
        queuePlayer = nil
        player = nil
        surfaceDisplayed = false
    }

    func stop() {
        guard !stopped else { return }
        saveProgress(flush: true)
        stopped = true; onSlide = nil; resumeAfterGesture = false
        requestTask?.cancel(); requestTask = nil
        qualityNoticeTask?.cancel(); qualityNoticeTask = nil; qualityNotice = nil
        cancelWarm()
        playID = UUID()
        releasePlayer()
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }
}
