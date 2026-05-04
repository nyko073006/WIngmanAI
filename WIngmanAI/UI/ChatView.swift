//
//  ChatView.swift
//  WingmanAI
//
//  Created by Nyko on 12.02.26.
//

import SwiftUI
import Auth
import Combine
import PhotosUI

private let chatBrand    = Color(.sRGB, red: 0xE8/255, green: 0x60/255, blue: 0x7A/255, opacity: 1)
private let chatBrandAlt = Color(.sRGB, red: 0xF5/255, green: 0x7C/255, blue: 0x5B/255, opacity: 1)

struct ChatView: View {
    @EnvironmentObject var auth: AppAuthService
    @Environment(\.dismiss) private var dismiss

    let matchId: UUID
    let otherName: String
    let otherUserId: UUID

    @StateObject private var vm = ChatViewModel()
    @State private var draft: String

    init(matchId: UUID, otherName: String, otherUserId: UUID, initialDraft: String = "") {
        self.matchId = matchId
        self.otherName = otherName
        self.otherUserId = otherUserId
        self._draft = State(initialValue: initialDraft)
    }
    @FocusState private var isTextFocused: Bool
    @State private var imagePickerItem: PhotosPickerItem? = nil
    @State private var fullscreenImageUrl: URL? = nil
    // Photo preview before sending
    @State private var pendingImageData: Data? = nil
    @State private var pendingUIImage: UIImage? = nil
    @State private var oneTimeEnabled: Bool = false
    // One-time view
    @State private var oneTimeViewItem: OneTimeViewItem? = nil
    @StateObject private var premium = PremiumService.shared
    @State private var showSubscription = false
    // reactions moved to vm.reactions / vm.myReactions (DB-backed)
    @State private var showReportDialog = false
    @State private var showBlockAlert = false
    @State private var showReportDetail = false
    @State private var pendingReportReason: String? = nil
    @State private var showDebrief = false
    @State private var showDatePlanner = false

    // True when the last message in the conversation was sent by us
    private var lastMessageIsFromMe: Bool {
        guard let myId = auth.session?.user.id,
              let last = vm.messages.last else { return false }
        return last.senderId == myId
    }

