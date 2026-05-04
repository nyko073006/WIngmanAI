//
//  ChatViewModel.swift
//  WingmanAI
//
//  Created by Nyko on 12.02.26.
//

import Foundation
import Combine
import Supabase
import UIKit
import Network

@MainActor
final class ChatViewModel: ObservableObject {

    enum SendStatus: Equatable {
        case sent
        case sending
        case failed(String)
    }

    struct Message: Identifiable, Equatable {
        let id: UUID
        let senderId: UUID
        let text: String
        let createdAt: Date
        var deletedAt: Date? = nil
        var deletedSilent: Bool = false
        var readAt: Date? = nil
        var status: SendStatus = .sent

        var isDeleted: Bool { deletedAt != nil }
    }

    @Published var isLoading: Bool = false
    @Published var isLoadingMore: Bool = false
    @Published var hasMore: Bool = true

    @Published var isSending: Bool = false
    @Published var isUploadingImage: Bool = false
    @Published var isOffline: Bool = false
    @Published var errorText: String? = nil
    @Published var messages: [Message] = []
    @Published var otherLastSeenAt: Date? = nil
    @Published var wingmanResponse: WingmanRouterResponse? = nil
    @Published var isLoadingWingSuggestions: Bool = false
    @Published var wingmanError: String? = nil

    // MARK: - Reactions
    // [messageId: [emoji: count]]  — derived from reactionRows
    @Published var reactions: [UUID: [String: Int]] = [:]
    // Which emoji did the current user react with per message
    @Published var myReactions: [UUID: String] = [:]

    private struct ReactionRow: Decodable {
        let id: UUID
        let message_id: UUID
        let user_id: UUID
        let emoji: String
    }

    /// True when a date was previously detected for this match and enough time has passed → auto-open debrief
    @Published var pendingDebrief: Bool = false
    @Published var matchProfile: WingmanMatchProfile? = nil
    /// Set by external callers (push tap) to force the debrief open
    var forcedDebriefMatchId: UUID? = nil

    var wingSuggestions: [String] {
        wingmanResponse?.variants?.map { $0.text } ?? []
    }

    private var client: SupabaseClient { SupabaseClientProvider.shared.client }

    private struct MessageRow: Decodable {
        let id: UUID
        let sender_id: UUID
        let text: String
        let created_at: Date
        let match_id: UUID
        let deleted_at: Date?
        let deleted_silent: Bool?
        let read_at: Date?
    }

    private struct MessageInsert: Encodable {
        let match_id: UUID
        let sender_id: UUID
        let text: String
    }

    // MARK: - Realtime

    private var channel: RealtimeChannelV2?
    private var streamTask: Task<Void, Never>?
    private var currentMatchId: UUID?

    // MARK: - Step 4 Read receipts (DB)
    private var myUserId: UUID?
    private var otherName: String = ""

    // MARK: - Offline Queue

    private struct QueuedMessage: Codable {
        let matchId: UUID
        let senderId: UUID
        let text: String
        let tempId: UUID
    }

    private var networkMonitor: NWPathMonitor?
    private var offlineQueueKey: String { "offline_msg_queue_\(myUserId?.uuidString ?? "guest")" }

    private func startNetworkMonitor() {
        guard networkMonitor == nil else { return }
        let monitor = NWPathMonitor()
        networkMonitor = monitor
        monitor.pathUpdateHandler = { [weak self] path in
            Task { @MainActor [weak self] in
                self?.isOffline = path.status != .satisfied
                if path.status == .satisfied {
                    self?.retryOfflineQueue()
                }
            }
        }
        monitor.start(queue: DispatchQueue(label: "nw.monitor"))
    }

    private func enqueueOffline(matchId: UUID, senderId: UUID, text: String, tempId: UUID) {
        var queue = loadOfflineQueue()
        queue.append(QueuedMessage(matchId: matchId, senderId: senderId, text: text, tempId: tempId))
        saveOfflineQueue(queue)
    }

    private func retryOfflineQueue() {
        let queue = loadOfflineQueue()
        guard !queue.isEmpty else { return }
        saveOfflineQueue([])
        for item in queue {
            Task { await self.send(matchId: item.matchId, senderId: item.senderId, text: item.text) }
        }
    }

    private func loadOfflineQueue() -> [QueuedMessage] {
        guard let data = UserDefaults.standard.data(forKey: offlineQueueKey),
              let decoded = try? JSONDecoder().decode([QueuedMessage].self, from: data)
        else { return [] }
        return decoded
    }

