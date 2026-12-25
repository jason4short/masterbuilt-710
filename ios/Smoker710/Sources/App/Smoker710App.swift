import SwiftUI
import UserNotifications

@main
struct Smoker710App: App {
    @Environment(\.scenePhase) private var scenePhase
    @State private var config: CookConfig
    @State private var model: SmokerModel
    @State private var alarms: AlarmEngine

    private static let notificationPresenter = NotificationPresenter()

    init() {
        let config = CookConfig()
        let model = SmokerModel()
        _config = State(initialValue: config)
        _model = State(initialValue: model)
        _alarms = State(initialValue: AlarmEngine(config: config, model: model))
        UNUserNotificationCenter.current().delegate = Self.notificationPresenter
    }

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(config)
                .environment(model)
                .environment(alarms)
                .tint(.orange)
                .onChange(of: scenePhase) { _, phase in
                    if phase == .active { model.refresh() }
                }
                .onChange(of: config.foods) { model.syncProbeTargets(config.foods) }
                .onChange(of: model.poweredOnAt) { _, on in
                    if let on { config.cookTimer.restart(forPowerOnAt: on) }
                }
                .onChange(of: model.smokerProbeTargets) {
                    if let held = model.smokerProbeTargets { config.adoptSmokerProbeTargets(held) }
                }
                .task {
                    model.connect(config: config)
                    model.syncProbeTargets(config.foods)
                    alarms.start()
                    _ = try? await UNUserNotificationCenter.current()
                        .requestAuthorization(options: [.alert, .sound, .badge])
                }
        }
    }
}

struct RootView: View {
    enum AppTab: String { case control, food, settings }

    /// `-tab food` on launch opens that tab (handy for simulator screenshots).
    @State private var tab = AppTab(rawValue: UserDefaults.standard.string(forKey: "tab") ?? "") ?? .control

    var body: some View {
        TabView(selection: $tab) {
            Tab("Control", systemImage: "flame.fill", value: AppTab.control) { ControlView() }
            Tab("Food", systemImage: "fork.knife", value: AppTab.food) { FoodView() }
            Tab("Settings", systemImage: "gearshape", value: AppTab.settings) { SettingsView() }
        }
        .fontDesign(.rounded)
    }
}

/// Shows alarms as banners even while the app is in the foreground.
final class NotificationPresenter: NSObject, UNUserNotificationCenterDelegate {
    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        [.banner, .sound, .list]
    }
}