    var body: some View {
        VStack(spacing: 0) {
            if vm.isOffline {
                HStack(spacing: 6) {
                    Image(systemName: "wifi.slash")
                        .font(.caption)
                    Text("Offline – Nachrichten werden gesendet, sobald du wieder verbunden bist.")
                        .font(.caption)
                        .lineLimit(2)
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .frame(maxWidth: .infinity)
                .background(Color.orange)
                .transition(.move(edge: .top).combined(with: .opacity))
            }
            content
            if !vm.messages.isEmpty && (vm.isLoadingWingSuggestions || vm.wingmanResponse != nil || vm.wingmanError != nil) {
                Divider()
                WingmanBar(
                    response: vm.wingmanResponse,
                    isLoading: vm.isLoadingWingSuggestions,
                    errorMessage: vm.wingmanError,
                    waitingForReply: false,
                    keyboardIsUp: isTextFocused,
                    onConfirm: { s, label in
                        draft = s
                        vm.recordVariantPicked(label: label)
                        AnalyticsService.shared.track(.wingmanSuggestionTapped)
                        if let eventId = vm.wingmanResponse?.eventId {
                            Task { await AIService.shared.recordVariantChosen(eventId: eventId, label: label) }
                        }
                    },
                    onGenerateMore: {
                        if UsageLimitService.shared.canUseAI() {
                            UsageLimitService.shared.recordAIUse()
                            Task { await vm.loadWingSuggestions(matchId: matchId, otherName: otherName, draftText: draft) }
                        } else {
                            showSubscription = true
                        }
                    }
                )
            }
            Divider()
            composer
        }
        .animation(.easeInOut(duration: 0.25), value: vm.isOffline)
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(true)
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
                Button {
                    dismiss()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "chevron.left")
                            .font(.system(size: 17, weight: .semibold))
                        Text("Zurück")
                            .font(.body)
                    }
                    .foregroundStyle(chatBrand)
                }
            }
            ToolbarItem(placement: .principal) {
                VStack(spacing: 2) {
                    Text(otherName).font(.headline)
                    if vm.otherIsTyping {
                        TypingDotsView()
                    }
                }
            }
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Button { showDatePlanner = true } label: {
                        Label("Date planen", systemImage: "calendar.badge.plus")
                    }
                    Divider()
                    Button(role: .destructive) { showReportDialog = true } label: {
                        Label("Melden", systemImage: "flag")
                    }
                    Button(role: .destructive) { showBlockAlert = true } label: {
                        Label("Blockieren", systemImage: "hand.raised")
                    }
                } label: {
                    Image(systemName: "ellipsis")
                }
            }
            ToolbarItem(placement: .topBarTrailing) {
                // Regenerate button — costs 1 credit (first load on open is free)
                Button {
                    if UsageLimitService.shared.canUseAI() {
                        UsageLimitService.shared.recordAIUse()
                        AnalyticsService.shared.track(.wingmanUsed, properties: ["trigger": "manual"])
                        Task { await vm.loadWingSuggestions(matchId: matchId, otherName: otherName, draftText: draft) }
                    } else {
                        showSubscription = true
                    }
                } label: {
                    if vm.isLoadingWingSuggestions {
                        ProgressView().scaleEffect(0.8)
                    } else if lastMessageIsFromMe {
                        Image(systemName: "sparkles")
                            .overlay(alignment: .topTrailing) {
                                Image(systemName: "hourglass")
                                    .font(.system(size: 8, weight: .black))
                                    .foregroundStyle(.secondary)
                                    .offset(x: 4, y: -4)
                            }
                            .foregroundStyle(.secondary)
                    } else {
                        let hasCredits = UsageLimitService.shared.canUseAI()
                        Image(systemName: "sparkles")
                            .overlay(alignment: .topTrailing) {
                                if !hasCredits {
                                    Image(systemName: "lock.fill")
                                        .font(.system(size: 8, weight: .black))
                                        .foregroundStyle(chatBrand)
                                        .offset(x: 4, y: -4)
                                }
                            }
                    }
                }
                .accessibilityLabel(lastMessageIsFromMe ? "Warte auf Antwort" : (UsageLimitService.shared.canUseAI() ? "Neue Vorschläge (-1 Credit)" : "Vorschläge (Keine Credits)"))
                .disabled(vm.isLoadingWingSuggestions || lastMessageIsFromMe)
            }
        }
        .task(id: matchId) {
            guard let myId = auth.session?.user.id else { return }
            vm.setMyUserId(myId)
            await vm.loadInitial(matchId: matchId)
            await vm.startRealtime(matchId: matchId)
            // First auto-load is always free (no credit consumed) — only regenerate costs credits
            // Skip when there are no messages: the icebreaker buttons are shown inline instead
            if !lastMessageIsFromMe && !vm.isLoadingWingSuggestions && !vm.messages.isEmpty {
                await vm.loadWingSuggestions(matchId: matchId, otherName: otherName)
            }
        }
        .refreshable {
            await vm.loadInitial(matchId: matchId)
        }
        .fullScreenCover(item: Binding(
            get: { fullscreenImageUrl.map { FullscreenImageItem(url: $0) } },
            set: { fullscreenImageUrl = $0?.url }
        )) { item in
            FullscreenImageView(url: item.url)
        }
        .sheet(isPresented: $showSubscription) { SubscriptionView() }
        .sheet(isPresented: $showDatePlanner) {
            DatePlannerSheet(
                matchName: otherName,
                matchCity: vm.matchProfile?.city,
                matchProfile: vm.matchProfile
            )
            .presentationDetents([.large])
            .presentationDragIndicator(.visible)
        }
        .sheet(isPresented: $showDebrief) {
            DateDebriefView(matchName: otherName, matchId: matchId)
                .presentationDetents([.large])
                .presentationDragIndicator(.visible)
        }
        // Photo preview before sending
        .sheet(isPresented: Binding(
            get: { pendingUIImage != nil },
            set: { if !$0 { pendingUIImage = nil; pendingImageData = nil } }
        )) {
            if let uiImage = pendingUIImage, let data = pendingImageData {
                PhotoSendPreviewSheet(
                    image: uiImage,
                    oneTimeEnabled: $oneTimeEnabled,
                    onSend: {
                        guard let myId = auth.session?.user.id else { return }
                        let d = data; let ot = oneTimeEnabled
                        pendingUIImage = nil; pendingImageData = nil
                        Task { await vm.sendImage(matchId: matchId, senderId: myId, imageData: d, isOneTime: ot) }
                    },
                    onCancel: { pendingUIImage = nil; pendingImageData = nil }
                )
                .presentationDetents([.large])
                .presentationDragIndicator(.hidden)
            }
        }
        // One-time view fullscreen
        .fullScreenCover(item: $oneTimeViewItem) { item in
            OneTimeImageView(url: item.url) {
                Task { await vm.markOneTimeViewed(messageId: item.messageId, imageUrl: item.url.absoluteString) }
            }
        }
        .onChange(of: vm.pendingDebrief) { _, isPending in
            if isPending { showDebrief = true; vm.pendingDebrief = false }
        }
        .onDisappear {
            Task { await vm.stopRealtime() }
        }
        .alert("Fehler", isPresented: Binding(
            get: { vm.errorText != nil },
            set: { if !$0 { vm.errorText = nil } }
        )) {
            Button("OK", role: .cancel) { vm.errorText = nil }
        } message: {
            Text(vm.errorText ?? "")
        }
        .alert("Blockieren?", isPresented: $showBlockAlert) {
            Button("Blockieren", role: .destructive) {
                guard let myId = auth.session?.user.id else { return }
                Task {
                    do {
                        try await SwipeService.shared.block(blockerId: myId, blockedId: otherUserId)
                        dismiss()
                    } catch {
                        vm.errorText = AppError.userMessage(for: error)
                    }
                }
            }
            Button("Abbrechen", role: .cancel) {}
        } message: {
            Text("Dieser Nutzer wird für dich blockiert.")
        }
        .confirmationDialog("Melden", isPresented: $showReportDialog, titleVisibility: .visible) {
            ForEach(["Spam", "Belästigung", "Fake-Profil", "Unangemessene Fotos", "Sonstiges"], id: \.self) { reason in
                Button(reason) { pendingReportReason = reason; showReportDetail = true }
            }
            Button("Abbrechen", role: .cancel) {}
        }
        .sheet(isPresented: $showReportDetail, onDismiss: { pendingReportReason = nil }) {
            if let reason = pendingReportReason {
                ReportDetailSheet(
                    reason: reason,
                    targetName: otherName,
                    onSubmit: { note, alsoBlock in
                        showReportDetail = false
                        submitReport(reason: reason, note: note, alsoBlock: alsoBlock)
                    },
                    onCancel: { showReportDetail = false; pendingReportReason = nil }
                )
            }
        }
    }

    @ViewBuilder
    private func messageRow(index: Int, m: ChatViewModel.Message, myId: UUID?, lastMineId: UUID?) -> some View {
        let prev = index > 0 ? vm.messages[index - 1] : nil
        let newDay = prev == nil || !Calendar.current.isDate(m.createdAt, inSameDayAs: prev!.createdAt)
        let sameSenderAsPrev = !newDay && prev?.senderId == m.senderId
        if newDay {
            ChatDateSeparator(date: m.createdAt)
        }
        messageBubbleRow(m: m, myId: myId, lastMineId: lastMineId)
            .padding(.top, newDay ? 4 : (sameSenderAsPrev ? 3 : 10))
    }

    private func messageBubbleRow(m: ChatViewModel.Message, myId: UUID?, lastMineId: UUID?) -> some View {
        let isMine: Bool = myId == m.senderId
        let isLastRead: Bool = isMine && m.id == lastMineId
        let msgId: UUID = m.id
        return MessageBubble(
            messageId: m.id,
            text: m.text,
            isMine: isMine,
            timestamp: m.createdAt,
            status: m.status,
            isLastRead: isLastRead,
            isDeleted: m.isDeleted,
            reactions: vm.reactions[m.id] ?? [:],
            myReaction: vm.myReactions[m.id],
            onImageTap: { [self] url in fullscreenImageUrl = url },
            onOneTimeTap: isMine ? nil : { [self] url, mid in
                oneTimeViewItem = OneTimeViewItem(url: url, messageId: mid)
            },
            onRetry: isMine ? { Task { await vm.retry(messageId: msgId, matchId: matchId) } } : nil,
            onReact: { emoji in
                Task { await vm.toggleReaction(messageId: msgId, emoji: emoji) }
            },
            onDelete: isMine && !m.isDeleted ? {
                let silent = PremiumService.shared.isPremium
                Task { await vm.deleteMessage(m, silent: silent) }
            } : nil
        )
        .id(m.id)
    }

    private func submitReport(reason: String, note: String = "", alsoBlock: Bool) {
        guard let myId = auth.session?.user.id else {
            pendingReportReason = nil
            return
        }
        pendingReportReason = nil

        Task {
            do {
                try await SwipeService.shared.report(reporterId: myId, reportedId: otherUserId, reason: reason, note: note.isEmpty ? nil : note)
                if alsoBlock {
                    try await SwipeService.shared.block(blockerId: myId, blockedId: otherUserId)
                    dismiss()
                }
            } catch {
                vm.errorText = AppError.userMessage(for: error)
            }
        }
    }

    @ViewBuilder
    private var content: some View {
        if vm.isLoading && vm.messages.isEmpty {
            VStack(spacing: 10) {
                ProgressView()
                Text("Lade Nachrichten…")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if vm.messages.isEmpty {
            ScrollView {
                VStack(spacing: 0) {
                    OtherUserProfileSheet(userId: otherUserId, isEmbedded: true)
                    icebreakerSection
                }
            }
        } else {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {

                        if vm.hasMore {
                            Button {
                                Task { await vm.loadMore(matchId: matchId) }
                            } label: {
                                HStack(spacing: 8) {
                                    if vm.isLoadingMore { ProgressView().scaleEffect(0.9) }
                                    Text(vm.isLoadingMore ? "Lade…" : "Ältere laden")
                                }
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                                .padding(.vertical, 8)
                                .frame(maxWidth: .infinity)
                            }
                            .buttonStyle(.plain)
                        }

                        let myId = auth.session?.user.id
                        // "Gelesen" shows on the last of my messages that has a read_at stamp.
                        // Falls back to otherLastSeenAt for messages sent before the migration.
                        let lastReadMineId: UUID? = vm.messages.last(where: {
                            myId == $0.senderId && $0.readAt != nil
                        })?.id ?? {
                            guard let seen = vm.otherLastSeenAt else { return nil }
                            return vm.messages.last(where: { myId == $0.senderId && $0.createdAt <= seen })?.id
                        }()
                        let lastMineId = lastReadMineId

                        ForEach(Array(vm.messages.enumerated()), id: \.element.id) { (index: Int, m: ChatViewModel.Message) in
                            messageRow(index: index, m: m, myId: myId, lastMineId: lastMineId)
                        }
                        if vm.otherIsTyping {
                            TypingBubble()
                                .id("typing")
                                .transition(.opacity.combined(with: .scale(scale: 0.9, anchor: .bottomLeading)))
                        }
                    }
                    .padding(12)
                }
                .background(Color(.systemGroupedBackground))
                .scrollDismissesKeyboard(.interactively)
                .onChange(of: vm.messages.last?.id) { _, _ in
                    scrollToBottom(proxy)
                }
                .onChange(of: vm.messages.count) { old, _ in
                    // First load: wait for layout before scrolling
                    if old == 0 {
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                            scrollToBottom(proxy, animated: false)
                        }
                    } else {
                        scrollToBottom(proxy)
                    }
                }
                .onChange(of: vm.otherIsTyping) { _, isTyping in
                    if isTyping {
                        withAnimation(.easeOut(duration: 0.2)) {
                            proxy.scrollTo("typing", anchor: .bottom)
                        }
                    }
                }
                .onChange(of: isTextFocused) { _, focused in
                    if focused {
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.32) {
                            scrollToBottom(proxy)
                        }
                    }
                }
                .onAppear {
                    scrollToBottom(proxy, animated: false)
                }
            }
        }
    }

    private var icebreakerSection: some View {
        VStack(spacing: 16) {
            VStack(spacing: 6) {
                Image(systemName: "sparkles")
                    .font(.system(size: 28))
                    .foregroundStyle(chatBrand)
                Text("Noch keine Nachrichten")
                    .font(.headline)
                Text("Wingman hat ein paar Ideen 💡")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }

            VStack(spacing: 8) {
                ForEach(icebreakers(for: otherName), id: \.self) { msg in
                    Button {
                        draft = msg
                        isTextFocused = true
                    } label: {
                        HStack(spacing: 10) {
                            Image(systemName: "sparkle")
                                .font(.caption)
                                .foregroundStyle(chatBrand)
                            Text(msg)
                                .font(.subheadline)
                                .foregroundStyle(.primary)
                                .multilineTextAlignment(.leading)
                            Spacer(minLength: 0)
                            Image(systemName: "arrow.up.circle")
                                .foregroundStyle(chatBrand.opacity(0.6))
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 12)
                        .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 14))
                        .overlay(RoundedRectangle(cornerRadius: 14).stroke(chatBrand.opacity(0.12), lineWidth: 1))
                    }
                    .buttonStyle(.plain)
                }
            }

            Text("AI Co-Pilot · Tippe auf eine Idee, um sie anzupassen")
                .font(.caption2)
                .foregroundStyle(.tertiary)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 32)
    }

    private func icebreakers(for name: String) -> [String] {
        let first = name.components(separatedBy: " ").first ?? name
        return [
            LocalIcebreakerGenerator.make(name: first, city: nil, bio: "", interests: []),
            "Hey \(first) 😄 Was war dein letztes Abenteuer – egal ob groß oder klein?",
            "Hey \(first) ✨ Wenn du morgen irgendwo auf der Welt aufwachen könntest: Wo wäre das?"
        ]
    }

    private var composer: some View {
        HStack(alignment: .center, spacing: 10) {
            let isUploading = vm.isUploadingImage
            PhotosPicker(selection: $imagePickerItem, matching: .images) {
                Image(systemName: isUploading ? "arrow.up.circle.fill" : "photo.fill")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(isUploading ? Color.secondary : chatBrand)
                    .frame(width: 38, height: 38)
                    .background(Color(.systemGray6))
                    .clipShape(Circle())
                    .accessibilityLabel(isUploading ? "Lädt Foto hoch" : "Foto auswählen")
            }
            .disabled(isUploading || vm.isSending)
            .onChange(of: imagePickerItem) { _, item in
                guard let item else { return }
                imagePickerItem = nil
                Task {
                    guard let data = try? await item.loadTransferable(type: Data.self),
                          let uiImage = UIImage(data: data) else { return }
                    await MainActor.run {
                        pendingImageData = data
                        pendingUIImage = uiImage
                        oneTimeEnabled = false
                    }
                }
            }

            TextField("Nachricht…", text: $draft, axis: .vertical)
                .lineLimit(1...4)
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .background(
                    RoundedRectangle(cornerRadius: 24)
                        .fill(Color(.systemGray6))
                        .shadow(color: .black.opacity(0.04), radius: 4, y: 2)
                )
                .focused($isTextFocused)
                .disabled(vm.isSending)
                .onChange(of: draft) { _, _ in
                    vm.userDidType(matchId: matchId)
                }
                .onSubmit {
                    Task { await send() }
                }
                .frame(minHeight: 40)

            Button {
                Task { await send() }
            } label: {
                Image(systemName: vm.isSending ? "ellipsis" : "arrow.up")
                    .font(.system(size: 16, weight: .bold))
                    .foregroundStyle(.white)
                    .frame(width: 38, height: 38)
                    .background(
                        draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                            ? AnyShapeStyle(Color.secondary.opacity(0.35))
                            : AnyShapeStyle(LinearGradient(colors: [chatBrand, chatBrandAlt], startPoint: .topLeading, endPoint: .bottomTrailing))
                    )
                    .clipShape(Circle())
                    .accessibilityLabel(vm.isSending ? "Sendet Nachricht" : "Nachricht senden")
            }
            .disabled(vm.isSending || draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(Color(.systemBackground))
    }

    private func send() async {
        guard let myId = auth.session?.user.id else {
            vm.errorText = "Nicht eingeloggt."
            return
        }

        let raw = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        // Strip accidental [IMG] prefix from user-typed text (images go via photo picker)
        let text = raw.hasPrefix("[IMG]") ? String(raw.dropFirst(5)) : raw
        guard !text.isEmpty else { return }

        draft = ""
        isTextFocused = false
        await vm.send(matchId: matchId, senderId: myId, text: text)
    }

    private func scrollToBottom(_ proxy: ScrollViewProxy, animated: Bool = true) {
        let target: AnyHashable = vm.otherIsTyping ? AnyHashable("typing") : (vm.messages.last.map { AnyHashable($0.id) } ?? AnyHashable("typing"))
        if animated {
            withAnimation(.easeOut(duration: 0.18)) {
                proxy.scrollTo(target, anchor: .bottom)
            }
        } else {
            proxy.scrollTo(target, anchor: .bottom)
        }
    }

}

// MARK: - One-time view identifiable wrapper

private struct OneTimeViewItem: Identifiable {
    let id = UUID()
    let url: URL
    let messageId: UUID
}

// MARK: - Photo send preview sheet

private struct PhotoSendPreviewSheet: View {
    let image: UIImage
    @Binding var oneTimeEnabled: Bool
    let onSend: () -> Void
    let onCancel: () -> Void

    var body: some View {
        ZStack(alignment: .bottom) {
            // Fullscreen photo
            Color.black.ignoresSafeArea()
            Image(uiImage: image)
                .resizable()
                .scaledToFill()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .clipped()
                .ignoresSafeArea()

            // Top bar
            HStack {
                Button(action: onCancel) {
                    Image(systemName: "xmark")
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(.white)
                        .padding(10)
                        .background(.black.opacity(0.35), in: Circle())
                }
                Spacer()
                Text("Vorschau")
                    .font(.headline)
                    .foregroundStyle(.white)
                Spacer()
                // Balance spacing
                Color.clear.frame(width: 40, height: 40)
            }
            .padding(.horizontal, 16)
            .padding(.top, 56)
            .frame(maxHeight: .infinity, alignment: .top)

            // Bottom controls with blur
            VStack(spacing: 14) {
                Toggle(isOn: $oneTimeEnabled) {
                    HStack(spacing: 10) {
                        Text("🔥").font(.title3)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Einmal ansehen")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.white)
                            Text("Das Foto kann nur einmal geöffnet werden")
                                .font(.caption).foregroundStyle(.white.opacity(0.65))
                        }
                    }
                }
                .tint(chatBrand)

                Button(action: onSend) {
                    HStack(spacing: 8) {
                        Image(systemName: oneTimeEnabled ? "flame.fill" : "paperplane.fill")
                        Text("Senden").font(.headline)
                    }
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 16)
                    .background(
                        LinearGradient(colors: [chatBrand, chatBrandAlt],
                                       startPoint: .leading, endPoint: .trailing),
                        in: RoundedRectangle(cornerRadius: 16)
                    )
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 20)
            .padding(.top, 20)
            .padding(.bottom, 36)
            .background(.ultraThinMaterial)
        }
        .ignoresSafeArea()
    }
}

