//
//  DatePlannerSheet.swift
//  WingmanAI
//

import SwiftUI

private let datePurple = Color(red: 0.55, green: 0.22, blue: 0.92)

struct DatePlannerSheet: View {
    let name: String
    let city: String?
    let matchProfile: WingmanMatchProfile
    let matchId: UUID
    let onInsert: (String) -> Void

    @State private var selectedMood = "romantic"
    @State private var customWish = ""
    @State private var ideas: [WingmanVariant] = []
    @State private var isLoading = false
    @State private var error: String? = nil

    @Environment(\.dismiss) private var dismiss

    private let moods: [(label: String, value: String)] = [
        ("Entspannt", "casual"),
        ("Romantisch", "romantic"),
        ("Abenteuer", "abenteuer"),
    ]

    private func moodColor(_ value: String) -> Color {
        switch value {
        case "casual":    return .blue
        case "romantic":  return Color(red: 0.96, green: 0.31, blue: 0.42)
        case "abenteuer": return .orange
        default:          return .secondary
        }
    }

    private func ideaColor(_ label: String) -> Color { moodColor(label) }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 24) {
                    // Header
                    HStack(spacing: 10) {
                        Image(systemName: "calendar.badge.clock")
                            .font(.title2)
                            .foregroundStyle(datePurple)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Date-Ideen für \(name)")
                                .font(.headline)
                            if let city {
                                Text("in \(city)")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        Spacer()
                    }
                    .padding(.top, 4)

                    // Mood chips
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Stimmung")
                            .font(.subheadline.weight(.semibold))
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 10) {
                                ForEach(moods, id: \.value) { mood in
                                    let isSelected = selectedMood == mood.value
                                    Button {
                                        selectedMood = mood.value
                                    } label: {
                                        Text(mood.label)
                                            .font(.subheadline.weight(isSelected ? .semibold : .regular))
                                            .padding(.horizontal, 18)
                                            .padding(.vertical, 9)
                                            .background(
                                                isSelected
                                                    ? moodColor(mood.value).opacity(0.15)
                                                    : Color(.systemGray6)
                                            )
                                            .foregroundStyle(isSelected ? moodColor(mood.value) : .primary)
                                            .clipShape(Capsule())
                                            .overlay(
                                                Capsule()
                                                    .stroke(isSelected ? moodColor(mood.value).opacity(0.5) : Color.clear, lineWidth: 1.5)
                                            )
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                        }
                    }

                    // Custom wish input
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Eigener Wunsch (optional)")
                            .font(.subheadline.weight(.semibold))
                        TextField("z.B. kein Restaurant, lieber draußen...", text: $customWish, axis: .vertical)
                            .lineLimit(2...3)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 10)
                            .background(Color(.systemGray6), in: RoundedRectangle(cornerRadius: 12))
                    }

                    // Generate button
                    Button {
                        Task { await generate() }
                    } label: {
                        HStack(spacing: 8) {
                            if isLoading {
                                ProgressView().tint(.white).scaleEffect(0.85)
                            } else {
                                Image(systemName: "star.fill")
                            }
                            Text(isLoading ? "Generiere…" : "Ideen generieren")
                                .font(.body.weight(.semibold))
                        }
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 14)
                        .background(datePurple, in: RoundedRectangle(cornerRadius: 14))
                    }
                    .buttonStyle(.plain)
                    .disabled(isLoading)

                    // Error
                    if let error {
                        HStack(spacing: 6) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundStyle(.orange)
                            Text(error)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }

                    // Results / Skeletons
                    if isLoading {
                        VStack(spacing: 12) {
                            ForEach(0..<3, id: \.self) { _ in
                                SkeletonCard()
                            }
                        }
                    } else if !ideas.isEmpty {
                        VStack(spacing: 12) {
                            ForEach(ideas) { idea in
                                IdeaCard(variant: idea, accentColor: ideaColor(idea.label)) {
                                    onInsert(idea.text)
                                    dismiss()
                                }
                            }
                        }
                    }
                }
                .padding(.horizontal, 20)
                .padding(.bottom, 32)
            }
            .navigationTitle("Date-Planner")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button { dismiss() } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }

    private func generate() async {
        isLoading = true
        error = nil
        ideas = []
        defer { isLoading = false }

        let userInput = customWish.trimmingCharacters(in: .whitespacesAndNewlines)
        let req = WingmanRouterRequest(
            taskType: "date_planning",
            conversationId: matchId.uuidString,
            screenContext: nil,
            userInput: userInput.isEmpty ? selectedMood : "\(selectedMood): \(userInput)",
            chatHistory: [],
            matchProfile: matchProfile
        )
        do {
            let response = try await AIService.shared.route(req)
            ideas = response.variants ?? []
            if ideas.isEmpty {
                error = "Keine Ideen erhalten. Bitte versuche es erneut."
            }
        } catch {
            self.error = error.localizedDescription
        }
    }
}

// MARK: - Idea Card

private struct IdeaCard: View {
    let variant: WingmanVariant
    let accentColor: Color
    let onInsert: () -> Void

    private var moodLabel: String {
        switch variant.label {
        case "casual":    return "Entspannt"
        case "romantic":  return "Romantisch"
        case "abenteuer": return "Abenteuer"
        default:          return variant.label.capitalized
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            // Badge
            Text(moodLabel)
                .font(.caption.weight(.semibold))
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .background(accentColor.opacity(0.12), in: Capsule())
                .foregroundStyle(accentColor)

            Text(variant.text)
                .font(.subheadline)
                .foregroundStyle(.primary)
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)

            Button {
                onInsert()
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "text.bubble")
                    Text("In Chat einfügen")
                }
                .font(.caption.weight(.semibold))
                .foregroundStyle(accentColor)
                .padding(.horizontal, 14)
                .padding(.vertical, 7)
                .background(accentColor.opacity(0.1), in: Capsule())
            }
            .buttonStyle(.plain)
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 16))
        .overlay(RoundedRectangle(cornerRadius: 16).stroke(accentColor.opacity(0.18), lineWidth: 1))
    }
}

// MARK: - Skeleton Card

private struct SkeletonCard: View {
    @State private var animate = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            RoundedRectangle(cornerRadius: 8)
                .fill(Color(.systemGray5))
                .frame(width: 80, height: 20)
            RoundedRectangle(cornerRadius: 6)
                .fill(Color(.systemGray5))
                .frame(maxWidth: .infinity)
                .frame(height: 14)
            RoundedRectangle(cornerRadius: 6)
                .fill(Color(.systemGray5))
                .frame(width: 200, height: 14)
            RoundedRectangle(cornerRadius: 8)
                .fill(Color(.systemGray5))
                .frame(width: 130, height: 28)
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 16))
        .opacity(animate ? 0.5 : 1.0)
        .animation(.easeInOut(duration: 0.8).repeatForever(autoreverses: true), value: animate)
        .onAppear { animate = true }
    }
}
