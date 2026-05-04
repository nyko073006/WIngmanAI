//
//  ModerationDashboardView.swift
//  WingmanAI
//

import SwiftUI
import Combine
import Supabase

// MARK: - Models

private struct PendingVerification: Identifiable, Decodable {
    let id: UUID
    let userId: UUID
    let selfieUrl: String
    let createdAt: Date

    enum CodingKeys: String, CodingKey {
        case id
        case userId     = "user_id"
        case selfieUrl  = "selfie_url"
        case createdAt  = "created_at"
    }
}

private struct ReportRow: Identifiable, Decodable {
    let id: UUID
    let reporterId: UUID
    let targetId: UUID
    let reason: String
    let note: String?
    let createdAt: Date
    var status: String

    enum CodingKeys: String, CodingKey {
        case id
        case reporterId = "reporter_id"
        case targetId   = "target_id"
        case reason, note, status
        case createdAt  = "created_at"
    }
}

// MARK: - ViewModel

@MainActor
private final class ModerationViewModel: ObservableObject {
    @Published var verifications: [PendingVerification] = []
    @Published var reports: [ReportRow] = []
    @Published var isLoading = false
    @Published var errorText: String?

    private var client: SupabaseClient { SupabaseClientProvider.shared.client }

    func load() async {
        isLoading = true
        defer { isLoading = false }
        async let v: [PendingVerification] = fetchVerifications()
        async let r: [ReportRow] = fetchReports()
        verifications = (try? await v) ?? []
        reports = (try? await r) ?? []
    }

    private func fetchVerifications() async throws -> [PendingVerification] {
        try await client
            .from("verification_requests")
            .select("id, user_id, selfie_url, created_at")
            .eq("status", value: "pending")
            .order("created_at", ascending: true)
            .execute()
            .value
    }

    private func fetchReports() async throws -> [ReportRow] {
        try await client
            .from("reports")
            .select("id, reporter_id, target_id, reason, note, status, created_at")
            .eq("status", value: "pending")
            .order("created_at", ascending: true)
            .execute()
            .value
    }

    func approveVerification(_ v: PendingVerification) async {
        do {
            try await client
                .from("verification_requests")
                .update(["status": "approved", "reviewed_at": ISO8601DateFormatter().string(from: Date())])
                .eq("id", value: v.id.uuidString)
                .execute()
            verifications.removeAll { $0.id == v.id }
        } catch {
            errorText = error.localizedDescription
        }
    }

    func rejectVerification(_ v: PendingVerification, note: String) async {
        do {
            try await client
                .from("verification_requests")
                .update(["status": "rejected", "reviewer_note": note, "reviewed_at": ISO8601DateFormatter().string(from: Date())])
                .eq("id", value: v.id.uuidString)
                .execute()
            verifications.removeAll { $0.id == v.id }
        } catch {
            errorText = error.localizedDescription
        }
    }

    func dismissReport(_ r: ReportRow) async {
        do {
            try await client
                .from("reports")
                .update(["status": "dismissed"])
                .eq("id", value: r.id.uuidString)
                .execute()
            reports.removeAll { $0.id == r.id }
        } catch {
            errorText = error.localizedDescription
        }
    }

    func banUser(userId: UUID) async {
        do {
            try await client
                .from("profiles")
                .update(["is_banned": true])
                .eq("user_id", value: userId.uuidString)
                .execute()
            reports.removeAll { $0.targetId == userId }
        } catch {
            errorText = error.localizedDescription
        }
    }
}

// MARK: - View

struct ModerationDashboardView: View {
    @StateObject private var vm = ModerationViewModel()
    @Environment(\.dismiss) private var dismiss

    @State private var rejectTarget: PendingVerification? = nil
    @State private var rejectNote = ""
    @State private var banTarget: UUID? = nil

    private let brand = Color(.sRGB, red: 0xE8/255.0, green: 0x60/255.0, blue: 0x7A/255.0, opacity: 1.0)

