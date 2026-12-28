import Flutter
import Intents
import UIKit

class SceneDelegate: FlutterSceneDelegate {

  override func scene(
    _ scene: UIScene,
    willConnectTo session: UISceneSession,
    options connectionOptions: UIScene.ConnectionOptions
  ) {
    super.scene(scene, willConnectTo: session, options: connectionOptions)
    // Cold launch by Siri or from the Phone app's call list: the intent rides in on the connection options.
    for activity in connectionOptions.userActivities {
      handleStartCall(activity)
    }
  }

  override func scene(_ scene: UIScene, continue userActivity: NSUserActivity) {
    if handleStartCall(userActivity) { return }
    super.scene(scene, continue: userActivity)
  }

  override func sceneWillResignActive(_ scene: UIScene) {
    super.sceneWillResignActive(scene)
    (UIApplication.shared.delegate as? AppDelegate)?.comeBackIfCovered()
  }

  @discardableResult
  private func handleStartCall(_ activity: NSUserActivity) -> Bool {
    (UIApplication.shared.delegate as? AppDelegate)?.handleStartCall(activity) ?? false
  }
}
