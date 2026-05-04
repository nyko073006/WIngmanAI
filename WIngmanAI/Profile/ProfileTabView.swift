//
//  ProfileTabView.swift
//  WingmanAI
//

import SwiftUI
import Combine
import Supabase
import PhotosUI
import UIKit

// MARK: - Main View

struct ProfileTabView: View {
    @EnvironmentObject var auth: AppAuthService
    @StateObject private var vm = ProfileViewModel()

    @StateObject private var premium = PremiumService.shared
    @StateObject private var usage = UsageLimitService.shared
    @State private var showSubscription = false
    @State private var showEditSheet = false
    @State private var showDiscoverySettings = false
    @State private var showBoundarySettings = false
    @State private var showProfilePreview = false
    @State private var photoPickerItem: PhotosPickerItem?
    @State private var isSigningOut = false
    @State private var showDeleteAccountConfirm = false
    @State private var isDeletingAccount = false
    @State private var showManagePhotos = false
    @State private var showProfileViews = false
    @State private var showShop = false
    @State private var showVerification = false
    @State private var showModeration = false
    @AppStorage var aiEnabled: Bool
    @AppStorage var notifNewMatch: Bool
    @AppStorage var notifNewMessage: Bool
    @AppStorage var notifDailyReward: Bool

    private let brand = Color(.sRGB, red: 0xE8/255.0, green: 0x60/255.0, blue: 0x7A/255.0, opacity: 1.0)

    init(userId: UUID) {
        let prefix = userId.uuidString + "_"
        self._aiEnabled = AppStorage(wrappedValue: true, prefix + "ai_enabled")
        self._notifNewMatch = AppStorage(wrappedValue: true, prefix + "notif_new_match")
        self._notifNewMessage = AppStorage(wrappedValue: true, prefix + "notif_new_message")
        self._notifDailyReward = AppStorage(wrappedValue: true, prefix + "notif_daily_reward")
    }

    /// 0.0 – 1.0 completeness score
    private var completeness: Double {
        var score = 0; var total = 0
        total += 1; if !vm.photos.isEmpty { score += 1 }
        total += 1; if vm.photos.count >= 3 { score += 1 }
        total += 1; if !vm.bio.isEmpty { score += 1 }
        total += 1; if !vm.interests.isEmpty { score += 1 }
        total += 1; if vm.firstDateVibes.count >= 2 { score += 1 }
        total += 1; if !vm.hooks.isEmpty { score += 1 }
        total += 1; if !vm.city.isEmpty { score += 1 }
        return total > 0 ? Double(score) / Double(total) : 0
    }

    private var completenessLabel: String {
        switch completeness {
        case 1.0:         return "Perfekt 🔥"
        case 0.85...:     return "Fast fertig 👌"
        case 0.6...:      return "Gut aufgestellt 👍"
        default:          return "Profil vervollständigen"
        }
    }

    private var completenessNextHint: String {
        if vm.photos.isEmpty { return "Füge dein erstes Foto hinzu" }
        if vm.photos.count < 3 { return "Füge \(3 - vm.photos.count) weitere Fotos hinzu" }
        if vm.bio.isEmpty { return "Schreib eine kurze Bio" }
        if vm.city.isEmpty { return "Gib deinen Wohnort an" }
        if vm.interests.isEmpty { return "Wähle deine Interessen" }
        if vm.firstDateVibes.count < 2 { return "Füge First-Date Vibes hinzu" }
        if vm.hooks.isEmpty { return "Füge Gesprächsstarter hinzu" }
        return "Profil ist vollständig!"
    }

    private func boundaryChipLabels(_ b: BoundaryPreferences) -> [String] {
        var chips: [String] = []
        switch b.relationshipGoal {
        case "serious": chips.append("💍 Ernsthaft")
        case "casual": chips.append("🌊 Casual")
        case "friendship": chips.append("🤝 Freundschaft")
        case "open": chips.append("✨ Offen")
        default: break
        }
        for d in b.dealbreakers.prefix(2) {
            switch d {
            case "smoking": chips.append("🚭")
            case "longdistance": chips.append("📍")
            case "kids": chips.append("👶")
            case "alcohol": chips.append("🍺")
            case "pets": chips.append("🐾")
            default: break
            }
        }
        return chips
    }

