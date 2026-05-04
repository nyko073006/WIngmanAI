//
//  ProfileViewModel.swift
//  WingmanAI
//

import SwiftUI
import Combine
import Supabase
import PhotosUI
import CoreLocation

extension Optional where Wrapped == String {
    var nilIfEmpty: String? { self.flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 } }
}

extension String {
    var nilIfEmpty: String? { trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : self }
}

@MainActor
final class ProfileViewModel: ObservableObject {
    @Published var isLoading = false
    @Published var isSaving = false
    @Published var errorText: String?

    // Profile fields
    @Published var displayName = ""
    @Published var bio = ""
    @Published var city = ""
    @Published var birthdate: String?
    @Published var interests: [String] = []
    @Published var firstDateVibes: [String] = []
    @Published var hooks: [String] = []

    // Discovery settings
    @Published var distanceKm: Int = 50
    @Published var ageMin: Int = 18
    @Published var ageMax: Int = 45
    @Published var interestedInArr: [String] = []
    @Published var lookingForStr: String? = nil

    // Boundaries
    @Published var boundaries = BoundaryPreferences()

    // Account pause
    @Published var isPaused: Bool = false
    @Published var isAdmin: Bool = false

    // Photos
    @Published var photos: [PhotoRow] = []

    struct PhotoRow: Identifiable, Equatable {
        let id: UUID
        let url: String
        let isPrimary: Bool
        let sortOrder: Int
        let isSnapshot: Bool
    }

    private var client: SupabaseClient { SupabaseClientProvider.shared.client }

    // Computed age from "YYYY-MM-DD"
    var age: Int? {
        guard let bd = birthdate else { return nil }
        let parts = bd.split(separator: "-").compactMap { Int($0) }
        guard parts.count == 3 else { return nil }
        var comps = DateComponents()
        comps.year = parts[0]; comps.month = parts[1]; comps.day = parts[2]
        guard let birthDate = Calendar.current.date(from: comps) else { return nil }
        return Calendar.current.dateComponents([.year], from: birthDate, to: Date()).year
    }

    func load(userId: UUID) async {
        isLoading = true
        errorText = nil
        defer { isLoading = false }

        struct ProfileRow: Decodable {
            let display_name: String?
            let bio: String?
            let city: String?
            let birthdate: String?
            let interests: [String]?
            let first_date_vibes: [String]?
            let hooks: [String]?
            let distance_km: Int?
            let age_min: Int?
            let age_max: Int?
            let interested_in_arr: [String]?
            let looking_for: String?
            let boundaries: BoundaryPreferences?
            let is_paused: Bool?
            let is_admin: Bool?
        }

        struct DBPhotoRow: Decodable {
            let id: UUID
            let url: String
            let is_primary: Bool?
            let sort_order: Int?
            let is_snapshot: Bool?
        }

        do {
            let rows: [ProfileRow] = try await client
                .from("profiles")
                .select("display_name,bio,city,birthdate,interests,first_date_vibes,hooks,distance_km,age_min,age_max,interested_in_arr,looking_for,boundaries,is_paused,is_admin")
                .eq("user_id", value: userId.uuidString)
                .limit(1)
                .execute()
                .value

            if let r = rows.first {
                displayName = r.display_name ?? ""
                bio = r.bio ?? ""
                city = r.city ?? ""
                birthdate = r.birthdate
                interests = r.interests ?? []
                firstDateVibes = r.first_date_vibes ?? []
                hooks = r.hooks ?? []
                distanceKm = r.distance_km ?? 50
                ageMin = r.age_min ?? 18
                ageMax = r.age_max ?? 45
                interestedInArr = r.interested_in_arr ?? []
                lookingForStr = r.looking_for
                boundaries = r.boundaries ?? BoundaryPreferences()
                isPaused = r.is_paused ?? false
                isAdmin = r.is_admin ?? false
            }

            let dbPhotos: [DBPhotoRow] = try await client
                .from("photos")
                .select("id,url,is_primary,sort_order,is_snapshot")
                .eq("user_id", value: userId.uuidString)
                .eq("is_snapshot", value: false)
                .order("sort_order", ascending: true)
                .execute()
                .value

            photos = dbPhotos.map {
                PhotoRow(id: $0.id, url: $0.url, isPrimary: $0.is_primary ?? false, sortOrder: $0.sort_order ?? 0, isSnapshot: $0.is_snapshot ?? false)
            }
        } catch {
            errorText = error.localizedDescription
        }
    }

