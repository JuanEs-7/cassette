// Cassette — Music client for Subsonic/OpenSubsonic servers
// Copyright (C) 2026 Mathieu Dubart
// Licensed under the Mozilla Public License 2.0.
// See LICENSE file in the project root for full license information.

import Foundation
import SwiftData
import SwiftSonic
import OSLog

/// Fetches and caches structured lyrics for the active server.
///
/// All persistence uses a private ModelContext created per operation.
/// No UIKit or SwiftUI imports — this actor is platform-agnostic.
actor LyricsService {
    private let serverService: any ServerServiceProtocol
    private let modelContainer: ModelContainer

    init(serverService: any ServerServiceProtocol, modelContainer: ModelContainer) {
        self.serverService = serverService
        self.modelContainer = modelContainer
    }

    // MARK: - Fetch

    /// Returns lyrics for a song. Checks cache first; falls back to network on miss.
    /// On network error, returns cached data if available (offline mode).
    func fetchLyrics(forSongId songId: String, serverId: UUID) async throws -> LyricsList {
        if let cached = await cachedLyrics(songId: songId, serverId: serverId) {
            Logger.lyrics.debug("Cache hit — songId=\(songId, privacy: .public)")
            return cached
        }

        let client = try await serverService.makeSwiftSonicClient()
        let capabilities = try await client.loadCapabilities()
        guard capabilities.supports(.songLyrics) else {
            throw LyricsError.notSupportedByServer
        }

        do {
            let list = try await client.getLyricsBySongId(id: songId)
            guard !list.structuredLyrics.isEmpty else {
                throw LyricsError.notFound
            }
            await persistLyrics(list, songId: songId, serverId: serverId)
            return list
        } catch let error as LyricsError {
            throw error
        } catch {
            if let cached = await cachedLyrics(songId: songId, serverId: serverId) {
                Logger.lyrics.info("Network error, returning cached lyrics — songId=\(songId, privacy: .public)")
                return cached
            }
            Logger.lyrics.error("Lyrics fetch failed — songId=\(songId, privacy: .public): \(error, privacy: .public)")
            throw LyricsError.networkError(underlying: error.localizedDescription)
        }
    }

    // MARK: - Language Selection

    /// Picks the best StructuredLyrics set for the given locale and optional user preference.
    ///
    /// Priority:
    /// 1. User-selected `preferred` language — synced variant if available, else unsynced.
    /// 2. System locale language — synced variant if available, else unsynced.
    /// 3. Any synced set, then first available.
    ///
    /// "xxx" is normalised to "und" per OpenSubsonic spec (both mean unspecified language).
    nonisolated func selectBestLanguage(
        from list: LyricsList,
        locale: Locale = .current,
        preferred: String? = nil
    ) -> StructuredLyrics? {
        let entries = list.structuredLyrics
        guard !entries.isEmpty else { return nil }

        func normalized(_ lang: String?) -> String? {
            lang == "xxx" ? "und" : lang
        }

        func best(among candidates: [StructuredLyrics]) -> StructuredLyrics? {
            candidates.first(where: { $0.synced }) ?? candidates.first
        }

        if let preferred {
            let matching = entries.filter { normalized($0.lang) == preferred }
            if let hit = best(among: matching) { return hit }
        }

        let langCode = locale.language.languageCode?.identifier ?? ""
        if !langCode.isEmpty {
            let matching = entries.filter { normalized($0.lang) == langCode }
            if let hit = best(among: matching) { return hit }
        }

        return entries.first(where: { $0.synced }) ?? entries.first
    }

    // MARK: - Translation Cache & Server Bilingual Matching

    /// Reuses a server-provided second lyric track when Navidrome/OpenSubsonic already ships
    /// lyrics in `targetLanguageCode` alongside the primary language.
    /// Matches 1:1 by line count or, when both tracks are time-synced, by nearest timestamp (<= 1.5s).
    nonisolated func serverTranslationLines(
        from list: LyricsList,
        primary: StructuredLyrics,
        targetLanguageCode: String
    ) -> [String]? {
        let normalizedTarget = Self.baseLanguageCode(targetLanguageCode)
        guard !normalizedTarget.isEmpty else { return nil }

        let primaryLang = Self.baseLanguageCode(primary.lang)
        if !primaryLang.isEmpty && primaryLang == normalizedTarget {
            return nil
        }

        let candidates = list.structuredLyrics.filter { entry in
            entry != primary && Self.baseLanguageCode(entry.lang) == normalizedTarget
        }
        guard let match = candidates.first(where: { $0.synced }) ?? candidates.first else {
            return nil
        }

        if match.line.count == primary.line.count {
            return match.line.map(\.value)
        }

        guard primary.synced && match.synced else { return nil }
        let toleranceMs = 1500
        var aligned: [String] = []
        aligned.reserveCapacity(primary.line.count)
        var matchedCount = 0

        for primaryLine in primary.line {
            guard let pStart = primaryLine.start else {
                aligned.append("")
                continue
            }
            let adjustedPrimary = pStart + primary.offset
            var bestText = ""
            var bestDelta = Int.max
            for candidateLine in match.line {
                guard let cStart = candidateLine.start else { continue }
                let delta = abs((cStart + match.offset) - adjustedPrimary)
                if delta < bestDelta && delta <= toleranceMs {
                    bestDelta = delta
                    bestText = candidateLine.value
                }
            }
            if !bestText.isEmpty { matchedCount += 1 }
            aligned.append(bestText)
        }

        return matchedCount > 0 ? aligned : nil
    }

    /// Reads previously persisted translated lyric lines from SwiftData for offline reuse.
    func cachedTranslation(
        forSongId songId: String,
        serverId: UUID,
        sourceLanguage: String,
        targetLanguage: String,
        expectedLineCount: Int
    ) async -> [String]? {
        let key = CachedTranslatedLyrics.makeKey(
            songId: songId,
            serverId: serverId,
            sourceLanguage: sourceLanguage,
            targetLanguage: targetLanguage
        )
        let payload: Data? = await MainActor.run {
            let context = ModelContext(modelContainer)
            let descriptor = FetchDescriptor<CachedTranslatedLyrics>(
                predicate: #Predicate { $0.compositeKey == key }
            )
            guard let entry = (try? context.fetch(descriptor))?.first,
                  entry.sourceLineCount == expectedLineCount else {
                return nil
            }
            return entry.linesPayload
        }
        guard let payload else { return nil }
        guard let lines = try? JSONDecoder().decode([String].self, from: payload),
              lines.count == expectedLineCount else {
            return nil
        }
        Logger.lyrics.debug("Translated lyrics cache hit — key=\(key, privacy: .public)")
        return lines
    }

    /// Persists translated lyric lines in SwiftData so future playbacks work offline instantly.
    func persistTranslation(
        _ lines: [String],
        forSongId songId: String,
        serverId: UUID,
        sourceLanguage: String,
        targetLanguage: String
    ) async {
        guard let data = try? JSONEncoder().encode(lines) else { return }
        let key = CachedTranslatedLyrics.makeKey(
            songId: songId,
            serverId: serverId,
            sourceLanguage: sourceLanguage,
            targetLanguage: targetLanguage
        )
        await MainActor.run {
            let context = ModelContext(modelContainer)
            let descriptor = FetchDescriptor<CachedTranslatedLyrics>(
                predicate: #Predicate { $0.compositeKey == key }
            )
            if let existing = (try? context.fetch(descriptor))?.first {
                context.delete(existing)
            }
            context.insert(
                CachedTranslatedLyrics(
                    songId: songId,
                    serverId: serverId,
                    sourceLanguage: sourceLanguage,
                    targetLanguage: targetLanguage,
                    sourceLineCount: lines.count,
                    linesPayload: data
                )
            )
            try? context.save()
        }
        Logger.lyrics.debug("Persisted translated lyrics — key=\(key, privacy: .public)")
    }

    nonisolated static func baseLanguageCode(_ raw: String?) -> String {
        guard let raw else { return "" }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty, trimmed != "und", trimmed != "xxx" else { return "" }
        if let separator = trimmed.firstIndex(where: { $0 == "-" || $0 == "_" }) {
            return String(trimmed[..<separator])
        }
        return trimmed
    }

    // MARK: - Private cache

    private func cachedLyrics(songId: String, serverId: UUID) async -> LyricsList? {
        let key = "\(serverId.uuidString):\(songId)"
        let context = ModelContext(modelContainer)
        let descriptor = FetchDescriptor<CachedLyrics>(
            predicate: #Predicate { $0.compositeKey == key }
        )
        guard let entry = (try? context.fetch(descriptor))?.first else { return nil }
        do {
            let payload = entry.jsonPayload
            return try await MainActor.run { try JSONDecoder().decode(LyricsList.self, from: payload) }
        } catch {
            Logger.lyrics.error("Cache corrupted — key=\(key, privacy: .public): \(error, privacy: .public)")
            return nil
        }
    }

    private func persistLyrics(_ list: LyricsList, songId: String, serverId: UUID) async {
        let data = try? await MainActor.run { try JSONEncoder().encode(list) }
        guard let data else { return }
        let key = "\(serverId.uuidString):\(songId)"
        let context = ModelContext(modelContainer)
        let descriptor = FetchDescriptor<CachedLyrics>(
            predicate: #Predicate { $0.compositeKey == key }
        )
        if let existing = (try? context.fetch(descriptor))?.first {
            context.delete(existing)
        }
        context.insert(CachedLyrics(songId: songId, serverId: serverId, jsonPayload: data))
        try? context.save()
        Logger.lyrics.debug("Persisted lyrics — songId=\(songId, privacy: .public)")
    }
}