    private func saveOfflineQueue(_ queue: [QueuedMessage]) {
        guard let data = try? JSONEncoder().encode(queue) else { return }
        UserDefaults.standard.set(data, forKey: offlineQueueKey)
    }

    // MARK: - Step 5 Typing

    @Published var otherIsTyping: Bool = false

    private var typingOffTask: Task<Void, Never>?
    private var typingTimeoutTask: Task<Void, Never>?
    private var lastTypingSentAt: Date = .distantPast

    /// Call from ChatView on each draft change.
    func userDidType(matchId: UUID) {
        // Only send typing for the currently active match channel
        guard currentMatchId == matchId else { return }
        guard let ch = channel else { return }
        guard let uid = myUserId else { return }

        // Throttle to avoid spamming
        let now = Date()
        if now.timeIntervalSince(lastTypingSentAt) < 0.35 { return }
        lastTypingSentAt = now

        // Send typing=true (fire-and-forget)
        Task {
            try? await ch.broadcast(event: "typing", message: [
                "user_id": uid.uuidString,
                "match_id": matchId.uuidString,
                "typing": "true"
            ])
        }

        // Schedule typing=false after idle
        typingOffTask?.cancel()
        typingOffTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            guard let self else { return }
            await self.sendTypingOff(matchId: matchId)
        }
    }

    /// Call once from ChatView (onAppear) so the VM can write match_reads.
    func setMyUserId(_ id: UUID) {
        self.myUserId = id
        startNetworkMonitor()
    }

    private func sendTypingOff(matchId: UUID) async {
        guard currentMatchId == matchId else { return }
        guard let ch = channel else { return }
        guard let uid = myUserId else { return }
        try? await ch.broadcast(event: "typing", message: [
            "user_id": uid.uuidString,
            "match_id": matchId.uuidString,
            "typing": "false"
        ])
    }

    private func startTypingListener(matchId: UUID) {
        guard let ch = channel else { return }
        let myUid = myUserId?.uuidString

        let stream = ch.broadcastStream(event: "typing")
        Task { [weak self] in
            guard let self else { return }

            func str(_ v: AnyJSON?) -> String? {
                if case let .string(s) = v { return s }
                return nil
            }

            for await raw in stream {
                // Some SDK versions deliver the user payload directly, others wrap it as {"payload": {...}}.
                var payload = raw
                if case let .object(inner)? = raw["payload"] {
                    payload = inner
                }

                let sender = str(payload["user_id"]) ?? ""
                if sender.isEmpty { continue }
                if let myUid, sender == myUid { continue }

                guard str(payload["match_id"]) == matchId.uuidString else { continue }

                let typingStr = str(payload["typing"]) ?? "false"
                let isTyping = (typingStr == "true")

                await MainActor.run {
                    self.otherIsTyping = isTyping
                    // Auto-timeout: clear after 3s in case typing=false is never sent
                    self.typingTimeoutTask?.cancel()
                    if isTyping {
                        self.typingTimeoutTask = Task { [weak self] in
                            try? await Task.sleep(nanoseconds: 3_000_000_000)
                            guard let self, !Task.isCancelled else { return }
                            await MainActor.run { self.otherIsTyping = false }
                        }
                    }
                }
            }
        }
    }

    private struct MatchReadUpsert: Encodable {
        let match_id: UUID
        let user_id: UUID
        let last_seen_at: Date
    }

    private func upsertLastSeen(matchId: UUID) async {
        guard let uid = myUserId else { return }
        do {
            let payload: [String: String] = [
                "match_id": matchId.uuidString,
                "user_id": uid.uuidString,
                "last_seen_at": Formatter.iso8601.string(from: Date())
            ]
            
            _ = try await client
                .from("match_reads")
                .upsert(
                    payload,
                    onConflict: "match_id,user_id"
                )
                .execute()
        } catch {
            // silent — read receipts are non-critical
        }
    }

    /// Stamps `read_at` on all received messages that haven't been read yet,
    /// and updates the local model so the sender sees "Gelesen" immediately.
    func markMessagesRead(matchId: UUID) async {
        guard let myId = myUserId else { return }
        let unread = messages.filter { $0.senderId != myId && $0.readAt == nil && !$0.isDeleted }
        guard !unread.isEmpty else { return }

        let now = Date()
        let isoStr = Formatter.iso8601.string(from: now)
        let ids = unread.map { $0.id.uuidString }

        // Optimistic local update
        for i in messages.indices where messages[i].senderId != myId && messages[i].readAt == nil {
            messages[i].readAt = now
        }

        // Persist to DB (best-effort)
        _ = try? await client
            .from("messages")
            .update(["read_at": isoStr])
            .in("id", values: ids)
            .execute()
    }

    // MARK: - Reaction helpers

    func loadReactions(matchId: UUID) async {
        guard let myId = myUserId else { return }
        struct Row: Decodable { let message_id: UUID; let user_id: UUID; let emoji: String }
        guard let rows: [Row] = try? await client
            .from("message_reactions")
            .select("message_id,user_id,emoji")
            .in("message_id", values: messages.map { $0.id.uuidString })
            .execute()
            .value
        else { return }

        var newReactions: [UUID: [String: Int]] = [:]
        var newMine: [UUID: String] = [:]
        for row in rows {
            newReactions[row.message_id, default: [:]][row.emoji, default: 0] += 1
            if row.user_id == myId { newMine[row.message_id] = row.emoji }
        }
        reactions = newReactions
        myReactions = newMine
    }

    func toggleReaction(messageId: UUID, emoji: String) async {
        guard let myId = myUserId else { return }

        if let current = myReactions[messageId] {
            // Remove existing reaction (optimistic)
            myReactions.removeValue(forKey: messageId)
            if var counts = reactions[messageId] {
                counts[current, default: 1] -= 1
                if counts[current, default: 0] <= 0 { counts.removeValue(forKey: current) }
                if counts.isEmpty { reactions.removeValue(forKey: messageId) }
                else { reactions[messageId] = counts }
            }
            _ = try? await client
                .from("message_reactions")
                .delete()
                .eq("message_id", value: messageId.uuidString)
                .eq("user_id", value: myId.uuidString)
                .execute()

            // If tapping same emoji → just remove. If different → set new one below.
            if current == emoji { return }
        }

        // Add new reaction (optimistic)
        myReactions[messageId] = emoji
        reactions[messageId, default: [:]][emoji, default: 0] += 1

        struct Insert: Encodable { let message_id: UUID; let user_id: UUID; let emoji: String }
        _ = try? await client
            .from("message_reactions")
            .upsert(Insert(message_id: messageId, user_id: myId, emoji: emoji),
                    onConflict: "message_id,user_id")
            .execute()
    }

    private func startReactionListener(matchId: UUID) {
        guard let ch = channel else { return }
        let messageIds = Set(messages.map { $0.id.uuidString })

        let insertStream = ch.postgresChange(
            Realtime.InsertAction.self,
            schema: "public",
            table: "message_reactions"
        )
        let deleteStream = ch.postgresChange(
            Realtime.DeleteAction.self,
            schema: "public",
            table: "message_reactions"
        )

        Task { [weak self] in
            guard let self else { return }
            for await ins in insertStream {
                guard let row = try? ins.decodeRecord(as: ReactionRow.self, decoder: JSONDecoder()) else { continue }
                guard messageIds.contains(row.message_id.uuidString) else { continue }
                self.reactions[row.message_id, default: [:]][row.emoji, default: 0] += 1
                if row.user_id == self.myUserId {
                    self.myReactions[row.message_id] = row.emoji
                }
            }
        }
        Task { [weak self] in
            guard let self else { return }
            for await del in deleteStream {
                guard let row = try? del.decodeOldRecord(as: ReactionRow.self, decoder: JSONDecoder()) else { continue }
                if var counts = self.reactions[row.message_id] {
                    counts[row.emoji, default: 1] -= 1
                    if counts[row.emoji, default: 0] <= 0 { counts.removeValue(forKey: row.emoji) }
                    if counts.isEmpty { self.reactions.removeValue(forKey: row.message_id) }
                    else { self.reactions[row.message_id] = counts }
                }
                if row.user_id == self.myUserId {
                    self.myReactions.removeValue(forKey: row.message_id)
                }
            }
        }
    }

    private var oldestCursor: Date? = nil
    private let pageSize: Int = 60

    private static let decoder: JSONDecoder = {
        let d = JSONDecoder()
        let f1 = Formatter.iso8601Fractional
        let f2 = Formatter.iso8601
        
        d.dateDecodingStrategy = .custom { decoder in
            let c = try decoder.singleValueContainer()
            let s = try c.decode(String.self)

            if let dt = f1.date(from: s) ?? f2.date(from: s) { return dt }
            throw DecodingError.dataCorruptedError(in: c, debugDescription: "Invalid ISO8601 date: \(s)")
        }
        return d
    }()

    func startRealtime(matchId: UUID) async {
        if currentMatchId == matchId, channel != nil, streamTask != nil { return }

        await stopRealtime()
        currentMatchId = matchId

        let uniqueChannelName = "chat-\(matchId.uuidString)-\(UUID().uuidString)"
        let ch = client.realtimeV2.channel(uniqueChannelName)
        channel = ch

        let insertStream = ch.postgresChange(
            Realtime.InsertAction.self,
            schema: "public",
            table: "messages",
            filter: .eq("match_id", value: matchId.uuidString)
        )
        let updateStream = ch.postgresChange(
            Realtime.UpdateAction.self,
            schema: "public",
            table: "messages",
            filter: .eq("match_id", value: matchId.uuidString)
        )

        streamTask = Task { [weak self] in
            guard let self else { return }

            do {
                try await ch.subscribeWithError()
                await self.upsertLastSeen(matchId: matchId)
                self.startTypingListener(matchId: matchId)
                self.startReactionListener(matchId: matchId)
            } catch {
                return
            }

            // UPDATE stream — detect when the other person reads our messages
            Task { [weak self] in
                guard let self else { return }
                do {
                    for await update in updateStream {
                        guard let row = try? update.decodeRecord(as: MessageRow.self, decoder: Self.decoder) else { continue }
                        if let idx = self.messages.firstIndex(where: { $0.id == row.id }) {
                            let cur = self.messages[idx]
                            self.messages[idx] = Message(
                                id: cur.id, senderId: cur.senderId, text: cur.text,
                                createdAt: cur.createdAt, deletedAt: row.deleted_at,
                                deletedSilent: row.deleted_silent ?? false,
                                readAt: row.read_at ?? cur.readAt,
                                status: cur.status
                            )
                        }
                    }
                }
            }

            do {
                for await insert in insertStream {
                    let row = try insert.decodeRecord(as: MessageRow.self, decoder: Self.decoder)

                    let msg = Message(
                        id: row.id,
                        senderId: row.sender_id,
                        text: row.text,
                        createdAt: row.created_at,
                        readAt: row.read_at,
                        status: .sent
                    )

                    if let idx = self.messages.firstIndex(where: {
                        $0.status != .sent &&
                        $0.senderId == msg.senderId &&
                        $0.text == msg.text &&
                        abs($0.createdAt.timeIntervalSince(msg.createdAt)) < 2
                    }) {
                        self.messages[idx] = msg
                    } else if !self.messages.contains(where: { $0.id == msg.id }) {
                        self.messages.append(msg)
                        let isFromThem = msg.senderId != (self.myUserId ?? UUID())
                        if isFromThem {
                            // Mark their message as read immediately
                            Task { [weak self] in await self?.markMessagesRead(matchId: matchId) }
                            if AIService.shared.isEnabled,
                               !self.isLoadingWingSuggestions,
                               self.wingmanResponse == nil,
                               !self.otherName.isEmpty {
                                Task { [weak self] in
                                    guard let self else { return }
                                    await self.loadWingSuggestions(matchId: matchId, otherName: self.otherName)
                                }
                            }
                        }
                    }

                    self.messages.sort { $0.createdAt < $1.createdAt }
                    self.oldestCursor = self.messages.first?.createdAt

                    await self.upsertLastSeen(matchId: matchId)
                    await self.fetchOtherLastSeen(matchId: matchId)
                }
            } catch {
                if Task.isCancelled { return }
            }

            // Stream ended — reconnect after 2s
            guard !Task.isCancelled else { return }
            await client.realtimeV2.removeChannel(ch)
            self.channel = nil
            self.streamTask = nil
            Task { [weak self] in
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                guard let self, !Task.isCancelled, self.currentMatchId == matchId else { return }
                await self.startRealtime(matchId: matchId)
            }
        }
    }

    func fetchOtherLastSeen(matchId: UUID) async {
        guard let myId = myUserId else { return }
        struct Row: Decodable { let user_id: UUID; let last_seen_at: Date }
        guard let response = try? await client
            .from("match_reads")
            .select("user_id,last_seen_at")
            .eq("match_id", value: matchId.uuidString)
            .execute() else { return }
        guard let rows = try? Self.decoder.decode([Row].self, from: response.data) else { return }
        if let other = rows.first(where: { $0.user_id != myId }) {
            self.otherLastSeenAt = other.last_seen_at
        }
    }

    func sendImage(matchId: UUID, senderId: UUID, imageData: Data, isOneTime: Bool = false) async {
        let compressed = compressImage(imageData) ?? imageData

        isUploadingImage = true
        defer { isUploadingImage = false }

        let bucket = "message-photos"
        let path = "\(matchId.uuidString.lowercased())/\(UUID().uuidString.lowercased()).jpg"
        let accessToken = (try? await SupabaseClientProvider.shared.client.auth.session.accessToken) ?? ""

        do {
            let url = SupabaseClientProvider.shared.supabaseURL
                .appendingPathComponent("storage/v1/object/\(bucket)/\(path)")
            var req = URLRequest(url: url)
            req.httpMethod = "POST"
            req.httpBody = compressed
            req.setValue(SupabaseClientProvider.shared.anonKey, forHTTPHeaderField: "apikey")
            req.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
            req.setValue("image/jpeg", forHTTPHeaderField: "Content-Type")
            req.setValue("true", forHTTPHeaderField: "x-upsert")
            let (uploadData, uploadResp) = try await URLSession.shared.data(for: req)
            if let http = uploadResp as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                let body = String(data: uploadData, encoding: .utf8) ?? ""
                throw NSError(domain: "StorageUpload", code: http.statusCode,
                              userInfo: [NSLocalizedDescriptionKey: "Upload fehlgeschlagen (\(http.statusCode)). \(body)"])
            }

            // store only the relative path; signed URLs will be fetched dynamically on read
            let prefix = isOneTime ? "[IMG1T]" : "[IMG]"
            await send(matchId: matchId, senderId: senderId, text: "\(prefix)\(path)")
        } catch {
            self.errorText = "Bild konnte nicht gesendet werden. \(AppError.userMessage(for: error))"
        }
    }

    func markOneTimeViewed(messageId: UUID, imageUrl: String) async {
        let newText = "[IMG1TV]\(imageUrl)"
        if let idx = messages.firstIndex(where: { $0.id == messageId }) {
            let old = messages[idx]
            messages[idx] = Message(id: old.id, senderId: old.senderId, text: newText,
                                    createdAt: old.createdAt, status: old.status)
        }
        do {
            try await client
                .from("messages")
                .update(["text": newText])
                .eq("id", value: messageId.uuidString)
                .execute()
        } catch {
            // Non-critical; local state already reflects viewed
        }
    }

    private func compressImage(_ data: Data) -> Data? {
        guard let img = UIImage(data: data) else { return nil }
        let maxSide: CGFloat = 1200
        let scale = min(1.0, maxSide / max(img.size.width, img.size.height))
        guard scale < 1.0 else { return img.jpegData(compressionQuality: 0.8) }
        let newSize = CGSize(width: (img.size.width * scale).rounded(), height: (img.size.height * scale).rounded())
        let renderer = UIGraphicsImageRenderer(size: newSize)
        let resized = renderer.image { _ in img.draw(in: CGRect(origin: .zero, size: newSize)) }
        return resized.jpegData(compressionQuality: 0.8)
    }

    func stopRealtime() async {
        streamTask?.cancel()
        streamTask = nil

        let mid = currentMatchId
        let ch = channel
        // Capture before nil so typing-off can still be sent
        channel = nil
        currentMatchId = nil

        typingOffTask?.cancel()
        typingOffTask = nil
        typingTimeoutTask?.cancel()
        typingTimeoutTask = nil
        otherIsTyping = false

        // Send typing=false using the captured channel before removal
        if let mid, let ch {
            try? await ch.broadcast(event: "typing", message: [
                "user_id": myUserId?.uuidString ?? "",
                "match_id": mid.uuidString,
                "typing": "false"
            ])
        }

        if let ch { await client.realtimeV2.removeChannel(ch) }
    }

    // MARK: - Wingman AI

    func loadWingSuggestions(matchId: UUID, otherName: String, draftText: String = "") async {
        self.otherName = otherName
        guard !isLoadingWingSuggestions else { return }
        guard let myId = myUserId else { return }
        // Silently skip if the user has opted out of AI
        guard AIService.shared.isEnabled else { return }
        isLoadingWingSuggestions = true
        wingmanResponse = nil
        wingmanError = nil
        defer { isLoadingWingSuggestions = false }

        // Derive other user ID
        struct MatchRow: Decodable { let user_low: UUID; let user_high: UUID }
        let otherUserId: UUID
        do {
            let match: MatchRow = try await client
                .from("matches")
                .select("user_low,user_high")
                .eq("id", value: matchId.uuidString)
                .single()
                .execute()
                .value
            otherUserId = (match.user_low == myId) ? match.user_high : match.user_low
        } catch {
            // Silently skip — no need to alert the user if match lookup fails
            return
        }

        // Fetch match profile
        struct ProfileRow: Decodable {
            let bio: String?
            let interests: [String]?
            let display_name: String?
            let birthdate: String?
            let city: String?
            let looking_for: String?
        }
        let profile: ProfileRow? = try? await client
            .from("profiles")
            .select("bio,interests,display_name,birthdate,city,looking_for")
            .eq("user_id", value: otherUserId.uuidString)
            .single()
            .execute()
            .value

        let matchProfile = WingmanMatchProfile(
            name: profile?.display_name ?? otherName,
            bio: profile?.bio,
            interests: profile?.interests ?? [],
            city: profile?.city,
            lookingFor: profile?.looking_for
        )
        self.matchProfile = matchProfile

        // Memory is loaded server-side in ai-router (has service role access to global docs).
        // Do NOT duplicate here — ai-router already injects facts, notes, conversation state,
        // and global knowledge base into every LLM call.

        // Build chat history (last 15 non-image messages)
        let chatHistory = messages.suffix(15)
            .filter { !$0.text.hasPrefix("[IMG]") }
            .map { WingmanMessage(role: $0.senderId == myId ? "me" : "them", text: $0.text) }

        do {
            let response = try await AIService.shared.suggestMessage(
                conversationId: matchId.uuidString,
                chatHistory: chatHistory,
                matchProfile: matchProfile,
                userDraft: draftText.isEmpty ? nil : draftText
            )
            self.wingmanResponse = response
            AnalyticsService.shared.track(.wingmanUsed, properties: ["match_id": matchId.uuidString])
        } catch {
            let code = (error as NSError).code
            if code == 429 {
                self.wingmanError = "Tageslimit erreicht. Morgen wieder verfügbar."
            } else if code == 401 {
                self.wingmanError = "Sitzung abgelaufen – bitte neu anmelden."
            } else {
                print("[Wingman] error \(code): \(error.localizedDescription)")
                self.wingmanError = "KI-Vorschlag fehlgeschlagen. Tippe zum erneuten Versuchen."
            }
        }
    }

    func deleteMessage(_ message: Message, silent: Bool) async {
        struct DeleteUpdate: Encodable {
            let deleted_at: String
            let deleted_silent: Bool
        }
        _ = try? await client
            .from("messages")
            .update(DeleteUpdate(deleted_at: Formatter.iso8601.string(from: Date()), deleted_silent: silent))
            .eq("id", value: message.id.uuidString)
            .execute()

        await MainActor.run {
            if silent {
                messages.removeAll { $0.id == message.id }
            } else {
                if let idx = messages.firstIndex(where: { $0.id == message.id }) {
                    messages[idx] = Message(
                        id: message.id, senderId: message.senderId, text: message.text,
                        createdAt: message.createdAt, deletedAt: Date(), deletedSilent: false,
                        status: message.status
                    )
                }
            }
        }
    }

    func recordVariantPicked(label: String) {
        guard let userId = SupabaseClientProvider.shared.client.auth.currentSession?.user.id else { return }
        Task {
            struct StyleFact: Encodable {
                let user_id: UUID
                let category: String
                let key: String
                let value_json: String
                let confidence: Double
            }
            _ = try? await SupabaseClientProvider.shared.client
                .from("ai_user_memory_facts")
                .upsert(
                    StyleFact(
                        user_id: userId,
                        category: "preferences",
                        key: "wingman_message_style",
                        value_json: "\"\(label)\"",
                        confidence: 0.9
                    ),
                    onConflict: "user_id,category,key"
                )
                .execute()
        }
    }

    // MARK: - Date Detection

    /// Scans the last 10 messages for date-planning language.
    /// Requires both a meeting keyword AND a concrete time/day reference.
    static func detectsDateIntent(in messages: [Message]) -> Bool {
        let text = messages.suffix(10)
            .map { $0.text.lowercased() }
            .joined(separator: " ")

        let meetingWords = ["treffen", "treff ", "café", "cafe", "restaurant",
                            " bar ", "kino", "spazier", "abhol", "picknik",
                            "vorbeikommen", "rüber kommen", "rüberkommen", "date "]
        let timeWords    = ["morgen", "übermorgen", "heute abend", "heute nacht",
                            "freitag", "samstag", "sonntag", "montag", "dienstag",
                            "mittwoch", "donnerstag", "nächste woche", " uhr",
                            ":00", ":30", " uhr "]

        let hasMeeting = meetingWords.contains { text.contains($0) }
        let hasTime    = timeWords.contains    { text.contains($0) }
        return hasMeeting && hasTime
    }

    /// Called after messages are loaded/updated. Marks the match if a date is detected,
    /// then sets `pendingDebrief = true` if enough time has passed (date likely happened).
    func checkDateDetection(matchId: UUID) async {
        guard Self.detectsDateIntent(in: messages) else { return }

        struct MatchRow: Decodable { let date_detected_at: Date? }

        // Fetch current date_detected_at
        let row = try? await client
            .from("matches")
            .select("date_detected_at")
            .eq("id", value: matchId.uuidString)
            .single()
            .execute()
            .value as MatchRow

        let existingDetectedAt = row?.date_detected_at

        if existingDetectedAt == nil {
            // First detection — write timestamp, show banner this session but NOT debrief yet
            struct Patch: Encodable { let date_detected_at: String }
            let iso = ISO8601DateFormatter()
            _ = try? await client
                .from("matches")
                .update(Patch(date_detected_at: iso.string(from: Date())))
                .eq("id", value: matchId.uuidString)
                .execute()
        } else if let detectedAt = existingDetectedAt,
                  Date().timeIntervalSince(detectedAt) > 3 * 3600 {
            // Date was detected in a previous session and ≥3 h have passed → debrief time
            // Only show if no debrief exists yet for this match
            let hasDebrief = (try? await client
                .from("date_debriefs")
                .select("id", head: true)
                .eq("match_id", value: matchId.uuidString)
                .execute()
                .count) ?? 0 > 0
            if !hasDebrief {
                pendingDebrief = true
            }
        }
    }

    // MARK: - Load / Send

    /// Returns true for any error that signals normal Task cancellation.
    /// Covers Swift CancellationError, URLError(.cancelled), and NSError bridge variants
    /// that different Supabase SDK versions may throw.
    private static func isCancellation(_ error: Error) -> Bool {
        if error is CancellationError { return true }
        if Task.isCancelled { return true }
        if let urlError = error as? URLError, urlError.code == .cancelled { return true }
        let ns = error as NSError
        if ns.domain == NSURLErrorDomain && ns.code == NSURLErrorCancelled { return true }
        return false
    }

    func loadInitial(matchId: UUID) async {
        isLoading = true
        errorText = nil
        defer { isLoading = false }

        do {
            let rows: [MessageRow] = try await client
                .from("messages")
                .select("id,sender_id,text,created_at,match_id,deleted_at,deleted_silent,read_at")
                .eq("match_id", value: matchId.uuidString)
                .order("created_at", ascending: false)
                .limit(pageSize)
                .execute()
                .value

            let mapped = rows.compactMap { row -> Message? in
                // Hide silent-deleted messages completely
                if row.deleted_at != nil && (row.deleted_silent ?? false) { return nil }
                return Message(id: row.id, senderId: row.sender_id, text: row.text,
                               createdAt: row.created_at,
                               deletedAt: row.deleted_at, deletedSilent: row.deleted_silent ?? false,
                               readAt: row.read_at)
            }.sorted { $0.createdAt < $1.createdAt }

            self.messages = mapped
            self.oldestCursor = mapped.first?.createdAt
            self.hasMore = rows.count >= pageSize

            await upsertLastSeen(matchId: matchId)
            await fetchOtherLastSeen(matchId: matchId)
            await markMessagesRead(matchId: matchId)
            await loadReactions(matchId: matchId)
            await checkDateDetection(matchId: matchId)
        } catch {
            // Cancellation is normal (task restarts on nav); silently ignore it.
            if Self.isCancellation(error) { return }
            self.errorText = "Nachrichten konnten nicht geladen werden. \(AppError.userMessage(for: error))"
            self.messages = []
            self.hasMore = false
        }
    }

    func loadMore(matchId: UUID) async {
        guard hasMore else { return }
        guard !isLoadingMore else { return }
        guard let cursor = oldestCursor else { return }

        isLoadingMore = true
        defer { isLoadingMore = false }

        do {
            let rows: [MessageRow] = try await client
                .from("messages")
                .select("id,sender_id,text,created_at,match_id,deleted_at,deleted_silent,read_at")
                .eq("match_id", value: matchId.uuidString)
                .lt("created_at", value: cursor)
                .order("created_at", ascending: false)
                .limit(pageSize)
                .execute()
                .value

            if rows.isEmpty { hasMore = false; return }

            let mapped = rows.compactMap { row -> Message? in
                if row.deleted_at != nil && (row.deleted_silent ?? false) { return nil }
                return Message(id: row.id, senderId: row.sender_id, text: row.text,
                               createdAt: row.created_at,
                               deletedAt: row.deleted_at, deletedSilent: row.deleted_silent ?? false,
                               readAt: row.read_at)
            }.sorted { $0.createdAt < $1.createdAt }

            let existing = Set(messages.map { $0.id })
            let newOnes = mapped.filter { !existing.contains($0.id) }

            self.messages = newOnes + self.messages
            self.oldestCursor = self.messages.first?.createdAt
            self.hasMore = rows.count >= pageSize
        } catch {
            if Self.isCancellation(error) { return }
            self.errorText = AppError.userMessage(for: error)
        }
    }

    func retry(messageId: UUID, matchId: UUID) async {
        guard let idx = messages.firstIndex(where: { $0.id == messageId }),
              case .failed = messages[idx].status,
              let senderId = myUserId else { return }

        let text = messages[idx].text
        messages[idx].status = .sending

        do {
            let payload: [String: String] = [
                "match_id": matchId.uuidString,
                "sender_id": senderId.uuidString,
                "text": text
            ]
            let inserted: MessageRow = try await client
                .from("messages")
                .insert([payload]) // Force JSON Array enclosure!
                .select("id,sender_id,text,created_at,match_id")
                .single()
                .execute()
                .value

            let final = Message(
                id: inserted.id,
                senderId: inserted.sender_id,
                text: inserted.text,
                createdAt: inserted.created_at,
                status: .sent
            )
            if let cur = self.messages.firstIndex(where: { $0.id == messageId }) {
                self.messages[cur] = final
            }
            self.messages.sort { $0.createdAt < $1.createdAt }
        } catch {
            if let cur = self.messages.firstIndex(where: { $0.id == messageId }) {
                self.messages[cur].status = .failed(AppError.userMessage(for: error))
            }
        }
    }

    func send(matchId: UUID, senderId: UUID, text: String) async {
        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return }

        isSending = true
        errorText = nil

        if myUserId == nil { myUserId = senderId }

        // Track first message sent
        let isFirstMessage = messages.filter { $0.senderId == senderId }.isEmpty
        if isFirstMessage {
            AnalyticsService.shared.track(.firstMessageSent, properties: ["match_id": matchId.uuidString])
        }
        AnalyticsService.shared.track(.messageSent, properties: ["match_id": matchId.uuidString])

        let tempId = UUID()
        let now = Date()

        let optimistic = Message(id: tempId, senderId: senderId, text: clean, createdAt: now, status: .sending)
        self.messages.append(optimistic)
        self.messages.sort { $0.createdAt < $1.createdAt }

        defer { isSending = false }

        do {
            let payload: [String: String] = [
                "match_id": matchId.uuidString,
                "sender_id": senderId.uuidString,
                "text": clean
            ]
            let inserted: MessageRow = try await client
                .from("messages")
                .insert([payload]) // Force JSON Array enclosure!
                .select("id,sender_id,text,created_at,match_id")
                .single()
                .execute()
                .value

            let final = Message(
                id: inserted.id,
                senderId: inserted.sender_id,
                text: inserted.text,
                createdAt: inserted.created_at,
                status: .sent
            )

            if let idx = self.messages.firstIndex(where: { $0.id == tempId }) {
                self.messages[idx] = final
            } else if !self.messages.contains(where: { $0.id == final.id }) {
                self.messages.append(final)
            }

            self.messages.sort { $0.createdAt < $1.createdAt }
            self.oldestCursor = self.messages.first?.createdAt

            AnalyticsService.shared.track(.messageSent, properties: ["match_id": matchId.uuidString])
            await upsertLastSeen(matchId: matchId)
        } catch {
            // Queue for offline retry if it looks like a network error
            let isNetworkError = (error as? URLError)?.code == .notConnectedToInternet
                || (error as? URLError)?.code == .networkConnectionLost
                || (error as? URLError)?.code == .timedOut
            if isNetworkError {
                enqueueOffline(matchId: matchId, senderId: senderId, text: clean, tempId: tempId)
                if let idx = self.messages.firstIndex(where: { $0.id == tempId }) {
                    self.messages[idx].status = .failed("Offline – wird gesendet sobald Verbindung besteht")
                }
            } else if let idx = self.messages.firstIndex(where: { $0.id == tempId }) {
                self.messages[idx].status = .failed(AppError.userMessage(for: error))
            }
        }
    }

    deinit {
        networkMonitor?.cancel()
    }
}