    func saveExtended(
        userId: UUID,
        displayName: String,
        bio: String,
        city: String,
        interests: [String],
        firstDateVibes: [String],
        hooks: [String]
    ) async {
        isSaving = true
        defer { isSaving = false }
        do {
            struct FullUpdate: Encodable {
                let display_name: String
                let bio: String
                let city: String
                let interests: [String]
                let first_date_vibes: [String]
                let hooks: [String]
                let updated_at: String
            }
            _ = try await client
                .from("profiles")
                .update(FullUpdate(
                    display_name: displayName, bio: bio, city: city,
                    interests: interests, first_date_vibes: firstDateVibes,
                    hooks: hooks,
                    updated_at: ISO8601DateFormatter().string(from: Date())
                ))
                .eq("user_id", value: userId.uuidString)
                .execute()
            let previousCity = self.city
            self.displayName = displayName
            self.bio = bio
            self.city = city
            self.interests = interests
            self.firstDateVibes = firstDateVibes
            self.hooks = hooks
            if city != previousCity {
                Task.detached(priority: .background) { [city, userId] in
                    await ProfileViewModel.geocodeAndUpdateLocation(city: city, userId: userId)
                }
            }
        } catch {
            errorText = error.localizedDescription
        }
    }

    func saveBasics(userId: UUID, displayName: String, bio: String, city: String) async {
        isSaving = true
        defer { isSaving = false }
        do {
            struct Update: Encodable {
                let display_name: String
                let bio: String
                let city: String
                let updated_at: String
            }
            _ = try await client
                .from("profiles")
                .update(Update(display_name: displayName, bio: bio, city: city, updated_at: ISO8601DateFormatter().string(from: Date())))
                .eq("user_id", value: userId.uuidString)
                .execute()
            let previousCity = self.city
            self.displayName = displayName
            self.bio = bio
            self.city = city
            // Re-geocode in background so distance calculations stay accurate
            if city != previousCity {
                Task.detached(priority: .background) { [city, userId] in
                    await ProfileViewModel.geocodeAndUpdateLocation(city: city, userId: userId)
                }
            }
        } catch {
            errorText = error.localizedDescription
        }
    }

    /// Geocodes the user's city and updates coordinates on every launch.
    /// GPS (LocationRefreshService) takes priority; this is a city-name fallback.
    static func geocodeIfNeeded(userId: UUID) async {
        struct Row: Decodable { let city: String? }
        guard let rows = try? await SupabaseClientProvider.shared.client
            .from("profiles")
            .select("city")
            .eq("user_id", value: userId.uuidString)
            .limit(1)
            .execute()
            .value as [Row],
              let row = rows.first,
              let city = row.city, !city.isEmpty
        else { return }
        await geocodeAndUpdateLocation(city: city, userId: userId)
    }

    /// Forward-geocodes a city name and writes the resulting lat/lng to the profiles table.
    /// Called after any save that changes the city field.
    static func geocodeAndUpdateLocation(city: String, userId: UUID) async {
        guard !city.isEmpty else { return }
        do {
            // Anchor search to Germany so ambiguous city names (e.g. "Rosenheim") resolve correctly
            let query = city.lowercased().contains("deutschland") ? city : "\(city), Deutschland"
            let placemarks = try await CLGeocoder().geocodeAddressString(query)
            guard let loc = placemarks.first?.location else { return }
            struct Coords: Encodable { let location_lat: Double; let location_lng: Double }
            _ = try? await SupabaseClientProvider.shared.client
                .from("profiles")
                .update(Coords(
                    location_lat: loc.coordinate.latitude,
                    location_lng: loc.coordinate.longitude
                ))
                .eq("user_id", value: userId.uuidString)
                .execute()
        } catch {
            // Geocoding failed — coordinates stay as-is; distance slightly off but non-breaking
        }
    }

    func saveDiscovery(userId: UUID, distanceKm: Int, ageMin: Int, ageMax: Int, interestedInArr: [String], lookingFor: String?) async {
        isSaving = true
        defer { isSaving = false }
        do {
            struct DiscoveryUpdate: Encodable {
                let distance_km: Int
                let age_min: Int
                let age_max: Int
                let interested_in_arr: [String]
                let looking_for: String?
                let updated_at: String
            }
            _ = try await client
                .from("profiles")
                .update(DiscoveryUpdate(
                    distance_km: distanceKm,
                    age_min: ageMin,
                    age_max: ageMax,
                    interested_in_arr: interestedInArr,
                    looking_for: lookingFor,
                    updated_at: ISO8601DateFormatter().string(from: Date())
                ))
                .eq("user_id", value: userId.uuidString)
                .execute()
            self.distanceKm = distanceKm
            self.ageMin = ageMin
            self.ageMax = ageMax
            self.interestedInArr = interestedInArr
            self.lookingForStr = lookingFor
        } catch {
            errorText = error.localizedDescription
        }
    }

