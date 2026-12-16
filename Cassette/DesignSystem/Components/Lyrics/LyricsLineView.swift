// Cassette — Music client for Subsonic/OpenSubsonic servers
// Copyright (C) 2026 Mathieu Dubart
// Licensed under the Mozilla Public License 2.0.
// See LICENSE file in the project root for full license information.

import SwiftUI

/// Single lyric line with Apple Music-style tiered blur, opacity, scale,
/// and optional bilingual translation subtitle directly beneath the original text.
/// Distance from `currentIndex` drives how much each visual effect is applied.
struct LyricsLineView: View {
    let value: String
    let translatedValue: String?
    let index: Int
    let currentIndex: Int?
    let isSynced: Bool
    let isTappable: Bool
    let onTap: () -> Void

    init(
        value: String,
        translatedValue: String? = nil,
        index: Int,
        currentIndex: Int?,
        isSynced: Bool,
        isTappable: Bool,
        onTap: @escaping () -> Void
    ) {
        self.value = value
        self.translatedValue = translatedValue
        self.index = index
        self.currentIndex = currentIndex
        self.isSynced = isSynced
        self.isTappable = isTappable
        self.onTap = onTap
    }

    private var distance: Int {
        guard let currentIndex else { return 0 }
        return abs(index - currentIndex)
    }

    private var blurRadius: CGFloat {
        guard isSynced, currentIndex != nil else { return 0 }
        switch distance {
        case 0: return 0
        case 1: return 1.5
        case 2: return 3.5
        default: return 6
        }
    }

    private var opacity: Double {
        guard isSynced, currentIndex != nil else { return 1.0 }
        switch distance {
        case 0: return 1.0
        case 1: return 0.7
        case 2: return 0.4
        default: return 0.25
        }
    }

    private var scale: CGFloat {
        guard isSynced, currentIndex != nil else { return 1.0 }
        return distance == 0 ? 1.05 : 1.0
    }

    private var lineFont: Font {
        .system(.title, design: .rounded, weight: .bold)
    }

    private var translationFont: Font {
        .system(.title3, design: .rounded, weight: .medium)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: CassetteSpacing.xs) {
            Text(value)
                .font(lineFont)
                .multilineTextAlignment(.leading)
                .frame(maxWidth: .infinity, alignment: .leading)
                .foregroundStyle(.white.opacity(opacity))

            if let translatedValue, !translatedValue.isEmpty {
                Text(translatedValue)
                    .font(translationFont)
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .foregroundStyle(.white.opacity(opacity * 0.72))
                    .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
        .blur(radius: blurRadius)
        .scaleEffect(scale, anchor: .leading)
        .animation(.easeInOut(duration: 0.25), value: currentIndex)
        .animation(.easeInOut(duration: 0.2), value: translatedValue)
        .contentShape(Rectangle())
        .onTapGesture {
            if isTappable { onTap() }
        }
    }
}
