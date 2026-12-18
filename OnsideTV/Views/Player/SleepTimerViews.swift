import SwiftUI

/// The moon in the player's and Multi-View's top row, with the time left
/// beside it while it's on.
struct SleepTimerButton: View {
    var iconPadding: CGFloat = 8
    var height: CGFloat?
    let action: () -> Void
    private var sleep: SleepTimer { .shared }

    var body: some View {
        Button {
            ChannelViewModel.shared.triggerSelectionHaptic()
            action()
        } label: {
            HStack(spacing: 5) {
                Image(systemName: sleep.isOn ? "moon.zzz.fill" : "moon.zzz")
                    .font(.system(size: 17, weight: .bold))
                    .frame(height: 22)
                if sleep.isOn {
                    Text(L(sleep.shortText))
                        .font(.system(size: 13, weight: .bold).monospacedDigit())
                        .lineLimit(1)
                        .fixedSize()
                }
            }
            .foregroundStyle(.white)
            .padding(.horizontal, height == nil ? iconPadding : 11)
            .padding(.vertical, height == nil ? iconPadding : 0)
            .frame(height: height)
            .modifier(GlassEffect(cornerRadius: 22, isSelected: height == nil, accentColor: nil))
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Sleep Timer")
    }
}

struct SleepTimerSheet: View {
    /// What "When This Ends" would wait for.
    let ending: SleepTimer.Ending?
    @Environment(\.dismiss) private var dismiss
    private var sleep: SleepTimer { .shared }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Sleep Timer")
                        .font(.system(size: 28, weight: .heavy))
                        .foregroundStyle(.white)
                    Text(L(status))
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(NuvioTheme.secondaryText)
                }

                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 10), count: 3), spacing: 10) {
                    ForEach(SleepTimer.choices, id: \.self) { minutes in
                        choice("\(minutes) min") { sleep.start(minutes: minutes) }
                    }
                }

                if let ending {
                    Button {
                        pick { sleep.start(whenEnds: ending) }
                    } label: {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("When This Ends")
                                .font(.system(size: 16, weight: .semibold))
                                .foregroundStyle(.white)
                            Text(detail(ending))
                                .font(.system(size: 13))
                                .foregroundStyle(NuvioTheme.secondaryText)
                                .lineLimit(1)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(14)
                        .background(NuvioTheme.surface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                    }
                    .buttonStyle(.plain)
                }

                if sleep.isOn {
                    HStack(spacing: 10) {
                        if sleep.endsAt != nil {
                            choice("Add 15 min") { sleep.add(minutes: 15) }
                        }
                        choice("Turn Off") { sleep.cancel() }
                    }
                }
            }
            .padding(.horizontal, 20)
            .padding(.top, 28)
            .padding(.bottom, 20)
        }
        .scrollBounceBehavior(.basedOnSize)
        .presentationDetents([.height(sleep.isOn ? 420 : 350), .large])
        .presentationDragIndicator(.visible)
        .presentationBackground(Color(white: 0.07))
        .preferredColorScheme(.dark)
    }

    private var status: String {
        guard sleep.isOn else { return "The sound fades out, then the stream stops. Recordings keep going." }
        guard let end = sleep.endsAt else { return "Stops when the game is over." }
        return "Stops at \(end.formatted(date: .omitted, time: .shortened))."
    }

    private func detail(_ ending: SleepTimer.Ending) -> String {
        switch ending {
        case .game(_, let title): "\(title), a few minutes after it finishes"
        case .show(let title, let stop): "\(title), \(stop.formatted(date: .omitted, time: .shortened))"
        case .recording: "The end of this recording"
        }
    }

    private func choice(_ title: String, _ action: @escaping () -> Void) -> some View {
        Button { pick(action) } label: {
            Text(L(title))
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(.white)
                .frame(maxWidth: .infinity)
                .frame(height: 46)
                .background(NuvioTheme.surface, in: Capsule())
        }
        .buttonStyle(.plain)
    }

    private func pick(_ action: () -> Void) {
        ChannelViewModel.shared.triggerSelectionHaptic()
        action()
        dismiss()
    }
}

/// The last minute's message, with a way to keep watching.
struct SleepTimerWarning: View {
    private var sleep: SleepTimer { .shared }

    var body: some View {
        ZStack {
            if sleep.isWarning, let end = sleep.endsAt {
                HStack(spacing: 12) {
                    HStack(spacing: 4) {
                        Image(systemName: "moon.zzz.fill").font(.system(size: 13, weight: .bold))
                        Text("Stopping in")
                        Text(timerInterval: Date()...max(end, Date()), countsDown: true)
                            .monospacedDigit()
                            .frame(width: 36, alignment: .leading)
                    }
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.white)
                    Button {
                        ChannelViewModel.shared.triggerSelectionHaptic()
                        sleep.add(minutes: 15)
                    } label: {
                        Text("Add 15 min")
                            .font(.system(size: 13, weight: .bold))
                            .foregroundStyle(.black)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 7)
                            .background(.white, in: Capsule())
                    }
                    .buttonStyle(.plain)
                }
                .padding(.leading, 16)
                .padding(.trailing, 7)
                .padding(.vertical, 7)
                .background(Color(white: 0.12).opacity(0.95), in: Capsule())
                .overlay { Capsule().stroke(.white.opacity(0.12), lineWidth: 0.5) }
                .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .animation(.easeInOut(duration: 0.3), value: sleep.isWarning)
    }
}
