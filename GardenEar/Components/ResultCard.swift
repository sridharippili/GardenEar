import SwiftUI

struct ResultCard: View {
    @Binding var detectedSpecies: [DetectedSpecies]
    let onToggle: (UUID) -> Void

    @Environment(\.colorScheme) private var colorScheme

    private var surfaceColor: Color {
        colorScheme == .dark ? Theme.surfaceDark : Theme.surface
    }

    private var confidentCount: Int {
        detectedSpecies.filter { $0.tier == .confident }.count
    }

    private var headline: String {
        switch confidentCount {
        case 0:  return "No confident match"
        case 1:  return "1 species identified"
        default: return "\(confidentCount) species identified"
        }
    }

    /// Section headers only when there's more than the plain confident list.
    private var showsSections: Bool {
        detectedSpecies.contains { $0.tier != .confident }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {

            // Header
            VStack(alignment: .leading, spacing: 4) {
                Text(headline)
                    .font(Theme.headingFont)
                    .foregroundColor(.primary)
                Text("Tap a species to select or deselect it")
                    .font(Theme.captionFont)
                    .foregroundColor(.secondary)
            }

            Divider()
                .background(Theme.accent.opacity(0.3))

            // Scrollable species list (capped at 320 pt), grouped by tier
            ScrollView(showsIndicators: false) {
                VStack(alignment: .leading, spacing: 4) {
                    tierSection(.confident, title: "Confident", note: nil, icon: "checkmark.seal.fill", color: Theme.primary)
                    tierSection(.possible, title: "Possible",
                                note: "Weaker or unconfirmed matches. Tick any you recognise.",
                                icon: "questionmark.circle", color: .secondary)
                    tierSection(.notExpected, title: "Not expected here",
                                note: "Unusual for your location this time of year. Saved ones are marked for review.",
                                icon: "mappin.and.ellipse", color: .orange)
                }
            }
            .frame(maxHeight: 360)
        }
        .padding(16)
        .background(surfaceColor)
        .cornerRadius(20)
        .shadow(color: .black.opacity(0.07), radius: 16, x: 0, y: 4)
    }

    @ViewBuilder
    private func tierSection(_ tier: DetectionTier, title: String, note: String?,
                             icon: String, color: Color) -> some View {
        let items = detectedSpecies.filter { $0.tier == tier }
        if !items.isEmpty {
            if showsSections {
                VStack(alignment: .leading, spacing: 2) {
                    Label(title, systemImage: icon)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundColor(color)
                    if let note {
                        Text(note)
                            .font(.system(size: 12))
                            .foregroundColor(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(.top, tier == .confident ? 0 : 10)
                .padding(.horizontal, 4)
            }
            ForEach(items) { detection in
                SpeciesRow(detection: detection) {
                    onToggle(detection.id)
                }
            }
        }
    }
}
