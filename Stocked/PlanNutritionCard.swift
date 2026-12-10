// PlanNutritionCard.swift — compact, honest plan nutrition under the planner summary.
import SwiftUI

struct PlanNutritionCard: View {
    @Environment(AppSession.self) private var session
    let meals: [PlannedMeal]
    @State private var expanded = false

    private var result: PlanNutritionResult {
        PlanNutritionSummary.summarize(
            meals: meals.filter { !$0.isCooked && !$0.isBuilding }.map {
                PlanNutritionMeal(dayIndex: $0.dayIndex, title: $0.title, servings: $0.servings, ingredients: $0.ingredients)
            },
            lookup: { raw in
                IngredientNutrition.macros(for: raw) { name in
                    guard let f = NutritionDatabase.facts(for: name) else { return nil }
                    return ServingMacros(servingSize: f.servingSize,
                                         macros: MacroTotals(calories: Double(f.calories), protein: f.protein,
                                                             carbs: f.totalCarbs, fat: f.totalFat))
                }
            })
    }

    var body: some View {
        let r = result
        if r.week.totalIngredients > 0 {
            VStack(alignment: .leading, spacing: 8) {
                Button { expanded.toggle() } label: {
                    HStack {
                        Label("Plan nutrition (known amounts)", systemImage: "chart.bar")
                        Spacer()
                        Image(systemName: expanded ? "chevron.up" : "chevron.down")
                    }.frame(minHeight: 44)
                }.buttonStyle(.plain)
                .accessibilityHint(expanded ? "Collapse" : "Expand")
                if expanded {
                    line("Week · one serving of each meal", r.week)
                    ForEach(r.perDay.keys.sorted(), id: \.self) { day in
                        line(day == 0 ? "Today" : "Day \(day + 1)", r.perDay[day]!)
                    }
                    Text("Rough estimates scaled from the amounts in your recipes. Ingredients with an unrecognized name, no amount, or a unit Stocked can't convert (for example cups of something listed by weight) are left out, not counted as zero. Not a diary or a health target.")
                        .font(.caption2).foregroundStyle(.secondary)
                }
            }
            .padding(14)
            .stockedPastelCard(radius: 14)
            .padding(.horizontal, 20)
        }
    }

    private func line(_ title: String, _ s: NutritionSubtotal) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.subheadline.weight(.semibold))
            Text("\(Int(s.known.calories.rounded())) kcal known · \(Int(s.known.protein.rounded()))g protein · \(Int(s.known.carbs.rounded()))g carbs · \(Int(s.known.fat.rounded()))g fat")
                .font(.caption)
            Text(s.isComplete ? "Complete: \(s.coverageText)" : "Incomplete: \(s.coverageText)")
                .font(.caption2).foregroundStyle(s.isComplete ? Color.secondary : Color.orange)
        }
        .accessibilityElement(children: .combine)
    }
}
