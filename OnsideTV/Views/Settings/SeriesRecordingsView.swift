import SwiftUI

/// Recordings → Series: every show being recorded, how many to keep, and
/// what is coming up.
struct SeriesRecordingsView: View {
    @State private var recorder = SeriesRecorder.shared
    @ObservedObject private var manager = RecordingManager.shared
    @Environment(\.dismiss) private var dismiss
    @State private var stopping: SeriesRecorder.Series?

    var body: some View {
        NavigationStack {
            ZStack {
                AppBackground().ignoresSafeArea()
                ScrollView(showsIndicators: false) {
                    VStack(alignment: .leading, spacing: 16) {
                        if recorder.series.isEmpty {
                            SettingsCard {
                                Text("Nothing yet. In a channel's Schedule, tap the bell on a show and choose Record Series.")
                                    .font(.system(size: 14))
                                    .foregroundStyle(NuvioTheme.secondaryText)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(16)
                            }
                        }
                        ForEach(recorder.series) { show in card(show) }
                        note("New episodes only: when the guide says which episode is on, a repeat of one already recorded is skipped. Shows are put on the schedule up to a day and a half ahead, as far as the guide reaches.")
                        note("Leave Onside TV in the background for it to record. If you swipe it away, it can't.")
                    }
                    .padding(20)
                    .padding(.bottom, 40)
                }
            }
            .navigationTitle("Series")
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(.hidden, for: .navigationBar)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
        .preferredColorScheme(.dark)
        .onAppear { recorder.update() }
        .confirmationDialog("Stop recording \(stopping.map(displayTitle) ?? "")?",
                            isPresented: Binding(get: { stopping != nil }, set: { if !$0 { stopping = nil } }),
                            titleVisibility: .visible, presenting: stopping) { show in
            Button("Stop Series", role: .destructive) { recorder.remove(show.id) }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("What's already recorded is kept. Upcoming ones are taken off the schedule.")
        }
    }

    /// The title as the guide writes it, from the newest recording.
    private func displayTitle(_ show: SeriesRecorder.Series) -> String {
        manager.recordings.last { $0.seriesID == show.id }?.programTitle ?? show.title.capitalized
    }

    private func card(_ show: SeriesRecorder.Series) -> some View {
        let upcoming = recorder.upcoming(show.id)
        return SettingsCard {
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(displayTitle(show))
                            .font(.system(size: 17, weight: .bold))
                            .foregroundStyle(.white)
                            .lineLimit(1)
                        Text("\(show.channelName) · \(recorder.kept(show.id)) recorded")
                            .font(.system(size: 13))
                            .foregroundStyle(NuvioTheme.secondaryText)
                            .lineLimit(1)
                    }
                    Spacer()
                    Button { stopping = show } label: {
                        Text("Stop")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(.red)
                    }
                    .buttonStyle(.plain)
                }
                .padding(16)
                Divider().background(Color.white.opacity(0.1)).padding(.leading, 16)
                Stepper(value: Binding(get: { show.keep }, set: { recorder.setKeep($0, for: show.id) }), in: 1...20) {
                    Text("Keep the last \(show.keep)")
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(.white)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                Divider().background(Color.white.opacity(0.1)).padding(.leading, 16)
                if upcoming.isEmpty {
                    Text("Nothing coming up in the guide yet")
                        .font(.system(size: 13))
                        .foregroundStyle(NuvioTheme.secondaryText)
                        .padding(16)
                } else {
                    ForEach(upcoming) { rec in
                        HStack {
                            if rec.status == .recording {
                                Circle().fill(.red).frame(width: 7, height: 7)
                            }
                            Text(rec.startTime.formatted(.dateTime.weekday(.abbreviated).hour().minute()))
                                .font(.system(size: 14, weight: .semibold).monospacedDigit())
                                .foregroundStyle(.white)
                            if let episode = rec.episode {
                                Text(Self.episodeText(episode))
                                    .font(.system(size: 13))
                                    .foregroundStyle(NuvioTheme.secondaryText)
                                    .lineLimit(1)
                            }
                            Spacer()
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 9)
                    }
                    .padding(.bottom, 6)
                }
            }
        }
    }

    /// "S2 E5" or the episode's own title, as stored.
    static func episodeText(_ episode: String) -> String {
        if episode.hasPrefix("title:") { return String(episode.dropFirst(6)) }
        if episode.hasPrefix("ns:") {
            // XMLTV counts from zero: "1.4.0/1" is season 2, episode 5.
            let parts = episode.dropFirst(3).split(separator: ".", omittingEmptySubsequences: false)
            let num = { (i: Int) -> Int? in
                guard parts.count > i else { return nil }
                return Int(parts[i].split(separator: "/").first ?? "").map { $0 + 1 }
            }
            switch (num(0), num(1)) {
            case let (s?, e?): return "S\(s) E\(e)"
            case let (nil, e?): return "Episode \(e)"
            default: return ""
            }
        }
        if let colon = episode.firstIndex(of: ":"), episode[..<colon].allSatisfy({ $0.isLetter || $0 == "_" || $0 == "-" }) {
            return String(episode[episode.index(after: colon)...])
        }
        return episode
    }

    private func note(_ text: String) -> some View {
        Text(L(text))
            .font(.system(size: 13))
            .foregroundStyle(NuvioTheme.secondaryText)
            .padding(.horizontal, 6)
            .fixedSize(horizontal: false, vertical: true)
    }
}