    var body: some View {
        NavigationStack {
            Group {
                if vm.isLoading {
                    ProgressView()
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ScrollView {
                        VStack(spacing: 0) {
                            photoHeader
                            profileContent
                        }
                    }
                    .background(Color(.systemGroupedBackground))
                    .refreshable { await reload() }
                }
            }
            .navigationTitle("")
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(.visible, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .principal) {
                    Button { Task { await reload() } } label: {
                        ZStack {
                            Image("colored-logo-ohne-schrift")
                                .resizable()
                                .scaledToFit()
                                .frame(height: 36)
                                .opacity(vm.isLoading ? 0.2 : 1)
                            if vm.isLoading {
                                ProgressView()
                                    .tint(.primary)
                                    .scaleEffect(0.85)
                            }
                        }
                    }
                    .buttonStyle(.plain)
                    .disabled(vm.isLoading)
                }
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        showProfilePreview = true
                    } label: {
                        Label("Vorschau", systemImage: "eye")
                    }
                    .tint(brand)
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Bearbeiten") { showEditSheet = true }
                        .tint(brand)
                }

            }
        }
        .task(id: auth.session?.user.id) { await reload() }
        .onChange(of: photoPickerItem) { _, item in
            guard let item, let userId = auth.session?.user.id else { return }
            Task { await vm.uploadAndSetPrimary(userId: userId, item: item) }
        }
        .sheet(isPresented: $showProfilePreview) {
            if let userId = auth.session?.user.id {
                OtherUserProfileSheet(userId: userId)
            }
        }
        .sheet(isPresented: $showEditSheet) {
            if let userId = auth.session?.user.id {
                EditProfileSheet(vm: vm, userId: userId, brand: brand)
            }
        }
        .sheet(isPresented: $showDiscoverySettings) {
            if let userId = auth.session?.user.id {
                DiscoverySettingsSheet(vm: vm, userId: userId, brand: brand)
            }
        }
        .sheet(isPresented: $showBoundarySettings) {
            if let userId = auth.session?.user.id {
                BoundarySettingsSheet(userId: userId, current: vm.boundaries) { saved in
                    vm.boundaries = saved
                }
            }
        }
        .sheet(isPresented: $showSubscription) {
            SubscriptionView()
        }
        .sheet(isPresented: $showManagePhotos) {
            if let userId = auth.session?.user.id {
                ManagePhotosSheet(vm: vm, userId: userId, brand: brand)
            }
        }
        .sheet(isPresented: $showProfileViews) {
            if let userId = auth.session?.user.id {
                ProfileViewsView(myId: userId)
            }
        }
        .sheet(isPresented: $showShop) {
            ConsumableShopView()
        }
        .sheet(isPresented: $showVerification) {
            if let userId = auth.session?.user.id {
                VerificationRequestView(userId: userId)
                    .presentationDragIndicator(.visible)
            }
        }
        .sheet(isPresented: $showModeration) {
            ModerationDashboardView()
                .presentationDragIndicator(.visible)
        }
        .alert("Fehler", isPresented: Binding(get: { vm.errorText != nil }, set: { if !$0 { vm.errorText = nil } })) {
            Button("OK", role: .cancel) { vm.errorText = nil }
        } message: {
            Text(vm.errorText ?? "")
        }
        .alert("Account wirklich löschen?", isPresented: $showDeleteAccountConfirm) {
            Button("Löschen", role: .destructive) {
                Task { await deleteAccountAction() }
            }
            Button("Abbrechen", role: .cancel) {}
        } message: {
            Text("Dein Konto, Profil und alle Daten werden dauerhaft gelöscht. Diese Aktion kann nicht rückgängig gemacht werden.")
        }
    }

    // MARK: Photo header

    private var photoHeader: some View {
        GeometryReader { geo in
            let w = geo.size.width
            let h: CGFloat = 340
            ZStack(alignment: .bottomLeading) {
                profilePhoto(w: w, h: h)

                LinearGradient(colors: [.clear, .black.opacity(0.60)], startPoint: .center, endPoint: .bottom)
                    .frame(width: w, height: h)
                    .allowsHitTesting(false)

                // Name + age + city
                VStack(alignment: .leading, spacing: 4) {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(vm.displayName.isEmpty ? "Dein Name" : vm.displayName)
                            .font(.title2).fontWeight(.bold).foregroundStyle(.white)
                        if let age = vm.age {
                            Text("\(age)").font(.title3).foregroundStyle(.white.opacity(0.85))
                        }
                    }
                    if !vm.city.isEmpty {
                        Label(vm.city, systemImage: "mappin")
                            .font(.subheadline).foregroundStyle(.white.opacity(0.85))
                    }
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 14)
                .frame(width: w, alignment: .leading)
                .allowsHitTesting(false)

                // Manage Photos button
                Button {
                    showManagePhotos = true
                } label: {
                    Image(systemName: "photo.on.rectangle.angled")
                        .font(.subheadline)
                        .foregroundStyle(.white)
                        .padding(10)
                        .background(.ultraThinMaterial)
                        .clipShape(Circle())
                }
                .accessibilityLabel("Fotos verwalten")
                .padding(16)
                .frame(width: w, alignment: .trailing)
            }
            .frame(width: w, height: h)
        }
        .frame(height: 340)
    }

    @ViewBuilder
    private func profilePhoto(w: CGFloat, h: CGFloat) -> some View {
        let primary = vm.photos.first(where: { $0.isPrimary }) ?? vm.photos.first
        if let urlStr = primary?.url, let url = URL(string: urlStr) {
            CachedAsyncImage(url: url) { phase in
                switch phase {
                case .success(let img):
                    img.resizable().scaledToFill().frame(width: w, height: h).clipped()
                default:
                    Color(.systemGray5).frame(width: w, height: h).overlay(ProgressView())
                }
            }
        } else {
            ZStack {
                LinearGradient(colors: [brand.opacity(0.3), brand.opacity(0.15)], startPoint: .top, endPoint: .bottom)
                Image(systemName: "person.fill").font(.system(size: 60)).foregroundStyle(.white.opacity(0.5))
            }
            .frame(width: w, height: h)
        }
    }

    // MARK: Profile content

    private var profileContent: some View {
        VStack(alignment: .leading, spacing: 20) {

            Spacer(minLength: 20)

            // Completeness banner
            if completeness < 1.0 {
                HStack(spacing: 14) {
                    ZStack {
                        Circle()
                            .stroke(brand.opacity(0.15), lineWidth: 4)
                            .frame(width: 46, height: 46)
                        Circle()
                            .trim(from: 0, to: completeness)
                            .stroke(
                                LinearGradient(colors: [brand, brand.opacity(0.6)], startPoint: .top, endPoint: .bottom),
                                style: StrokeStyle(lineWidth: 4, lineCap: .round)
                            )
                            .rotationEffect(.degrees(-90))
                            .frame(width: 46, height: 46)
                            .animation(.easeOut(duration: 0.8), value: completeness)
                        Text("\(Int(completeness * 100))%")
                            .font(.system(size: 11, weight: .bold))
                            .foregroundStyle(brand)
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        Text(completenessLabel)
                            .font(.system(.subheadline, design: .rounded).weight(.semibold))
                        Text(completenessNextHint)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                }
                .padding(14)
                .background(brand.opacity(0.07))
                .clipShape(RoundedRectangle(cornerRadius: 16))
                .overlay(RoundedRectangle(cornerRadius: 16).stroke(brand.opacity(0.12), lineWidth: 1))
                .onTapGesture { showEditSheet = true }
                .padding(.horizontal, 16)
            }

            // Verification entry point
            Button { showVerification = true } label: {
                HStack(spacing: 14) {
                    Image(systemName: "checkmark.seal.fill")
                        .font(.title3)
                        .foregroundStyle(.blue)
                        .frame(width: 32)
                    Text("Profil verifizieren")
                        .font(.system(.subheadline, design: .rounded).weight(.semibold))
                        .foregroundStyle(.primary)
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                }
                .padding(14)
                .background(Color(.secondarySystemBackground))
                .clipShape(RoundedRectangle(cornerRadius: 16))
            }
            .buttonStyle(.plain)
            .padding(.horizontal, 16)

            // Profile Views entry point
            Button { showProfileViews = true } label: {
                HStack(spacing: 14) {
                    Image(systemName: "eye.fill")
                        .font(.title3)
                        .foregroundStyle(brand)
                        .frame(width: 32)
                    Text("Profilbesucher")
                        .font(.system(.subheadline, design: .rounded).weight(.semibold))
                        .foregroundStyle(.primary)
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                }
                .padding(14)
                .background(Color(.secondarySystemBackground))
                .clipShape(RoundedRectangle(cornerRadius: 16))
            }
            .buttonStyle(.plain)
            .padding(.horizontal, 16)

            VStack(alignment: .leading, spacing: 16) {

                // Bio
                if !vm.bio.isEmpty {
                    section("Über mich") {
                        Text(vm.bio)
                            .font(.body)
                            .foregroundStyle(.primary)
                    }
                }

                // Interests
                if !vm.interests.isEmpty {
                    section("Interessen") {
                        FlowChips(items: vm.interests, brand: brand)
                    }
                }

                // First date vibes
                if !vm.firstDateVibes.isEmpty {
                    section("First-Date Vibes") {
                        FlowChips(items: vm.firstDateVibes, brand: brand.opacity(0.7))
                    }
                }

                // Hooks
                if !vm.hooks.isEmpty {
                    section("Gesprächsstarter") {
                        FlowChips(items: Array(vm.hooks.prefix(3)), brand: brand.opacity(0.6))
                    }
                }

                // Subscription
                section("Wingman Pro") {
                    if premium.isPremium {
                        Button { showSubscription = true } label: {
                            HStack(spacing: 12) {
                                ZStack {
                                    Circle()
                                        .fill(brand.opacity(0.12))
                                        .frame(width: 36, height: 36)
                                    Image(systemName: "crown.fill")
                                        .font(.system(size: 15, weight: .semibold))
                                        .foregroundStyle(brand)
                                }
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(premium.isElite ? "Elite aktiv" : "Premium aktiv")
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(.primary)
                                    Text("Tippen zum Verwalten oder Upgraden")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                Image(systemName: "checkmark.circle.fill")
                                    .foregroundStyle(brand)
                                Image(systemName: "chevron.right")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .buttonStyle(.plain)
                    } else {
                        Button { showSubscription = true } label: {
                            HStack(spacing: 12) {
                                ZStack {
                                    Circle()
                                        .fill(brand.opacity(0.12))
                                        .frame(width: 36, height: 36)
                                    Image(systemName: "crown.fill")
                                        .font(.system(size: 15, weight: .semibold))
                                        .foregroundStyle(brand)
                                }
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("Wingman Pro freischalten")
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(.primary)
                                    Text("Unbegrenzte AI · Likes sehen · Mehr")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                Image(systemName: "chevron.right")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .buttonStyle(.plain)
                    }

                    Divider()

                    Button { showShop = true } label: {
                        HStack(spacing: 12) {
                            ZStack {
                                Circle()
                                    .fill(Color.purple.opacity(0.12))
                                    .frame(width: 36, height: 36)
                                Image(systemName: "cart.fill")
                                    .font(.system(size: 15, weight: .semibold))
                                    .foregroundStyle(.purple)
                            }
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Shop")
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(.primary)
                                Text("Super Likes · Boosts · Rewinds kaufen")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Image(systemName: "chevron.right")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                        }
                    }
                    .buttonStyle(.plain)
                }

                // Daily usage
                section("Heutige Nutzung") {
                    UsageRow(
                        title: "AI Credits",
                        subtitle: nil,
                        value: usage.usedAIToday,
                        total: usage.totalAIToday,
                        icon: "sparkles",
                        color: brand
                    )
                    Divider()
                    UsageRow(
                        title: "Swipes",
                        subtitle: nil,
                        value: usage.usedSwipesToday,
                        total: usage.totalSwipesToday,
                        icon: "hand.draw.fill",
                        color: .orange
                    )
                    Divider()
                    UsageRow(
                        title: "Rewinds",
                        subtitle: nil,
                        value: usage.current.rewindsPerDay - usage.remainingRewinds,
                        total: usage.current.rewindsPerDay,
                        icon: "arrow.uturn.backward",
                        color: .blue
                    )
                }

                // AI Assistant toggle
                section("KI-Assistent") {
                    Toggle(isOn: $aiEnabled) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("Wingman KI-Assistent")
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(.primary)
                            Text(aiEnabled ? "Nachrichtenvorschläge & Bio-Hilfe aktiv" : "Alle KI-Funktionen deaktiviert")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .tint(brand)
                }

                // Notification preferences
                section("Benachrichtigungen") {
                    Toggle(isOn: $notifNewMatch) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Neue Matches")
                                .font(.subheadline.weight(.medium))
                            Text("Wenn jemand dein Like erwidert")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    .tint(brand)

                    Divider()

                    Toggle(isOn: $notifNewMessage) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Neue Nachrichten")
                                .font(.subheadline.weight(.medium))
                            Text("Wenn du eine Nachricht erhältst")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    .tint(brand)

                    Divider()

                    Toggle(isOn: $notifDailyReward) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Tägliche Belohnung")
                                .font(.subheadline.weight(.medium))
                            Text("Erinnerung zum täglichen Check-in")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    .tint(brand)

                    Divider()

                    Button {
                        if let url = URL(string: UIApplication.openNotificationSettingsURLString) {
                            UIApplication.shared.open(url)
                        }
                    } label: {
                        HStack {
                            Text("iOS-Benachrichtigungseinstellungen")
                                .font(.subheadline)
                                .foregroundStyle(.primary)
                            Spacer()
                            Image(systemName: "arrow.up.right.square")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                        }
                    }
                    .buttonStyle(.plain)
                }

                // Discovery settings
                section("Sucheinstellungen") {
                    Button {
                        showDiscoverySettings = true
                    } label: {
                        HStack {
                            VStack(alignment: .leading, spacing: 3) {
                                Text("Radius & Alter · Ich suche")
                                    .font(.subheadline.weight(.medium))
                                    .foregroundStyle(.primary)
                                Text("\(vm.distanceKm) km · \(vm.ageMin)–\(vm.ageMax) Jahre")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Image(systemName: "chevron.right")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                        }
                    }
                    .buttonStyle(.plain)
                }

                // Account
                section("Account") {
                    if let email = auth.session?.user.email {
                        Label(email, systemImage: "envelope")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }

                    Divider()

                    // Profil pausieren
                    Toggle(isOn: Binding(
                        get: { vm.isPaused },
                        set: { paused in
                            guard let userId = auth.session?.user.id else { return }
                            Task { await vm.setPaused(paused, userId: userId) }
                        }
                    )) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Profil pausieren")
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(.primary)
                            Text(vm.isPaused
                                 ? "Dein Profil ist unsichtbar – du wirst niemandem angezeigt"
                                 : "Wenn aktiv, erscheinst du nicht im Entdecken")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .tint(Color.orange)

                    Divider()

                    // Admin: moderation dashboard (hidden unless admin)
                    if vm.isAdmin {
                        Divider()
                        Button { showModeration = true } label: {
                            Label("Moderation", systemImage: "shield.lefthalf.filled")
                                .font(.subheadline)
                                .foregroundStyle(.orange)
                        }
                        .buttonStyle(.plain)
                    }

                    if let url = URL(string: "https://wingmanapp.de/datenschutz") {
                        Link(destination: url) {
                            Label("Datenschutzerklärung", systemImage: "hand.raised")
                                .font(.subheadline)
                                .foregroundStyle(.primary)
                        }
                    }

                    if let url = URL(string: "https://wingmanapp.de/agb") {
                        Link(destination: url) {
                            Label("AGB & Nutzungsbedingungen", systemImage: "doc.text")
                                .font(.subheadline)
                                .foregroundStyle(.primary)
                        }
                    }

                    Divider()

                    Button {
                        Task { await signOut() }
                    } label: {
                        if isSigningOut {
                            HStack(spacing: 8) {
                                ProgressView().scaleEffect(0.85)
                                Text("Abmelden…")
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                            }
                        } else {
                            Label("Abmelden", systemImage: "rectangle.portrait.and.arrow.right")
                                .font(.subheadline)
                                .foregroundStyle(.orange)
                        }
                    }
                    .disabled(isSigningOut)

                    Button(role: .destructive) {
                        showDeleteAccountConfirm = true
                    } label: {
                        if isDeletingAccount {
                            HStack(spacing: 8) {
                                ProgressView().scaleEffect(0.85)
                                Text("Account wird gelöscht…")
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                            }
                        } else {
                            Label("Account löschen", systemImage: "trash")
                                .font(.subheadline)
                                .foregroundStyle(.red)
                        }
                    }
                    .disabled(isDeletingAccount)
                }

            }
            .padding(.horizontal, 16)
            .padding(.bottom, 30)
        }
    }

    private func section<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(.system(.footnote, design: .rounded).weight(.semibold))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 2)

            VStack(alignment: .leading, spacing: 12) {
                content()
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(16)
            .background(Color(.systemBackground))
            .clipShape(RoundedRectangle(cornerRadius: 16))
            .shadow(color: .black.opacity(0.04), radius: 8, y: 2)
        }
    }

    // MARK: Actions

    private func reload() async {
        guard let userId = auth.session?.user.id else { return }
        await vm.load(userId: userId)
    }

    private func signOut() async {
        isSigningOut = true
        defer { isSigningOut = false }
        await auth.signOut()
    }

    private func deleteAccountAction() async {
        isDeletingAccount = true
        defer { isDeletingAccount = false }
        await auth.deleteAccount()
    }
}
