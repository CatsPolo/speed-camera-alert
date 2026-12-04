import SwiftUI
import MapKit
import CoreLocation
import UserNotifications
import AppIntents

struct Camera: Decodable, Identifiable {
    var lat: Double
    var lon: Double
    var status: String
    var street: String?
    var limit_mph: Int?
    var id: String { "\(lat),\(lon)" }
    var coordinate: CLLocationCoordinate2D { .init(latitude: lat, longitude: lon) }
}

final class Tracker: NSObject, ObservableObject, CLLocationManagerDelegate {
    static let shared = Tracker()
    private let manager = CLLocationManager()
    @Published var active = false
    @Published var location: CLLocation?
    @Published var heading: Double? = nil
    @Published var warning = false
    @Published var status = "Stopped"
    @Published var cameras: [Camera] = []
    @AppStorage("distance") var distance = 500.0
    @AppStorage("sound") var sound = true
    @AppStorage("visual") var visual = true
    private var compass: Double?
    private var alerted = Set<String>()
    override init() {
        super.init()
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyBestForNavigation
        manager.distanceFilter = 3
        manager.headingFilter = 3
        manager.activityType = .automotiveNavigation
        manager.pausesLocationUpdatesAutomatically = false
        if let url = Bundle.main.url(forResource: "cameras", withExtension: "json"), let data = try? Data(contentsOf: url) {
            cameras = (try? JSONDecoder().decode([Camera].self, from: data)) ?? []
        }
    }
    func start() {
        active = true
        status = "Waiting for GPS"
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert,.sound]) { _,_ in }
        configure()
    }
    private func configure() {
        guard active else { return }
        switch manager.authorizationStatus {
        case .notDetermined: manager.requestWhenInUseAuthorization()
        case .authorizedWhenInUse, .authorizedAlways:
            manager.allowsBackgroundLocationUpdates = true
            manager.showsBackgroundLocationIndicator = true
            manager.startUpdatingLocation()
            if CLLocationManager.headingAvailable() { manager.startUpdatingHeading() }
        default: status = "Location permission required"; active = false
        }
    }
    func requestAlways() { manager.requestAlwaysAuthorization() }
    func stop() {
        active = false; warning = false; status = "Stopped"
        manager.stopUpdatingLocation(); manager.stopUpdatingHeading()
        alerted.removeAll()
    }
    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) { configure() }
    func locationManager(_ manager: CLLocationManager, didUpdateHeading h: CLHeading) {
        guard h.headingAccuracy >= 0, h.trueHeading >= 0 else { return }
        compass = h.trueHeading
        updateHeading()
    }
    private func updateHeading() {
        let target: Double? = location.flatMap { $0.speed >= 2 && $0.course >= 0 ? $0.course : compass } ?? compass
        guard let target else { return }
        if let old = heading { heading = old + ((target - old).truncatingRemainder(dividingBy: 360) + 540).truncatingRemainder(dividingBy: 360) - 180 } else { heading = target }
    }
    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) { status = error.localizedDescription }
    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard active, let loc = locations.last, loc.horizontalAccuracy >= 0, loc.horizontalAccuracy <= 100, abs(loc.timestamp.timeIntervalSinceNow) < 15 else { return }
        location = loc; status = "GPS connected"; updateHeading()
        let nearby = cameras.filter { c in
            c.status == "live" && loc.distance(from: CLLocation(latitude: c.lat, longitude: c.lon)) <= distance
        }
        alerted = alerted.intersection(Set(nearby.map(\.id)))
        let ahead = nearby.filter { c in
            guard loc.speed > 1 else { return false }
            guard loc.course >= 0 else { return true }
            let a = loc.coordinate.latitude * .pi / 180, b = c.lat * .pi / 180
            let d = (c.lon - loc.coordinate.longitude) * .pi / 180
            let bearing = atan2(sin(d)*cos(b), cos(a)*sin(b)-sin(a)*cos(b)*cos(d))*180 / .pi
            return abs((bearing-loc.course+540).truncatingRemainder(dividingBy: 360)-180) < 60
        }
        warning = !ahead.isEmpty
        for c in ahead where !alerted.contains(c.id) {
            alerted.insert(c.id)
            guard visual || sound else { continue }
            let n = UNMutableNotificationContent()
            n.title = "Speed camera ahead"; n.body = c.street ?? "Check your speed"
            if sound { n.sound = .default }
            UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: UUID().uuidString, content: n, trigger: nil))
        }
    }
}