    func saveBoundaries(userId: UUID, boundaries: BoundaryPreferences) async {
        isSaving = true
        defer { isSaving = false }
        struct BoundaryUpdate: Encodable {
            let boundaries: BoundaryPreferences
            let updated_at: String
        }
        do {
            _ = try await client
                .from("profiles")
                .update(BoundaryUpdate(boundaries: boundaries, updated_at: ISO8601DateFormatter().string(from: Date())))
                .eq("user_id", value: userId.uuidString)
                .execute()
            self.boundaries = boundaries
        } catch {
            errorText = error.localizedDescription
        }
    }

    func uploadAndSetPrimary(userId: UUID, item: PhotosPickerItem) async {
        guard let data = try? await item.loadTransferable(type: Data.self) else { return }
        guard let compressed = compressJPEG(data) else {
            errorText = "Foto konnte nicht komprimiert werden. Bitte wähle ein anderes Bild."
            return
        }

        isLoading = true
        defer { isLoading = false }

        let bucket = "profile-photos"
        let path = "\(userId.uuidString.lowercased())/\(UUID().uuidString.lowercased()).jpg"

        do {
            let publicUrl = try await storageUpload(data: compressed, bucket: bucket, path: path)

            // NSFW + Text check
            let (flagged, reason) = await AIService.shared.moderatePhoto(imageUrl: publicUrl)
            if flagged {
                _ = try? await client.storage.from(bucket).remove(paths: [path])
                errorText = reason == "text_overlay"
                    ? "Profilfotos dürfen keinen Text, Logos oder Wasserzeichen enthalten."
                    : "Dieses Foto entspricht nicht unseren Richtlinien und wurde nicht hochgeladen."
                return
            }

            _ = try? await client.from("photos")
                .update(["is_primary": false])
                .eq("user_id", value: userId.uuidString)
                .execute()

            struct PhotoInsert: Encodable {
                let user_id: UUID; let url: String; let sort_order: Int; let is_primary: Bool; let is_snapshot: Bool
            }
            _ = try await client.from("photos")
                .insert(PhotoInsert(user_id: userId, url: publicUrl, sort_order: 0, is_primary: true, is_snapshot: false))
                .execute()

            await load(userId: userId)
        } catch {
            errorText = "Foto-Upload fehlgeschlagen: \(error.localizedDescription)"
        }
    }

    func uploadAdditionalPhoto(userId: UUID, item: PhotosPickerItem) async {
        guard let data = try? await item.loadTransferable(type: Data.self) else { return }
        guard let compressed = compressJPEG(data) else {
            errorText = "Foto konnte nicht komprimiert werden. Bitte wähle ein anderes Bild."
            return
        }

        let bucket = "profile-photos"
        let path = "\(userId.uuidString.lowercased())/\(UUID().uuidString.lowercased()).jpg"

        do {
            let publicUrl = try await storageUpload(data: compressed, bucket: bucket, path: path)

            // NSFW + Text check
            let (flagged, reason) = await AIService.shared.moderatePhoto(imageUrl: publicUrl)
            if flagged {
                _ = try? await client.storage.from(bucket).remove(paths: [path])
                errorText = reason == "text_overlay"
                    ? "Profilfotos dürfen keinen Text, Logos oder Wasserzeichen enthalten."
                    : "Dieses Foto entspricht nicht unseren Richtlinien und wurde nicht hochgeladen."
                return
            }

            let maxSortOrder = photos.map { $0.sortOrder }.max() ?? -1
            let newSortOrder = maxSortOrder + 1
            let isPrimary = photos.isEmpty

            struct PhotoInsert: Encodable {
                let user_id: UUID; let url: String; let sort_order: Int; let is_primary: Bool; let is_snapshot: Bool
            }
            _ = try await client.from("photos")
                .insert(PhotoInsert(user_id: userId, url: publicUrl, sort_order: newSortOrder, is_primary: isPrimary, is_snapshot: false))
                .execute()

            await load(userId: userId)
        } catch {
            errorText = "Foto-Upload fehlgeschlagen: \(error.localizedDescription)"
        }
    }

    func deletePhoto(userId: UUID, photoId: UUID) async {
        do {
            _ = try await client.from("photos")
                .delete()
                .eq("id", value: photoId.uuidString)
                .eq("user_id", value: userId.uuidString)
                .execute()
            photos.removeAll { $0.id == photoId }
            // Promote first remaining photo as primary if needed
            if !photos.isEmpty, !photos.contains(where: { $0.isPrimary }) {
                let firstId = photos[0].id
                _ = try? await client.from("photos")
                    .update(["is_primary": true])
                    .eq("id", value: firstId.uuidString)
                    .execute()
                let p = photos[0]
                photos[0] = PhotoRow(id: p.id, url: p.url, isPrimary: true, sortOrder: p.sortOrder, isSnapshot: p.isSnapshot)
            }
        } catch {
            errorText = error.localizedDescription
        }
    }