// MARK: - One-time image viewer (full screen, view-once)

private struct OneTimeImageView: View {
    let url: URL
    let onViewed: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var hasMarked = false

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            CachedAsyncImage(url: url) { phase in
                switch phase {
                case .success(let image):
                    image.resizable().scaledToFit()
                        .onAppear {
                            guard !hasMarked else { return }
                            hasMarked = true
                            onViewed()
                        }
                case .empty:
                    ProgressView().tint(.white)
                default:
                    VStack(spacing: 10) {
                        Image(systemName: "photo").font(.largeTitle)
                            .foregroundStyle(.white.opacity(0.6))
                        Text("Bild nicht verfügbar").font(.caption)
                            .foregroundStyle(.white.opacity(0.6))
                    }
                }
            }
        }
        .overlay(alignment: .top) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    Text("🔥").font(.title3)
                    Text("Einmal ansehen")
                        .font(.subheadline.weight(.semibold)).foregroundStyle(.white)
                    Spacer()
                    Button { dismiss() } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 28)).foregroundStyle(.white.opacity(0.8))
                    }
                    .accessibilityLabel("Schließen")
                }
                Text("Dieses Foto wird danach als angesehen markiert")
                    .font(.caption2).foregroundStyle(.white.opacity(0.55))
            }
            .padding(.horizontal, 20).padding(.top, 56)
        }
    }
}

