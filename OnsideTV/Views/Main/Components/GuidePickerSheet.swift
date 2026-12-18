import SwiftUI

/// Lets the user point a channel at the right guide when the automatic match
/// is wrong or missing. Each guide channel shows what's on it now, which is
/// the easiest way to tell look-alikes apart.
struct GuidePickerSheet: View {
    let channel: StreamChannel
    @ObservedObject var viewModel: ChannelViewModel
    @Environment(\.dismiss) private var dismiss

    @State private var entries: [ChannelViewModel.GuideEntry] = []
    @State private var query = ""
    @State private var current: String?
    @State private var picked: String?

    /// Best guesses first: guide names sharing words with the channel's name.
    private var shown: [ChannelViewModel.GuideEntry] {
        let typed = query.trimmingCharacters(in: .whitespaces)
        if !typed.isEmpty {
            let words = Self.words(typed)
            return entries.filter { entry in
                let hay = (entry.name + " " + entry.id).lowercased()
                return words.allSatisfy { hay.contains($0) }
            }
        }
        let words = Self.words(NameCleaner.clean(channel.name))
        guard !words.isEmpty else { return entries }
        func score(_ e: ChannelViewModel.GuideEntry) -> Int {
            let hay = Self.words(e.name + " " + e.id)
            return words.filter { hay.contains($0) }.count
        }
        let scored = entries.map { ($0, score($0)) }
        let likely = scored.filter { $0.1 > 0 }.sorted { $0.1 > $1.1 }.map(\.0)
        return likely.isEmpty ? entries : likely + entries.filter { e in !likely.contains(e) }
    }

    nonisolated static func words(_ text: String) -> [String] {
        text.lowercased().components(separatedBy: CharacterSet.alphanumerics.inverted).filter { $0.count > 1 }
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    row(id: nil, name: "Automatic", detail: "Let the app match the guide")
                } footer: {
                    Text("Pick the guide channel that shows the same programmes as \(channel.name). What's on each one now is listed under its name.")
                }
                Section(query.isEmpty ? "Suggested first" : "Results") {
                    ForEach(shown.prefix(300)) { entry in
                        row(id: entry.id, name: entry.name, detail: entry.now.map { "Now: \($0)" } ?? "Nothing listed now")
                    }
                    if shown.isEmpty {
                        Text("No guide channels match.")
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .listStyle(.insetGrouped)
            .scrollContentBackground(.hidden)
            .background(Color.black)
            .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "Search the guide")
            .navigationTitle("Fix Guide")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        if picked != viewModel.guideOverride(for: channel) { viewModel.setGuide(picked, for: channel) }
                        dismiss()
                    }
                    .bold()
                }
            }
        }
        .preferredColorScheme(.dark)
        .onAppear {
            entries = viewModel.guideEntries()
            current = viewModel.guideID(for: channel)
            picked = viewModel.guideOverride(for: channel)
        }
    }

    private func row(id: String?, name: String, detail: String) -> some View {
        let isPicked = picked == id
        return Button {
            ChannelViewModel.shared.triggerSelectionHaptic()
            picked = id
        } label: {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(name).font(.body.weight(.semibold)).foregroundStyle(.white).lineLimit(1)
                        if id != nil, id == current, picked == nil {
                            Text("CURRENT")
                                .font(.system(size: 9, weight: .heavy))
                                .foregroundStyle(.black)
                                .padding(.horizontal, 5).padding(.vertical, 2)
                                .background(Capsule().fill(.white.opacity(0.8)))
                        }
                    }
                    Text(L(detail)).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    if let id, id != name {
                        Text(id).font(.caption2).foregroundStyle(.tertiary).lineLimit(1)
                    }
                }
                Spacer(minLength: 8)
                if isPicked {
                    Image(systemName: "checkmark").font(.body.weight(.bold)).foregroundStyle(.white)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}