    func reorderPhotos(userId: UUID, orderedIds: [UUID]) async {
        // Optimistic update: first photo becomes primary
        photos = orderedIds.enumerated().compactMap { i, id in
            guard let p = photos.first(where: { $0.id == id }) else { return nil }
            return PhotoRow(id: p.id, url: p.url, isPrimary: i == 0, sortOrder: i, isSnapshot: p.isSnapshot)
        }
        // Persist
        for (i, id) in orderedIds.enumerated() {
            struct OrderUpdate: Encodable { let sort_order: Int; let is_primary: Bool }
            _ = try? await client.from("photos")
                .update(OrderUpdate(sort_order: i, is_primary: i == 0))
                .eq("id", value: id.uuidString)
                .eq("user_id", value: userId.uuidString)
                .execute()
        }
    }

    // ============================================================
    // ⚠️  DO NOT REFACTOR THIS FUNCTION  ⚠️
    // ------------------------------------------------------------
    // Storage upload intentionally uses URLSession + explicit
    // Authorization: Bearer header — NOT client.storage.upload().
    //
    // Root cause (confirmed in production, April 2026):
    // The Supabase Swift SDK storage client does NOT send the JWT
    // with upload requests. Every upload returns 403 "new row
    // violates row-level security policy" because Supabase Storage
    // evaluates the request as anon, not authenticated.
    //
    // Fix: read the access token from client.auth.session and set
    // it explicitly in the URLRequest. This is the ONLY approach
    // that works. Do not replace this with client.storage.upload().
    // ============================================================
    @discardableResult
    private func storageUpload(data: Data, bucket: String, path: String) async throws -> String {
        let session = try await client.auth.session
        let supabaseURL = SupabaseClientProvider.shared.supabaseURL
        let anonKey = SupabaseClientProvider.shared.anonKey

        let uploadURL = supabaseURL
            .appendingPathComponent("storage/v1/object")
            .appendingPathComponent(bucket)
            .appendingPathComponent(path)

        var request = URLRequest(url: uploadURL)
        request.httpMethod = "POST"
        request.setValue("Bearer \(session.accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue(anonKey, forHTTPHeaderField: "apikey")
        request.setValue("image/jpeg", forHTTPHeaderField: "Content-Type")

        let (responseData, response) = try await URLSession.shared.upload(for: request, from: data)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            let msg = String(data: responseData, encoding: .utf8) ?? "Upload fehlgeschlagen"
            throw NSError(domain: "Storage", code: (response as? HTTPURLResponse)?.statusCode ?? -1,
                          userInfo: [NSLocalizedDescriptionKey: msg])
        }

        return try client.storage.from(bucket).getPublicURL(path: path).absoluteString
    }

    private func compressJPEG(_ data: Data) -> Data? {
        guard let img = UIImage(data: data) else { return nil }

        // Step 1: resize to max 1600px on longest side
        let maxSide: CGFloat = 1600
        let scale = min(1.0, maxSide / max(img.size.width, img.size.height))
        let base: UIImage
        if scale < 1.0 {
            let newSize = CGSize(width: (img.size.width * scale).rounded(),
                                 height: (img.size.height * scale).rounded())
            let renderer = UIGraphicsImageRenderer(size: newSize)
            base = renderer.image { _ in img.draw(in: CGRect(origin: .zero, size: newSize)) }
        } else {
            base = img
        }

        // Step 2: try progressively lower quality until output is < 4 MB
        let maxBytes = 4 * 1024 * 1024
        for quality in [0.82, 0.70, 0.55, 0.40] as [CGFloat] {
            if let out = base.jpegData(compressionQuality: quality), out.count <= maxBytes {
                return out
            }
        }

        // Step 3: last resort — halve the resolution and compress hard
        let smallSize = CGSize(width: (base.size.width * 0.6).rounded(),
                               height: (base.size.height * 0.6).rounded())
        let renderer = UIGraphicsImageRenderer(size: smallSize)
        let small = renderer.image { _ in base.draw(in: CGRect(origin: .zero, size: smallSize)) }
        return small.jpegData(compressionQuality: 0.55)
    }

    // MARK: - Account Pause

    func setPaused(_ paused: Bool, userId: UUID) async {
        do {
            _ = try await client
                .from("profiles")
                .update(["is_paused": paused])
                .eq("user_id", value: userId.uuidString)
                .execute()
            isPaused = paused
        } catch {
            errorText = "Fehler: \(error.localizedDescription)"
        }
    }
}
