import CarPlay
import UIKit

/// The call history as the car shows it: written by Dart (`syncRecents`), kept
/// on disk because CarPlay can open the app with nothing else of it running.
struct CarPlayCalls {
  struct Entry: Codable {
    let uid: String
    let name: String
    let detail: String
    let missed: Bool
    let at: Double
  }

  struct Person: Codable {
    let uid: String
    let displayName: String
    let listed: Bool?
  }

  private static func file(_ name: String) -> URL? {
    FileManager.default.containerURL(
      forSecurityApplicationGroupIdentifier: AppDelegate.appGroupId)?
      .appendingPathComponent(name)
  }

  private static func load<T: Decodable>(_ name: String) -> [T] {
    guard let url = file(name), let data = try? Data(contentsOf: url) else { return [] }
    return (try? JSONDecoder().decode([T].self, from: data)) ?? []
  }

  static func save(_ arguments: Any?) {
    guard let recents = (arguments as? [String: Any])?["recents"] as? [[String: Any]],
      let url = file("recents.json"),
      let json = try? JSONSerialization.data(withJSONObject: recents)
    else { return }
    try? json.write(to: url, options: .atomic)
  }

  static var recents: [Entry] { load("recents.json") }

  /// The people in the phone's Contacts tab, out of the snapshot syncContacts
  /// writes for Siri.
  static var people: [Person] {
    (load(AppDelegate.contactsFile) as [Person]).filter { $0.listed ?? true }.sorted {
      $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending
    }
  }
}

/// The app on the car's screen: who called, and everyone who can be called. A
/// tap calls, by voice. The call itself is drawn by CarPlay, from CallKit;
/// Apple gives calling apps no way to show video there.
class CarPlaySceneDelegate: UIResponder, CPTemplateApplicationSceneDelegate {
  private static weak var current: CarPlaySceneDelegate?

  private var controller: CPInterfaceController?
  private let recents = CPListTemplate(title: "Недавние", sections: [])
  private let people = CPListTemplate(title: "Контакты", sections: [])

  /// Show what Dart has just written.
  static func refresh() { current?.reload() }

  func templateApplicationScene(
    _ scene: CPTemplateApplicationScene,
    didConnect interfaceController: CPInterfaceController
  ) {
    Self.current = self
    controller = interfaceController

    recents.tabImage = UIImage(systemName: "clock.fill")
    recents.emptyViewTitleVariants = ["Пока нет звонков"]
    people.tabImage = UIImage(systemName: "person.crop.circle.fill")
    people.emptyViewTitleVariants = ["Пока никого нет"]
    people.emptyViewSubtitleVariants = ["Откройте приложение на iPhone"]
    reload()
    interfaceController.setRootTemplate(
      CPTabBarTemplate(templates: [recents, people]), animated: false, completion: nil)

    // Dart places the calls, and nothing else starts it when the car opens the
    // app and the phone stays in a pocket.
    (UIApplication.shared.delegate as? AppDelegate)?.startEngineWithoutScene()
  }

  func templateApplicationScene(
    _ scene: CPTemplateApplicationScene,
    didDisconnectInterfaceController interfaceController: CPInterfaceController
  ) {
    controller = nil
  }

  private func reload() {
    let limit = Int(CPListTemplate.maximumItemCount)
    recents.updateSections([
      CPListSection(
        items: CarPlayCalls.recents.prefix(limit).map { call in
          item(
            uid: call.uid, name: call.name, detail: "\(call.detail) · \(Self.time(call.at))",
            symbol: call.missed ? "phone.arrow.down.left.fill" : "phone.fill",
            color: call.missed ? .systemRed : .systemGreen)
        })
    ])
    people.updateSections([
      CPListSection(
        items: CarPlayCalls.people.prefix(limit).map {
          item(
            uid: $0.uid, name: $0.displayName, detail: nil,
            symbol: "person.crop.circle.fill", color: .systemGray)
        })
    ])
  }

  private func item(
    uid: String, name: String, detail: String?, symbol: String, color: UIColor
  ) -> CPListItem {
    let item = CPListItem(
      text: name, detailText: detail,
      image: UIImage(systemName: symbol)?.withTintColor(color, renderingMode: .alwaysOriginal))
    item.handler = { _, done in
      (UIApplication.shared.delegate as? AppDelegate)?
        .startCall(["contactUid": uid, "video": false])
      done()
    }
    return item
  }

  private static func time(_ at: Double) -> String {
    let format = DateFormatter()
    format.locale = Locale(identifier: "ru")
    format.doesRelativeDateFormatting = true
    format.dateStyle = .short
    format.timeStyle = .short
    return format.string(from: Date(timeIntervalSince1970: at))
  }
}

/// WebRTC, starting the camera, asks any one of the app's scenes which way up it
/// is, taking it for the phone's own. In a car it can get CarPlay's, which does
/// not know the question, and the app crashed (three times by 2026-12-28).
extension CPTemplateApplicationScene {
  @objc var interfaceOrientation: UIInterfaceOrientation {
    UIApplication.shared.connectedScenes
      .compactMap { ($0 as? UIWindowScene)?.interfaceOrientation }
      .first { $0 != .unknown } ?? .portrait
  }
}
