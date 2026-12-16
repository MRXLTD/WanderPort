import SwiftUI
import MapKit

/// MKMapView wrapper: long-press drops a target (Teleport) or adds a waypoint (Route).
struct MapView: UIViewRepresentable {
    @ObservedObject var state: AppState

    func makeCoordinator() -> Coordinator { Coordinator(state: state) }

    func makeUIView(context: Context) -> MKMapView {
        let map = MKMapView()
        map.delegate = context.coordinator
        map.showsCompass = true
        map.pointOfInterestFilter = .excludingAll
        // Keep MapKit's compass/legal label clear of the top bar and bottom panel.
        map.layoutMargins = UIEdgeInsets(top: 56, left: 8, bottom: 8, right: 8)
        let lp = UILongPressGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.longPress(_:)))
        lp.minimumPressDuration = 0.4
        map.addGestureRecognizer(lp)
        context.coordinator.map = map
        return map
    }

    func updateUIView(_ map: MKMapView, context: Context) {
        context.coordinator.sync(map)
    }

    final class Coordinator: NSObject, MKMapViewDelegate {
        let state: AppState
        weak var map: MKMapView?
        private var lastFocus: CLLocationCoordinate2D?
        private var lastPathCount = -1
        private var lastWaypointCount = -1

        init(state: AppState) { self.state = state }

        @MainActor @objc func longPress(_ g: UILongPressGestureRecognizer) {
            guard g.state == .began, let map else { return }
            let c = map.convert(g.location(in: map), toCoordinateFrom: map)
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            state.mapLongPress(c)
        }

        @MainActor func sync(_ map: MKMapView) {
            // Annotations: rebuild (cheap at these counts).
            map.removeAnnotations(map.annotations)
            var anns: [MKAnnotation] = []
            if state.mode == .teleport, let t = state.target {
                anns.append(Pin(coordinate: t, kind: .target))
            }
            if state.mode == .route {
                // Large GPX tracks: only mark start/end.
                let wps = state.waypoints
                if wps.count <= 40 {
                    for (i, w) in wps.enumerated() { anns.append(Pin(coordinate: w, kind: .waypoint(i + 1))) }
                } else if let f = wps.first, let l = wps.last {
                    anns.append(Pin(coordinate: f, kind: .waypoint(1)))
                    anns.append(Pin(coordinate: l, kind: .waypoint(wps.count)))
                }
            }
            if let s = state.simulated { anns.append(Pin(coordinate: s, kind: .current)) }
            map.addAnnotations(anns)

            // Overlay only when the route changed.
            let line = state.path.count >= 2 ? state.path : state.waypoints
            if line.count != lastPathCount || state.waypoints.count != lastWaypointCount {
                map.removeOverlays(map.overlays)
                if line.count >= 2 {
                    map.addOverlay(MKPolyline(coordinates: line, count: line.count))
                }
                lastPathCount = line.count
                lastWaypointCount = state.waypoints.count
            }

            if let f = state.focus, f.latitude != lastFocus?.latitude || f.longitude != lastFocus?.longitude {
                lastFocus = f
                map.setRegion(MKCoordinateRegion(center: f, latitudinalMeters: 1500, longitudinalMeters: 1500), animated: true)
            }
        }

        func mapView(_ mapView: MKMapView, rendererFor overlay: MKOverlay) -> MKOverlayRenderer {
            let r = MKPolylineRenderer(overlay: overlay)
            r.strokeColor = UIColor.wpBlue
            r.lineWidth = 5
            return r
        }

        func mapView(_ mapView: MKMapView, viewFor annotation: MKAnnotation) -> MKAnnotationView? {
            guard let pin = annotation as? Pin else { return nil }
            let v = MKMarkerAnnotationView(annotation: pin, reuseIdentifier: nil)
            v.displayPriority = .required
            switch pin.kind {
            case .target:
                v.markerTintColor = .wpIndigo
                v.glyphImage = UIImage(systemName: "mappin")
            case .current:
                v.markerTintColor = .wpBlue
                v.glyphImage = UIImage(systemName: "location.fill")
            case .waypoint(let n):
                v.markerTintColor = .wpIndigo
                v.glyphText = "\(n)"
            }
            return v
        }
    }
}

final class Pin: NSObject, MKAnnotation {
    enum Kind { case target, current, waypoint(Int) }
    let coordinate: CLLocationCoordinate2D
    let kind: Kind
    init(coordinate: CLLocationCoordinate2D, kind: Kind) { self.coordinate = coordinate; self.kind = kind }
}
