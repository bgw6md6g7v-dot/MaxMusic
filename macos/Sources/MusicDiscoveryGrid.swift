import SwiftUI

struct MusicDiscoveryGrid: View {
    let select: (String) -> Void

    private struct Category: Identifiable {
        let name: String
        let displayName: String
        let color: Color
        let symbol: String
        var id: String { name }

        init(name: String, displayName: String? = nil, color: Color, symbol: String) {
            self.name = name
            self.displayName = displayName ?? name
            self.color = color
            self.symbol = symbol
        }
    }

    private static let genres: [Category] = [
        .init(name: "Pop", color: .pink, symbol: "music.mic"),
        .init(name: "Rock", color: .red, symbol: "guitars"),
        .init(name: "Hip-hop", color: .orange, symbol: "headphones"),
        .init(name: "Phonk", color: .indigo, symbol: "waveform"),
        .init(name: "R&B et soul", displayName: String(localized: "R&B and Soul"), color: .purple, symbol: "heart.circle"),
        .init(name: "Jazz", color: .indigo, symbol: "music.quarternote.3"),
        .init(name: "Bossa nova", color: .brown, symbol: "guitars"),
        .init(name: "Classique", displayName: String(localized: "Classical"), color: .blue, symbol: "pianokeys"),
        .init(name: "Électronique", displayName: String(localized: "Electronic"), color: .teal, symbol: "waveform.path"),
        .init(name: "Indie", color: .mint, symbol: "record.circle"),
        .init(name: "Latino", color: .orange, symbol: "sun.max"),
        .init(name: "Afrobeats", color: .green, symbol: "globe.europe.africa"),
        .init(name: "K-pop", color: .pink, symbol: "sparkles"),
        .init(name: "Chanson française", displayName: String(localized: "French Chanson"), color: .blue, symbol: "quote.bubble"),
        .init(name: "Blues", color: .cyan, symbol: "music.note"),
        .init(name: "Reggae", color: .green, symbol: "sun.horizon"),
        .init(name: "Metal", color: .gray, symbol: "bolt.fill"),
        .init(name: "Folk", color: .brown, symbol: "mountain.2"),
    ]

    private static let moods: [Category] = [
        .init(name: "Concentration", displayName: String(localized: "Focus"), color: .blue, symbol: "scope"),
        .init(name: "Détente", displayName: String(localized: "Chill"), color: .teal, symbol: "leaf"),
        .init(name: "Sport", displayName: String(localized: "Workout"), color: .orange, symbol: "figure.run"),
        .init(name: "Soirée", displayName: String(localized: "Party"), color: .pink, symbol: "party.popper"),
        .init(name: "Sommeil", displayName: String(localized: "Sleep"), color: .indigo, symbol: "moon.stars"),
        .init(name: "Bandes originales", displayName: String(localized: "Soundtracks"), color: .purple, symbol: "film"),
    ]

    private let inset: CGFloat = 14
    private let spacing: CGFloat = 12
    private let sectionSpacing: CGFloat = 20
    private let headingHeight: CGFloat = 30

    var body: some View {
        GeometryReader { geometry in
            let columns = columnCount(geometry.size.width)
            let rows = rowCount(Self.genres.count, columns) + rowCount(Self.moods.count, columns)
            let fixedHeight = inset * 2 + sectionSpacing + headingHeight * 2 + spacing * CGFloat(rows)
            let height = max(86, floor((geometry.size.height - fixedHeight) / CGFloat(rows)))
            let grid = Array(repeating: GridItem(.flexible(minimum: 0), spacing: spacing), count: columns)

            ScrollView {
                LazyVStack(alignment: .leading, spacing: sectionSpacing) {
                    categorySection("Genres", categories: Self.genres, columns: grid, height: height)
                    categorySection(String(localized: "Moods"), categories: Self.moods, columns: grid, height: height)
                }
                .padding(.horizontal, 2)
                .padding(.vertical, inset)
            }
            .modifier(MusicScrollEdges())
        }
    }

    private func columnCount(_ width: CGFloat) -> Int {
        switch width {
        case 876...: 6
        case 432...: 3
        default: 2
        }
    }

    private func rowCount(_ items: Int, _ columns: Int) -> Int {
        (items + columns - 1) / columns
    }

    private func categorySection(_ title: String, categories: [Category], columns: [GridItem], height: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: spacing) {
            Text(title).font(.title2.weight(.semibold))
                .frame(height: headingHeight, alignment: .leading)
                .accessibilityAddTraits(.isHeader)
            let grid = Array(columns.prefix(min(columns.count, categories.count)))
            LazyVGrid(columns: grid, spacing: spacing) {
                ForEach(categories) { category in
                    Button { select(category.name) } label: {
                        VStack(alignment: .leading, spacing: 6) {
                            Image(systemName: category.symbol)
                                .font(.system(size: min(38, max(21, height * 0.25)), weight: .medium))
                                .foregroundStyle(.secondary)
                                .accessibilityHidden(true)
                            Spacer(minLength: 0)
                            Text(category.displayName).font(.headline).multilineTextAlignment(.leading)
                        }
                        .padding(12)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .frame(height: height)
                        .background(category.color.opacity(0.15), in: .rect(cornerRadius: 14))
                        .contentShape(.rect(cornerRadius: 14))
                    }
                    .buttonStyle(.plain)
                    .help(String(localized: "Search for “\(category.displayName)”"))
                }
            }
        }
    }
}
