import 'dart:async';
import 'dart:convert';

import 'package:dbus/dbus.dart';
import 'package:desktop_drop/src/drop_item.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:universal_platform/universal_platform.dart';

import 'events.dart';
import 'web_drop_item.dart';

typedef RawDropListener = void Function(DropEvent);

class DesktopDrop {
  static const MethodChannel _channel = MethodChannel('desktop_drop');

  DesktopDrop._();

  static final instance = DesktopDrop._();

  final _listeners = <RawDropListener>{};

  var _inited = false;

  Offset? _offset;

  /// The [DropTarget]s the drag is over.
  final _hovered = <Object>{};

  @internal
  void setHovered(Object target, bool hovered) {
    hovered ? _hovered.add(target) : _hovered.remove(target);
  }

  void init() {
    if (_inited) {
      return;
    }
    _inited = true;
    _channel.setMethodCallHandler((call) async {
      try {
        return await _handleMethodChannel(call);
      } catch (e, s) {
        debugPrint('_handleMethodChannel: $e $s');
      }
    });
    if (UniversalPlatform.isIOS) unawaited(_attach());
  }

  Future<void> _attach() async {
    try {
      final attached = await _channel.invokeMethod<bool>('attach');
      if (attached != true) debugPrint('desktop_drop: no view to attach to');
    } catch (e) {
      debugPrint('desktop_drop: attach failed: $e');
    }
  }

  /// macOS: Attempt to start security-scoped access for a bookmarked URL.
  ///
  /// Pass the [DropItem.extraAppleBookmark] bytes from a dropped file that
  /// originated outside the app container. Returns `true` if access began.
  ///
  /// If [bookmark] is empty, this function returns `false` and does not
  /// invoke the platform call. Promise files written under your container do
  /// not require security-scoped access.
  Future<bool> startAccessingSecurityScopedResource(
      {required Uint8List bookmark}) async {
    if (bookmark.isEmpty) return false;
    Map<String, dynamic> resultMap = {};
    resultMap["apple-bookmark"] = bookmark;
    final bool? result = await _channel.invokeMethod(
        "startAccessingSecurityScopedResource", resultMap);
    if (result == null) return false;
    return result;
  }

  /// macOS: Stop security-scoped access previously started.
  ///
  /// If [bookmark] is empty, this function returns `true` and does not
  /// invoke the platform call, acting as a no-op.
  Future<bool> stopAccessingSecurityScopedResource(
      {required Uint8List bookmark}) async {
    if (bookmark.isEmpty) return true;
    Map<String, dynamic> resultMap = {};
    resultMap["apple-bookmark"] = bookmark;
    final bool result = await _channel.invokeMethod(
        "stopAccessingSecurityScopedResource", resultMap);
    return result;
  }

