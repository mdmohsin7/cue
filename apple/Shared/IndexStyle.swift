import SwiftUI
import ImageIO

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

struct ScreenshotSearchResult: View {
    let match: ScreenshotSearchMatch
    let cacheKey: String
    var localFile: URL? = nil
    let load: () async throws -> Data
    @State private var thumbnail: CGImage?
    private static let cache: NSCache<NSString, CGImage> = {
        let cache = NSCache<NSString, CGImage>()
        cache.totalCostLimit = 6 * 1024 * 1024
        return cache
    }()

    private var highlighted: AttributedString {
        var phrase = AttributedString(match.before)
        var hit = AttributedString(match.hit)
        hit.inlinePresentationIntent = .stronglyEmphasized
        phrase += hit
        phrase += AttributedString(match.after)
        return phrase
    }

    var body: some View {
        HStack(spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 6).fill(IndexStyle.rule.opacity(0.32))
                if let thumbnail {
                    Image(decorative: thumbnail, scale: 1).resizable().scaledToFit()
                } else {
                    Image(systemName: "photo").foregroundStyle(.secondary)
                }
            }
            .frame(width: 58, height: 44)
            .clipShape(RoundedRectangle(cornerRadius: 6))
            .overlay { RoundedRectangle(cornerRadius: 6).strokeBorder(IndexStyle.rule.opacity(0.6), lineWidth: 0.5) }
            .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                if let title = match.title { Text(title).font(.subheadline.weight(.medium)).lineLimit(1) }
                Text(highlighted).font(.subheadline).lineLimit(3)
            }.multilineTextAlignment(.leading).frame(maxWidth: .infinity, alignment: .leading)
        }
        .task(id: cacheKey) {
            thumbnail = Self.cache.object(forKey: cacheKey as NSString)
            guard thumbnail == nil else { return }
            do {
                // Let rapid typing settle before starting a private image request.
                try await Task.sleep(nanoseconds: 150_000_000)
                let data = localFile == nil ? try await load() : nil
                try Task.checkCancellation()
                let file = localFile
                let image = await Task.detached(priority: .utility) {
                    let source = file.flatMap { CGImageSourceCreateWithURL($0 as CFURL, nil) }
                        ?? data.flatMap { CGImageSourceCreateWithData($0 as CFData, nil) }
                    guard let source else { return nil as CGImage? }
                    let options: [CFString: Any] = [
                        kCGImageSourceCreateThumbnailFromImageAlways: true,
                        kCGImageSourceCreateThumbnailWithTransform: true,
                        kCGImageSourceThumbnailMaxPixelSize: 192,
                        kCGImageSourceShouldCacheImmediately: true
                    ]
                    return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
                }.value
                try Task.checkCancellation()
                if let image {
                    Self.cache.setObject(image, forKey: cacheKey as NSString, cost: image.bytesPerRow * image.height)
                    thumbnail = image
                }
            } catch { /* The matching text is available even when the image is offline. */ }
        }
    }
}

struct WindowImagePreview: View {
    let load: () async throws -> Data
    @State private var image: Image?
    @State private var size: CGSize = .zero
    @State private var failed = false
    @State private var attempt = 0
    @State private var expanded = false

    var body: some View {
        Group {
            if let image {
                Button { expanded = true } label: {
                    image.resizable().scaledToFit().frame(maxHeight: 360).clipShape(RoundedRectangle(cornerRadius: 8))
                }.buttonStyle(.plain).accessibilityLabel("Open saved screenshot")
            } else if failed {
                Button("Reload screenshot") { attempt += 1 }
            } else {
                ProgressView("Loading screenshot")
            }
        }
        .task(id: attempt) {
            failed = false
            do {
                let data = try await load()
                try Task.checkCancellation()
                #if os(macOS)
                guard let bitmap = NSImage(data: data) else { throw URLError(.cannotDecodeContentData) }
                image = Image(nsImage: bitmap)
                #else
                guard let bitmap = UIImage(data: data) else { throw URLError(.cannotDecodeContentData) }
                image = Image(uiImage: bitmap)
                #endif
                size = bitmap.size
            } catch { if !Task.isCancelled { failed = true } }
        }
        .sheet(isPresented: $expanded) {
            VStack(alignment: .trailing) {
                Button("Done") { expanded = false }.padding()
                ScrollView([.horizontal, .vertical]) {
                    image?.resizable().frame(width: size.width, height: size.height)
                }
            }
            #if os(macOS)
            .frame(minWidth: 580, minHeight: 420)
            #endif
        }
    }
}
