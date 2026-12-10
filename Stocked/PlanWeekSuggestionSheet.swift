// PlanWeekSuggestionSheet.swift — preview-then-confirm "plan my week" from saved recipes.
// Local only: no network, no AI. Dietary exclusions come from Cook Now's classifier (allergens,
// dislikes) and recipes that would consume reserved ingredients are left out. Nothing is written
// until "Add", and then only as dated meals via PlanAheadStore.applySuggestions.
import SwiftUI

struct PlanWeekSuggestionSheet: View {
    @Environment(AppSession.self) private var session
    @Environment(\.dismiss) private var dismiss
    let firstDay: Date
    var onApplied: (Int) -> Void

    private enum Phase: Equatable { case loading, ready, empty(String), failed(String) }
    @State private var phase = Phase.loading
    @State private var shuffles = 0
    @State private var previewFingerprints: [UUID: String] = [:]
    @State private var notice: String?
    @State private var maxMinutes: Int? = nil
    @State private var candidates: [WeekCandidate] = []
    @State private var recipesByID: [UUID: UserRecipe] = [:]
    @State private var openDates: [String] = []
    @State private var baselineRevision: UInt64 = 0
    private var store: PlanAheadStore { .shared }

    private var seed: UInt64 {
        PlanWeekSuggester.defaultSeed(dates: openDates, recipeFingerprints: previewFingerprints.values.map { $0 }, shuffles: shuffles)
    }
    private var suggestions: [WeekSuggestion] {
        PlanWeekSuggester.suggest(candidates: candidates, dates: openDates, seed: seed, maxMinutes: maxMinutes)
    }

    private struct Inputs {
        var candidates: [WeekCandidate]; var recipes: [UUID: UserRecipe]; var openDates: [String]
        var fingerprints: [UUID: String]; var revision: UInt64
    }

