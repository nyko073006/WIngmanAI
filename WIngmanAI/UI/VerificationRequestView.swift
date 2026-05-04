//
//  VerificationRequestView.swift
//  WingmanAI
//

import SwiftUI
import PhotosUI
import Combine
import Supabase

// MARK: - Models

private struct VerificationRequest: Decodable {
    let status: String
    let reviewerNote: String?

    enum CodingKeys: String, CodingKey {
        case status
        case reviewerNote = "reviewer_note"
    }
}

// MARK: - ViewModel

@MainActor
private final class VerificationViewModel: ObservableObject {

    enum State {
        case loading
        case notRequested
        case uploading
        case pending
        case approved
        case rejected(note: String?)
    }

    @Published var state: State = .loading
    @Published var selectedPhoto: PhotosPickerItem?
    @Published var selectedImage: UIImage?
    @Published var errorText: String?

    private var client: SupabaseClient { SupabaseClientProvider.shared.client }

    func load(userId: UUID) async {
        do {
            let rows: [VerificationRequest] = try await client
                .from("verification_requests")
                .select("status, reviewer_note")
                .eq("user_id", value: userId.uuidString)
                .limit(1)
                .execute()
                .value

            if let row = rows.first {
                switch row.status {
                case "approved":  state = .approved
                case "rejected":  state = .rejected(note: row.reviewerNote)
                default:          state = .pending
                }
            } else {
                state = .notRequested
            }
        } catch {
            state = .notRequested
        }
    }

    func loadImage(from item: PhotosPickerItem?) async {
        guard let item else { return }
        if let data = try? await item.loadTransferable(type: Data.self),
           let img = UIImage(data: data) {
            selectedImage = img
        }
    }

    func submitRequest(userId: UUID) async {
        guard let image = selectedImage,
              let imageData = image.jpegData(compressionQuality: 0.8)
        else {
            errorText = "Bitte wähle zuerst ein Foto aus."
            return
        }

        state = .uploading
        errorText = nil

        do {
            let path = "\(userId.uuidString)/selfie.jpg"
            try await client.storage
                .from("verification-selfies")
                .upload(path, data: imageData, options: .init(contentType: "image/jpeg", upsert: true))

            let url = try client.storage
                .from("verification-selfies")
                .getPublicURL(path: path)

            try await client
                .from("verification_requests")
                .upsert([
                    "user_id": userId.uuidString,
                    "selfie_url": url.absoluteString,
                    "status": "pending"
                ], onConflict: "user_id")
                .execute()

            AnalyticsService.shared.track(.verificationRequested)
            state = .pending
        } catch {
            state = .notRequested
            errorText = "Upload fehlgeschlagen. Bitte versuche es erneut."
        }
    }
}

// MARK: - View

struct VerificationRequestView: View {
    let userId: UUID

    @StateObject private var vm = VerificationViewModel()
    @Environment(\.dismiss) private var dismiss

    private let brand = Color(.sRGB, red: 0xE8/255.0, green: 0x60/255.0, blue: 0x7A/255.0, opacity: 1.0)

