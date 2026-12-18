import Combine
import Foundation
import SwiftUI

/// The user's own groups of favorite channels ("News", "Kids", "Soccer").
/// A channel can sit in several. Putting one in a folder favorites it, and
/// unfavoriting it takes it out of every folder, so a folder only ever holds
/// favorites.
@MainActor
final class FavoriteFolders: ObservableObject {
    static let shared = FavoriteFolders()
    static let key = "favoriteFolders"

    struct Folder: Codable, Identifiable, Hashable {
        var id: String = UUID().uuidString
        var name: String
        var channelIDs: [Int] = []
    }

    @Published private(set) var folders: [Folder] = []

    private init() { reload() }

    func reload() {
        folders = UserDefaults.standard.data(forKey: Self.key)
            .flatMap { try? JSONDecoder().decode([Folder].self, from: $0) } ?? []
    }

    private func save() {
        UserDefaults.standard.set(try? JSONEncoder().encode(folders), forKey: Self.key)
    }

    func folder(_ id: String?) -> Folder? { folders.first { $0.id == id } }

    func contains(_ channelID: Int, in folderID: String) -> Bool {
        folder(folderID)?.channelIDs.contains(channelID) ?? false
    }

    nonisolated static func cleanName(_ name: String) -> String {
        name.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    @discardableResult
    func create(named name: String, channelIDs: [Int] = []) -> Folder? {
        let name = Self.cleanName(name)
        guard !name.isEmpty else { return nil }
        let folder = Folder(name: name, channelIDs: channelIDs)
        folders.append(folder)
        save()
        favorite(channelIDs)
        return folder
    }

    func rename(_ id: String, to name: String) {
        let name = Self.cleanName(name)
        guard !name.isEmpty, let i = folders.firstIndex(where: { $0.id == id }) else { return }
        folders[i].name = name
        save()
    }

    func delete(_ id: String) {
        folders.removeAll { $0.id == id }
        save()
    }

    func move(from source: IndexSet, to destination: Int) {
        folders.move(fromOffsets: source, toOffset: destination)
        save()
    }

    /// Replaces what's in a folder, keeping the order channels were added in.
    func setChannels(_ ids: [Int], in folderID: String) {
        guard let i = folders.firstIndex(where: { $0.id == folderID }) else { return }
        let wanted = Set(ids)
        var kept = folders[i].channelIDs.filter { wanted.contains($0) }
        kept += ids.filter { !kept.contains($0) }
        folders[i].channelIDs = kept
        save()
        favorite(kept)
    }

    func toggle(_ channelID: Int, in folderID: String) {
        guard let i = folders.firstIndex(where: { $0.id == folderID }) else { return }
        if let at = folders[i].channelIDs.firstIndex(of: channelID) {
            ChannelViewModel.shared.triggerHaptic(.light)
            folders[i].channelIDs.remove(at: at)
        } else {
            ChannelViewModel.shared.triggerHaptic(.medium)
            folders[i].channelIDs.append(channelID)
            favorite([channelID])
        }
        save()
    }

    /// Called when a channel is unfavorited.
    func removeEverywhere(_ channelID: Int) {
        guard folders.contains(where: { $0.channelIDs.contains(channelID) }) else { return }
        for i in folders.indices { folders[i].channelIDs.removeAll { $0 == channelID } }
        save()
    }

    private func favorite(_ ids: [Int]) {
        let vm = ChannelViewModel.shared
        for id in ids where !vm.favoriteIDs.contains(id) { vm.addFavoriteQuietly(id) }
    }
}
