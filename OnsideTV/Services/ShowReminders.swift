import Combine
import Foundation
import UIKit
import UserNotifications

/// "Tell me when it starts" for any show in the guide. A notification a
/// couple of minutes before; tapping it plays the channel.
@MainActor
final class ShowReminders: ObservableObject {
    static let shared = ShowReminders()
    static let key = "showReminders"
    /// How long before the start the notification comes.
    static let lead: TimeInterval = 120

    struct Reminder: Codable, Identifiable, Equatable {
        let channelID: Int
        let channelName: String
        let title: String
        let start: Date
        var id: String { Self.id(channelID: channelID, start: start) }
        static func id(channelID: Int, start: Date) -> String { "show_\(channelID)_\(Int(start.timeIntervalSince1970))" }
    }

    @Published private(set) var reminders: [Reminder] = []

    private init() { reload() }

    /// Reads the saved list, dropping ones that have started.
    func reload() {
        let saved = (UserDefaults.standard.data(forKey: Self.key))
            .flatMap { try? JSONDecoder().decode([Reminder].self, from: $0) } ?? []
        reminders = saved.filter { $0.start > Date() }
        if reminders.count != saved.count { save() }
    }

    private func save() {
        UserDefaults.standard.set(try? JSONEncoder().encode(reminders), forKey: Self.key)
    }

    func isSet(_ program: EPGProgram, on channel: StreamChannel) -> Bool {
        let id = Reminder.id(channelID: channel.id, start: program.start)
        return reminders.contains { $0.id == id }
    }

    func toggle(_ program: EPGProgram, on channel: StreamChannel) {
        if isSet(program, on: channel) { remove(program, on: channel) } else { add(program, on: channel) }
    }

    func add(_ program: EPGProgram, on channel: StreamChannel) {
        guard program.start > Date(), !isSet(program, on: channel) else { return }
        ChannelViewModel.shared.triggerHaptic(.medium)
        let reminder = Reminder(channelID: channel.id, channelName: channel.name, title: program.title, start: program.start)
        reminders.append(reminder)
        reminders.sort { $0.start < $1.start }
        save()
        Self.schedule(reminder)
    }

    func remove(_ program: EPGProgram, on channel: StreamChannel) {
        ChannelViewModel.shared.triggerHaptic(.light)
        let id = Reminder.id(channelID: channel.id, start: program.start)
        reminders.removeAll { $0.id == id }
        save()
        UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: [id])
    }

    /// After a restore from backup: puts every saved reminder back on the clock.
    func rescheduleAll() {
        reload()
        for reminder in reminders { Self.schedule(reminder) }
    }

    nonisolated static func body(_ reminder: Reminder, now: Date = Date()) -> String {
        let time = reminder.start.formatted(date: .omitted, time: .shortened)
        return reminder.start.timeIntervalSince(now) > 30
            ? String(localized: "Starts at \(time) on \(reminder.channelName).")
            : String(localized: "On now on \(reminder.channelName).")
    }

    private static func schedule(_ reminder: Reminder) {
        let center = UNUserNotificationCenter.current()
        center.requestAuthorization(options: [.alert, .sound, .badge]) { granted, _ in
            guard granted else { return }
            let content = UNMutableNotificationContent()
            content.title = reminder.title
            content.body = body(reminder, now: reminder.start.addingTimeInterval(-lead))
            content.sound = .default
            content.interruptionLevel = .timeSensitive
            content.userInfo = ["channelID": reminder.channelID]
            // A couple of minutes ahead, or at once when it's closer than that.
            let delay = max(1, reminder.start.timeIntervalSinceNow - lead)
            let trigger = UNTimeIntervalNotificationTrigger(timeInterval: delay, repeats: false)
            center.add(UNNotificationRequest(identifier: reminder.id, content: content, trigger: trigger))
        }
    }
}
