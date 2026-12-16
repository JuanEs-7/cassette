// Cassette — Music client for Subsonic/OpenSubsonic servers
// Copyright (C) 2026 Mathieu Dubart
// Licensed under the Mozilla Public License 2.0.
// See LICENSE file in the project root for full license information.

import SwiftUI
import SwiftSonic
#if canImport(Translation)
@preconcurrency import Translation
#endif

/// Full-player lyrics panel. Displays all five ViewModel states with tiered blur on lines
/// and optional Apple Music-style bilingual on-device translation.
struct LyricsView: View {
    @Bindable var viewModel: LyricsViewModel
    #if canImport(Translation)
    @State private var translationConfiguration: TranslationSession.Configuration?
    #endif

    var body: some View {
        Group {
            switch viewModel.state {
            case .loading:
                ProgressView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)

            case .loaded(let structured):
                loadedContent(structured)

            case .empty:
                emptyState

            case .unsupported:
                unsupportedState

            case .error(let message):
                errorState(message)
            }
        }
        .onAppear {
            viewModel.setVisible(true)
            if viewModel.translationState == .translating {
                triggerOnDeviceTranslation()
            }
        }
        .onDisappear { viewModel.setVisible(false) }
        // A track change hands this view a brand-new view model, which starts out believing it is
        // not on screen — and `onAppear` does not fire again, because the view itself never left.
        // Without this, the line tracking stopped at the end of the first song and only came back
        // by hiding and showing the panel.
        .onChange(of: viewModel.songId) { _, _ in
            viewModel.setVisible(true)
            if viewModel.translationState == .translating {
                triggerOnDeviceTranslation()
            }
        }
        .onChange(of: viewModel.isPlaying) { _, _ in viewModel.reconcileTracking() }
        .onChange(of: viewModel.translationRequestId) { _, _ in
            triggerOnDeviceTranslation()
        }
        #if canImport(Translation)
        .translationTask(translationConfiguration) { session in
            await translateCurrentLyrics(using: session)
        }
        #endif
    }

    // MARK: - Loaded

    @ViewBuilder
    private func loadedContent(_ structured: StructuredLyrics) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 32) {
                    ForEach(Array(structured.line.enumerated()), id: \.offset) { index, line in
                        LyricsLineView(
                            value: line.value,
                            translatedValue: translatedLine(at: index),
                            index: index,
                            currentIndex: viewModel.currentLineIndex,
                            isSynced: structured.synced,
                            isTappable: structured.synced && line.start != nil,
                            onTap: { viewModel.userTapped(lineIndex: index) }
                        )
                        .id(index)
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 200)
            }
            .scrollIndicators(.hidden)
            .onChange(of: viewModel.currentLineIndex) { _, newIndex in
                guard viewModel.autoScrollEnabled,
                      !viewModel.isUserScrolling,
                      let newIndex else { return }
                withAnimation(.easeInOut(duration: 0.3)) {
                    proxy.scrollTo(newIndex, anchor: .center)
                }
            }
            .onScrollPhaseChange { _, newPhase in
                switch newPhase {
                case .interacting:
                    viewModel.userStartedScrolling()
                case .decelerating, .idle:
                    guard viewModel.isUserScrolling else { return }
                    viewModel.userStoppedScrolling()
                default:
                    break
                }
            }
            .safeAreaInset(edge: .top, spacing: 0) {
                header
            }
        }
    }

    // MARK: - Header

    @ViewBuilder
    private var header: some View {
        HStack(spacing: 16) {
            if viewModel.availableLanguages.count > 1 {
                Menu {
                    ForEach(viewModel.availableLanguages, id: \.self) { lang in
                        Button(displayName(for: lang)) {
                            viewModel.selectLanguage(lang)
                        }
                    }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "globe")
                        Text(displayName(for: viewModel.selectedLanguage ?? "und"))
                    }
                    .font(.callout)
                    .foregroundStyle(.white.opacity(0.8))
                }
            }

            Spacer()

            translationStatusBadge

            HStack(spacing: CassetteSpacing.m) {
                #if canImport(Translation)
                Button {
                    viewModel.toggleTranslation()
                } label: {
                    Group {
                        if case .translating = viewModel.translationState {
                            ProgressView()
                                .controlSize(.small)
                                .tint(.white)
                                .frame(width: 22, height: 22)
                        } else {
                            Image(systemName: "translate")
                                .font(.title3)
                                .foregroundStyle(
                                    viewModel.isTranslationEnabled
                                        ? Color.white
                                        : Color.white.opacity(0.75)
                                )
                        }
                    }
                    .padding(.horizontal, CassetteSpacing.s)
                    .padding(.vertical, CassetteSpacing.xs)
                    .background(
                        Capsule().fill(
                            viewModel.isTranslationEnabled
                                ? Color.white.opacity(0.22)
                                : Color.clear
                        )
                    )
                }
                .buttonStyle(.plain)
                .accessibilityLabel(
                    viewModel.isTranslationEnabled
                        ? String(localized: "Hide translation")
                        : String(localized: "Translate lyrics")
                )
                #endif

                Button {
                    viewModel.autoScrollEnabled.toggle()
                } label: {
                    Image(systemName: viewModel.autoScrollEnabled
                        ? "arrow.up.arrow.down.circle.fill"
                        : "arrow.up.arrow.down.circle")
                        .font(.title3)
                        .foregroundStyle(.white.opacity(0.8))
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, CassetteSpacing.xxxl)
        .padding(.vertical, CassetteSpacing.m)
    }

    @ViewBuilder
    private var translationStatusBadge: some View {
        if viewModel.isTranslationEnabled {
            switch viewModel.translationState {
            case .sameLanguage:
                Text("Already in your language")
                    .font(.cassetteCaption)
                    .foregroundStyle(.white.opacity(0.75))
                    .lineLimit(1)
            case .unavailable(let message):
                Text(message)
                    .font(.cassetteCaption)
                    .foregroundStyle(.white.opacity(0.75))
                    .lineLimit(1)
            default:
                EmptyView()
            }
        }
    }

    // MARK: - Empty states

    private var emptyState: some View {
        VStack(spacing: 16) {
            Image(systemName: "music.note.list")
                .font(.system(size: 40))
                .foregroundStyle(.secondary)
            Text("No lyrics available")
                .font(.cassetteDetailTitle)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var unsupportedState: some View {
        VStack(spacing: 16) {
            Image(systemName: "exclamationmark.triangle")
                .font(.system(size: 40))
                .foregroundStyle(.secondary)
            Text("Lyrics not supported")
                .font(.cassetteDetailTitle)
                .foregroundStyle(.secondary)
            Text("Update your Navidrome server to enable the songLyrics extension")
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .padding()
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func errorState(_ message: String) -> some View {
        VStack(spacing: 16) {
            Image(systemName: "exclamationmark.octagon")
                .font(.system(size: 40))
                .foregroundStyle(.secondary)
            Text("Failed to load lyrics")
                .font(.cassetteDetailTitle)
            Text(message)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding()
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - Helpers

    private func translatedLine(at index: Int) -> String? {
        guard let lines = viewModel.translatedLines, index < lines.count else {
            return nil
        }
        let value = lines[index]
        return value.isEmpty ? nil : value
    }

    private func triggerOnDeviceTranslation() {
        #if canImport(Translation)
        guard viewModel.isTranslationEnabled,
              viewModel.translationState == .translating else {
            return
        }
        let source: Locale.Language? = viewModel.detectedSourceLanguageCode.map {
            Locale.Language(identifier: $0)
        }
        let target = Locale.Language(identifier: viewModel.targetLanguageIdentifier)
        if translationConfiguration != nil,
           translationConfiguration?.source == source,
           translationConfiguration?.target == target {
            translationConfiguration?.invalidate()
        } else {
            translationConfiguration = TranslationSession.Configuration(
                source: source,
                target: target
            )
        }
        #endif
    }

    #if canImport(Translation)
    private func translateCurrentLyrics(using session: TranslationSession) async {
        guard viewModel.isTranslationEnabled,
              viewModel.translationState == .translating,
              let structured = viewModel.currentStructuredLyrics else {
            return
        }

        let activeSongId = viewModel.songId
        let sourceLines = structured.line.map(\.value)
        let requests: [TranslationSession.Request] = sourceLines.enumerated().compactMap { index, text in
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            return TranslationSession.Request(
                sourceText: trimmed,
                clientIdentifier: String(index)
            )
        }

        guard !requests.isEmpty else {
            await viewModel.applyOnDeviceTranslation(
                Array(repeating: "", count: sourceLines.count),
                expectedSongId: activeSongId
            )
            return
        }

        do {
            let responses = try await session.translations(from: requests)
            var translated = Array(repeating: "", count: sourceLines.count)
            for response in responses {
                guard let idString = response.clientIdentifier,
                      let index = Int(idString),
                      index < translated.count else {
                    continue
                }
                let candidate = response.targetText.trimmingCharacters(in: .whitespacesAndNewlines)
                let original = sourceLines[index].trimmingCharacters(in: .whitespacesAndNewlines)
                // Omit duplicate subtitles when a line is identical in both languages (e.g. "Oh yeah").
                if !candidate.isEmpty,
                   candidate.caseInsensitiveCompare(original) != .orderedSame {
                    translated[index] = candidate
                }
            }
            await viewModel.applyOnDeviceTranslation(translated, expectedSongId: activeSongId)
        } catch is CancellationError {
            return
        } catch {
            viewModel.markTranslationUnavailable(
                String(localized: "Translation unavailable"),
                expectedSongId: activeSongId
            )
        }
    }
    #endif

    private func displayName(for lang: String) -> String {
        guard lang != "und", lang != "xxx" else { return "—" }
        return Locale.current.localizedString(forLanguageCode: lang)?.capitalized ?? lang.uppercased()
    }
}
