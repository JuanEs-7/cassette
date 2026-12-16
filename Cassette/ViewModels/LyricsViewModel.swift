// Cassette — Music client for Subsonic/OpenSubsonic servers
// Copyright (C) 2026 Mathieu Dubart
// Licensed under the Mozilla Public License 2.0.
// See LICENSE file in the project root for full license information.

import Foundation
import NaturalLanguage
import SwiftUI
import SwiftSonic

@Observable
@MainActor
final class LyricsViewModel {
    private let lyricsService: LyricsService
    private let playerService: any PlayerServiceProtocol
    private let playerState: PlayerState
    /// Readable so the view can tell one song's view model from the next: a new instance arrives
    /// without the view appearing again, and that difference is what has to be noticed.
    let songId: String
    private let serverId: UUID

    private(set) var state: State = .loading
    private(set) var currentLineIndex: Int?
    private(set) var availableLanguages: [String] = []
    var selectedLanguage: String?
    var autoScrollEnabled: Bool = true
    private(set) var isUserScrolling: Bool = false

    // MARK: - Translation state

    private static let translationEnabledKey = "cassette.lyrics.translationEnabled"

    private(set) var isTranslationEnabled: Bool
    private(set) var translationState: TranslationState = .idle
    private(set) var detectedSourceLanguageCode: String?
    private(set) var translationRequestId: UUID?
    let targetLanguageIdentifier: String

    /// The pending translation preparation task (server match / SwiftData cache / detection).
    /// Exposed so tests can await completion deterministically without sleeping.
    private(set) var translationPrepTask: Task<Void, Never>?

    private var lyricsList: LyricsList?
    private var trackingTimer: Timer?
    /// The pending auto-scroll resume. Exposed so a caller can await the reset rather than
    /// wait out `resumeDelay` and hope the continuation has been scheduled.
    private(set) var resumeTask: Task<Void, Never>?

    /// How long after the user stops scrolling before auto-scroll resumes. Injected so tests
    /// exercise the behaviour without spending the real delay.
    private let resumeDelay: Duration
    private var isShown = false

    nonisolated enum State: Equatable {
        case loading
        case loaded(StructuredLyrics)
        case empty
        case unsupported
        case error(String)
    }

    nonisolated enum TranslationState: Equatable, Sendable {
        case idle
        case translating
        case translated([String])
        case sameLanguage
        case unavailable(String)
    }

    init(
        songId: String,
        serverId: UUID,
        lyricsService: LyricsService,
        playerService: any PlayerServiceProtocol,
        playerState: PlayerState,
        resumeDelay: Duration = .seconds(3),
        targetLanguageIdentifier: String = Locale.current.language.languageCode?.identifier ?? "en",
        translationEnabled: Bool? = nil
    ) {
        self.songId = songId
        self.serverId = serverId
        self.lyricsService = lyricsService
        self.playerService = playerService
        self.playerState = playerState
        self.resumeDelay = resumeDelay
        self.targetLanguageIdentifier = targetLanguageIdentifier
        self.isTranslationEnabled = translationEnabled
            ?? UserDefaults.standard.bool(forKey: Self.translationEnabledKey)
    }

    // MARK: - Load

    func load() async {
        state = .loading
        do {
            let list = try await lyricsService.fetchLyrics(forSongId: songId, serverId: serverId)
            lyricsList = list
            applyCurrentLanguage()
        } catch LyricsError.notSupportedByServer {
            state = .unsupported
        } catch LyricsError.notFound {
            state = .empty
        } catch let error as LyricsError {
            state = .error(networkErrorMessage(from: error))
        } catch {
            state = .error(error.localizedDescription)
        }
    }

    // MARK: - Line tracking

    func update(elapsedMs: Int) {
        guard case .loaded(let structured) = state, structured.synced else {
            currentLineIndex = nil
            return
        }
        let adjustedMs = elapsedMs - structured.offset
        var newIndex: Int? = nil
        for (index, line) in structured.line.enumerated() {
            guard let start = line.start else { continue }
            if start <= adjustedMs {
                newIndex = index
            } else {
                break
            }
        }
        if newIndex != currentLineIndex {
            currentLineIndex = newIndex
        }
    }