    var body: some View {
        NavigationStack {
            Group {
                if vm.isLoading {
                    ProgressView()
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    List {
                        verificationSection
                        reportsSection
                    }
                    .listStyle(.insetGrouped)
                }
            }
            .navigationTitle("Moderation")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Schließen") { dismiss() }
                        .tint(brand)
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        Task { await vm.load() }
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .tint(brand)
                }
            }
            .task { await vm.load() }
            .refreshable { await vm.load() }
            .alert("Fehler", isPresented: Binding(
                get: { vm.errorText != nil },
                set: { if !$0 { vm.errorText = nil } }
            )) {
                Button("OK", role: .cancel) { vm.errorText = nil }
            } message: {
                Text(vm.errorText ?? "")
            }
            .alert("Ablehnen", isPresented: Binding(
                get: { rejectTarget != nil },
                set: { if !$0 { rejectTarget = nil; rejectNote = "" } }
            )) {
                TextField("Grund (optional)", text: $rejectNote)
                Button("Ablehnen", role: .destructive) {
                    if let v = rejectTarget {
                        Task { await vm.rejectVerification(v, note: rejectNote) }
                        rejectTarget = nil; rejectNote = ""
                    }
                }
                Button("Abbrechen", role: .cancel) { rejectTarget = nil; rejectNote = "" }
            } message: {
                Text("Verifizierungsantrag ablehnen")
            }
            .alert("Nutzer bannen?", isPresented: Binding(
                get: { banTarget != nil },
                set: { if !$0 { banTarget = nil } }
            )) {
                Button("Bannen", role: .destructive) {
                    if let uid = banTarget { Task { await vm.banUser(userId: uid) } }
                    banTarget = nil
                }
                Button("Abbrechen", role: .cancel) { banTarget = nil }
            } message: {
                Text("Dieser Account wird dauerhaft gesperrt.")
            }
        }
    }

    // MARK: - Sections

    private var verificationSection: some View {
        Section {
            if vm.verifications.isEmpty {
                Text("Keine offenen Anträge")
                    .foregroundStyle(.secondary)
                    .font(.subheadline)
            } else {
                ForEach(vm.verifications) { v in
                    VerificationRow(v: v, onApprove: {
                        Task { await vm.approveVerification(v) }
                    }, onReject: {
                        rejectTarget = v
                    })
                }
            }
        } header: {
            Label("Verifizierungen (\(vm.verifications.count))", systemImage: "checkmark.seal")
        }
    }

    private var reportsSection: some View {
        Section {
            if vm.reports.isEmpty {
                Text("Keine offenen Meldungen")
                    .foregroundStyle(.secondary)
                    .font(.subheadline)
            } else {
                ForEach(vm.reports) { r in
                    ReportRowView(r: r, onDismiss: {
                        Task { await vm.dismissReport(r) }
                    }, onBan: {
                        banTarget = r.targetId
                    })
                }
            }
        } header: {
            Label("Meldungen (\(vm.reports.count))", systemImage: "flag")
        }
    }
}

// MARK: - Row Views

private struct VerificationRow: View {
    let v: PendingVerification
    let onApprove: () -> Void
    let onReject: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(v.userId.uuidString.prefix(8) + "…")
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                    Text(v.createdAt, style: .relative)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if let url = URL(string: v.selfieUrl) {
                    Link(destination: url) {
                        Label("Selfie", systemImage: "photo.fill")
                            .font(.caption.weight(.semibold))
                    }
                }
            }

            HStack(spacing: 10) {
                Button {
                    onApprove()
                } label: {
                    Label("Approve", systemImage: "checkmark")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.white)
                        .padding(.vertical, 7)
                        .frame(maxWidth: .infinity)
                        .background(Color.green)
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                }
                .buttonStyle(.plain)

                Button {
                    onReject()
                } label: {
                    Label("Ablehnen", systemImage: "xmark")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.white)
                        .padding(.vertical, 7)
                        .frame(maxWidth: .infinity)
                        .background(Color.red)
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.vertical, 4)
    }
}

private struct ReportRowView: View {
    let r: ReportRow
    let onDismiss: () -> Void
    let onBan: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(r.reason)
                        .font(.subheadline.weight(.medium))
                    if let note = r.note, !note.isEmpty {
                        Text(note)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }
                    Text("Gemeldet \(r.createdAt, style: .relative)")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }

            HStack(spacing: 10) {
                Button {
                    onDismiss()
                } label: {
                    Text("Ignorieren")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.primary)
                        .padding(.vertical, 7)
                        .frame(maxWidth: .infinity)
                        .background(Color(.systemGray5))
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                }
                .buttonStyle(.plain)

                Button {
                    onBan()
                } label: {
                    Text("Bannen")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.white)
                        .padding(.vertical, 7)
                        .frame(maxWidth: .infinity)
                        .background(Color.red)
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.vertical, 4)
    }
}
