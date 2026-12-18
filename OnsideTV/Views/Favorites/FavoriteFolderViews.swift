import SwiftUI

// MARK: - Folder chips

/// "All · News · Kids · +" above the favorite channels.
struct FavoriteFolderChips: View {
    @ObservedObject var folders = FavoriteFolders.shared
    @Binding var selected: String?
    let onNew: () -> Void
    let onEdit: (FavoriteFolders.Folder) -> Void
    let onRename: (FavoriteFolders.Folder) -> Void
    let onDelete: (FavoriteFolders.Folder) -> Void

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                chip("All", count: nil, isOn: selected == nil) { selected = nil }
                ForEach(folders.folders) { folder in
                    chip(folder.name, count: folder.channelIDs.count, isOn: selected == folder.id) { selected = folder.id }
                        .contextMenu {
                            Button { onEdit(folder) } label: { Label("Choose Channels", systemImage: "checklist") }
                            Button { onRename(folder) } label: { Label("Rename", systemImage: "pencil") }
                            Button(role: .destructive) { onDelete(folder) } label: { Label("Delete Folder", systemImage: "trash") }
                        }
                }
                Button(action: onNew) {
                    HStack(spacing: 5) {
                        Image(systemName: "plus").font(.system(size: 12, weight: .bold))
                        Text(folders.folders.isEmpty ? "New Folder" : "New")
                    }
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.8))
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .overlay(Capsule().strokeBorder(Color.white.opacity(0.25), style: StrokeStyle(lineWidth: 1, dash: [4, 3])))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("New folder")
            }
            .padding(.horizontal, 20)
        }
        .scrollClipDisabled()
    }

    private func chip(_ title: String, count: Int?, isOn: Bool, action: @escaping () -> Void) -> some View {
        Button {
            ChannelViewModel.shared.triggerSelectionHaptic()
            withAnimation(.easeOut(duration: 0.2)) { action() }
        } label: {
            HStack(spacing: 6) {
                Text(L(title)).lineLimit(1)
                if let count {
                    Text("\(count)")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundStyle(isOn ? .black.opacity(0.6) : .white.opacity(0.55))
                }
            }
            .font(.system(size: 14, weight: .semibold))
            .foregroundStyle(isOn ? .black : .white)
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(Capsule().fill(isOn ? Color.white : Color.white.opacity(0.12)))
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Making or changing a folder

/// Name and channels of a folder. Lists every favorite channel, and anything
/// else from the playlist through the search box.
struct FavoriteFolderEditor: View {
    @ObservedObject var viewModel: ChannelViewModel
    /// Nil makes a new folder.
    let folder: FavoriteFolders.Folder?
    /// Ticked already in a new folder (made from a channel's menu).
    var startingChannels: [Int] = []
    var onSaved: ((String) -> Void)? = nil
    @Environment(\.dismiss) private var dismiss

    @State private var name = ""
    @State private var chosen: [Int] = []
    @State private var query = ""

    private var favorites: [StreamChannel] { viewModel.orderedFavoriteChannels() }

    private var shown: [StreamChannel] {
        let typed = query.trimmingCharacters(in: .whitespaces).lowercased()
        guard !typed.isEmpty else { return favorites }
        let words = typed.split(separator: " ").map(String.init)
        let matches = viewModel.channels.filter { channel in
            let name = channel.name.lowercased()
            return words.allSatisfy { name.contains($0) }
        }
        // Favorites first, then the rest of the playlist.
        let favs = Set(viewModel.favoriteIDs)
        return Array((matches.filter { favs.contains($0.id) } + matches.filter { !favs.contains($0.id) }).prefix(200))
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    TextField("Folder name, like News or Kids", text: $name)
                        .font(.body.weight(.semibold))
                } header: { Text("Name") }

                Section {
                    if shown.isEmpty {
                        Text(query.isEmpty ? "No favorite channels yet. Search to add any channel." : "No channels match.")
                            .foregroundStyle(.secondary)
                    }
                    ForEach(shown) { channel in
                        let isIn = chosen.contains(channel.id)
                        Button {
                            ChannelViewModel.shared.triggerSelectionHaptic()
                            if isIn { chosen.removeAll { $0 == channel.id } } else { chosen.append(channel.id) }
                        } label: {
                            HStack(spacing: 12) {
                                Image(systemName: isIn ? "checkmark.circle.fill" : "circle")
                                    .font(.title3)
                                    .foregroundStyle(isIn ? Color.white : Color.white.opacity(0.3))
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(channel.name).foregroundStyle(.white).lineLimit(1)
                                    if let now = viewModel.getCurrentProgram(for: channel)?.title {
                                        Text(L(now)).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                                    }
                                }
                                Spacer(minLength: 0)
                                if !viewModel.favoriteIDs.contains(channel.id) {
                                    Image(systemName: "star").font(.caption).foregroundStyle(.tertiary)
                                }
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                } header: {
                    Text(query.isEmpty ? "Favorite channels · \(chosen.count) chosen" : "Results · \(chosen.count) chosen")
                } footer: {
                    Text("Channels you add that aren't favorites yet become favorites.")
                }
            }
            .listStyle(.insetGrouped)
            .scrollContentBackground(.hidden)
            .background(Color.black)
            .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "Search all channels")
            .navigationTitle(folder == nil ? "New Folder" : "Edit Folder")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button(folder == nil ? "Create" : "Save") { save() }
                        .bold()
                        .disabled(FavoriteFolders.cleanName(name).isEmpty)
                }
            }
        }
        .preferredColorScheme(.dark)
        .onAppear {
            name = folder?.name ?? ""
            chosen = folder?.channelIDs ?? startingChannels
        }
    }

    private func save() {
        let store = FavoriteFolders.shared
        if let folder {
            store.rename(folder.id, to: name)
            store.setChannels(chosen, in: folder.id)
            onSaved?(folder.id)
        } else if let made = store.create(named: name, channelIDs: chosen) {
            onSaved?(made.id)
        }
        ChannelViewModel.shared.triggerNotificationHaptic(.success)
        dismiss()
    }
}

// MARK: - "Add to Folder" menu

/// The folders a channel is in, each a checkmark toggle, plus New Folder.
struct AddToFolderMenuItems: View {
    @ObservedObject var folders = FavoriteFolders.shared
    let channelID: Int
    let onNewFolder: () -> Void

    var body: some View {
        ForEach(folders.folders) { folder in
            Button {
                folders.toggle(channelID, in: folder.id)
            } label: {
                if folder.channelIDs.contains(channelID) {
                    Label(folder.name, systemImage: "checkmark")
                } else {
                    Text(folder.name)
                }
            }
        }
        Button(action: onNewFolder) { Label("New Folder…", systemImage: "folder.badge.plus") }
    }
}
