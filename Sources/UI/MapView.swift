import SwiftUI
import MapKit

/// MKMapView wrapper. The blue dot is what iOS reports for this phone (the simulated location
/// while a simulation runs). Long-press drops a pin (Teleport) or sets the destination (Route).
struct MapView: UIViewRepresentable {
    @ObservedObject var state: AppState

    func makeCoordinator() -> Coordinator { Coordinator(state: state) }

    func makeUIView(context: Context) -> MKMapView {
        let map = MKMapView()
        map.delegate = context.coordinator
        map.showsCompass = true
        map.showsUserLocation = true
        map.pointOfInterestFilter = .excludingAll
        // Keep MapKit's compass/legal label clear of the top bar and bottom panel.
        map.layoutMargins = UIEdgeInsets(top: 92, left: 8, bottom: 8, right: 8)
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
        private var lastCameraID: UUID?
        private var lastLine: [CLLocationCoordinate2D] = []
        private var lastAnnotationKey = ""

        init(state: AppState) { self.state = state }

        @MainActor @objc func longPress(_ g: UILongPressGestureRecognizer) {
            guard g.state == .began, let map else { return }
            let c = map.convert(g.location(in: map), toCoordinateFrom: map)
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            state.mapLongPress(c)
        }

        @MainActor func sync(_ map: MKMapView) {
            // Annotations: rebuild only when something changed.
            var anns: [Pin] = []
            if state.mode == .teleport, let t = state.target {
                anns.append(Pin(coordinate: t, kind: .target))
            }
            if state.mode == .route {
                if let f = state.routeFrom { anns.append(Pin(coordinate: f.coordinate, kind: .start)) }
                for (i, v) in state.routeVia.enumerated() { anns.append(Pin(coordinate: v.coordinate, kind: .via(i + 1))) }
                if let t = state.routeTo { anns.append(Pin(coordinate: t.coordinate, kind: .destination)) }
            }
            if state.simulated != nil, let r = state.realLocation {
                anns.append(Pin(coordinate: r, kind: .real))
            }
            let key = anns.map { "\($0.kind)\($0.coordinate.latitude),\($0.coordinate.longitude)" }.joined(separator: "|")
            if key != lastAnnotationKey {
                lastAnnotationKey = key
                map.removeAnnotations(map.annotations.filter { $0 is Pin })
                map.addAnnotations(anns)
            }

            // Route line.
            let line = state.mode == .route ? (state.path.count >= 2 ? state.path : state.routePoints) : []
            if !line.elementsEqual(lastLine, by: { $0.latitude == $1.latitude && $0.longitude == $1.longitude }) {
                lastLine = line
                map.removeOverlays(map.overlays)
                if line.count >= 2 { map.addOverlay(MKPolyline(coordinates: line, count: line.count)) }
            }

            // Camera.
            if let cmd = state.camera, cmd.id != lastCameraID {
                lastCameraID = cmd.id
                apply(cmd, to: map)
            }
        }

        @MainActor private func apply(_ cmd: CameraCommand, to map: MKMapView) {
            if !cmd.fit.isEmpty {
                let rect = MKPolyline(coordinates: cmd.fit, count: cmd.fit.count).boundingMapRect
                map.setVisibleMapRect(rect, edgePadding: UIEdgeInsets(top: 110, left: 40, bottom: 40, right: 40), animated: true)
                return
            }
            guard let c = cmd.center else { return }
            let cam = MKMapCamera(lookingAtCenter: c, fromDistance: cmd.distance,
                                  pitch: cmd.pitch, heading: cmd.heading ?? (cmd.pitch > 0 ? map.camera.heading : 0))
            if cmd.duration <= 0 {
                map.setCamera(cam, animated: false)
            } else {
                UIView.animate(withDuration: cmd.duration, delay: 0,
                               options: [.curveLinear, .beginFromCurrentState, .allowUserInteraction]) {
                    map.camera = cam
                }
            }
        }

        /// A pan/pinch/rotate by the user stops "follow" mode, like in navigation apps.
        func mapView(_ mapView: MKMapView, regionWillChangeAnimated animated: Bool) {
            let touching = mapView.subviews.first?.gestureRecognizers?.contains {
                $0.state == .began || $0.state == .changed
            } ?? false
            if touching { Task { @MainActor in state.userMovedMap() } }
        }

        func mapView(_ mapView: MKMapView, rendererFor overlay: MKOverlay) -> MKOverlayRenderer {
            let r = MKPolylineRenderer(overlay: overlay)
            r.strokeColor = UIColor.wpBlue
            r.lineWidth = 6
            return r
        }

        func mapView(_ mapView: MKMapView, viewFor annotation: MKAnnotation) -> MKAnnotationView? {
            guard let pin = annotation as? Pin else { return nil } // the blue dot keeps MapKit's style
            if case .real = pin.kind {
                let v = MKMarkerAnnotationView(annotation: pin, reuseIdentifier: nil)
                v.markerTintColor = .systemGray
                v.glyphImage = UIImage(systemName: "person.fill")
                v.displayPriority = .defaultLow
                return v
            }
            let v = MKMarkerAnnotationView(annotation: pin, reuseIdentifier: nil)
            v.displayPriority = .required
            switch pin.kind {
            case .target:
                v.markerTintColor = .wpIndigo
                v.glyphImage = UIImage(systemName: "mappin")
            case .start:
                v.markerTintColor = .wpBlue
                v.glyphImage = UIImage(systemName: "circle.fill")
            case .via(let n):
                v.markerTintColor = .wpIndigo
                v.glyphText = "\(n)"
            case .destination:
                v.markerTintColor = .wpIndigo
                v.glyphImage = UIImage(systemName: "flag.checkered")
            case .real:
                break
            }
            return v
        }
    }
}

final class Pin: NSObject, MKAnnotation {
    enum Kind: CustomStringConvertible {
        case target, start, via(Int), destination, real
        var description: String {
            switch self {
            case .target: return "t"
            case .start: return "s"
            case .via(let n): return "v\(n)"
            case .destination: return "d"
            case .real: return "r"
            }
        }
    }
    let coordinate: CLLocationCoordinate2D
    let kind: Kind
    var title: String? { if case .real = kind { return "Real location" }; return nil }
    init(coordinate: CLLocationCoordinate2D, kind: Kind) { self.coordinate = coordinate; self.kind = kind }
}
