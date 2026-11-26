import SwiftUI

enum IndexStyle {
    static func adaptive(_ light: UInt32, _ dark: UInt32) -> Color {
        #if os(macOS)
        Color(nsColor: NSColor(name: nil) { appearance in
            let hex = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light
            return NSColor(srgbRed: CGFloat(hex >> 16) / 255, green: CGFloat((hex >> 8) & 255) / 255,
                           blue: CGFloat(hex & 255) / 255, alpha: 1)
        })
        #else
        Color(UIColor { traits in
            let hex = traits.userInterfaceStyle == .dark ? dark : light
            return UIColor(red: CGFloat(hex >> 16) / 255, green: CGFloat((hex >> 8) & 255) / 255,
                           blue: CGFloat(hex & 255) / 255, alpha: 1)
        })
        #endif
    }
    #if os(iOS)
    static let paper = adaptive(0xF3F3F1, 0x1B1C1A)
    static let surface = adaptive(0xFFFFFF, 0x292A28)
    #else
    static let paper = adaptive(0xF7F6F1, 0x191919)
    static let surface = adaptive(0xFFFDF8, 0x272727)
    #endif
    static let ink = adaptive(0x232722, 0xF5F3EE)
    static let muted = adaptive(0x65625D, 0xB9B6B0)
    static let rule = adaptive(0xD6D8CF, 0x42403E)
    static let toggleOn = adaptive(0x23764F, 0x349361)
    static let connected = adaptive(0x216C48, 0x77C99A)
    #if os(iOS)
    static let accent = Color(uiColor: .label)
    static let action = Color(uiColor: .label)
    #else
    static let accent = adaptive(0xAB4018, 0xFF9B71)
    static let action = adaptive(0xAB4018, 0xAB4018)
    #endif
    static let graphite = adaptive(0x272727, 0x282828)
    static let onGraphite = Color(red: 0.97, green: 0.96, blue: 0.92)
}

extension View {
    func highlightedRow(_ highlighted: Bool) -> some View {
        background {
            if highlighted {
                RoundedRectangle(cornerRadius: 9).fill(IndexStyle.ink.opacity(0.07))
            }
        }
        .overlay(alignment: .leading) {
            if highlighted {
                Capsule().fill(IndexStyle.muted).frame(width: 3)
                    .padding(.vertical, 8).allowsHitTesting(false).accessibilityHidden(true)
            }
        }
    }
}

struct SavedCaptureDetail: View {
    let note: SavedCaptureNote

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            VStack(alignment: .leading, spacing: 5) {
                Text("From " + note.source).font(.subheadline.weight(.medium)).foregroundStyle(.secondary)
                Text(note.title).font(.title2.weight(.semibold)).textSelection(.enabled)
            }
            if !note.excerpt.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text(note.legacyBody ? "Saved text" : "Selected text").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                    Text(note.excerpt).textSelection(.enabled).padding(.leading, 12)
                        .overlay(alignment: .leading) { Capsule().fill(.secondary.opacity(0.4)).frame(width: 2) }
                }
            }
            if !note.annotation.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Your note").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                    Text(note.annotation).textSelection(.enabled)
                }
            }
            if let url = note.url { Link(destination: url) { Label("Open original", systemImage: "arrow.up.right.square") } }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
}
