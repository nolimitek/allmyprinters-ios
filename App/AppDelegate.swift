import UIKit

/// AllMyPrinters für iOS: ein Fenster, eine WKWebView mit derselben Oberfläche wie die Android-App (www/).
/// Alles Druckerwissen steckt in der Oberfläche (backend.js); hier nur, was der Browser nicht darf — siehe Bridge.swift.
/// Fenster über UIScene (28.11.2026): mit dem iOS-27-SDK Pflicht, sonst beendet UIKit die App beim Start (Builds 16 und 17).
@main
final class AppDelegate: UIResponder, UIApplicationDelegate {
    func application(_ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?) -> Bool {
        Push.shared.launched()   // Meldungs-Empfänger setzen, bevor iOS ein angetipptes Push beim Kaltstart zustellt
        News.register()   // Neuigkeiten im Hintergrund (App/News.swift) — muss vor dem Ende des Starts angemeldet sein
        News.schedule()
        Billing.listen()   // Käufe außerhalb des Kauffensters (App/Billing.swift): Apple liefert offene gleich nach dem Start
        Log.write("start \(Bundle.main.infoDictionary?["CFBundleShortVersionString"] ?? "?") iOS \(UIDevice.current.systemVersion)")
        return true
    }

    func application(_ application: UIApplication, configurationForConnecting session: UISceneSession, options: UIScene.ConnectionOptions) -> UISceneConfiguration {
        let c = UISceneConfiguration(name: "Default", sessionRole: session.role)
        if session.role == .windowApplication { c.delegateClass = SceneDelegate.self }
        return c
    }

    // Apple-Push (Druck-Meldungen über den Agenten, App/Push.swift)
    func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) { Push.shared.didRegister(deviceToken) }
    func application(_ application: UIApplication, didFailToRegisterForRemoteNotificationsWithError error: Error) { Push.shared.didFail(error) }
}

/// Das eine Fenster der App. Info.plist UIApplicationSceneManifest (project.yml): keine mehreren Fenster.
final class SceneDelegate: UIResponder, UIWindowSceneDelegate {
    var window: UIWindow?

    func scene(_ scene: UIScene, willConnectTo session: UISceneSession, options connectionOptions: UIScene.ConnectionOptions) {
        guard let ws = scene as? UIWindowScene else { return }
        let w = UIWindow(windowScene: ws)
        let vc = WebViewController()
        Push.shared.vc = vc
        w.rootViewController = vc
        w.makeKeyAndVisible()
        window = w
        Log.write("scene connect")
    }

    func sceneDidEnterBackground(_ scene: UIScene) { News.schedule() }
}
