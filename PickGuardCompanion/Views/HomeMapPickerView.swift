import SwiftUI
import MapKit

struct HomeMapPickerView: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject var bleManager: BLEManager
    @EnvironmentObject var locationManager: LocationManager

    @State private var cameraPosition: MapCameraPosition = .automatic
    @State private var selectedCoordinate: CLLocationCoordinate2D?
    @State private var searchText = ""
    @State private var searchResults: [MKMapItem] = []

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                searchBar
                if !searchResults.isEmpty {
                    searchResultsList
                }
                mapSection
                bottomActionPanel
            }
            .navigationTitle("Select Home on Map")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
            .onAppear { centerInitialCamera() }
        }
    }

    private var searchBar: some View {
        HStack {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)
            TextField("Search home address or landmark...", text: $searchText)
                .textInputAutocapitalization(.words)
                .submitLabel(.search)
                .onSubmit { performSearch() }
            if !searchText.isEmpty {
                Button {
                    searchText = ""
                    searchResults = []
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                }
            }
        }
        .padding(10)
        .background(.secondary.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
        .padding(.horizontal)
        .padding(.vertical, 8)
    }

    private var searchResultsList: some View {
        List(searchResults, id: \.self) { item in
            Button {
                let coord = item.placemark.coordinate
                selectedCoordinate = coord
                cameraPosition = .region(
                    MKCoordinateRegion(
                        center: coord,
                        span: MKCoordinateSpan(latitudeDelta: 0.004, longitudeDelta: 0.004)
                    )
                )
                searchResults = []
                searchText = item.name ?? ""
            } label: {
                VStack(alignment: .leading, spacing: 2) {
                    Text(item.name ?? "Selected Location")
                        .font(.subheadline.bold())
                        .foregroundStyle(.primary)
                    if let title = item.placemark.title {
                        Text(title)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
            }
        }
        .listStyle(.plain)
        .frame(maxHeight: 180)
    }

    private var mapSection: some View {
        MapReader { proxy in
            Map(position: $cameraPosition) {
                UserAnnotation()
                if let coord = selectedCoordinate {
                    Marker("Home", systemImage: "house.fill", coordinate: coord)
                        .tint(.blue)
                    MapCircle(center: coord, radius: 50)
                        .foregroundStyle(.blue.opacity(0.15))
                        .stroke(.blue, lineWidth: 2)
                }
            }
            .onTapGesture { screenPoint in
                if let coord = proxy.convert(screenPoint, from: .local) {
                    selectedCoordinate = coord
                }
            }
        }
        .overlay(alignment: .top) {
            Text("Tap anywhere on the map or search above to place Home")
                .font(.caption)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(.ultraThinMaterial, in: Capsule())
                .padding(.top, 10)
        }
    }

    private var bottomActionPanel: some View {
        VStack(spacing: 10) {
            if let coord = selectedCoordinate {
                let pinText = String(format: "Pinned: %.5f, %.5f", coord.latitude, coord.longitude)
                Text(pinText)
                    .font(.caption)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            } else {
                Text("No Home pinned (Manual button/app mode)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            HStack(spacing: 10) {
                Button {
                    if let loc = locationManager.lastLocation {
                        selectedCoordinate = loc.coordinate
                        cameraPosition = .region(
                            MKCoordinateRegion(
                                center: loc.coordinate,
                                span: MKCoordinateSpan(latitudeDelta: 0.004, longitudeDelta: 0.004)
                            )
                        )
                    }
                } label: {
                    Label("Current GPS", systemImage: "location.fill")
                        .font(.subheadline.bold())
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 10)
                }
                .buttonStyle(.bordered)
                .disabled(locationManager.lastLocation == nil)

                Button {
                    if let coord = selectedCoordinate {
                        bleManager.setHomeLocation(coord)
                        dismiss()
                    }
                } label: {
                    Label("Save Home", systemImage: "checkmark.circle.fill")
                        .font(.subheadline.bold())
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 10)
                }
                .buttonStyle(.borderedProminent)
                .disabled(selectedCoordinate == nil)
            }

            if bleManager.savedHomeCoordinate != nil {
                Button(role: .destructive) {
                    bleManager.clearHomeLocation()
                    selectedCoordinate = nil
                    dismiss()
                } label: {
                    Text("Clear Home (Switch to Manual Mode)")
                        .font(.footnote.bold())
                }
                .padding(.top, 2)
            }
        }
        .padding()
        .background(.background)
    }

    private func centerInitialCamera() {
        if let existing = bleManager.savedHomeCoordinate {
            selectedCoordinate = existing
            cameraPosition = .region(
                MKCoordinateRegion(
                    center: existing,
                    span: MKCoordinateSpan(latitudeDelta: 0.004, longitudeDelta: 0.004)
                )
            )
        } else if let current = locationManager.lastLocation {
            cameraPosition = .region(
                MKCoordinateRegion(
                    center: current.coordinate,
                    span: MKCoordinateSpan(latitudeDelta: 0.006, longitudeDelta: 0.006)
                )
            )
        }
    }

    private func performSearch() {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return }

        let request = MKLocalSearch.Request()
        request.naturalLanguageQuery = query
        if let loc = locationManager.lastLocation {
            request.region = MKCoordinateRegion(
                center: loc.coordinate,
                span: MKCoordinateSpan(latitudeDelta: 0.1, longitudeDelta: 0.1)
            )
        }

        MKLocalSearch(request: request).start { response, _ in
            Task { @MainActor in
                self.searchResults = response?.mapItems ?? []
            }
        }
    }
}