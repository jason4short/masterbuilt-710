import SwiftUI

enum Theme {
    static let ember = LinearGradient(colors: [Color(red: 1, green: 0.62, blue: 0.2), Color(red: 0.93, green: 0.27, blue: 0.13)],
                                      startPoint: .topLeading, endPoint: .bottomTrailing)
    static let emberColors = [Color(red: 1, green: 0.8, blue: 0.3), Color(red: 1, green: 0.55, blue: 0.15),
                              Color(red: 0.92, green: 0.22, blue: 0.12)]
    static let charcoal = Color(red: 0.13, green: 0.13, blue: 0.14)
    static let steel = LinearGradient(colors: [Color(white: 0.86), Color(white: 0.72)], startPoint: .top, endPoint: .bottom)

    /// Cold blue → warm orange → done green, for food progress.
    static func doneness(_ fraction: Double) -> Color {
        switch fraction {
        case ..<0.5: Color(red: 0.35, green: 0.6, blue: 0.95)
        case ..<0.9: .orange
        case ..<1: Color(red: 0.95, green: 0.45, blue: 0.1)
        default: .green
        }
    }
}

extension View {
    func card(padding: CGFloat = 16) -> some View {
        self.padding(padding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 22, style: .continuous))
    }

    /// Small uppercase label above a value.
    func eyebrow() -> some View {
        font(.caption.weight(.semibold)).tracking(1.2).textCase(.uppercase).foregroundStyle(.secondary)
    }
}

extension LinkStatus {
    var color: Color {
        switch self {
        case .disconnected: .gray
        case .connecting: .yellow
        case .online: .green
        case .stale: .orange
        case .offline: .red
        case .demo: .purple
        }
    }
}

extension CookEstimate {
    var color: Color {
        switch self {
        case .done: .green
        case .stall: .orange
        case .eta: .primary
        default: .secondary
        }
    }
}

struct StatusPill: View {
    let status: LinkStatus

    var body: some View {
        HStack(spacing: 6) {
            Circle().fill(status.color).frame(width: 8, height: 8)
            Text(status.label)
        }
        .font(.subheadline.weight(.medium))
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(.thinMaterial, in: Capsule())
    }
}

struct EmojiPicker: View {
    @Binding var selection: String

    static let choices = ["🐔", "🍗", "🦃", "🐄", "🥩", "🐖", "🥓", "🍖", "🐟", "🦐", "🌭", "🧀", "🌶️", "🔥"]

    var body: some View {
        LazyVGrid(columns: Array(repeating: GridItem(.flexible()), count: 7), spacing: 8) {
            ForEach(Self.choices, id: \.self) { emoji in
                Button {
                    selection = emoji
                } label: {
                    Text(emoji)
                        .font(.system(size: 30))
                        .frame(width: 42, height: 42)
                        .background(selection == emoji ? Color.orange.opacity(0.25) : .clear,
                                    in: RoundedRectangle(cornerRadius: 10))
                }
                .buttonStyle(.plain)
            }
        }
    }
}
