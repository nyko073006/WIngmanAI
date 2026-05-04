import SwiftUI
import LinkPresentation
import Supabase
#if canImport(UIKit)
import UIKit
#endif

fileprivate let chatBrand    = Color(.sRGB, red: 0xE8/255, green: 0x60/255, blue: 0x7A/255, opacity: 1)
fileprivate let chatBrandAlt = Color(.sRGB, red: 0xF5/255, green: 0x7C/255, blue: 0x5B/255, opacity: 1)

// MARK: - Link Metadata Cache

fileprivate actor LinkMetaCache {
    static let shared = LinkMetaCache()
    private var cache: [URL: LPLinkMetadata] = [:]
    func get(_ url: URL) -> LPLinkMetadata? { cache[url] }
    func set(_ url: URL, meta: LPLinkMetadata) { cache[url] = meta }
}

// MARK: - URL detection

fileprivate func firstURL(in text: String) -> URL? {
    guard let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue) else { return nil }
    let range = NSRange(text.startIndex..., in: text)
    guard let match = detector.firstMatch(in: text, range: range),
          let url = match.url,
          let scheme = url.scheme,
          (scheme == "http" || scheme == "https") else { return nil }
    return url
}

// MARK: - Link Preview Card

fileprivate struct LinkPreviewCard: View {
    let url: URL
    @State private var meta: LPLinkMetadata? = nil
    @State private var image: Image? = nil

    var body: some View {
        Group {
            if let meta {
                VStack(alignment: .leading, spacing: 0) {
                    if let img = image {
                        img
                            .resizable()
                            .scaledToFill()
                            .frame(maxWidth: .infinity, maxHeight: 110)
                            .clipped()
                    }
                    VStack(alignment: .leading, spacing: 3) {
                        if let title = meta.title, !title.isEmpty {
                            Text(title)
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.primary)
                                .lineLimit(2)
                        }
                        Text(url.host ?? url.absoluteString)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                }
                .background(Color(.secondarySystemBackground))
                .clipShape(RoundedRectangle(cornerRadius: 12))
                .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color(.separator).opacity(0.4), lineWidth: 0.5))
                .onTapGesture {
                    #if canImport(UIKit)
                    UIApplication.shared.open(url)
                    #endif
                }
            }
        }
        .task(id: url) { await loadMeta() }
    }

    private func loadMeta() async {
        if let cached = await LinkMetaCache.shared.get(url) {
            await applyOnMain(cached)
            return
        }
        let provider = LPMetadataProvider()
        provider.shouldFetchSubresources = false
        guard let m = try? await provider.startFetchingMetadata(for: url) else { return }
        await LinkMetaCache.shared.set(url, meta: m)
        await applyOnMain(m)
    }

    @MainActor
    private func applyOnMain(_ m: LPLinkMetadata) {
        meta = m
        guard let imageProvider = m.imageProvider else { return }
        #if canImport(UIKit)
        imageProvider.loadObject(ofClass: UIImage.self) { obj, _ in
            guard let uiImg = obj as? UIImage else { return }
            Task { @MainActor in self.image = Image(uiImage: uiImg) }
        }
        #endif
    }
}

// MARK: - Reaction Picker

private struct EmojiPickerBar: View {
    let isMine: Bool
    let onPick: (String) -> Void
    let onDismiss: () -> Void
    static let emojis = ["❤️", "😂", "😮", "😢", "👍", "🔥"]

