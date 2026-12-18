import SwiftUI

/// Settings → Report a Bug: a title and what happened, then GitHub's new
/// issue page opens with everything filled in, ready to submit.
struct BugReportView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var title = ""
    @State private var description = ""
    @State private var includeLog = true
    @State private var showPreview = false
    @FocusState private var focused: Bool

    private var canSend: Bool { !title.trimmingCharacters(in: .whitespaces).isEmpty }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Short summary", text: $title)
                        .focused($focused)
                    ZStack(alignment: .topLeading) {
                        if description.isEmpty {
                            Text("What happened, and what were you doing? Which channel or game, if it matters.")
                                .foregroundStyle(.tertiary)
                                .padding(.top, 8)
                                .padding(.leading, 4)
                        }
                        TextEditor(text: $description)
                            .frame(minHeight: 140)
                            .scrollContentBackground(.hidden)
                    }
                } header: {
                    Text("The problem")
                }

                Section {
                    Toggle("Include recent app log", isOn: $includeLog)
                    ForEach(BugReport.details(), id: \.self) { line in
                        Text(L(line)).font(.footnote).foregroundStyle(.secondary)
                    }
                    Button(showPreview ? "Hide what's sent" : "Show what's sent") { showPreview.toggle() }
                    if showPreview {
                        Text(BugReport.body(description: description, includeLog: includeLog))
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    }
                } header: {
                    Text("Sent with it")
                } footer: {
                    Text("Logins, passwords and playlist addresses are taken out of the log. The report opens on GitHub, where you can read it before you submit. You'll need a free GitHub account, and reports there are public.")
                }

                Section {
                    Button {
                        let body = BugReport.body(description: description.trimmingCharacters(in: .whitespacesAndNewlines),
                                                  includeLog: includeLog)
                        if let url = BugReport.url(title: title.trimmingCharacters(in: .whitespaces), body: body) {
                            UIApplication.shared.open(url)
                            dismiss()
                        }
                    } label: {
                        HStack {
                            Spacer()
                            Label("Continue to GitHub", systemImage: "arrow.up.right.square")
                                .font(.headline)
                            Spacer()
                        }
                    }
                    .disabled(!canSend)
                } footer: {
                    if !canSend { Text("Add a short summary first.") }
                }
            }
            .scrollContentBackground(.hidden)
            .background(Color.black)
            .navigationTitle("Report a Bug")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
            }
        }
        .preferredColorScheme(.dark)
        .onAppear { focused = true }
    }
}
