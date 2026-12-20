import CarPlay
import Flutter
import UIKit

/// The `projectaudio/carplay` channel (see lib/platform/car_play_bridge.dart).
/// Dart owns the content; this side only draws it.
final class CarPlayChannel {
  static let shared = CarPlayChannel()

  private(set) var channel: FlutterMethodChannel?

  /// Set by the CarPlay scene while a car is connected.
  var onInvalidate: ((String) -> Void)?
  var onNowPlayingChanged: (() -> Void)?

  func attach(to messenger: FlutterBinaryMessenger) {
    let channel = FlutterMethodChannel(name: "projectaudio/carplay", binaryMessenger: messenger)
    channel.setMethodCallHandler { [weak self] call, result in
      switch call.method {
      case "invalidate":
        let args = call.arguments as? [String: Any]
        if let id = args?["parentId"] as? String { self?.onInvalidate?(id) }
        result(nil)
      case "nowPlayingChanged":
        self?.onNowPlayingChanged?()
        result(nil)
      default:
        result(FlutterMethodNotImplemented)
      }
    }
    self.channel = channel
  }

  /// Children of a browse folder from Dart. `nil` while Dart isn't ready yet
  /// (CarPlay can connect while the engine is still starting).
  func children(of parentId: String, completion: @escaping ([[String: Any]]?) -> Void) {
    guard let channel else { return completion(nil) }
    channel.invokeMethod("getChildren", arguments: ["parentId": parentId]) { value in
      if let list = value as? [[String: Any]] {
        completion(list)
      } else {
        completion(nil)  // FlutterMethodNotImplemented or a FlutterError
      }
    }
  }

  func play(_ mediaId: String) {
    channel?.invokeMethod("play", arguments: ["mediaId": mediaId])
  }
}

/// CarPlay UI for an audio app: a tab bar of lists (Stations, Playlists,
/// Podcasts, Songs) plus the system Now Playing screen.
///
/// Now Playing needs no code here: `CPNowPlayingTemplate.shared` reads
/// `MPNowPlayingInfoCenter`, and its buttons go to `MPRemoteCommandCenter`,
/// both of which audio_service keeps up to date from the Dart handler.
///
/// Needs the `com.apple.developer.carplay-audio` entitlement, which Apple
/// grants on request (see docs/GUIDE.md, "CarPlay").
final class CarPlaySceneDelegate: UIResponder, CPTemplateApplicationSceneDelegate {
  private var interfaceController: CPInterfaceController?

  /// Folder id → list template currently in the CarPlay UI.
  private var lists: [String: CPListTemplate] = [:]
  private let images = NSCache<NSString, UIImage>()

  /// Tabs: (browse folder ids, title, SF Symbol). Stations shows favorites
  /// and recently played as two sections.
  private static let tabs: [([String], String, String)] = [
    (["stations", "recent-stations"], "Stations", "dot.radiowaves.left.and.right"),
    (["playlists"], "Playlists", "music.note.list"),
    (["podcasts"], "Podcasts", "mic"),
    (["songs"], "Songs", "music.note"),
  ]

  private static let sectionTitles = [
    "stations": "Favorites",
    "recent-stations": "Recently played",
  ]

  // MARK: Connection

  func templateApplicationScene(
    _ templateApplicationScene: CPTemplateApplicationScene,
    didConnect interfaceController: CPInterfaceController
  ) {
    self.interfaceController = interfaceController
    let channel = CarPlayChannel.shared
    channel.onInvalidate = { [weak self] id in self?.reload(containing: id) }
    channel.onNowPlayingChanged = { [weak self] in self?.reloadAll() }

    let maxTabs = CPTabBarTemplate.maximumTabCount
    let templates: [CPTemplate] = Self.tabs.prefix(maxTabs).map { tab in
      let (folders, title, symbol) = tab
      let list = CPListTemplate(title: title, sections: [])
      list.tabTitle = title
      list.tabImage = UIImage(systemName: symbol)
      list.emptyViewTitleVariants = ["Loading…"]
      let key = folders.joined(separator: ",")
      lists[key] = list
      load(key, into: list)
      return list
    }
    interfaceController.setRootTemplate(
      CPTabBarTemplate(templates: templates), animated: false, completion: nil)
  }

