// QuickAccessMenu.swift
// QuickAccessMenu has been removed. All settings now live in the Left Drawer (iPhone)
// and iPad Sidebar. Only QuickGrocerySheet remains here.
import SwiftUI

// MARK: - Quick Grocery Sheet
struct QuickGrocerySheet: View {
    @Environment(AppSession.self) var session
    @Environment(\.dismiss) var dismiss
    @State private var newItem = ""

    private var store: GuestDataStore { session.guestStore }
    private var needed: [LocalGroceryItem] { store.groceryItems.filter { !$0.isChecked } }
    private var done:   [LocalGroceryItem] { store.groceryItems.filter {  $0.isChecked } }

    var body: some View {
        StockedSheet(title: "Shopping List") {
            VStack(spacing: 0) {
                HStack {
                    Text("\(needed.count) item\(needed.count == 1 ? "" : "s") needed")
                        .scaledFont(13).foregroundStyle(session.themeTextColor.opacity(0.7))
                    Spacer()
                }.padding(.horizontal, 24).padding(.vertical, 12)
                HStack(spacing: 10) {
                    TextField("Add item…", text: $newItem)
                        .textFieldStyle(.plain)
                    .foregroundStyle(session.isDarkMode ? Color.stockedWhite : Color.stockedCharcoal).scaledFont(15).foregroundStyle(session.themeTextColor).onSubmit { addItem() }
                    Button { addItem() } label: {
                        Image(systemName: "plus.circle.fill").scaledFont(24)
                            .foregroundStyle(newItem.isEmpty ? Color.stockedCharcoal.opacity(0.7) : Color.stockedAccentInk)
                    }.disabled(newItem.isEmpty)
                }
                .padding(12).stockedPastelCard(radius: StockedUI.cornerRadiusMd)
                .padding(.horizontal, 20).padding(.bottom, 12)
                ScrollView(showsIndicators: false) {
                    VStack(spacing: 0) {
                        if needed.isEmpty {
                            VStack(spacing: 10) {
                                Image(systemName: "checkmark.circle.fill").scaledFont(36).foregroundStyle(Color.stockedAccentInk)
                                Text("All items in stock!").scaledFont(15, design: .serif).foregroundStyle(session.themeTextColor.opacity(0.7))
                            }.frame(maxWidth: .infinity).padding(.vertical, 24)
                        } else { ForEach(needed) { groceryRow($0) } }
                        if !done.isEmpty {
                            Text("Done (\(done.count))").scaledFont(11, weight: .bold)
                                .foregroundStyle(session.themeTextColor.opacity(0.7))
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.horizontal, 24).padding(.top, 14).padding(.bottom, 4)
                            ForEach(done) { groceryRow($0) }
                        }
                    }
                }
            }
        }.presentationDetents([.medium, .large])
    }
    private func addItem() {
        let n = newItem.trimmingCharacters(in: .whitespaces); guard !n.isEmpty else { return }
        store.addGroceryItem(name: n); newItem = ""
    }
    private func groceryRow(_ item: LocalGroceryItem) -> some View {
        HStack(spacing: 12) {
            Button { store.toggleGrocery(id: item.id) } label: {
                Image(systemName: item.isChecked ? "checkmark.circle.fill" : "circle")
                    .scaledFont(22).foregroundStyle(item.isChecked ? Color.stockedAccentInk : Color.stockedCharcoal.opacity(0.7))
            }.buttonStyle(.plain)
            .stockedIconButton(item.isChecked ? "Uncheck \(item.name)" : "Check off \(item.name)")
            Text(item.name).scaledFont(15).foregroundStyle(item.isChecked ? session.themeTextColor.opacity(0.7) : session.themeTextColor).strikethrough(item.isChecked)
            Spacer()
            Button { store.removeGrocery(id: item.id) } label: { Image(systemName: "xmark").accessibilityLabel("Remove from grocery list").scaledFont(14).foregroundStyle(session.themeSecondaryText) }.buttonStyle(.plain)
                .stockedIconButton("Remove \(item.name)")
        }
        .padding(.horizontal, 24).padding(.vertical, 10).contentShape(Rectangle())
    }
}