#if false
private struct WingmanBar: View {
    let response: WingmanRouterResponse?
    let isLoading: Bool
    var waitingForReply: Bool = false
    var keyboardIsUp: Bool = false   // compact mode when keyboard is visible
    let onConfirm: (String, String) -> Void  // text in draft, label for learning
    var onGenerateMore: (() -> Void)? = nil

    @State private var selectedIndex: Int = -1  // -1 = use bestVariantIndex

    private struct VariantStyle {
        let label: String
        let emoji: String
        let color: Color
    }

    private let variantStyles: [String: VariantStyle] = [
        "safe":    VariantStyle(label: "Sanft",  emoji: "🟢", color: Color(.systemGreen)),
        "playful": VariantStyle(label: "Locker", emoji: "😄", color: chatBrand),
        "bold":    VariantStyle(label: "Mutig",  emoji: "🔥", color: Color(.systemOrange)),
    ]

    /// Strip any AI-generated label/emoji prefix the model sometimes adds to the text field.
    /// e.g. "🎭 Playful: Hallo" → "Hallo"   |   "Eröffnung: Hallo" → "Hallo"
    private func cleanText(_ raw: String) -> String {
        // Remove leading emoji clusters
        var s = raw.trimmingCharacters(in: .whitespaces)
        // Strip a leading emoji (up to 3 chars) + optional space
        let scalars = s.unicodeScalars
        var idx = s.startIndex
        if let first = scalars.first, first.properties.isEmoji {
            idx = s.index(after: idx)
            // Some emoji are 2 scalars (e.g. flag emoji); skip second if also emoji
            if idx < s.endIndex, s.unicodeScalars[idx].properties.isEmoji {
                idx = s.index(after: idx)
            }
            s = String(s[idx...]).trimmingCharacters(in: .whitespaces)
        }
        // Strip a leading word-like label followed by colon e.g. "Playful:", "Eröffnung:", "Bold:"
        if let colonRange = s.range(of: ":") {
            let prefix = String(s[..<colonRange.lowerBound])
            // Only strip if the prefix is a single word (no spaces) and ≤ 20 chars
            if !prefix.contains(" ") && prefix.count <= 20 {
                s = String(s[colonRange.upperBound...]).trimmingCharacters(in: .whitespaces)
            }
        }
        return s.isEmpty ? raw : s
    }