  func templateApplicationScene(
    _ templateApplicationScene: CPTemplateApplicationScene,
    didDisconnectInterfaceController interfaceController: CPInterfaceController
  ) {
    self.interfaceController = nil
    lists.removeAll()
    CarPlayChannel.shared.onInvalidate = nil
    CarPlayChannel.shared.onNowPlayingChanged = nil
  }

  // MARK: Loading

  private func reloadAll() {
    for (key, list) in lists { load(key, into: list) }
  }

  private func reload(containing folderId: String) {
    for (key, list) in lists where key.split(separator: ",").contains(Substring(folderId)) {
      load(key, into: list)
    }
  }

  /// Fills [list] with the folders in [key] (comma-separated), one section
  /// each. Retries while Dart is still starting.
  private func load(_ key: String, into list: CPListTemplate, attempt: Int = 0) {
    let folders = key.split(separator: ",").map(String.init)
    var sections = [CPListSection?](repeating: nil, count: folders.count)
    var pending = folders.count
    var dartReady = true

    for (i, folder) in folders.enumerated() {
      CarPlayChannel.shared.children(of: folder) { [weak self] items in
        guard let self else { return }
        if let items {
          let rows = items.prefix(CPListTemplate.maximumItemCount).map(self.row)
          if !rows.isEmpty {
            sections[i] = CPListSection(
              items: rows,
              header: folders.count > 1 ? Self.sectionTitles[folder] : nil,
              sectionIndexTitle: nil)
          }
        } else {
          dartReady = false
        }
        pending -= 1
        guard pending == 0 else { return }
        if !dartReady && attempt < 10 {
          DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
            self.load(key, into: list, attempt: attempt + 1)
          }
          return
        }
        list.emptyViewTitleVariants = ["Nothing here yet"]
        list.updateSections(sections.compactMap { $0 })
      }
    }
  }

  private func row(_ item: [String: Any]) -> CPListItem {
    let id = item["id"] as? String ?? ""
    let playable = item["playable"] as? Bool ?? false
    let placeholder = UIImage(systemName: playable ? "music.note" : "folder")
    let row = CPListItem(
      text: item["title"] as? String,
      detailText: item["subtitle"] as? String,
      image: placeholder)
    if playable {
      row.isPlaying = item["playing"] as? Bool ?? false
      row.playingIndicatorLocation = .trailing
    } else {
      row.accessoryType = .disclosureIndicator
    }
    if let art = item["artUri"] as? String { loadImage(art, into: row) }
    let title = item["title"] as? String ?? ""
    row.handler = { [weak self] _, completion in
      guard let self else { return completion() }
      if playable {
        CarPlayChannel.shared.play(id)
        self.showNowPlaying()
      } else {
        self.open(folder: id, title: title)
      }
      completion()
    }
    return row
  }

  private func open(folder id: String, title: String) {
    let list = CPListTemplate(title: title, sections: [])
    list.emptyViewTitleVariants = ["Loading…"]
    lists[id] = list
    load(id, into: list)
    interfaceController?.pushTemplate(list, animated: true, completion: nil)
  }

  private func showNowPlaying() {
    guard let controller = interfaceController else { return }
    let nowPlaying = CPNowPlayingTemplate.shared
    if controller.topTemplate === nowPlaying { return }
    controller.pushTemplate(nowPlaying, animated: true, completion: nil)
  }

  // MARK: Artwork

  private func loadImage(_ uri: String, into row: CPListItem) {
    if let cached = images.object(forKey: uri as NSString) {
      row.setImage(cached)
      return
    }
    guard let url = URL(string: uri) else { return }
    if url.isFileURL {
      DispatchQueue.global(qos: .utility).async { [weak self] in
        guard let image = UIImage(contentsOfFile: url.path) else { return }
        self?.images.setObject(image, forKey: uri as NSString)
        DispatchQueue.main.async { row.setImage(image) }
      }
      return
    }
    guard url.scheme == "https" else { return }  // no cleartext, like the app
    URLSession.shared.dataTask(with: url) { [weak self] data, _, _ in
      guard let data, let image = UIImage(data: data) else { return }
      self?.images.setObject(image, forKey: uri as NSString)
      DispatchQueue.main.async { row.setImage(image) }
    }.resume()
  }
}
