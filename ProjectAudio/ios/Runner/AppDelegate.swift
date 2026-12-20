import Flutter
import UIKit

/// One Flutter engine for everything: the phone screen, CarPlay and
/// background audio.
///
/// CarPlay can start the app with no phone screen at all (the phone stays
/// locked in a pocket), so the engine can't be the one a storyboard creates
/// for the phone window. It is created and run here at launch; the phone
/// scene (`SceneDelegate`) shows it in a `FlutterViewController`, and the
/// CarPlay scene (`CarPlaySceneDelegate`) talks to the same Dart code
/// through `CarPlayChannel`.
@main
@objc class AppDelegate: FlutterAppDelegate {
  lazy var sharedEngine: FlutterEngine = {
    let engine = FlutterEngine(name: "projectaudio")
    engine.run()
    GeneratedPluginRegistrant.register(with: engine)
    CarPlayChannel.shared.attach(to: engine.binaryMessenger)
    return engine
  }()

  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    _ = sharedEngine  // start Dart now: CarPlay may connect before any window
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }
}