  /// For a drag's progress, answers whether a [DropTarget] would take it. Only
  /// iOS asks.
  Future<bool?> _handleMethodChannel(MethodCall call) async {
    switch (call.method) {
      case "entered":
        final position = (call.arguments as List).cast<double>();
        _offset = Offset(position[0], position[1]);
        _notifyEvent(DropEnterEvent(location: _offset!));
        return _hovered.isNotEmpty;
      case "updated":
        if (_offset == null && UniversalPlatform.isLinux) {
          final position = (call.arguments as List).cast<double>();
          _offset = Offset(position[0], position[1]);
          _notifyEvent(DropEnterEvent(location: _offset!));
          return null;
        }
        final position = (call.arguments as List).cast<double>();
        _offset = Offset(position[0], position[1]);
        _notifyEvent(DropUpdateEvent(location: _offset!));
        return _hovered.isNotEmpty;
      case "exited":
        _notifyEvent(DropExitEvent(location: _offset ?? Offset.zero));
        _offset = null;
        break;
      case "performOperation":
        final paths = (call.arguments as List).cast<String>();
        _notifyEvent(
          DropDoneEvent(
            location: _offset ?? Offset.zero,
            files: paths.map((e) => DropItemFile(e)).toList(),
          ),
        );
        _offset = null;
        break;
      case "performOperation_macos":
        final items = (call.arguments as List).cast<Map>();
        _notifyEvent(
          DropDoneEvent(
            location: _offset ?? Offset.zero,
            files: items.map((raw) {
              final path = raw["path"] as String;
              final bookmark = raw["apple-bookmark"] as Uint8List?;
              final isDir = (raw["isDirectory"] as bool?) ?? false;
              final fromPromise = (raw["fromPromise"] as bool?) ?? false;
              if (isDir) {
                return DropItemDirectory(
                  path,
                  const [],
                  extraAppleBookmark: bookmark,
                  fromPromise: fromPromise,
                );
              }
              return DropItemFile(
                path,
                extraAppleBookmark: bookmark,
                fromPromise: fromPromise,
              );
            }).toList(),
          ),
        );
        _offset = null;
        break;

      case "performOperation_ios":
        final taken = _hovered.isNotEmpty;
        final items = (call.arguments as List).cast<Map>();
        _notifyEvent(
          DropDoneEvent(
            location: _offset ?? Offset.zero,
            files: [
              for (final item in items)
                DropItemPromise(
                  name: item['name'] as String,
                  isDirectory: item['isDirectory'] as bool,
                  load: () => _loadItem(item['id'] as int),
                ),
            ],
          ),
        );
        _offset = null;
        return taken;

      case "performOperation_linux":
        // gtk notify 'exit' before 'performOperation'.
        final text = (call.arguments as List<dynamic>)[0] as String;
        final offset = ((call.arguments as List<dynamic>)[1] as List<dynamic>)
            .cast<double>();
        final paths = const LineSplitter().convert(text).map((e) {
          try {
            final uri = Uri.tryParse(e);
            if (uri == null || !uri.hasScheme) {
              // No scheme = likely a portal key
              return '';
            }
            if (uri.scheme == 'file') {
              return uri.toFilePath();
            }
            // smb://, http://, etc. - keep as-is (not portal keys)
            return e;
          } catch (error, stacktrace) {
            debugPrint('failed to parse linux path: $error $stacktrace');
          }
          return '';
        }).where((e) => e.isNotEmpty);
        _notifyEvent(DropDoneEvent(
          location: Offset(offset[0], offset[1]),
          files: paths.map((e) => DropItemFile(e)).toList(),
          rawText: text,
        ));
        break;
      case "performOperation_portal":
        // The portal target carries a one-time transfer key instead of
        // file paths. Resolve it against org.freedesktop.portal.FileTransfer
        // so consumers receive paths they can open directly.
        final portalText = (call.arguments as List<dynamic>)[0] as String;
        final portalOffset =
            ((call.arguments as List<dynamic>)[1] as List<dynamic>)
                .cast<double>();
        final paths = await _resolvePortalFiles(portalText);
        _notifyEvent(DropDoneEvent(
          location: Offset(portalOffset[0], portalOffset[1]),
          files: paths.map((e) => DropItemFile(e)).toList(),
          rawText: portalText,
        ));
        break;
      case "performOperation_web":
        final results = (call.arguments as List)
            .cast<Map>()
            .map((e) => WebDropItem.fromJson(e.cast<String, dynamic>()))
            .map((e) => e.toDropItem())
            .toList();
        _notifyEvent(
          DropDoneEvent(location: _offset ?? Offset.zero, files: results),
        );
        _offset = null;
        break;
      default:
        throw UnimplementedError('${call.method} not implement.');
    }
    return null;
  }

  Future<DropItem?> _loadItem(int id) async {
    final loaded = await _channel.invokeMapMethod<String, Object?>(
      'loadItem',
      id,
    );
    if (loaded == null) return null;
    final path = loaded['path'] as String;
    return loaded['isDirectory'] == true
        ? DropItemDirectory(path, const [], fromPromise: true)
        : DropItemFile(path, fromPromise: true);
  }

  /// Resolves an XDG FileTransfer portal key into document-portal paths.
  ///
  /// RetrieveFiles exports each dropped file for this application and
  /// returns paths under /run/user/$UID/doc that are readable both inside
  /// and outside a Flatpak sandbox. On any failure an empty list is
  /// returned; rawText still carries the key for callers that implement
  /// their own resolution.
  Future<List<String>> _resolvePortalFiles(String key) async {
    DBusClient? client;
    try {
      client = DBusClient.session();
      final result = await client.callMethod(
        destination: 'org.freedesktop.portal.Documents',
        path: DBusObjectPath('/org/freedesktop/portal/documents'),
        interface: 'org.freedesktop.portal.FileTransfer',
        name: 'RetrieveFiles',
        values: [DBusString(key), DBusDict.stringVariant({})],
      );
      if (result.values.isEmpty || result.values.first is! DBusArray) {
        return const [];
      }
      return (result.values.first as DBusArray)
          .children
          .map((value) => value.asString())
          .toList();
    } catch (error) {
      debugPrint('desktop_drop: failed to resolve portal transfer: $error');
      return const [];
    } finally {
      await client?.close();
    }
  }

  void _notifyEvent(DropEvent event) {
    for (final listener in _listeners) {
      listener(event);
    }
  }

  void addRawDropEventListener(RawDropListener listener) {
    assert(!_listeners.contains(listener));
    _listeners.add(listener);
  }

  void removeRawDropEventListener(RawDropListener listener) {
    assert(_listeners.contains(listener));
    _listeners.remove(listener);
  }
}
