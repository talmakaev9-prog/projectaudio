import Flutter
import UIKit

/// The phone window. It shows the shared engine from `AppDelegate` instead
/// of a storyboard-created one, so the phone UI and CarPlay drive the same
/// player.
///
/// Scene events are forwarded to Flutter's plugin delegate (the pattern in
/// Flutter's UIScene migration guide), so plugins keep receiving them.
class SceneDelegate: UIResponder, UIWindowSceneDelegate, FlutterSceneLifeCycleProvider {
  let sceneLifeCycleDelegate = FlutterPluginSceneLifeCycleDelegate()
  var window: UIWindow?

  func scene(
    _ scene: UIScene,
    willConnectTo session: UISceneSession,
    options connectionOptions: UIScene.ConnectionOptions
  ) {
    guard let windowScene = scene as? UIWindowScene,
      let app = UIApplication.shared.delegate as? AppDelegate
    else { return }
    let engine = app.sharedEngine
    if engine.viewController != nil {
      // One engine can drive one window. A second phone window (iPad
      // split view) would need a second player, so close it.
      UIApplication.shared.requestSceneSessionDestruction(session, options: nil)
      return
    }
    // Multiple scenes are on (CarPlay needs them), so plugins only get the
    // launch options if the engine is registered by hand.
    _ = sceneLifeCycleDelegate.registerSceneLifeCycle(with: engine)
    let window = UIWindow(windowScene: windowScene)
    window.rootViewController = FlutterViewController(
      engine: engine, nibName: nil, bundle: nil)
    self.window = window
    window.makeKeyAndVisible()
    sceneLifeCycleDelegate.scene(scene, willConnectTo: session, options: connectionOptions)
  }

  func sceneDidDisconnect(_ scene: UIScene) {
    sceneLifeCycleDelegate.sceneDidDisconnect(scene)
    if let app = UIApplication.shared.delegate as? AppDelegate,
      app.sharedEngine.viewController === window?.rootViewController
    {
      // Detach so the engine (and the audio) keep running without a
      // window, and a new phone window can attach later.
      app.sharedEngine.viewController = nil
      _ = sceneLifeCycleDelegate.unregisterSceneLifeCycle(with: app.sharedEngine)
    }
    window = nil
  }

  func sceneWillEnterForeground(_ scene: UIScene) {
    sceneLifeCycleDelegate.sceneWillEnterForeground(scene)
  }

  func sceneDidBecomeActive(_ scene: UIScene) {
    sceneLifeCycleDelegate.sceneDidBecomeActive(scene)
  }

  func sceneWillResignActive(_ scene: UIScene) {
    sceneLifeCycleDelegate.sceneWillResignActive(scene)
  }

  func sceneDidEnterBackground(_ scene: UIScene) {
    sceneLifeCycleDelegate.sceneDidEnterBackground(scene)
  }

  func scene(_ scene: UIScene, openURLContexts URLContexts: Set<UIOpenURLContext>) {
    sceneLifeCycleDelegate.scene(scene, openURLContexts: URLContexts)
  }

  func scene(_ scene: UIScene, continue userActivity: NSUserActivity) {
    sceneLifeCycleDelegate.scene(scene, continue: userActivity)
  }

  func windowScene(
    _ windowScene: UIWindowScene,
    performActionFor shortcutItem: UIApplicationShortcutItem,
    completionHandler: @escaping (Bool) -> Void
  ) {
    sceneLifeCycleDelegate.windowScene(
      windowScene, performActionFor: shortcutItem, completionHandler: completionHandler)
  }
}