    var body: some View {
        NavigationStack {
            ZStack {
                Color(.systemGroupedBackground).ignoresSafeArea()

                switch vm.state {
                case .loading:
                    ProgressView()
                case .notRequested:
                    notRequestedView
                case .uploading:
                    uploadingView
                case .pending:
                    pendingView
                case .approved:
                    approvedView
                case .rejected(let note):
                    rejectedView(note: note)
                }
            }
            .navigationTitle("Verifizierung")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Schließen") { dismiss() }
                        .tint(brand)
                }
            }
            .task { await vm.load(userId: userId) }
            .onChange(of: vm.selectedPhoto) { _, item in
                Task { await vm.loadImage(from: item) }
            }
            .alert("Fehler", isPresented: Binding(
                get: { vm.errorText != nil },
                set: { if !$0 { vm.errorText = nil } }
            )) {
                Button("OK", role: .cancel) { vm.errorText = nil }
            } message: {
                Text(vm.errorText ?? "")
            }
        }
    }

    // MARK: - State views

    private var notRequestedView: some View {
        ScrollView {
            VStack(spacing: 28) {
                Spacer(minLength: 20)

                // Header
                VStack(spacing: 12) {
                    Image(systemName: "checkmark.seal.fill")
                        .font(.system(size: 60))
                        .foregroundStyle(.blue)

                    Text("Verifiziertes Profil")
                        .font(.title2.weight(.bold))

                    Text("Lade ein Selfie hoch. Wir prüfen es manuell und vergeben das ✓ Badge innerhalb von 24h.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 8)
                }
                .padding(.horizontal, 24)

                // Photo preview
                if let image = vm.selectedImage {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFill()
                        .frame(width: 160, height: 160)
                        .clipShape(RoundedRectangle(cornerRadius: 20))
                        .overlay(
                            RoundedRectangle(cornerRadius: 20)
                                .stroke(brand.opacity(0.3), lineWidth: 2)
                        )
                } else {
                    ZStack {
                        RoundedRectangle(cornerRadius: 20)
                            .fill(Color(.secondarySystemBackground))
                            .frame(width: 160, height: 160)
                        VStack(spacing: 8) {
                            Image(systemName: "camera.fill")
                                .font(.system(size: 30))
                                .foregroundStyle(.secondary)
                            Text("Kein Foto")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }

                // Photo picker
                PhotosPicker(selection: $vm.selectedPhoto, matching: .images) {
                    Label("Selfie auswählen", systemImage: "photo.on.rectangle")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(brand)
                        .padding(.vertical, 12)
                        .padding(.horizontal, 24)
                        .background(brand.opacity(0.1))
                        .clipShape(RoundedRectangle(cornerRadius: 12))
                }

                // Submit button
                Button {
                    Task { await vm.submitRequest(userId: userId) }
                } label: {
                    Text("Verifizierung beantragen")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 16)
                        .background(vm.selectedImage == nil ? Color.gray : brand)
                        .clipShape(RoundedRectangle(cornerRadius: 16))
                }
                .disabled(vm.selectedImage == nil)
                .padding(.horizontal, 24)

                Spacer(minLength: 20)
            }
        }
    }

    private var uploadingView: some View {
        VStack(spacing: 16) {
            ProgressView()
                .scaleEffect(1.4)
            Text("Selfie wird hochgeladen...")
                .font(.subheadline)
                .foregroundStyle(.secondary)
        }
    }

    private var pendingView: some View {
        VStack(spacing: 20) {
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 64))
                .foregroundStyle(.green)

            Text("Anfrage eingegangen")
                .font(.title2.weight(.bold))

            Text("Wir prüfen dein Profil innerhalb von 24 Stunden.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 32)
        }
    }

    private var approvedView: some View {
        VStack(spacing: 20) {
            Image(systemName: "checkmark.seal.fill")
                .font(.system(size: 64))
                .foregroundStyle(.blue)

            Text("Du bist verifiziert! ✓")
                .font(.title2.weight(.bold))
                .foregroundStyle(.blue)
        }
    }

    private func rejectedView(note: String?) -> some View {
        VStack(spacing: 20) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 64))
                .foregroundStyle(.orange)

            Text("Leider abgelehnt")
                .font(.title2.weight(.bold))

            if let note, !note.isEmpty {
                Text(note)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 32)
            }

            Button {
                vm.selectedImage = nil
                vm.selectedPhoto = nil
                vm.state = .notRequested
            } label: {
                Text("Erneut versuchen")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white)
                    .padding(.vertical, 14)
                    .padding(.horizontal, 32)
                    .background(brand)
                    .clipShape(RoundedRectangle(cornerRadius: 14))
            }
        }
    }
}
