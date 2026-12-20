import 'dart:typed_data';

import 'package:cross_file/cross_file.dart';

/// A dropped item.
///
/// On desktop, this is usually a filesystem path (file or directory).
///
/// macOS specifics:
/// - If the drag source provided a real file URL (e.g. Finder/JetBrains),
///   [extraAppleBookmark] will typically be non-null and allow security-scoped
///   access when running sandboxed.
/// - If the drag source used a file promise (e.g. VS Code/Electron), the
///   system delivers bytes into a per-drop temporary folder inside your app's
///   container. In that case [fromPromise] is true and [extraAppleBookmark]
///   is usually null/empty. There is no original source path in this flow.
abstract class DropItem extends XFile {
  /// Security-scoped bookmark bytes for the dropped item (macOS only).
  ///
  /// Use with [DesktopDrop.startAccessingSecurityScopedResource] to gain
  /// temporary access to files outside your sandbox. When empty or null,
  /// you typically don't need to call start/stop (e.g. promise files in
  /// your app's container).
  Uint8List? extraAppleBookmark;

  /// True when this item was delivered via a macOS file promise and was
  /// written into your app's temporary Drops directory.
  ///
  /// In this case, the original source path is not available by design.
  final bool fromPromise;
  DropItem(
    super.path, {
    super.mimeType,
    super.name,
    super.length,
    super.bytes,
    super.lastModified,
    this.extraAppleBookmark,
    this.fromPromise = false,
  });

  DropItem.fromData(
    super.bytes, {
    super.mimeType,
    super.name,
    super.length,
    super.lastModified,
    super.path,
    this.extraAppleBookmark,
    this.fromPromise = false,
  }) : super.fromData();
}

class DropItemFile extends DropItem {
  DropItemFile(
    super.path, {
    super.mimeType,
    super.name,
    super.length,
    super.bytes,
    super.lastModified,
    super.extraAppleBookmark,
    super.fromPromise,
  });

  DropItemFile.fromData(
    super.bytes, {
    super.mimeType,
    super.name,
    super.length,
    super.lastModified,
    super.path,
    super.fromPromise,
  }) : super.fromData();
}

/// A dropped directory.
class DropItemDirectory extends DropItem {
  final List<DropItem> children;

  DropItemDirectory(
    super.path,
    this.children, {
    super.mimeType,
    super.name,
    super.length,
    super.bytes,
    super.lastModified,
    super.extraAppleBookmark,
    super.fromPromise,
  });

  DropItemDirectory.fromData(
    super.bytes,
    this.children, {
    super.mimeType,
    super.name,
    super.length,
    super.lastModified,
    super.path,
    super.extraAppleBookmark,
    super.fromPromise,
  }) : super.fromData();
}

/// A file or folder dropped on iOS, where what was dropped arrives only after
/// the drop: after a download, when it was still in iCloud.
///
/// [path] is empty. Await [loaded] for the [DropItemFile] or
/// [DropItemDirectory] to read. It is a copy in the app's cache folder, under
/// `desktop_drop` in a folder of its own, and the app's to move or delete. What
/// the app leaves there goes on a later launch.
class DropItemPromise extends DropItem {
  DropItemPromise({
    required String name,
    required this.isDirectory,
    required Future<DropItem?> Function() load,
  })  : _name = name,
        _load = load,
        super('', fromPromise: true);

  final String _name;
  final Future<DropItem?> Function() _load;

  /// Whether the source app offered a folder.
  final bool isDirectory;

  /// What the source app suggests calling it, often without an extension. May
  /// be empty.
  @override
  String get name => _name;

  /// The item once it has arrived, or null if the user canceled. Fails with a
  /// `PlatformException` if the source app could not provide it.
  late final Future<DropItem?> loaded = _load();
}
