import Flutter
import UIKit
import UniformTypeIdentifiers

/// Receives files dragged in from another app.
///
/// iOS lets a drop's files be requested only inside `performDrop`, and delivers
/// them later: after a download, for one that is still in iCloud. Dart is told
/// about the drop at once, so it lands on whatever was under the finger at that
/// moment, and asks for each file with `loadItem`.
public class DesktopDropPlugin: NSObject, FlutterPlugin, UIDropInteractionDelegate {
  private typealias Kept = (url: URL, isDirectory: Bool)

  /// One dropped item on its way over. Touched only on the main thread.
  private final class Load {
    var progress: Progress?
    var outcome: Result<Kept, Error>?
    var waiter: FlutterResult?
  }

  private let registrar: FlutterPluginRegistrar
  private let channel: FlutterMethodChannel
  private weak var host: UIView?
  private var interaction: UIDropInteraction?

  /// Whether a DropTarget was under the drag when Dart last answered.
  private var accepted = false
  private var inside = false
  private var loads: [Int: Load] = [:]
  private var nextID = 0

  private init(registrar: FlutterPluginRegistrar, channel: FlutterMethodChannel) {
    self.registrar = registrar
    self.channel = channel
  }

  public static func register(with registrar: FlutterPluginRegistrar) {
    let channel = FlutterMethodChannel(name: "desktop_drop", binaryMessenger: registrar.messenger())
    registrar.addMethodCallDelegate(DesktopDropPlugin(registrar: registrar, channel: channel), channel: channel)
  }

  public func detachFromEngine(for registrar: FlutterPluginRegistrar) {
    if let interaction { host?.removeInteraction(interaction) }
    interaction = nil
  }

