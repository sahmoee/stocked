import SwiftUI

struct RecipeSitePicksView: View {
  @Environment(AppSession.self) private var session
  @Environment(\.dismiss) private var dismiss
  @State private var entries: [RecipeSitePicksFeed.Entry] = []
  @State private var search = ""
  @State private var loading = true
  @State private var showedStalePicks = false
  @State private var refreshFailed = false
  @State private var importing: RecipeSitePicksFeed.Entry?
  @State private var importError: String?
  @State private var review: Review?
  @State private var savedTitle: String?

  private struct Review: Identifiable {
    let entry: RecipeSitePicksFeed.Entry
    let form: AddRecipeForm
    var id: String { entry.id }
  }

  private let store = RecipeSitePicksStore.applicationStore()

  private var filtered: [RecipeSitePicksFeed.Entry] {
    let term = search.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !term.isEmpty else { return entries }
    return entries.filter {
      $0.title.localizedStandardContains(term) || $0.source.localizedStandardContains(term)
        || $0.collection.localizedStandardContains(term)
    }
  }

  var body: some View {
    NavigationStack {
      List {
        if let savedTitle {
          Label("Saved to My Recipes: \(savedTitle)", systemImage: "checkmark.circle")
            .foregroundStyle(session.themeTextColor)
        }
        if showedStalePicks {
          Label("Showing saved picks. Pull to refresh.", systemImage: "arrow.clockwise")
            .font(.footnote)
            .foregroundStyle(.secondary)
        }
        if entries.isEmpty {
          if loading {
            ProgressView("Loading recipe picks…")
          } else if refreshFailed {
            ContentUnavailableView {
              Label("Recipe sites unavailable", systemImage: "network")
            } description: {
              Text("Check your connection and try again.")
            } actions: {
              Button("Try Again") { Task { await reload() } }
            }
          }
        } else if filtered.isEmpty {
          ContentUnavailableView.search(text: search)
        } else {
          Section {
            ForEach(filtered) { entry in
              Button { importing = entry; savedTitle = nil } label: {
                HStack(alignment: .firstTextBaseline, spacing: 12) {
                  VStack(alignment: .leading, spacing: 4) {
                    Text(entry.title).font(.headline).foregroundStyle(.primary)
                    Text(entry.source).font(.subheadline).foregroundStyle(.secondary)
                    Text(entry.collection).font(.caption).foregroundStyle(.secondary)
                  }
                  Spacer(minLength: 8)
                  if importing?.id == entry.id {
                    ProgressView().controlSize(.small)
                  } else {
                    Image(systemName: "square.and.arrow.down").font(.footnote).accessibilityHidden(true)
                  }
                }
                .padding(.vertical, 5)
                .contentShape(Rectangle())
              }
              .disabled(importing != nil)
              .accessibilityHint("Imports this recipe for private review before saving.")
            }
          } header: {
            Text("Publisher picks")
          } footer: {
            Text("Tap a recipe to review its ingredients and steps. Nothing is saved until you choose Save privately.")
          }
        }
      }
      .searchable(text: $search, prompt: "Find a recipe or site")
      .refreshable { await reload() }
      .navigationTitle("Recipe Sites")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .confirmationAction) {
          Button("Done") { dismiss() }
        }
      }
      .stockedSheet(item: $review) { item in
        CreateRecipeView(prefill: item.form, prefillSource: item.entry.source,
          allowAIStructuring: false, forcePrivateSave: true,
          validateBeforeSave: { recipe in
            guard !recipe.ingredients.isEmpty, !recipe.instructions.isEmpty else {
              throw PickImportError.incomplete
            }
          },
          onSaved: { savedTitle = $0.title })
      }
      .alert("Recipe couldn’t be imported", isPresented: Binding(
        get: { importError != nil }, set: { if !$0 { importError = nil } })
      ) { Button("OK", role: .cancel) {} } message: { Text(importError ?? "") }
      .task(id: importing?.id) {
        guard let entry = importing else { return }
        await importPick(entry)
      }
      .task {
        if let saved = await store.cached() {
          entries = saved.entries
          showedStalePicks = true
        }
        await reload()
      }
    }
  }

  @MainActor private func importPick(_ entry: RecipeSitePicksFeed.Entry) async {
    defer { importing = nil }
    do {
      let page = try await WebRecipeFetcher.shared.importPageHTML(entry.url.absoluteString, stayOnPublisher: true)
      guard page.url.scheme == "https", RecipePageRedirectGuard.canonicalPublisherHost(page.url.host)
              == RecipePageRedirectGuard.canonicalPublisherHost(entry.url.host),
            let parsed = await RecipeImportCoordinator.parsePage(
              html: page.html, url: page.url, allowTextFallback: false) else {
        throw PickImportError.incomplete
      }
      try Task.checkCancellation()
      var form = parsed.form
      form.sourceURL = entry.url.absoluteString
      form.imageURL = ""
      form.imageAttribution = ""
      if let existing = RecipeImportQuality.exactDuplicate(form, in: session.guestStore.userRecipes) {
        throw PickImportError.alreadySaved(existing.title)
      }
      var privateSource = try PortableRecipeSource(
        format: "Recipe Website", filename: entry.url.lastPathComponent, originalText: form.originalText)
      privateSource.originalSourceURL = entry.url.absoluteString
      privateSource.catalogueSharingApproved = false
      try privateSource.validateSize()
      form.portableSource = privateSource
      review = Review(entry: entry, form: form)
    } catch is CancellationError {
      return
    } catch {
      if !Task.isCancelled {
        importError = (error as? PickImportError)?.errorDescription
          ?? "The publisher’s recipe couldn’t be read. Check your connection and try again."
      }
    }
  }

  private enum PickImportError: LocalizedError {
    case incomplete, alreadySaved(String)

    var errorDescription: String? {
      switch self {
      case .incomplete: return "This recipe needs ingredients and instructions before it can be saved."
      case .alreadySaved(let title): return "“\(title)” is already in My Recipes."
      }
    }
  }

  @MainActor private func reload() async {
    loading = true
    defer { loading = false }
    do {
      let snapshot = try await store.refresh()
      entries = snapshot.feed.entries
      showedStalePicks = snapshot.servedFromCache
      refreshFailed = false
    } catch is CancellationError {
      return
    } catch {
      refreshFailed = true
      showedStalePicks = !entries.isEmpty
    }
  }
}
