import SwiftUI
import MapKit

struct MapView: View {
    @StateObject private var viewModel = MapViewModel()
    @ObservedObject private var location = LocationService.shared
    /// Neutral world view until we know where the user is (no hard-coded city).
    @State private var region = MKCoordinateRegion(
        center: CLLocationCoordinate2D(latitude: 20, longitude: 0),
        span: MKCoordinateSpan(latitudeDelta: 120, longitudeDelta: 120)
    )
    @State private var selectedSighting: Sighting? = nil
    @State private var didInitialCenter = false
    @State private var isLocating = false
    @State private var showLocationSettingsAlert = false

    /// Zoom used when centring on the user: roughly a neighbourhood.
    private let userSpan = MKCoordinateSpan(latitudeDelta: 0.05, longitudeDelta: 0.05)

    // Span clamps so zoom controls never go out of bounds
    private let minSpan = 0.001
    private let maxSpan = 150.0

    var body: some View {
        ZStack(alignment: .bottom) {

            // ── Map ──────────────────────────────────────────────────────
            Map(
                coordinateRegion: $region,
                showsUserLocation: true,
                annotationItems: viewModel.displayPins
            ) { pin in
                MapAnnotation(coordinate: pin.coordinate) {
                    switch pin {
                    case .single(let sighting):
                        // Existing pin + tap → show card
                        SightingMapPin(sighting: sighting)
                            .onTapGesture {
                                withAnimation(.spring()) {
                                    selectedSighting = sighting
                                }
                            }

                    case .cluster(_, _, let count):
                        // Cluster bubble → tap to zoom in
                        MapClusterPin(count: count)
                            .onTapGesture {
                                withAnimation(.easeInOut(duration: 0.4)) {
                                    region.span = MKCoordinateSpan(
                                        latitudeDelta:  max(region.span.latitudeDelta  / 4, minSpan),
                                        longitudeDelta: max(region.span.longitudeDelta / 4, minSpan)
                                    )
                                    region.center = pin.coordinate
                                }
                            }
                    }
                }
            }
            .ignoresSafeArea()

            // ── Initial loading overlay ───────────────────────────────────
            if viewModel.isLoading {
                ZStack {
                    Color.black.opacity(0.25).ignoresSafeArea()
                    ProgressView()
                        .progressViewStyle(.circular)
                        .tint(.white)
                        .scaleEffect(1.4)
                        .padding(20)
                        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
                }
                .transition(.opacity)
            }

            // ── Selected sighting card (slides up from bottom) ────────────
            if let sighting = selectedSighting {
                SightingMapCard(sighting: sighting) {
                    withAnimation { selectedSighting = nil }
                }
                .transition(.move(edge: .bottom).combined(with: .opacity))
                .padding(.horizontal, 16)
                .padding(.bottom, 32)
            }

            // ── Overlaid controls (stats chip + zoom buttons) ─────────────
            VStack(spacing: 0) {

                // Stats chip — top centre
                HStack {
                    Spacer()
                    Text(
                        "\(viewModel.sightingsWithLocation.count) " +
                        "pinned sighting\(viewModel.sightingsWithLocation.count == 1 ? "" : "s")"
                    )
                    .font(.system(size: 13, weight: .medium))
                    .foregroundColor(.primary)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(Color(UIColor.systemBackground))
                    .clipShape(Capsule())
                    .shadow(color: .black.opacity(0.08), radius: 8, y: 2)
                    Spacer()
                }
                .padding(.top, 60)

                Spacer()

                // Locate-me + zoom controls — bottom right, thumb reach.
                // Locate sits on top as its own button (Apple Maps convention),
                // separate from zoom because it does something different.
                HStack {
                    Spacer()
                    glassGroup {
                        VStack(spacing: 12) {
                            locateButton
                            zoomControls
                        }
                    }
                    .padding(.trailing, 16)
                    .padding(.bottom, 100) // clear tab bar (~83 pt) + breathing room
                }
            }
        }
        .onAppear {
            viewModel.load()
            guard !didInitialCenter else { return }
            didInitialCenter = true
            // Show sightings straight away, then move to the user once we have a fix.
            centerOnSightings()
            Task { await centerOnUser(showAlertIfDenied: false) }
        }
        .alert("Location access is off", isPresented: $showLocationSettingsAlert) {
            Button("Open Settings") {
                if let url = URL(string: UIApplication.openSettingsURLString) {
                    UIApplication.shared.open(url)
                }
            }
            Button("Not now", role: .cancel) {}
        } message: {
            Text("Allow GardenEar to use your location to centre the map on you and pin where each species was recorded.")
        }
        // Recompute visible/clustered pins when the zoom level changes
        .onChange(of: region.span.latitudeDelta) { _ in
            viewModel.updateRegion(region)
        }
        .animation(.easeInOut(duration: 0.2), value: viewModel.isLoading)
        .animation(.spring(),                  value: selectedSighting?.id)
    }

    // MARK: - Zoom helpers

    private func zoomIn() {
        withAnimation(.easeInOut(duration: 0.3)) {
            region.span = MKCoordinateSpan(
                latitudeDelta:  max(region.span.latitudeDelta  / 2, minSpan),
                longitudeDelta: max(region.span.longitudeDelta / 2, minSpan)
            )
        }
    }

