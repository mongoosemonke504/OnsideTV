import SwiftUI
import WidgetKit

/// The favorite channels and what's on them. A tap plays one.
struct ChannelsWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "tv.onside.channels", provider: ChannelsProvider()) { entry in
            ChannelsView(entry: entry)
        }
        .configurationDisplayName("Channels")
        .description("What's on your favorite channels. Tap one to watch it.")
        .supportedFamilies([.systemMedium, .systemLarge])
        .contentMarginsDisabled()
    }
}

struct ChannelsEntry: TimelineEntry {
    let date: Date
    var channels: [WidgetChannels.Channel]
    var hasOpenedApp = true
}

struct ChannelsProvider: TimelineProvider {
    func placeholder(in context: Context) -> ChannelsEntry { Self.sample }

    func getSnapshot(in context: Context, completion: @escaping (ChannelsEntry) -> Void) {
        let saved = WidgetChannels.load()
        completion(context.isPreview && saved?.channels.isEmpty != false ? Self.sample
                   : ChannelsEntry(date: Date(), channels: saved?.channels ?? [], hasOpenedApp: saved != nil))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<ChannelsEntry>) -> Void) {
        let saved = WidgetChannels.load()
        let channels = saved?.channels ?? []
        let entries = Self.moments(channels, from: Date()).map { ChannelsEntry(date: $0, channels: channels, hasOpenedApp: saved != nil) }
        completion(Timeline(entries: entries, policy: .after(Date().addingTimeInterval(6 * 3600))))
    }

    /// Now, and each time something on one of them ends.
    static func moments(_ channels: [WidgetChannels.Channel], from now: Date) -> [Date] {
        let changes = Set(channels.prefix(6).flatMap(\.shows).map(\.stop)).filter { $0 > now && $0 < now.addingTimeInterval(12 * 3600) }
        return [now] + changes.sorted().prefix(40)
    }

    static let sample: ChannelsEntry = {
        let now = Date()
        func channel(_ id: Int, _ name: String, _ show: String, _ tone: String) -> WidgetChannels.Channel {
            .init(id: id, name: name, logoFile: nil, toneHex: tone, shows: [.init(title: show, start: now - 1800, stop: now + 2400)])
        }
        return ChannelsEntry(date: now, channels: [
            channel(1, "Sports One", "Live Football", "1F3A5F"), channel(2, "News Now", "Evening News", "5F1F2A"),
            channel(3, "Movie Time", "Late Film", "3A2A5F"), channel(4, "Sports Two", "Live Hockey", "1F5F4A"),
            channel(5, "World TV", "Nature Hour", "5F4A1F"), channel(6, "Music Box", "Top 40", "4A1F5F")
        ])
    }()
}

struct ChannelsView: View {
    let entry: ChannelsEntry
    @Environment(\.widgetFamily) private var family

    var body: some View {
        Group {
            if entry.channels.isEmpty {
                EmptyWidget(symbol: "tv", text: entry.hasOpenedApp ? "Add a favorite channel in Onside TV" : "Open Onside TV to load your channels")
            } else if family == .systemMedium {
                medium
            } else {
                large
            }
        }
        .containerBackground(for: .widget) { Color.black }
    }

    private var medium: some View {
        let shown = Array(entry.channels.prefix(4))
        return VStack(spacing: 8) {
            ForEach(0..<2, id: \.self) { row in
                HStack(spacing: 8) {
                    ForEach(0..<2, id: \.self) { column in
                        let index = row * 2 + column
                        if index < shown.count { link(shown[index]) { ChannelCell(channel: shown[index], date: entry.date) } } else { Color.clear }
                    }
                }
            }
        }
        .padding(12)
    }

    private var large: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("On Now")
                .font(.system(size: 18, weight: .bold))
                .foregroundStyle(.white)
                .padding(.bottom, 6)
            ForEach(entry.channels.prefix(6)) { channel in
                link(channel) { ChannelLine(channel: channel, date: entry.date) }
                    .frame(maxHeight: 50)
            }
            Spacer(minLength: 0)
        }
        .padding(16)
    }

    private func link<Content: View>(_ channel: WidgetChannels.Channel, @ViewBuilder content: () -> Content) -> some View {
        Link(destination: URL(string: "nebulo://channel/\(channel.id)")!, label: content).buttonStyle(.plain)
    }
}

/// The channel's logo on its own color, as on the app's channel tiles.
private struct ChannelSlab: View {
    let channel: WidgetChannels.Channel
    let width: CGFloat
    @Environment(\.widgetRenderingMode) private var mode

    var body: some View {
        ZStack {
            if mode == .fullColor { widgetColor(channel.toneHex, or: Color(white: 0.14)) } else { Color.white.opacity(0.12) }
            if channel.logoFile != nil {
                WidgetLogo(file: channel.logoFile, fallback: channel.name, size: width * 0.68)
            } else {
                Text(channel.name.prefix(2).uppercased()).font(.system(size: 14, weight: .heavy)).foregroundStyle(.white)
            }
        }
        .frame(width: width)
    }
}

private struct ChannelCell: View {
    let channel: WidgetChannels.Channel
    let date: Date
    @Environment(\.widgetRenderingMode) private var mode

    var body: some View {
        HStack(spacing: 8) {
            ChannelSlab(channel: channel, width: 54)
            VStack(alignment: .leading, spacing: 2) {
                Text(channel.show(at: date)?.title ?? channel.name)
                    .font(.system(size: 12, weight: .bold))
                    .foregroundStyle(.white)
                    .lineLimit(2)
                if channel.show(at: date) != nil {
                    Text(channel.name)
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.55))
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.trailing, 6)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(.white.opacity(mode == .fullColor ? 0.08 : 0.1))
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .contentShape(Rectangle())
    }
}

private struct ChannelLine: View {
    let channel: WidgetChannels.Channel
    let date: Date

    var body: some View {
        let show = channel.show(at: date)
        HStack(spacing: 10) {
            ChannelSlab(channel: channel, width: 52)
                .frame(height: 38)
                .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
            VStack(alignment: .leading, spacing: 2) {
                Text(show?.title ?? channel.name)
                    .font(.system(size: 13, weight: .bold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                if let show {
                    Text("\(channel.name) · until \(show.stop.formatted(date: .omitted, time: .shortened))")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.55))
                        .lineLimit(1)
                    ProgressView(timerInterval: show.start...max(show.stop, show.start.addingTimeInterval(1)), countsDown: false) { EmptyView() } currentValueLabel: { EmptyView() }
                        .tint(.white)
                        .scaleEffect(y: 0.6)
                        .frame(height: 3)
                }
            }
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .contentShape(Rectangle())
    }
}