    var body: some View {
        ScrollView(.vertical, showsIndicators: false) {
        VStack(alignment: .leading, spacing: 8) {
            if waitingForReply {
                HStack(spacing: 6) {
                    Image(systemName: "hourglass")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Text("Warte auf Antwort…")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 9)
                .background(Color(.systemGray6), in: Capsule())
                .frame(maxWidth: .infinity)
            } else if isLoading {
                HStack(spacing: 8) {
                    ProgressView().scaleEffect(0.75)
                    Text("Wingman denkt…")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 9)
                .background(Color(.systemGray6), in: Capsule())
                .frame(maxWidth: .infinity)
            } else if let variants = response?.variants, !variants.isEmpty {
                let bestIdx = response?.bestVariantIndex ?? 0
                let activeIdx = selectedIndex >= 0 && selectedIndex < variants.count ? selectedIndex : min(bestIdx, variants.count - 1)
                let activeVariant = variants[activeIdx]
                let activeStyle = variantStyles[activeVariant.label.lowercased()] ?? VariantStyle(label: activeVariant.label, emoji: "✨", color: chatBrand)
                let isRecommended = activeIdx == min(bestIdx, variants.count - 1) && selectedIndex < 0

                // Header
                HStack {
                    HStack(spacing: 4) {
                        Image(systemName: "sparkles")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(chatBrand)
                        Text("Wingman")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(chatBrand)
                        if let confidence = response?.confidence {
                            Text("· \(Int(confidence * 100))%")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                    Spacer()
                    if let onGenerateMore {
                        Button { onGenerateMore() } label: {
                            HStack(spacing: 3) {
                                Image(systemName: "arrow.clockwise")
                                Text("Neu generieren")
                            }
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                    }
                }

                // Big preview card — tap to put in text field
                let cleanedText = cleanText(activeVariant.text)
                Button { onConfirm(cleanedText, activeVariant.label) } label: {
                    HStack(alignment: .top, spacing: 10) {
                        VStack(alignment: .leading, spacing: 4) {
                            HStack(spacing: 4) {
                                Text(activeStyle.emoji).font(.caption)
                                Text(activeStyle.label)
                                    .font(.caption.weight(.bold))
                                    .foregroundStyle(activeStyle.color)
                                if isRecommended {
                                    Text("· Empfohlen")
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                            }
                            Text(cleanedText)
                                .font(.subheadline)
                                .foregroundStyle(.primary)
                                .multilineTextAlignment(.leading)
                                .fixedSize(horizontal: false, vertical: true) // never clip vertically
                        }
                        Spacer(minLength: 0)
                        VStack {
                            Image(systemName: "arrow.up.circle.fill")
                                .font(.title3)
                                .foregroundStyle(activeStyle.color)
                            Text("Übernehmen")
                                .font(.system(size: 9))
                                .foregroundStyle(.secondary)
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 12)
                    .background(activeStyle.color.opacity(0.08), in: RoundedRectangle(cornerRadius: 16))
                    .overlay(RoundedRectangle(cornerRadius: 16).stroke(activeStyle.color.opacity(0.25), lineWidth: 1))
                }
                .buttonStyle(.plain)

                // Other variant chips — tap to preview (no text field yet)
                let otherVariants = variants.indices.filter { $0 != activeIdx }
                if !otherVariants.isEmpty {
                    HStack(spacing: 8) {
                        ForEach(otherVariants, id: \.self) { idx in
                            let v = variants[idx]
                            let style = variantStyles[v.label.lowercased()] ?? VariantStyle(label: v.label, emoji: "💬", color: .secondary)
                            Button { withAnimation(.easeInOut(duration: 0.18)) { selectedIndex = idx } } label: {
                                HStack(spacing: 5) {
                                    Text(style.emoji).font(.caption)
                                    Text(style.label)
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(style.color)
                                }
                                .padding(.horizontal, 12)
                                .padding(.vertical, 7)
                                .background(style.color.opacity(0.08), in: Capsule())
                                .overlay(Capsule().stroke(style.color.opacity(0.15), lineWidth: 1))
                            }
                            .buttonStyle(.plain)
                        }
                        Spacer()
                    }
                }

                if let flags = response?.riskFlags, !flags.isEmpty {
                    HStack(spacing: 4) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                            .font(.caption2)
                        Text("Nachricht konnte nicht generiert werden.")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .animation(.easeInOut(duration: 0.2), value: isLoading)
        .onChange(of: response?.variants?.first?.text) { _, _ in
            selectedIndex = -1  // reset when new suggestions arrive
        }
        } // end ScrollView content
        .background(Color(.systemBackground))
        // Compact when keyboard is up so messages above stay visible.
        // Full height when keyboard is down so longer suggestions aren't clipped.
        .frame(maxHeight: keyboardIsUp ? 130 : 220)
    }
}

private struct MessageBubble: View {
    var messageId: UUID = UUID()
    let text: String
    let isMine: Bool
    let timestamp: Date
    let status: ChatViewModel.SendStatus
    var isLastRead: Bool = false
    var isDeleted: Bool = false
    /// emoji → count for all reactions on this message
    var reactions: [String: Int] = [:]
    /// emoji the current user reacted with (nil = no reaction)
    var myReaction: String? = nil
    var onImageTap: ((URL) -> Void)? = nil
    var onOneTimeTap: ((URL, UUID) -> Void)? = nil
    var onRetry: (() -> Void)? = nil
    var onReact: ((String) -> Void)? = nil
    var onDelete: (() -> Void)? = nil

    @State private var showEmojiPicker: Bool = false

    private static let emojiChoices = ["❤️", "😂", "😮", "😢", "👍", "🔥"]

    // [IMG]url       — normal photo
    // [IMG1T]url     — one-time, not yet viewed
    // [IMG1TV]url    — one-time, already viewed
    private var isImage: Bool       { text.hasPrefix("[IMG]") && !text.hasPrefix("[IMG1T]") }
    private var isOneTime: Bool     { text.hasPrefix("[IMG1T]") && !text.hasPrefix("[IMG1TV]") }
    private var isOneTimeViewed: Bool { text.hasPrefix("[IMG1TV]") }
    private var imageURL: URL? {
        if isImage         { return URL(string: String(text.dropFirst(5))) }
        if isOneTime       { return URL(string: String(text.dropFirst(7))) }
        if isOneTimeViewed { return URL(string: String(text.dropFirst(8))) }
        return nil
    }

    var body: some View {
        HStack(alignment: .bottom) {
            if isMine { Spacer(minLength: 60) }

            VStack(alignment: isMine ? .trailing : .leading, spacing: 3) {

                // Emoji picker bar — appears on double-tap or context menu
                if showEmojiPicker {
                    HStack(spacing: 6) {
                        ForEach(Self.emojiChoices, id: \.self) { emoji in
                            Button {
                                onReact?(emoji)
                                withAnimation(.spring(response: 0.25)) { showEmojiPicker = false }
                                UIImpactFeedbackGenerator(style: .light).impactOccurred()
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
                    .padding(.horizontal, 10).padding(.vertical, 8)
                    .background(.ultraThinMaterial, in: Capsule())
                    .shadow(color: .black.opacity(0.18), radius: 12, y: 4)
                    .transition(.scale(scale: 0.8, anchor: isMine ? .bottomTrailing : .bottomLeading).combined(with: .opacity))
                }

                if isOneTimeViewed {
                    // Einmal-Foto bereits angesehen — verbrannt 🔥
                    HStack(spacing: 6) {
                        Text("🔥")
                        Text("Einmal angesehen")
                            .font(.subheadline.weight(.medium))
                    }
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 12)
                    .background(Color(.systemGray5), in: RoundedRectangle(cornerRadius: 20))
                } else if isOneTime, let url = imageURL {
                    if isMine {
                        // Sender sieht sein Einmal-Foto immer
                        CachedAsyncImage(url: url) { phase in
                            switch phase {
                            case .success(let image):
                                image.resizable().scaledToFill()
                                    .frame(maxWidth: 220, maxHeight: 260).clipped()
                            case .empty:
                                ZStack {
                                    RoundedRectangle(cornerRadius: 14).fill(Color(.systemGray5))
                                        .frame(width: 180, height: 180)
                                    ProgressView()
                                }
                            default:
                                ZStack {
                                    RoundedRectangle(cornerRadius: 14).fill(Color(.systemGray5))
                                        .frame(width: 180, height: 180)
                                    Image(systemName: "photo").font(.title2).foregroundStyle(.secondary)
                                }
                            }
                        }
                        .clipShape(RoundedRectangle(cornerRadius: 18))
                        .overlay(alignment: .topTrailing) {
                            Text("🔥").font(.title3)
                                .padding(6)
                                .background(.ultraThinMaterial, in: Circle())
                                .offset(x: 6, y: -6)
                        }
                        .onTapGesture { onImageTap?(url) }
                    } else {
                        // Empfänger sieht Platzhalter → antippen öffnet OneTimeImageView
                        Button { onOneTimeTap?(url, messageId) } label: {
                            HStack(spacing: 12) {
                                Image(systemName: "flame.fill")
                                    .font(.title2).foregroundStyle(.orange)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("Foto")
                                        .font(.subheadline.weight(.semibold)).foregroundStyle(.primary)
                                    Text("Einmal ansehen")
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                            }
                            .padding(.horizontal, 16).padding(.vertical, 14)
                            .background(Color(.systemGray5), in: RoundedRectangle(cornerRadius: 20))
                        }
                        .buttonStyle(.plain)
                    }
                } else if let url = imageURL {
                    // Normales Foto
                    CachedAsyncImage(url: url) { phase in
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
                    .onTapGesture { onImageTap?(url) }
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
                    VStack(alignment: isMine ? .trailing : .leading, spacing: 4) {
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

                        // Reaction pills
                        if !reactions.isEmpty {
                            let sorted = reactions.sorted { $0.value > $1.value }
                            HStack(spacing: 4) {
                                ForEach(sorted, id: \.key) { entry in
                                    let isMineEmoji = myReaction == entry.key
                                    Button {
                                        onReact?(entry.key)
                                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                                    } label: {
                                        HStack(spacing: 2) {
                                            Text(entry.key).font(.system(size: 13))
                                            if entry.value > 1 {
                                                Text("\(entry.value)")
                                                    .font(.system(size: 10, weight: .semibold))
                                                    .foregroundStyle(isMineEmoji ? .white : .primary)
                                            }
                                        }
                                        .padding(.horizontal, 7).padding(.vertical, 3)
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
                            .transition(.scale(scale: 0.8).combined(with: .opacity))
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

// MARK: - Typing indicators

private struct TypingDotsView: View {
    @State private var phase: Int = 0
    private let timer = Timer.publish(every: 0.4, on: .main, in: .common).autoconnect()

    var body: some View {
        HStack(spacing: 3) {
            ForEach(0..<3) { i in
                Circle()
                    .fill(Color.secondary)
                    .frame(width: 4, height: 4)
                    .scaleEffect(phase == i ? 1.4 : 0.8)
                    .animation(.easeInOut(duration: 0.35), value: phase)
            }
        }
        .onReceive(timer) { _ in phase = (phase + 1) % 3 }
    }
}

private struct TypingBubble: View {
    @State private var phase: Int = 0
    private let timer = Timer.publish(every: 0.4, on: .main, in: .common).autoconnect()

    var body: some View {
        HStack {
            HStack(spacing: 5) {
                ForEach(0..<3) { i in
                    Circle()
                        .fill(Color.secondary.opacity(0.6))
                        .frame(width: 8, height: 8)
                        .scaleEffect(phase == i ? 1.3 : 0.85)
                        .offset(y: phase == i ? -3 : 0)
                        .animation(.easeInOut(duration: 0.35), value: phase)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .background(Color(.systemGray6))
            .clipShape(RoundedRectangle(cornerRadius: 20))
            Spacer(minLength: 60)
        }
        .onReceive(timer) { _ in phase = (phase + 1) % 3 }
    }
}

// MARK: - Fullscreen image viewer

private struct FullscreenImageItem: Identifiable {
    let id = UUID()
    let url: URL
}

private struct ChatDateSeparator: View {
    let date: Date

    private var label: String {
        let cal = Calendar.current
        if cal.isDateInToday(date) { return "Heute" }
        if cal.isDateInYesterday(date) { return "Gestern" }
        return date.formatted(.dateTime.day().month(.abbreviated).year())
    }

    var body: some View {
        HStack(spacing: 8) {
            Rectangle().fill(Color(.systemGray4)).frame(height: 0.5)
            Text(label)
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .background(Color(.systemGray6), in: Capsule())
            Rectangle().fill(Color(.systemGray4)).frame(height: 0.5)
        }
        .padding(.vertical, 6)
        .padding(.horizontal, 4)
    }
}

private struct FullscreenImageView: View {
    let url: URL
    @Environment(\.dismiss) private var dismiss
    @State private var scale: CGFloat = 1
    @State private var offset: CGSize = .zero

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            CachedAsyncImage(url: url) { phase in
                switch phase {
                case .success(let image):
                    image.resizable()
                        .scaledToFit()
                        .scaleEffect(scale)
                        .offset(offset)
                        .gesture(
                            MagnificationGesture()
                                .onChanged { scale = max(1, $0) }
                                .onEnded { _ in withAnimation(.spring()) { if scale < 1.2 { scale = 1; offset = .zero } } }
                        )
                        .simultaneousGesture(
                            DragGesture()
                                .onChanged { if scale == 1 { offset = $0.translation } }
                                .onEnded { v in
                                    if scale == 1 && abs(v.translation.height) > 80 { dismiss() }
                                    else { withAnimation(.spring()) { offset = .zero } }
                                }
                        )
                default:
                    ProgressView().tint(.white)
                }
            }
        }
        .overlay(alignment: .topTrailing) {
            Button { dismiss() } label: {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 30))
                    .foregroundStyle(.white.opacity(0.8))
                    .padding(20)
            }
            .accessibilityLabel("Schließen")
        }
    }
}

#endif