struct StartMonitoring: AppIntent {
    static var title: LocalizedStringResource = "Start camera monitoring"
    static var openAppWhenRun = true
    @MainActor func perform() async throws -> some IntentResult { Tracker.shared.start(); return .result() }
}
struct StopMonitoring: AppIntent {
    static var title: LocalizedStringResource = "Stop camera monitoring"
    @MainActor func perform() async throws -> some IntentResult { Tracker.shared.stop(); return .result() }
}
struct CameraShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: StartMonitoring(), phrases: ["Start monitoring with \(.applicationName)"], shortTitle: "Start monitoring", systemImageName: "location.fill")
        AppShortcut(intent: StopMonitoring(), phrases: ["Stop monitoring with \(.applicationName)"], shortTitle: "Stop monitoring", systemImageName: "stop.fill")
    }
}
final class Notifications: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    func application(_ application: UIApplication, didFinishLaunchingWithOptions options: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool { UNUserNotificationCenter.current().delegate = self; return true }
    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification, withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) { completionHandler([.banner,.sound]) }
}
@main struct SpeedCameraAlertApp: App {
    @UIApplicationDelegateAdaptor(Notifications.self) var notifications
    var body: some Scene { WindowGroup { ContentView() } }
}
struct ContentView: View {
    @ObservedObject var tracker = Tracker.shared
    @AppStorage("night") var night = false
    @AppStorage("distance") var distance = 500.0
    @AppStorage("sound") var sound = true
    @AppStorage("visual") var visual = true
    @AppStorage("miles") var miles = true
    @State private var settings = false
    @State private var camera: MapCameraPosition = .region(MKCoordinateRegion(center: .init(latitude: 34.0522, longitude: -118.2437), latitudinalMeters: 20000, longitudinalMeters: 20000))
    @State private var zoom = 20000.0
    var body: some View {
        VStack(spacing: 8) {
            HStack { Text("Speed Camera Alert").font(.headline); Spacer(); Button("Settings") { settings = true } }
            HStack { Text(tracker.status); Spacer(); Text("Cameras: \(tracker.cameras.count)") }.font(.caption)
            if tracker.cameras.isEmpty { Text("Camera database missing or empty").foregroundStyle(.orange) }
            Map(position: $camera, interactionModes: [.pan,.zoom]) {
                ForEach(tracker.cameras) { c in
                    Annotation(c.street ?? "Camera", coordinate: c.coordinate) { Circle().fill(c.status == "live" ? Color.red : Color.gray).frame(width: 12,height: 12) }
                }
                if let loc = tracker.location {
                    Annotation("", coordinate: loc.coordinate) {
                        Image(systemName: tracker.heading == nil ? "location.circle.fill" : "location.north.fill").font(.system(size: 32)).foregroundStyle(.blue).rotationEffect(.degrees(tracker.heading ?? 0)).animation(.linear(duration: 0.2), value: tracker.heading)
                    }
                }
            }.onMapCameraChange(frequency: .onEnd) { context in zoom = context.camera.distance }
            .onReceive(tracker.$location) { loc in if let loc { center(loc) } }
            HStack {
                Button("Center") { if let loc = tracker.location { center(loc) } }
                Spacer()
                if let loc = tracker.location, loc.speed >= 0 { Text("\(Int(loc.speed * (miles ? 2.23694 : 3.6))) \(miles ? "mph" : "km/h")") }
                Spacer()
                Button(tracker.active ? "Stop" : "Start") { tracker.active ? tracker.stop() : tracker.start() }.padding(12).background(Color(red: 1, green: 1, blue: 0.94)).foregroundStyle(.black).clipShape(Capsule())
            }
            if tracker.warning && visual { Text("SPEED CAMERA AHEAD").bold().foregroundStyle(.red) }
        }.padding(12).background(Color(white: 0.10)).foregroundStyle(.white).preferredColorScheme(night ? .dark : .light)
        .sheet(isPresented: $settings) {
            NavigationStack { Form {
                Toggle("Night mode", isOn: $night)
                Toggle("Miles / mph", isOn: $miles)
                Toggle("Sound", isOn: $sound)
                Toggle("Visual warnings", isOn: $visual)
                Slider(value: $distance, in: 100...1500, step: 50)
                Text("Warning distance: \(Int(distance)) m")
                Button("Allow background location") { tracker.requestAlways() }
            }.navigationTitle("Settings").toolbar { Button("Done") { settings = false } } }
        }
    }
    private func center(_ loc: CLLocation) { camera = .camera(MapCamera(centerCoordinate: loc.coordinate, distance: zoom, heading: 0, pitch: 0)) }
}
