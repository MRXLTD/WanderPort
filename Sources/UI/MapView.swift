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
        map.showsCompass = false   // WanderPort's own compass button replaces it
        map.showsUserLocation = true
        map.pointOfInterestFilter = .excludingAll
        // Keep MapKit's compass/legal label clear of the top bar and bottom panel.
        map.layoutMargins = UIEdgeInsets(top: 112, left: 8, bottom: 300, right: 8)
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
        private var lastInsets = UIEdgeInsets.zero
        private var lastHeadingUp = false
        /// The point the map was last centred on (until the user moves the map by hand).
        private var focus: CLLocationCoordinate2D?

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

            // Overlays changed size (mode switch, route started…): keep the focused point in view.
            let insets = state.mapInsets
            if insets != lastInsets {
                let first = lastInsets == .zero
                lastInsets = insets
                map.layoutMargins = UIEdgeInsets(top: insets.top + 4, left: 8, bottom: insets.bottom + 4, right: 8)
                if !first, let f = focus, !state.following { recenter(on: f, in: map, animated: true) }
            }

            // Camera.
            if let cmd = state.camera, cmd.id != lastCameraID {
                lastCameraID = cmd.id
                apply(cmd, to: map)
            }

            // Compass button (not while the navigation camera follows a route; it sets its own heading).
            if !(state.isPlaying && state.following) {
                let want = state.headingUp ? state.compassHeading : 0
                var diff = abs(map.camera.heading - want).truncatingRemainder(dividingBy: 360)
                if diff > 180 { diff = 360 - diff }
                if state.headingUp != lastHeadingUp || diff > 2 {
                    let switched = state.headingUp != lastHeadingUp
                    lastHeadingUp = state.headingUp
                    let cam = map.camera.copy() as! MKMapCamera
                    cam.heading = want
                    UIView.animate(withDuration: switched ? 0.4 : 0.2, delay: 0,
                                   options: [.curveEaseOut, .beginFromCurrentState, .allowUserInteraction]) {
                        map.camera = cam
                    }
                }
            }
        }

        /// Centre of the part of the map not covered by the top buttons and the bottom panel.
        private func visibleCenter(in map: MKMapView) -> CGPoint {
            let i = lastInsets
            let h = map.bounds.height
            return CGPoint(x: map.bounds.midX, y: (i.top + (h - i.bottom)) / 2)
        }

        @MainActor private func apply(_ cmd: CameraCommand, to map: MKMapView) {
            let i = lastInsets
            if !cmd.fit.isEmpty {
                focus = nil
                let rect = MKPolyline(coordinates: cmd.fit, count: cmd.fit.count).boundingMapRect
                map.setVisibleMapRect(rect, edgePadding: UIEdgeInsets(top: i.top + 16, left: 40, bottom: i.bottom + 24, right: 40),
                                      animated: true)
                return
            }
            guard let c = cmd.center else { return }

            if cmd.pitch == 0 && cmd.heading == nil {
                // A plain "show this place": square of `distance` metres, centred in the visible area.
                focus = c
                let region = MKCoordinateRegion(center: c, latitudinalMeters: cmd.distance, longitudinalMeters: cmd.distance)
                let tl = MKMapPoint(CLLocationCoordinate2D(latitude: c.latitude + region.span.latitudeDelta / 2,
                                                           longitude: c.longitude - region.span.longitudeDelta / 2))
                let br = MKMapPoint(CLLocationCoordinate2D(latitude: c.latitude - region.span.latitudeDelta / 2,
                                                           longitude: c.longitude + region.span.longitudeDelta / 2))
                let rect = MKMapRect(x: tl.x, y: tl.y, width: br.x - tl.x, height: br.y - tl.y)
                map.setVisibleMapRect(rect, edgePadding: UIEdgeInsets(top: i.top, left: 0, bottom: i.bottom, right: 0),
                                      animated: cmd.duration > 0)
                return
            }

            // Navigation camera (tilted, heading-up): put the car in the visible centre by moving the
            // camera centre along the heading by the screen offset, measured at the current zoom.
            focus = nil
            let heading = cmd.heading ?? map.camera.heading
            let mid = CGPoint(x: map.bounds.midX, y: map.bounds.midY)
            let dy = visibleCenter(in: map).y - mid.y           // negative: visible centre is above screen centre
            let a = map.convert(mid, toCoordinateFrom: map)
            let b = map.convert(CGPoint(x: mid.x, y: mid.y + 40), toCoordinateFrom: map)
            let metresPerPoint = RouteMath.distance(a, b) / 40
            let shift = dy * (metresPerPoint.isFinite ? metresPerPoint : 0)
            let center = Self.move(c, bearing: heading, metres: shift)
            let cam = MKMapCamera(lookingAtCenter: center, fromDistance: cmd.distance, pitch: cmd.pitch, heading: heading)
            if cmd.duration <= 0 {
                map.setCamera(cam, animated: false)
            } else {
                UIView.animate(withDuration: cmd.duration, delay: 0,
                               options: [.curveLinear, .beginFromCurrentState, .allowUserInteraction]) {
                    map.camera = cam
                }
            }
        }

        /// Moves the map (same zoom) so `c` sits in the visible centre.
        @MainActor private func recenter(on c: CLLocationCoordinate2D, in map: MKMapView, animated: Bool) {
            let p = map.convert(c, toPointTo: map)
            let target = visibleCenter(in: map)
            let mid = CGPoint(x: map.bounds.midX, y: map.bounds.midY)
            let newCenter = map.convert(CGPoint(x: mid.x + (p.x - target.x), y: mid.y + (p.y - target.y)), toCoordinateFrom: map)
            guard CLLocationCoordinate2DIsValid(newCenter) else { return }
            let cam = map.camera.copy() as! MKMapCamera
            cam.centerCoordinate = newCenter
            if animated {
                UIView.animate(withDuration: 0.35, delay: 0, options: [.curveEaseInOut, .beginFromCurrentState, .allowUserInteraction]) {
                    map.camera = cam
                }
            } else {
                map.camera = cam
            }
        }

        static func move(_ c: CLLocationCoordinate2D, bearing: Double, metres: Double) -> CLLocationCoordinate2D {
            let b = bearing * .pi / 180
            return CLLocationCoordinate2D(latitude: c.latitude + metres * cos(b) / 111_320,
                                          longitude: c.longitude + metres * sin(b) / (111_320 * cos(c.latitude * .pi / 180)))
        }

        /// A pan/pinch/rotate by the user stops "follow" mode, like in navigation apps.
        func mapView(_ mapView: MKMapView, regionWillChangeAnimated animated: Bool) {
            let touching = mapView.subviews.first?.gestureRecognizers?.contains {
                $0.state == .began || $0.state == .changed
            } ?? false
            if touching {
                focus = nil
                Task { @MainActor in state.userMovedMap() }
            }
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