  public func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    switch call.method {
    // From Dart rather than at registration, which can come before the view.
    case "attach":
      result(attach())
    case "loadItem":
      guard let id = call.arguments as? Int, let load = loads[id] else {
        result(FlutterError(code: "unknown_item", message: "No such dropped item", details: nil))
        return
      }
      load.waiter = result
      answer(id)
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  private func attach() -> Bool {
    guard let view = registrar.viewController?.view else { return false }
    guard view !== host else { return true }
    if let interaction { host?.removeInteraction(interaction) }
    let interaction = UIDropInteraction(delegate: self)
    view.addInteraction(interaction)
    self.interaction = interaction
    host = view
    DispatchQueue.global(qos: .utility).async { Self.sweepCache() }
    return true
  }

  // MARK: - UIDropInteractionDelegate

  public func dropInteraction(_ interaction: UIDropInteraction, canHandle session: UIDropSession) -> Bool {
    session.items.contains { Self.fileType(of: $0.itemProvider) != nil }
  }

  public func dropInteraction(_ interaction: UIDropInteraction, sessionDidEnter session: UIDropSession) {
    accepted = false
    inside = true
    report("entered", session)
  }

  public func dropInteraction(_ interaction: UIDropInteraction, sessionDidUpdate session: UIDropSession) -> UIDropProposal {
    // Dart's answer arrives after this returns, so each proposal goes by the one
    // before. Updates come with every movement, far closer together than targets.
    report("updated", session)
    return UIDropProposal(operation: accepted ? .copy : .cancel)
  }

  public func dropInteraction(_ interaction: UIDropInteraction, sessionDidExit session: UIDropSession) {
    exit()
  }

  public func dropInteraction(_ interaction: UIDropInteraction, sessionDidEnd session: UIDropSession) {
    // A drag let go over nothing ends without exiting.
    exit()
  }

  public func dropInteraction(_ interaction: UIDropInteraction, performDrop session: UIDropSession) {
    inside = false
    var offered: [[String: Any]] = []
    var ids: [Int] = []
    for item in session.items {
      let provider = item.itemProvider
      guard let type = Self.fileType(of: provider) else { continue }
      let id = nextID
      nextID += 1
      ids.append(id)
      offered.append([
        "id": id,
        "name": provider.suggestedName ?? "",
        "isDirectory": UTType(type)?.conforms(to: .directory) ?? false,
      ])
      let load = Load()
      loads[id] = load
      load.progress = provider.loadFileRepresentation(forTypeIdentifier: type) { [weak self] url, error in
        // [url] is gone once this returns.
        let outcome = Result { try Self.keep(url, type: type, error: error) }
        DispatchQueue.main.async {
          guard let self else {
            Self.discard(outcome)
            return
          }
          self.finish(id, outcome)
        }
      }
    }
    report("updated", session)
    channel.invokeMethod("performOperation_ios", arguments: offered) { [weak self] taken in
      guard let self, taken as? Bool != true else { return }
      // It landed on nothing, so whatever is still downloading need not.
      ids.forEach(self.abandon)
    }
  }

  private func report(_ method: String, _ session: UIDropSession) {
    guard let host else { return }
    let point = session.location(in: host)
    channel.invokeMethod(method, arguments: [Double(point.x), Double(point.y)]) { [weak self] answer in
      self?.accepted = answer as? Bool == true
    }
  }

  private func exit() {
    guard inside else { return }
    inside = false
    channel.invokeMethod("exited", arguments: nil)
  }

  // MARK: - Files

  /// The type to ask [provider] for, or nil when what it carries is not a file.
  ///
  /// Types are listed best first, so this is the original where there is one.
  private static func fileType(of provider: NSItemProvider) -> String? {
    let named = !(provider.suggestedName ?? "").isEmpty
    // Text dragged out of a page or a note. A text file comes with its name.
    if !named && provider.canLoadObject(ofClass: NSString.self) { return nil }
    return provider.registeredTypeIdentifiers.first { identifier in
      // A Live Photo lists its picture and its video beside the pair.
      if identifier.hasPrefix("com.apple.live-photo") { return false }
      guard let type = UTType(identifier) else { return named }
      if type.conforms(to: .url) { return false }
      return type.conforms(to: .data) || type.conforms(to: .content) || type.conforms(to: .directory)
    }
  }

  /// Each item gets a folder of its own, so two of the same name never meet.
  private static var cache: URL {
    FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
      .appendingPathComponent("desktop_drop", isDirectory: true)
  }

  private static func keep(_ source: URL?, type: String, error: Error?) throws -> Kept {
    guard let source else { throw error ?? CocoaError(.fileReadUnknown) }
    let manager = FileManager.default
    let holder = cache.appendingPathComponent(UUID().uuidString, isDirectory: true)
    try manager.createDirectory(at: holder, withIntermediateDirectories: true)
    do {
      let isDirectory = try source.resourceValues(forKeys: [.isDirectoryKey]).isDirectory ?? false
      var kept = holder.appendingPathComponent(source.lastPathComponent, isDirectory: isDirectory)
      if !isDirectory, kept.pathExtension.isEmpty, let ext = UTType(type)?.preferredFilenameExtension {
        kept.appendPathExtension(ext)
      }
      do {
        // Costs nothing, where copying a long video would need its size again.
        try manager.moveItem(at: source, to: kept)
      } catch {
        try manager.copyItem(at: source, to: kept)
      }
      return (kept, isDirectory)
    } catch {
      try? manager.removeItem(at: holder)
      throw error
    }
  }

  private static func discard(_ outcome: Result<Kept, Error>) {
    guard case .success(let kept) = outcome else { return }
    try? FileManager.default.removeItem(at: kept.url.deletingLastPathComponent())
  }

  private func finish(_ id: Int, _ outcome: Result<Kept, Error>) {
    guard let load = loads[id] else {
      Self.discard(outcome)
      return
    }
    load.outcome = outcome
    answer(id)
  }

  /// Once the file has arrived and Dart has asked for it, in either order.
  private func answer(_ id: Int) {
    guard let load = loads[id], let outcome = load.outcome, let waiter = load.waiter else { return }
    loads[id] = nil
    switch outcome {
    case .success(let kept):
      waiter(["path": kept.url.path, "isDirectory": kept.isDirectory])
    case .failure(let error):
      // Cancel on the progress iOS shows for a slow drop.
      if load.progress?.isCancelled == true || Self.isCancellation(error) {
        waiter(nil)
      } else {
        waiter(FlutterError(code: "load_failed", message: error.localizedDescription, details: nil))
      }
    }
  }

  private func abandon(_ id: Int) {
    guard let load = loads.removeValue(forKey: id) else { return }
    load.progress?.cancel()
    if let outcome = load.outcome { Self.discard(outcome) }
  }

  private static func isCancellation(_ error: Error) -> Bool {
    let error = error as NSError
    if error.domain == NSCocoaErrorDomain && error.code == NSUserCancelledError { return true }
    return (error.userInfo[NSUnderlyingErrorKey] as? Error).map(isCancellation) ?? false
  }

  /// Removes what earlier runs left: files nobody asked for, and those the app
  /// read in place. Not yesterday's, which it may still be sending.
  private static func sweepCache() {
    let manager = FileManager.default
    let holders = try? manager.contentsOfDirectory(at: cache, includingPropertiesForKeys: [.creationDateKey])
    for holder in holders ?? [] {
      let created = try? holder.resourceValues(forKeys: [.creationDateKey]).creationDate
      if let created, created.timeIntervalSinceNow < -2 * 24 * 60 * 60 { try? manager.removeItem(at: holder) }
    }
  }
}