    var body: some View {
        NavigationStack {
            List {
                switch phase {
                case .loading:
                    Section { ProgressView("Looking through your saved recipes…") }
                case .empty(let why):
                    Section { Label(why, systemImage: "tray") }
                case .failed(let why):
                    Section { Label(why, systemImage: "exclamationmark.triangle").foregroundStyle(.orange) }
                case .ready:
                    if let notice { Section { Label(notice, systemImage: "info.circle").foregroundStyle(.orange) } }
                    Section {
                        Picker("Time limit", selection: $maxMinutes) {
                            Text("Any").tag(Int?.none); Text("30 min").tag(Int?.some(30))
                            Text("45 min").tag(Int?.some(45)); Text("60 min").tag(Int?.some(60))
                        }
                        Button { shuffles += 1 } label: { Label("Shuffle", systemImage: "shuffle") }
                    } footer: {
                        Text("Prefers recipes you can nearly cook now and food that should be used soon, and avoids repeating a main ingredient back to back. Recipes with unknown time are kept when a limit is set.")
                    }
                    Section("Proposed dinners") {
                        if suggestions.isEmpty { Text("No recipe fits that time limit.").foregroundStyle(.secondary) }
                        ForEach(suggestions) { s in
                            VStack(alignment: .leading) {
                                Text(s.title); Text(label(for: s.civilDate)).font(.caption).foregroundStyle(.secondary)
                            }.accessibilityElement(children: .combine)
                        }
                    }
                }
            }
            .navigationTitle("Suggest a week")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Add \(suggestions.count)") { confirm() }.disabled(phase != .ready || suggestions.isEmpty)
                }
            }
            .task { await load() }
        }
    }

    private func label(for civil: String) -> String {
        guard let d = try? PlanAheadCore.parseDate(civil, timeZoneID: TimeZone.current.identifier) else { return civil }
        return d.formatted(.dateTime.weekday(.wide).month().day())
    }

    /// One computation used for the preview and again at confirm. nil = couldn't check the kitchen.
    private func computeInputs() async -> Inputs? {
        let guest = session.guestStore
        guard let output = await CookNowCompute.runYielding(store: guest, session: nil) else { return nil }
        let savedByID = Dictionary(guest.userRecipes.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        var out: [WeekCandidate] = []
        var prints: [UUID: String] = [:]
        for row in output.classified {
            let recipe = savedByID[row.id]
            guard PlanWeekSuggester.isEligible(isSaved: recipe != nil, excludedByDiet: row.readiness == .excluded,
                                               usesReservedIngredients: row.usesReservedIngredients,
                                               hasIngredients: !(recipe?.ingredients.isEmpty ?? true)),
                  let recipe else { continue }
            let required = recipe.ingredients.filter { !$0.isOptional }.map(\.name)
            let minutes = [recipe.prepTime, recipe.cookTime].compactMap { PlanWeekSuggester.minutes(from: $0) }
            out.append(WeekCandidate(recipeID: recipe.id, title: recipe.title,
                                     mainKey: PlanWeekSuggester.mainKey(requiredNames: required),
                                     unresolvedCount: row.unresolvedCount, useUpScore: row.useUpScore ?? 0,
                                     minutes: minutes.isEmpty ? nil : minutes.reduce(0, +)))
            prints[recipe.id] = "\(recipe.id)|\(recipe.updatedAt)|\(recipe.title)|\(recipe.servings)|\(recipe.ingredients.count)"
        }
        let tz = TimeZone.current.identifier, cal = Calendar.current
        let days = (0..<PlanWeekSuggester.maxDays).compactMap { cal.date(byAdding: .day, value: $0, to: firstDay) }
        let keys = days.compactMap { try? PlanAheadCore.dateKey(for: $0, timeZoneID: tz) }
        let occupied = Set(store.scheduledMeals.filter { !$0.isSkipped }.map(\.civilDate))
        let start = cal.startOfDay(for: Date())
        let activeDays = Set(guest.plannedMeals.compactMap { cal.date(byAdding: .day, value: $0.dayIndex, to: start) }
            .compactMap { try? PlanAheadCore.dateKey(for: $0, timeZoneID: tz) })
        let today = (try? PlanAheadCore.dateKey(for: Date(), timeZoneID: tz)) ?? ""
        let open = keys.filter { !occupied.contains($0) && !activeDays.contains($0) && $0 >= today }
        return Inputs(candidates: out, recipes: savedByID, openDates: open, fingerprints: prints, revision: store.revision)
    }

    private func load() async {
        phase = .loading
        guard HouseholdSync.shared.can(.mealPlanEdit) else { phase = .failed("Your household role cannot edit meal plans."); return }
        guard !session.guestStore.userRecipes.isEmpty else { phase = .empty("Save a few recipes first. Suggestions use only recipes in your own collection."); return }
        guard let inputs = await computeInputs() else { phase = .failed("Couldn't check your kitchen just now. Try again."); return }
        candidates = inputs.candidates; recipesByID = inputs.recipes; openDates = inputs.openDates
        previewFingerprints = inputs.fingerprints; baselineRevision = inputs.revision
        if inputs.candidates.isEmpty {
            phase = .empty("None of your saved recipes fit right now. Allergens, dislikes and ingredients reserved for planned meals are never suggested.")
        } else if inputs.openDates.isEmpty {
            phase = .empty("Every day this week already has a plan. Choose a different week start.")
        } else { phase = .ready }
    }

    private func confirm() {
        let shown = suggestions
        Task {
            // Re-check diet, reservations, saved recipes and open dates NOW; never write from a stale preview.
            guard HouseholdSync.shared.can(.mealPlanEdit) else { phase = .failed("Your household role cannot edit meal plans."); return }
            guard let fresh = await computeInputs() else { notice = "Couldn't re-check your kitchen. Nothing was added."; return }
            let baselineMoved = fresh.revision != baselineRevision
            let valid = !baselineMoved && PlanWeekSuggester.stillValid(shown, freshCandidates: fresh.candidates, freshOpenDates: fresh.openDates,
                                                                     previewFingerprints: previewFingerprints, freshFingerprints: fresh.fingerprints)
            guard valid else {
                candidates = fresh.candidates; recipesByID = fresh.recipes; openDates = fresh.openDates
                previewFingerprints = fresh.fingerprints; baselineRevision = fresh.revision
                notice = "Something changed (your plan, saved recipes, diet or reserved ingredients), so nothing was added. Review the updated suggestions."
                if fresh.candidates.isEmpty || fresh.openDates.isEmpty { phase = .empty("Nothing is eligible to suggest right now.") }
                return
            }
            apply(shown)
        }
    }

    private func apply(_ shown: [WeekSuggestion]) {
        let tz = TimeZone.current.identifier
        let meals = shown.compactMap { s -> ScheduledMeal? in
            guard let r = recipesByID[s.recipeID] else { return nil }
            let lines = r.ingredients.prefix(PlanAheadCore.maximumIngredients).map {
                String("\($0.amount) \($0.name)".trimmingCharacters(in: .whitespacesAndNewlines)
                    .replacingOccurrences(of: "\n", with: " ").prefix(PlanAheadCore.maximumLineCharacters))
            }
            return ScheduledMeal(civilDate: s.civilDate, timeZoneID: tz, title: String(r.title.prefix(200)),
                                 mealType: "Dinner", servings: min(100, max(1, r.servings)),
                                 ingredients: lines, recipeID: r.id)
        }
        do {
            let count = try store.applySuggestions(meals, expectedRevision: baselineRevision)
            onApplied(count); dismiss()
        } catch {
            notice = (error as? LocalizedError)?.errorDescription ?? "Couldn't add these meals. Close this and try again."
        }
    }
}
