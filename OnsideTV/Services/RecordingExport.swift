import SwiftUI
import UIKit

/// Hands a finished recording to the share sheet: Save to Files, AirDrop,
/// another app, or Save Video for the ones Photos can take.
enum RecordingExport {
    /// The file as it should be called outside the app: "Lakers at Celtics,
    /// Dec 17 2026.mp4", rather than the id it's stored under.
    nonisolated static func exportName(title: String, date: Date, ext: String) -> String {
        let banned = CharacterSet(charactersIn: "/\\:?%*|\"<>").union(.newlines).union(.controlCharacters)
        var clean = title.components(separatedBy: banned).joined(separator: " ")
            .components(separatedBy: .whitespaces).filter { !$0.isEmpty }.joined(separator: " ")
        if clean.isEmpty { clean = "Recording" }
        if clean.count > 80 { clean = String(clean.prefix(80)).trimmingCharacters(in: .whitespaces) }
        let day = date.formatted(.dateTime.month(.abbreviated).day().year())
        return "\(clean), \(day).\(ext.isEmpty ? "ts" : ext)"
    }

    /// A copy under the export name, made as a hard link so a two-hour game
    /// takes no extra space. Nil when the recording has no finished file.
    static func prepare(_ recording: Recording) -> URL? {
        guard recording.status == .completed, let stored = recording.localFileName else { return nil }
        let fm = FileManager.default
        let source = fm.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent(stored)
        guard fm.fileExists(atPath: source.path) else { return nil }

        let folder = fm.temporaryDirectory.appendingPathComponent("Export", isDirectory: true)
        // Only one export at a time is ever on offer; clear the last.
        try? fm.removeItem(at: folder)
        try? fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let target = folder.appendingPathComponent(
            exportName(title: recording.displayName, date: recording.startTime, ext: source.pathExtension))
        do {
            try fm.linkItem(at: source, to: target)
        } catch {
            do { try fm.copyItem(at: source, to: target) } catch { return nil }
        }
        return target
    }
}

/// Puts up the share sheet for `recording` when it's set.
struct RecordingExportSheet: ViewModifier {
    @Binding var recording: Recording?
    @State private var file: ExportFile?
    @State private var failed = false

    struct ExportFile: Identifiable {
        let url: URL
        var id: String { url.path }
    }

    func body(content: Content) -> some View {
        content
            .onChange(of: recording?.id) { _, id in
                guard id != nil, let recording else { return }
                self.recording = nil
                if let url = RecordingExport.prepare(recording) {
                    file = ExportFile(url: url)
                } else {
                    failed = true
                }
            }
            .sheet(item: $file, onDismiss: {
                try? FileManager.default.removeItem(at: FileManager.default.temporaryDirectory.appendingPathComponent("Export"))
            }) { file in
                ActivitySheet(items: [file.url])
                    .ignoresSafeArea()
                    .presentationDetents([.medium, .large])
            }
            .alert("Can't Export", isPresented: $failed) {
                Button("OK", role: .cancel) {}
            } message: {
                Text("This recording's file isn't on the phone. It may still be recording or it was removed.")
            }
    }
}

private struct ActivitySheet: UIViewControllerRepresentable {
    let items: [Any]
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }
    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}
