// Cassette — Music client for Subsonic/OpenSubsonic servers
// Copyright (C) 2026 Mathieu Dubart
// Licensed under the Mozilla Public License 2.0.
// See LICENSE file in the project root for full license information.

import Foundation
import SwiftData

/// Persisted on-device lyric translation keyed by server, song, source language, and target language.
/// Enables instant offline bilingual lyrics after a song is translated once.
@Model
final class CachedTranslatedLyrics {
    @Attribute(.unique) var compositeKey: String  // "{serverId}:{songId}:{sourceLang}:{targetLang}"
    var songId: String
    var serverId: UUID
    var sourceLanguage: String
    var targetLanguage: String
    var sourceLineCount: Int
    var linesPayload: Data  // JSON-encoded [String] aligned 1:1 with StructuredLyrics.line
    var translatedAt: Date

    init(
        songId: String,
        serverId: UUID,
        sourceLanguage: String,
        targetLanguage: String,
        sourceLineCount: Int,
        linesPayload: Data,
        translatedAt: Date = Date()
    ) {
        self.compositeKey = Self.makeKey(
            songId: songId,
            serverId: serverId,
            sourceLanguage: sourceLanguage,
            targetLanguage: targetLanguage
        )
        self.songId = songId
        self.serverId = serverId
        self.sourceLanguage = sourceLanguage
        self.targetLanguage = targetLanguage
        self.sourceLineCount = sourceLineCount
        self.linesPayload = linesPayload
        self.translatedAt = translatedAt
    }

    nonisolated static func makeKey(
        songId: String,
        serverId: UUID,
        sourceLanguage: String,
        targetLanguage: String
    ) -> String {
        "\(serverId.uuidString):\(songId):\(sourceLanguage):\(targetLanguage)"
    }
}