    // MARK: - Seek

    func userTapped(lineIndex: Int) {
        guard case .loaded(let structured) = state, structured.synced else { return }
        guard lineIndex < structured.line.count else { return }
        guard let startMs = structured.line[lineIndex].start else { return }
        let targetSeconds = TimeInterval(startMs + structured.offset) / 1000.0
        Task { [weak self] in
            await self?.playerService.seek(to: targetSeconds)
        }
    }

    // MARK: - Auto-scroll

    func userStartedScrolling() {
        isUserScrolling = true
        resumeTask?.cancel()
        resumeTask = Task { [weak self, resumeDelay] in
            try? await Task.sleep(for: resumeDelay)
            guard !Task.isCancelled else { return }
            self?.isUserScrolling = false
        }
    }

    func userStoppedScrolling() {
        userStartedScrolling()
    }

    // MARK: - Translation

    /// Active translated lines aligned 1:1 with the displayed lyrics when translation is toggled on.
    var translatedLines: [String]? {
        guard isTranslationEnabled, case .translated(let lines) = translationState else {
            return nil
        }
        return lines
    }

    /// Currently loaded `StructuredLyrics`, if any.
    var currentStructuredLyrics: StructuredLyrics? {
        if case .loaded(let structured) = state { return structured }
        return nil
    }

    /// Toggles bilingual lyrics translation and persists the preference across songs.
    func toggleTranslation() {
        isTranslationEnabled.toggle()
        UserDefaults.standard.set(isTranslationEnabled, forKey: Self.translationEnabledKey)

        if isTranslationEnabled {
            if case .translated = translationState { return }
            translationPrepTask?.cancel()
            translationPrepTask = Task { [weak self] in
                await self?.prepareTranslationIfNeeded()
            }
        } else {
            translationPrepTask?.cancel()
            translationPrepTask = nil
            if case .translating = translationState {
                translationState = .idle
            } else if case .unavailable = translationState {
                translationState = .idle
            }
        }
    }

    /// Resolves translation in priority order:
    /// 1. Same-language short-circuit
    /// 2. Server-provided second language track from Navidrome/OpenSubsonic
    /// 3. Offline SwiftData cache (`CachedTranslatedLyrics`)
    /// 4. Signals `LyricsView` to run Apple's on-device `Translation` framework
    func prepareTranslationIfNeeded() async {
        guard isTranslationEnabled, case .loaded(let structured) = state else { return }
        guard !structured.line.isEmpty else {
            translationState = .idle
            return
        }

        let serverLang = LyricsService.baseLanguageCode(structured.lang)
        let sourceLang = serverLang.isEmpty
            ? Self.detectLanguageCode(for: structured.line)
            : serverLang
        detectedSourceLanguageCode = sourceLang.isEmpty ? nil : sourceLang

        let targetBase = LyricsService.baseLanguageCode(targetLanguageIdentifier)
        if !sourceLang.isEmpty && !targetBase.isEmpty && sourceLang == targetBase {
            translationState = .sameLanguage
            return
        }

        if let list = lyricsList,
           let serverLines = lyricsService.serverTranslationLines(
               from: list,
               primary: structured,
               targetLanguageCode: targetLanguageIdentifier
           ) {
            guard !Task.isCancelled else { return }
            translationState = .translated(serverLines)
            return
        }

        let cacheSourceKey = sourceLang.isEmpty ? "auto" : sourceLang
        let cacheTargetKey = targetBase.isEmpty ? targetLanguageIdentifier.lowercased() : targetBase
        if let cached = await lyricsService.cachedTranslation(
            forSongId: songId,
            serverId: serverId,
            sourceLanguage: cacheSourceKey,
            targetLanguage: cacheTargetKey,
            expectedLineCount: structured.line.count
        ) {
            guard !Task.isCancelled else { return }
            translationState = .translated(cached)
            return
        }

        guard !Task.isCancelled else { return }
        translationState = .translating
        translationRequestId = UUID()
    }

