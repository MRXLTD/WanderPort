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
        map.showsUserLocation = !Demo.active   // screenshots draw their own dot (see Pin.Kind.demoDot)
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
        /// The point the map was last centred on, and how many metres it showed across
        /// (until the user moves the map by hand).
        private var focus: CLLocationCoordinate2D?
        private var focusSpan: Double = 0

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
            if Demo.active, let d = state.deviceLocation { anns.append(Pin(coordinate: d, kind: .demoDot)) }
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
                if !first, let f = focus, !state.following { show(f, span: focusSpan, in: map, duration: 0.35) }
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
                // "Show this place": `distance` metres across the visible area, centred in it.
                show(c, span: cmd.distance, in: map, duration: cmd.duration)
                return
            }

            // Navigation camera (tilted, heading-up): put the car in the visible centre by moving the
            // camera centre along the heading by the screen offset.
            focus = nil
            let heading = cmd.heading ?? map.camera.heading
            let dy = visibleCenter(in: map).y - map.bounds.midY   // negative: visible centre is above screen centre
            let shift = dy * metresPerPoint(atDistance: cmd.distance, in: map)
            let center = Self.move(c, bearing: heading, metres: shift)
            let cam = MKMapCamera(lookingAtCenter: center, fromDistance: cmd.distance, pitch: cmd.pitch, heading: heading)
            animate(cam, on: map, duration: cmd.duration, linear: true)
        }

        /// Metres per screen point at the centre of the map for a camera `distance` metres away.
        /// Measured from the map as it is now (the ratio doesn't depend on zoom or tilt).
        private func metresPerPoint(atDistance distance: Double, in map: MKMapView) -> Double {
            let mid = CGPoint(x: map.bounds.midX, y: map.bounds.midY)
            let a = map.convert(CGPoint(x: mid.x - 50, y: mid.y), toCoordinateFrom: map)
            let b = map.convert(CGPoint(x: mid.x + 50, y: mid.y), toCoordinateFrom: map)
            let now = RouteMath.distance(a, b) / 100
            let ratio = now / max(map.camera.centerCoordinateDistance, 1)
            if ratio.isFinite && ratio > 0 { return distance * ratio }
            return distance / 470   // typical iPhone value, if the map isn't laid out yet
        }

        /// Shows `c` straight down from above, `span` metres across the visible part of the map
        /// (its shorter side), centred between the top buttons and the bottom panel.
        @MainActor private func show(_ c: CLLocationCoordinate2D, span: Double, in map: MKMapView, duration: Double) {
            focus = c
            focusSpan = span
            let visibleHeight = max(map.bounds.height - lastInsets.top - lastInsets.bottom, 120)
            let across = min(visibleHeight, map.bounds.width)
            let wantMPP = span / max(across, 1)
            let distance = wantMPP / max(metresPerPoint(atDistance: 1, in: map), 1e-9)
            let heading = map.camera.heading
            let dy = visibleCenter(in: map).y - map.bounds.midY
            let center = Self.move(c, bearing: heading, metres: dy * wantMPP)
            let cam = MKMapCamera(lookingAtCenter: center, fromDistance: distance, pitch: 0, heading: heading)
            animate(cam, on: map, duration: duration, linear: false)
        }

        @MainActor private func animate(_ cam: MKMapCamera, on map: MKMapView, duration: Double, linear: Bool) {
            if duration <= 0 {
                map.setCamera(cam, animated: false)
            } else {
                UIView.animate(withDuration: duration, delay: 0,
                               options: [linear ? .curveLinear : .curveEaseInOut, .beginFromCurrentState, .allowUserInteraction]) {
                    map.camera = cam
                }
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
            if case .demoDot = pin.kind {
                // Looks like MapKit's own location dot, for screenshots in the Simulator.
                let v = MKAnnotationView(annotation: pin, reuseIdentifier: nil)
                v.image = UIGraphicsImageRenderer(size: CGSize(width: 30, height: 30)).image { ctx in
                    let g = ctx.cgContext
                    g.setFillColor(UIColor.systemBlue.withAlphaComponent(0.16).cgColor)
                    g.fillEllipse(in: CGRect(x: 0, y: 0, width: 30, height: 30))
                    g.setShadow(offset: CGSize(width: 0, height: 1), blur: 3, color: UIColor.black.withAlphaComponent(0.3).cgColor)
                    g.setFillColor(UIColor.white.cgColor)
                    g.fillEllipse(in: CGRect(x: 6, y: 6, width: 18, height: 18))
                    g.setShadow(offset: .zero, blur: 0, color: nil)
                    g.setFillColor(UIColor.systemBlue.cgColor)
                    g.fillEllipse(in: CGRect(x: 9, y: 9, width: 12, height: 12))
                }
                v.displayPriority = .required
                return v
            }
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
            case .real, .demoDot:
                break
            }
            return v
        }
    }
}

final class Pin: NSObject, MKAnnotation {
    enum Kind: CustomStringConvertible {
        case target, start, via(Int), destination, real, demoDot
        var description: String {
            switch self {
            case .demoDot: return "me"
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
