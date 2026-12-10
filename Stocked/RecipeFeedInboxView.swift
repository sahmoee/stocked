// RecipeFeedInboxView.swift — Recipe Feeds inbox: explicit subscriptions, manual refresh, previews.
// An entry never becomes a saved recipe on its own; "Import" opens the normal review-and-save form.
import SwiftUI

struct RecipeFeedInboxView: View {
    @Environment(AppSession.self) private var session
    private let store = RecipeFeedStore.shared
    @State private var newURL = ""
    @State private var adding = false
    @State private var addError: String?
    @State private var importing: String?          // entry id being read
    @State private var importError: String?
    @State private var form: SharedRecipeFormBox?
    @State private var formSource = ""

    var body: some View {
        List {
            Section {
                TextField("https://example.com/feed.xml", text: $newURL)
                    .textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.URL)
                Button { subscribe() } label: {
                    if adding { ProgressView() } else { Text("Subscribe") }
                }.disabled(adding || newURL.trimmingCharacters(in: .whitespaces).isEmpty)
                if let addError { Text(addError).foregroundStyle(.orange).font(.footnote) }
            } header: { Text("Add a feed") } footer: {
                Text("Only feeds you add are read, and only when you refresh. Entries are previews; nothing is saved to your recipes until you import it. Feeds are saved on this device only.")
            }
            if store.subscriptions.isEmpty {
                Section { Text("No feeds yet. Paste a recipe blog's RSS or Atom address above.").foregroundStyle(.secondary) }
            }
            ForEach(store.subscriptions) { sub in
                Section {
                    if let msg = store.errors[sub.id] { Label(msg, systemImage: "exclamationmark.triangle").foregroundStyle(.orange).font(.footnote) }
                    let entries = store.cache[sub.id] ?? []
                    if entries.isEmpty && store.errors[sub.id] == nil && !store.busy.contains(sub.id) {
                        Text("This feed has no readable recipe links right now.").foregroundStyle(.secondary).font(.footnote)
                    }
                    ForEach(entries) { entry in
                        VStack(alignment: .leading, spacing: 4) {
                            Text(entry.title).font(.headline)
                            if !entry.summary.isEmpty { Text(entry.summary).font(.footnote).foregroundStyle(.secondary).lineLimit(3) }
                            HStack {
                                if let d = entry.published { Text(d.formatted(date: .abbreviated, time: .omitted)).font(.caption2).foregroundStyle(.secondary) }
                                Spacer()
                                Button(importing == entry.id ? "Reading…" : "Import") { importEntry(entry) }
                                    .buttonStyle(.bordered).disabled(importing != nil)
                                    .accessibilityLabel("Import \(entry.title) as a recipe for review")
                            }
                        }.accessibilityElement(children: .contain)
                    }
                } header: {
                    HStack {
                        Text(sub.title)
                        Spacer()
                        if store.busy.contains(sub.id) { ProgressView() }
                        else { Button { Task { await store.refresh(sub) } } label: { Image(systemName: "arrow.clockwise") }
                            .accessibilityLabel("Refresh \(sub.title)") }
                    }
                } footer: {
                    Text(sub.lastFetched.map { "Updated \($0.formatted(.relative(presentation: .named)))" } ?? "Not refreshed yet")
                }
                .swipeActions { Button("Unsubscribe", role: .destructive) { store.unsubscribe(sub) } }
            }
            if let importError { Section { Text(importError).foregroundStyle(.orange) } }
        }
        .navigationTitle("Recipe Feeds")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { ToolbarItem(placement: .topBarTrailing) {
            Button { Task { await store.refreshAll() } } label: { Image(systemName: "arrow.clockwise.circle") }
                .disabled(store.subscriptions.isEmpty).accessibilityLabel("Refresh all feeds")
        } }
        .stockedSheet(item: $form) { box in
            CreateRecipeView(prefill: box.form, prefillSource: formSource).environment(session).stockedPresentationSurface()
        }
    }

    private func subscribe() {
        adding = true; addError = nil
        Task {
            defer { adding = false }
            do { try await store.subscribe(newURL); newURL = "" }
            catch is CancellationError { }
            catch { addError = RecipeFeedStore.message(for: error) }
        }
    }

    private func importEntry(_ entry: FeedEntry) {
        importing = entry.id; importError = nil
        Task {
            defer { importing = nil }
            if let f = await SharedRecipeImporter.parsePageText(entry.link) { formSource = entry.link; form = SharedRecipeFormBox(form: f) }
            else { importError = "Couldn't read a recipe from that page. Open it in your browser instead." }
        }
    }
}
