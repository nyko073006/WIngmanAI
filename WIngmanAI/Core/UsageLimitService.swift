//
//  UsageLimitService.swift
//  WIngmanAI
//

import Foundation
import Combine
import Supabase

@MainActor
final class UsageLimitService: ObservableObject {
    static let shared = UsageLimitService()

    // Forward PremiumService tier changes → re-render any observing view
    private var tierCancellable: AnyCancellable?

    // MARK: - Tier Limits

    struct Limits {
        let swipesPerDay: Int
        let aiCreditsPerDay: Int
        let rewindsPerDay: Int
        let boostsPerWeek: Int
        let superLikesPerDay: Int
        let inkognito: Bool
        let likesWindowHours: Int? // nil = alle Likes sichtbar
    }

    static let free    = Limits(swipesPerDay: 25,  aiCreditsPerDay: 10, rewindsPerDay: 3,   boostsPerWeek: 0, superLikesPerDay: 1, inkognito: false, likesWindowHours: 6)
    static let premium = Limits(swipesPerDay: 50,  aiCreditsPerDay: 25, rewindsPerDay: 10,  boostsPerWeek: 1, superLikesPerDay: 5, inkognito: true,  likesWindowHours: 12)
    static let elite   = Limits(swipesPerDay: 500, aiCreditsPerDay: 50, rewindsPerDay: 500, boostsPerWeek: 3, superLikesPerDay: 1, inkognito: true,  likesWindowHours: nil)

    // MARK: - Keys

    private var userPrefix: String {
        guard let id = SupabaseClientProvider.shared.client.auth.currentSession?.user.id.uuidString else { return "guest_" }
        return id + "_"
    }

    private var swipeDateKey: String   { userPrefix + "usage_swipe_date" }
    private var swipeCountKey: String  { userPrefix + "usage_swipe_count" }
    private var aiDateKey: String      { userPrefix + "usage_ai_date" }
    private var aiCountKey: String     { userPrefix + "usage_ai_count" }
    private var rewindDateKey: String      { userPrefix + "usage_rewind_date" }
    private var rewindCountKey: String     { userPrefix + "usage_rewind_count" }
    private var superLikeDateKey: String    { userPrefix + "usage_superlike_date" }
    private var superLikeCountKey: String   { userPrefix + "usage_superlike_count" }
    private var superLikeLastTimeKey: String { userPrefix + "usage_superlike_lasttime" }
    // Bonus credits are now date-scoped to avoid unlimited accumulation
    private var bonusAIKey: String       { userPrefix + "bonus_ai_credits" }
    private var bonusAIDateKey: String   { userPrefix + "bonus_ai_date" }
    private var bonusSwipesKey: String   { userPrefix + "bonus_swipes" }
    private var bonusSwipesDateKey: String { userPrefix + "bonus_swipes_date" }

    private init() {
        // When PremiumService.currentTier changes (e.g. DB load completes),
        // tell SwiftUI to re-evaluate all views observing UsageLimitService.
        tierCancellable = PremiumService.shared.$currentTier
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.objectWillChange.send() }
            
