// StepCaptionView.swift — renders StepIngredientCaptions under a cooking step.
import SwiftUI

/// Small caption line(s) under a step; renders nothing when there is no unambiguous match.
struct StepCaptionView: View {
    let captions: [String]
    var tint: Color
    var body: some View {
        if !captions.isEmpty {
            Label(captions.joined(separator: "  ·  "), systemImage: "scalemass")
                .scaledFont(12, weight: .semibold)
                .foregroundStyle(tint)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 24)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityLabel("Amounts for this step: \(captions.joined(separator: ", "))")
        }
    }
}