    var body: some View {
        HStack(spacing: 6) {
            ForEach(Self.emojis, id: \.self) { emoji in
                Button {
                    onPick(emoji)
                    onDismiss()
                } label: {
                    Text(emoji)
                        .font(.title2)
                        .padding(7)
                        .background(Color(.systemBackground), in: Circle())
                        .shadow(color: .black.opacity(0.15), radius: 4, y: 2)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(.ultraThinMaterial, in: Capsule())
        .shadow(color: .black.opacity(0.18), radius: 12, y: 4)
    }
}

// MARK: - Reaction Pills

private struct ReactionPills: View {
    let reactions: [String: Int]
    let myReaction: String?
    let isMine: Bool
    let onTap: (String) -> Void

    var body: some View {
        let sorted = reactions.sorted { $0.value > $1.value }
        HStack(spacing: 4) {
            ForEach(sorted, id: \.key) { entry in
                let isMineEmoji = myReaction == entry.key
                Button {
                    onTap(entry.key)
                } label: {
                    HStack(spacing: 2) {
                        Text(entry.key).font(.system(size: 13))
                        if entry.value > 1 {
                            Text("\(entry.value)")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(isMineEmoji ? .white : .primary)
                        }
                    }
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(
                        isMineEmoji
                            ? AnyShapeStyle(LinearGradient(colors: [chatBrand, chatBrandAlt], startPoint: .leading, endPoint: .trailing))
                            : AnyShapeStyle(Color(.systemBackground))
                    )
                    .clipShape(Capsule())
                    .shadow(color: .black.opacity(0.12), radius: 3, y: 1)
                    .overlay(Capsule().stroke(Color(.separator).opacity(0.25), lineWidth: 0.5))
                }
                .buttonStyle(.plain)
            }
        }
    }
}

// MARK: - MessageBubble

struct MessageBubble: View {
    var messageId: UUID = UUID()
    let text: String
    let isMine: Bool
    let timestamp: Date
    let status: ChatViewModel.SendStatus
    var isLastRead: Bool = false
    var isDeleted: Bool = false
    /// emoji → count
    var reactions: [String: Int] = [:]
    /// emoji this user has reacted with (nil = no reaction)
    var myReaction: String? = nil
    var onImageTap: ((URL) -> Void)? = nil
    var onOneTimeTap: ((URL, UUID) -> Void)? = nil
    var onRetry: (() -> Void)? = nil
    /// Called with chosen emoji when user picks a reaction
    var onReact: ((String) -> Void)? = nil
    var onDelete: (() -> Void)? = nil

    @State private var showEmojiPicker: Bool = false
    @State private var resolvedURL: URL? = nil

    private var isImage: Bool       { text.hasPrefix("[IMG]") && !text.hasPrefix("[IMG1T]") }
    private var isOneTime: Bool     { text.hasPrefix("[IMG1T]") && !text.hasPrefix("[IMG1TV]") }
    private var isOneTimeViewed: Bool { text.hasPrefix("[IMG1TV]") }
    private var imageURL: URL? {
        if isImage         { return URL(string: String(text.dropFirst(5))) }
        if isOneTime       { return URL(string: String(text.dropFirst(7))) }
        if isOneTimeViewed { return URL(string: String(text.dropFirst(8))) }
        return nil
    }

    private func resolveURL(_ url: URL) async {
        if url.scheme == "http" || url.scheme == "https" {
            resolvedURL = url
            return
        }
        let path = url.absoluteString // For relative URLs, absoluteString is just the path
        do {
            let signed = try await SupabaseClientProvider.shared.client.storage
                .from("message-photos").createSignedURL(path: path, expiresIn: 86400) // 24 hours
            await MainActor.run { resolvedURL = signed }
        } catch {
            print("Failed to sign url:", error)
        }
    }

    var body: some View {
        HStack(alignment: .bottom) {
            if isMine { Spacer(minLength: 60) }

            VStack(alignment: isMine ? .trailing : .leading, spacing: 3) {
                // Emoji picker bar (shown above/below bubble when active)
                if showEmojiPicker {
                    EmojiPickerBar(isMine: isMine, onPick: { emoji in
                        onReact?(emoji)
                    }, onDismiss: {
                        withAnimation(.spring(response: 0.25)) { showEmojiPicker = false }
                    })
                    .transition(.scale(scale: 0.8, anchor: isMine ? .bottomTrailing : .bottomLeading).combined(with: .opacity))
                }
                if isOneTimeViewed {
                    // Already-viewed one-time image — show placeholder
                    ZStack {
                        RoundedRectangle(cornerRadius: 18).fill(Color(.systemGray5)).frame(width: 180, height: 180)
                        VStack(spacing: 6) {
                            Image(systemName: "flame.fill").font(.largeTitle).foregroundStyle(.orange)
                            Text("Bereits angesehen").font(.caption2).foregroundStyle(.secondary)
                        }
                    }
                } else if isOneTime, let url = imageURL {
                    // One-time unviewed — blur + tap to open
                    ZStack {
                        RoundedRectangle(cornerRadius: 18).fill(Color(.systemGray5)).frame(width: 180, height: 180)
                        VStack(spacing: 8) {
                            Image(systemName: "flame.fill").font(.largeTitle).foregroundStyle(.orange)
                            Text("Einmal ansehen").font(.caption).foregroundStyle(.primary)
                        }
                    }
                    .onTapGesture { if let r = resolvedURL { onOneTimeTap?(r, messageId) } }
                    .task(id: url) { await resolveURL(url) }
                } else if let url = imageURL {
                    Group {
                        if let r = resolvedURL {
                            CachedAsyncImage(url: r) { phase in
                                switch phase {
                                case .success(let image):
                                    image.resizable().scaledToFill()
                                        .frame(maxWidth: 220, maxHeight: 260)
                                        .clipped()
                                case .empty:
                                    ZStack {
                                        RoundedRectangle(cornerRadius: 14)
                                            .fill(Color(.systemGray5))
                                            .frame(width: 180, height: 180)
                                        ProgressView()
                                    }
                                case .failure:
                                    ZStack {
                                        RoundedRectangle(cornerRadius: 14)
                                            .fill(Color(.systemGray5))
                                            .frame(width: 180, height: 180)
                                        VStack(spacing: 6) {
                                            Image(systemName: "photo")
                                                .font(.title2)
                                                .foregroundStyle(.secondary)
                                            Text("Bild nicht verfügbar")
                                                .font(.caption2)
                                                .foregroundStyle(.tertiary)
                                        }
                                    }
                                }
                            }
                            .clipShape(RoundedRectangle(cornerRadius: 18))
                            .onTapGesture { onImageTap?(r) }
                        } else {
                            ZStack {
                                RoundedRectangle(cornerRadius: 14)
                                    .fill(Color(.systemGray5))
                                    .frame(width: 180, height: 180)
                                ProgressView()
                            }
                        }
                    }
                    .task(id: url) { await resolveURL(url) }
                } else if isDeleted {
                    HStack(spacing: 5) {
                        Image(systemName: "trash")
                            .font(.caption2)
                        Text("Nachricht gelöscht")
                            .font(.subheadline)
                            .italic()
                    }
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 10)
                    .padding(.horizontal, 14)
                    .background(Color(.systemGray6), in: RoundedRectangle(cornerRadius: 20))
                } else {
                    let linkURL = firstURL(in: text)

                    VStack(alignment: isMine ? .trailing : .leading, spacing: 6) {
                        Text(text)
                            .font(.body)
                            .padding(.vertical, 10)
                            .padding(.horizontal, 14)
                            .foregroundStyle(isMine ? .white : .primary)
                            .background(
                                isMine
                                    ? AnyShapeStyle(LinearGradient(colors: [chatBrand, chatBrandAlt], startPoint: .topLeading, endPoint: .bottomTrailing))
                                    : AnyShapeStyle(Color(.systemGray4))
                            )
                            .clipShape(RoundedRectangle(cornerRadius: 20))
                            .shadow(color: isMine ? chatBrand.opacity(0.25) : .black.opacity(0.1), radius: 6, y: 2)
                            .gesture(TapGesture(count: 2).onEnded {
                                withAnimation(.spring(response: 0.25)) { showEmojiPicker.toggle() }
                            })

                        // Reaction pills
                        if !reactions.isEmpty {
                            ReactionPills(reactions: reactions, myReaction: myReaction, isMine: isMine) { emoji in
                                onReact?(emoji)
                            }
                            .transition(.scale(scale: 0.8).combined(with: .opacity))
                        }

                        // Link preview card — shown below the bubble when text contains a URL
                        if let url = linkURL {
                            LinkPreviewCard(url: url)
                                .frame(maxWidth: 260)
                                .transition(.opacity)
                        }
                    }
                    .contentShape(Rectangle())
                    .onTapGesture {
                        if showEmojiPicker {
                            withAnimation(.spring(response: 0.25)) { showEmojiPicker = false }
                        }
                    }
                    .contextMenu {
                        Button {
                            withAnimation(.spring(response: 0.25)) { showEmojiPicker.toggle() }
                        } label: {
                            Label("Reagieren", systemImage: "face.smiling")
                        }
                        if let onDelete {
                            Button(role: .destructive) { onDelete() } label: {
                                Label("Löschen", systemImage: "trash")
                            }
                        }
                    }
                }

                HStack(spacing: 4) {
                    Text(timestamp.formatted(date: .omitted, time: .shortened))
                    if isMine {
                        switch status {
                        case .sending: Text("Sende…")
                        case .failed(let errMsg):
                            Text("Fehler: \(errMsg)").foregroundStyle(.red)
                            if let onRetry {
                                Button(action: onRetry) {
                                    Image(systemName: "arrow.clockwise")
                                        .foregroundStyle(.red)
                                }
                                .buttonStyle(.plain)
                            }
                        case .sent: EmptyView()
                        }
                    }
                    if isLastRead {
                        Text("Gelesen").foregroundStyle(chatBrand)
                    }
                }
                .font(.caption2)
                .foregroundStyle(.secondary)
            }

            if !isMine { Spacer(minLength: 60) }
        }
    }
}
