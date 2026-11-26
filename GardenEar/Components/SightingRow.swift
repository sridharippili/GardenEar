import SwiftUI

struct SightingRow: View {
    let sighting: Sighting

    private var timeString: String {
        let f = DateFormatter()
        f.dateFormat = "h:mm a"
        return f.string(from: sighting.recordedAt)
    }

    var body: some View {
        HStack(spacing: 12) {
            // Species + call type
            VStack(alignment: .leading, spacing: 3) {
                Text(sighting.speciesName)
                    .font(.body.weight(.semibold))
                    .foregroundColor(.primary)
                Text(sighting.callType)
                    .font(.caption)
                    .foregroundColor(.secondary)
                if sighting.isUnusualForLocation {
                    UnusualBadge()
                }
            }
            .layoutPriority(1)

            Spacer()

            // Life stage badge
            LifeStageBadge(lifeStage: sighting.lifeStage)

            // Time
            Text(timeString)
                .font(.caption)
                .foregroundColor(.secondary)
        }
        .contentShape(Rectangle())  // full-width tap area
        .padding(.vertical, 4)
    }
}

/// Marks a sighting saved despite the location model not expecting it there.
struct UnusualBadge: View {
    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: "mappin.and.ellipse")
            Text("Unusual here").lineLimit(1)
        }
            .font(.system(size: 11, weight: .semibold))
            .foregroundColor(.orange)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(Color.orange.opacity(0.12))
            .clipShape(Capsule())
            .fixedSize()
    }
}