    private func zoomOut() {
        withAnimation(.easeInOut(duration: 0.3)) {
            region.span = MKCoordinateSpan(
                latitudeDelta:  min(region.span.latitudeDelta  * 2, maxSpan),
                longitudeDelta: min(region.span.longitudeDelta * 2, maxSpan)
            )
        }
    }

    /// Lets neighbouring glass controls render together on iOS 26+.
    @ViewBuilder
    private func glassGroup<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        if #available(iOS 26, *) {
            GlassEffectContainer(spacing: 12) { content() }
        } else {
            content()
        }
    }

    // MARK: - Locate me

    /// Centres on the user's current position (fresh fix, so it follows them
    /// to a new area). Asks for permission the first time; if it was refused,
    /// offers a shortcut to Settings because iOS won't show the prompt again.
    private func centerOnUser(showAlertIfDenied: Bool) async {
        if location.isDenied {
            if showAlertIfDenied { showLocationSettingsAlert = true }
            return
        }
        isLocating = true
        defer { isLocating = false }
        guard let fix = await location.requestOneTimeLocation() else {
            if showAlertIfDenied && location.isDenied { showLocationSettingsAlert = true }
            return
        }
        withAnimation(.easeInOut(duration: 0.5)) {
            region = MKCoordinateRegion(center: fix.coordinate, span: userSpan)
        }
        viewModel.updateRegion(region)
    }

    private var isCenteredOnUser: Bool {
        guard let here = location.lastLocation?.coordinate else { return false }
        return abs(region.center.latitude - here.latitude) < region.span.latitudeDelta * 0.05
            && abs(region.center.longitude - here.longitude) < region.span.longitudeDelta * 0.05
    }

    private var locateButton: some View {
        Button {
            Task { await centerOnUser(showAlertIfDenied: true) }
        } label: {
            ZStack {
                if isLocating {
                    ProgressView().controlSize(.small)
                } else {
                    Image(systemName: location.isDenied
                          ? "location.slash"
                          : (isCenteredOnUser ? "location.fill" : "location"))
                        .font(.system(size: 18, weight: .medium))
                        .foregroundColor(location.isDenied ? .secondary : Theme.primary)
                }
            }
            .frame(width: 44, height: 44)
        }
        .disabled(isLocating)
        .mapControlBackground()
        .accessibilityLabel("Show my location")
    }

    // MARK: - Zoom controls widget

    private var zoomControls: some View {
        VStack(spacing: 0) {
            // + button
            Button(action: zoomIn) {
                Image(systemName: "plus")
                    .font(.system(size: 18, weight: .medium))
                    .foregroundColor(.primary)
                    .frame(width: 44, height: 44)
            }

            Divider()
                .frame(width: 44)

            // − button
            Button(action: zoomOut) {
                Image(systemName: "minus")
                    .font(.system(size: 18, weight: .medium))
                    .foregroundColor(.primary)
                    .frame(width: 44, height: 44)
            }
        }
        .mapControlBackground()
    }

    // MARK: - Centre on all sightings

    private func centerOnSightings() {
        guard !viewModel.sightingsWithLocation.isEmpty else { return }
        let lats = viewModel.sightingsWithLocation.compactMap { $0.latitude }
        let lons = viewModel.sightingsWithLocation.compactMap { $0.longitude }
        guard let maxLat = lats.max(), let minLat = lats.min(),
              let maxLon = lons.max(), let minLon = lons.min() else { return }
        let centerLat = (maxLat + minLat) / 2
        let centerLon = (maxLon + minLon) / 2
        let spanLat = max((maxLat - minLat) * 1.5, 0.1)
        let spanLon = max((maxLon - minLon) * 1.5, 0.1)
        withAnimation {
            region = MKCoordinateRegion(
                center: CLLocationCoordinate2D(latitude: centerLat, longitude: centerLon),
                span:   MKCoordinateSpan(latitudeDelta: spanLat, longitudeDelta: spanLon)
            )
        }
    }
}

// MARK: - Cluster pin view

private struct MapClusterPin: View {
    let count: Int

    var body: some View {
        ZStack {
            // Outer glow ring
            Circle()
                .strokeBorder(Theme.primary.opacity(0.25), lineWidth: 4)
                .frame(width: 52, height: 52)

            // Filled circle
            Circle()
                .fill(Theme.primary)
                .frame(width: 42, height: 42)
                .shadow(color: Theme.primary.opacity(0.4), radius: 6, y: 2)

            // Count label
            Text("\(count)")
                .font(.system(size: 14, weight: .bold, design: .rounded))
                .foregroundColor(.white)
        }
    }
}

// MARK: - Map control background

private extension View {
    /// Liquid Glass on iOS 26+ to match the system tab bar; frosted material
    /// with a soft shadow on older versions.
    @ViewBuilder
    func mapControlBackground() -> some View {
        if #available(iOS 26, *) {
            self.glassEffect(.regular.interactive(), in: .rect(cornerRadius: 12))
        } else {
            self
                .background(.regularMaterial)
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                .shadow(color: .black.opacity(0.15), radius: 8, x: 0, y: 2)
        }
    }
}