    /// Stores the on-device Apple Translation output and persists it to SwiftData for offline playback.
    func applyOnDeviceTranslation(_ lines: [String], expectedSongId: String) async {
        guard expectedSongId == songId,
              case .loaded(let structured) = state,
              lines.count == structured.line.count else {
            return
        }
        translationState = .translated(lines)

        let cacheSourceKey = detectedSourceLanguageCode.flatMap { $0.isEmpty ? nil : $0 } ?? "auto"
        let targetBase = LyricsService.baseLanguageCode(targetLanguageIdentifier)
        let cacheTargetKey = targetBase.isEmpty ? targetLanguageIdentifier.lowercased() : targetBase
        await lyricsService.persistTranslation(
            lines,
            forSongId: songId,
            serverId: serverId,
            sourceLanguage: cacheSourceKey,
            targetLanguage: cacheTargetKey
        )
    }

    /// Records a non-fatal translation error (e.g., user declined language download or unsupported pair).
    func markTranslationUnavailable(_ message: String, expectedSongId: String) {
        guard expectedSongId == songId else { return }
        translationState = .unavailable(message)
    }

    nonisolated static func detectLanguageCode(for lines: [Line]) -> String {
        let sample = lines
            .map { $0.value.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .prefix(40)
            .joined(separator: "\n")
        guard !sample.isEmpty else { return "" }
        let recognizer = NLLanguageRecognizer()
        recognizer.processString(sample)
        guard let dominant = recognizer.dominantLanguage, dominant != .undetermined else {
            return ""
        }
        return LyricsService.baseLanguageCode(dominant.rawValue)
    }

    // MARK: - Language selection

    func selectLanguage(_ lang: String) {
        guard selectedLanguage != lang else { return }
        selectedLanguage = lang
        currentLineIndex = nil
        applyCurrentLanguage()
    }

    // MARK: - Timer lifecycle

    /// True while playback is playing. Exposed so the lyrics view can reconcile tracking on play/pause.
    var isPlaying: Bool { playerState.playbackState == .playing }

    private var hasSyncedLyrics: Bool {
        if case .loaded(let structured) = state { return structured.synced }
        return false
    }

    /// Called when the lyrics view appears/disappears. The auto-scroll resume task is torn down on hide.
    func setVisible(_ visible: Bool) {
        isShown = visible
        if !visible {
            resumeTask?.cancel()
            resumeTask = nil
        }
        reconcileTracking()
    }

    /// Single source of truth for the 10 Hz line-tracking timer: it runs ONLY while the lyrics are
    /// visible AND playback is playing AND the current lyrics are time-synced. The timer is never started
    /// at init; it is torn down the instant any condition goes false (hide, pause, unsynced) so a paused or
    /// hidden player does no per-tick work. Idempotent — safe to call on any condition change.
    func reconcileTracking() {
        if isShown && isPlaying && hasSyncedLyrics {
            startTimer()
        } else {
            stopTimer()
        }
    }

    private func startTimer() {
        guard trackingTimer == nil else { return }
        trackingTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.update(elapsedMs: Int(self.playerState.position * 1000))
            }
        }
    }

    private func stopTimer() {
        trackingTimer?.invalidate()
        trackingTimer = nil
    }

    // MARK: - Private helpers

    private func applyCurrentLanguage() {
        guard let list = lyricsList else { return }
        var seen = Set<String>()
        availableLanguages = list.structuredLyrics
            .compactMap { $0.lang }
            .filter { seen.insert($0).inserted }
        let best = lyricsService.selectBestLanguage(from: list, preferred: selectedLanguage)
        currentLineIndex = nil
        translationPrepTask?.cancel()
        translationPrepTask = nil
        translationState = .idle
        detectedSourceLanguageCode = nil
        state = best.map { .loaded($0) } ?? .empty
        // Lyrics (and their synced-ness) just changed — start the timer if it should now run.
        reconcileTracking()
        if isTranslationEnabled, case .loaded = state {
            translationPrepTask = Task { [weak self] in
                await self?.prepareTranslationIfNeeded()
            }
        }
    }

    private func networkErrorMessage(from error: LyricsError) -> String {
        if case .networkError(let msg) = error { return msg }
        return error.localizedDescription
    }
}