        Task { await refreshFromServer() }
    }
    
    func refreshFromServer() async {
        do {
            struct StatusRow: Decodable {
                let ai_used: Int
                let swipes_used: Int
                let rewinds_used: Int
                let superlikes_used: Int
                let bonus_ai: Int
                let bonus_swipes: Int
                let elite_superlike_last_used: String?
            }
            
            let rows: [StatusRow] = try await SupabaseClientProvider.shared.client
                .rpc("get_usage_status")
                .execute().value
                
            guard let status = rows.first else { return }
            
            let defaults = UserDefaults.standard
            defaults.set(Date(), forKey: swipeDateKey)
            defaults.set(status.swipes_used, forKey: swipeCountKey)
            
            defaults.set(Date(), forKey: aiDateKey)
            defaults.set(status.ai_used, forKey: aiCountKey)
            
            defaults.set(Date(), forKey: rewindDateKey)
            defaults.set(status.rewinds_used, forKey: rewindCountKey)
            
            defaults.set(Date(), forKey: superLikeDateKey)
            defaults.set(status.superlikes_used, forKey: superLikeCountKey)
            
            defaults.set(Date(), forKey: bonusAIDateKey)
            defaults.set(status.bonus_ai, forKey: bonusAIKey)
            
            defaults.set(Date(), forKey: bonusSwipesDateKey)
            defaults.set(status.bonus_swipes, forKey: bonusSwipesKey)
            
            if let dateStr = status.elite_superlike_last_used {
                if let d = Formatter.iso8601Fractional.date(from: dateStr) ?? Formatter.iso8601.date(from: dateStr) {
                    defaults.set(d, forKey: superLikeLastTimeKey)
                }
            }
            
            await MainActor.run { self.objectWillChange.send() }
        } catch {
            print("UsageLimitService refresh error:", error)
        }
    }

    // MARK: - Active Limits

    var current: Limits {
        switch PremiumService.shared.currentTier {
        case .elite:   return Self.elite
        case .premium: return Self.premium
        case .none:    return Self.free
        }
    }

    // MARK: - Swipes

    var remainingSwipes: Int {
        let used = todayCount(dateKey: swipeDateKey, countKey: swipeCountKey)
        let bonus = todayBonus(countKey: bonusSwipesKey, dateKey: bonusSwipesDateKey)
        return max(0, current.swipesPerDay + bonus - used)
    }

    var totalSwipesToday: Int {
        let bonus = todayBonus(countKey: bonusSwipesKey, dateKey: bonusSwipesDateKey)
        return current.swipesPerDay + bonus
    }

    var usedSwipesToday: Int { max(0, totalSwipesToday - remainingSwipes) }

    func canSwipe() -> Bool { remainingSwipes > 0 }

    func recordSwipe() { 
        increment(dateKey: swipeDateKey, countKey: swipeCountKey)
        let limit = current.swipesPerDay
        Task {
            do {
                _ = try await SupabaseClientProvider.shared.client.rpc("consume_swipe", params: ["p_limit": limit]).execute()
            } catch { print("consume_swipe error:", error) }
        }
    }

    // MARK: - AI Credits

    var remainingAI: Int {
        let used = todayCount(dateKey: aiDateKey, countKey: aiCountKey)
        let bonus = todayBonus(countKey: bonusAIKey, dateKey: bonusAIDateKey)
        return max(0, current.aiCreditsPerDay + bonus - used)
    }

    var totalAIToday: Int {
        let bonus = todayBonus(countKey: bonusAIKey, dateKey: bonusAIDateKey)
        return current.aiCreditsPerDay + bonus
    }

    var usedAIToday: Int { max(0, totalAIToday - remainingAI) }

    func canUseAI() -> Bool { remainingAI > 0 }

    func recordAIUse() {
        // Local counter only — server-side consume_ai_credit was double-counting
        // (auto-load + manual trigger both hit the server, depleting the daily budget).
        // Client-side UserDefaults is the source of truth for the UI lock icon.
        increment(dateKey: aiDateKey, countKey: aiCountKey)
    }

    // MARK: - Rewinds

    var remainingRewinds: Int {
        max(0, current.rewindsPerDay - todayCount(dateKey: rewindDateKey, countKey: rewindCountKey))
    }

    func canRewind() -> Bool { remainingRewinds > 0 }

    func recordRewind() { 
        increment(dateKey: rewindDateKey, countKey: rewindCountKey)
        let limit = current.rewindsPerDay
        Task {
            do {
                _ = try await SupabaseClientProvider.shared.client.rpc("consume_rewind", params: ["p_limit": limit]).execute()
            } catch { print("consume_rewind error:", error) }
        }
    }

    // MARK: - Super Likes

    private static let eliteSuperLikeCooldownHours: Double = 12

    var remainingSuperLikes: Int {
        if PremiumService.shared.currentTier == .elite {
            return eliteSuperLikeAvailable ? 1 : 0
        }
        return max(0, current.superLikesPerDay - todayCount(dateKey: superLikeDateKey, countKey: superLikeCountKey))
    }

    /// True when 12h have passed since the last Elite superlikes (or never used)
    private var eliteSuperLikeAvailable: Bool {
        guard let last = UserDefaults.standard.object(forKey: superLikeLastTimeKey) as? Date else { return true }
        return Date().timeIntervalSince(last) >= Self.eliteSuperLikeCooldownHours * 3600
    }

    /// Seconds remaining until next Elite superlikes (0 if available)
    var superLikeCooldownSeconds: TimeInterval {
        guard PremiumService.shared.currentTier == .elite else { return 0 }
        guard let last = UserDefaults.standard.object(forKey: superLikeLastTimeKey) as? Date else { return 0 }
        let remaining = Self.eliteSuperLikeCooldownHours * 3600 - Date().timeIntervalSince(last)
        return max(0, remaining)
    }

    func canSuperLike() -> Bool { remainingSuperLikes > 0 }

    func recordSuperLike() {
        let isElite = PremiumService.shared.currentTier == .elite
        if isElite {
            UserDefaults.standard.set(Date(), forKey: superLikeLastTimeKey)
        } else {
            increment(dateKey: superLikeDateKey, countKey: superLikeCountKey)
        }
        
        let limit = current.superLikesPerDay
        Task {
            do {
                struct ConsumeSuperLikeParams: Encodable { let p_limit: Int; let p_is_elite: Bool }
                _ = try await SupabaseClientProvider.shared.client.rpc("consume_superlike", params: ConsumeSuperLikeParams(p_limit: limit, p_is_elite: isElite)).execute()
            } catch { print("consume_superlike error:", error) }
        }
    }

    // MARK: - Bonus (from Daily Rewards)

    /// Adds bonus AI credits that expire at end of day (prevents unlimited accumulation)
    func addBonusAI(_ amount: Int) {
        let existing = todayBonus(countKey: bonusAIKey, dateKey: bonusAIDateKey)
        UserDefaults.standard.set(Date(), forKey: bonusAIDateKey)
        UserDefaults.standard.set(existing + amount, forKey: bonusAIKey)
    }

    /// Adds bonus swipes that expire at end of day
    func addBonusSwipes(_ amount: Int) {
        let existing = todayBonus(countKey: bonusSwipesKey, dateKey: bonusSwipesDateKey)
        UserDefaults.standard.set(Date(), forKey: bonusSwipesDateKey)
        UserDefaults.standard.set(existing + amount, forKey: bonusSwipesKey)
    }

    // MARK: - Likes Window

    /// Frühestes Datum ab dem Likes sichtbar sind. nil = kein Limit (Elite)
    var likesWindowDate: Date? {
        guard let hours = current.likesWindowHours else { return nil }
        return Date().addingTimeInterval(-Double(hours) * 3600)
    }

    // MARK: - Helpers

    private func todayCount(dateKey: String, countKey: String) -> Int {
        let defaults = UserDefaults.standard
        guard let last = defaults.object(forKey: dateKey) as? Date,
              Calendar.current.isDateInToday(last) else { return 0 }
        return defaults.integer(forKey: countKey)
    }

    /// Returns bonus credits only if they were awarded today; otherwise 0.
    private func todayBonus(countKey: String, dateKey: String) -> Int {
        let defaults = UserDefaults.standard
        guard let date = defaults.object(forKey: dateKey) as? Date,
              Calendar.current.isDateInToday(date) else { return 0 }
        return defaults.integer(forKey: countKey)
    }

    private func increment(dateKey: String, countKey: String) {
        let defaults = UserDefaults.standard
        let last = defaults.object(forKey: dateKey) as? Date ?? .distantPast
        let count = Calendar.current.isDateInToday(last) ? defaults.integer(forKey: countKey) : 0
        defaults.set(Date(), forKey: dateKey)
        defaults.set(count + 1, forKey: countKey)
    }
    
#if DEBUG
    // For testing purposes
    func clearAllLimits() {
        let keys = [swipeDateKey, swipeCountKey, aiDateKey, aiCountKey, rewindDateKey, rewindCountKey, superLikeDateKey, superLikeCountKey, superLikeLastTimeKey, bonusAIKey, bonusAIDateKey, bonusSwipesKey, bonusSwipesDateKey]
        for key in keys {
            UserDefaults.standard.removeObject(forKey: key)
        }
    }
#endif
}
