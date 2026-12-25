// Linux and Windows only: the tray icon that keeps the app reachable while its
// window is hidden, and the entry that starts the app at login.
import 'dart:async';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:tray_manager/tray_manager.dart';
import 'package:window_manager/window_manager.dart';

import 'globals.dart';

// What the login entry passes, so the app starts in the tray with no window.
// The native runners read the same word.
const String startHiddenArg = '--hidden';

final DesktopTray desktopTray = DesktopTray();

class DesktopTray with TrayListener {
  // True while the icon is up: only then may the window be hidden.
  bool get active => _active;
  bool _active = false;

  // The menu's Exit, owned by the screen that knows how to shut down.
  void Function()? onExit;

  // Brings the icon in line with the setting, and relabels its menu.
  Future<void> sync() async {
    if (Platform.isAndroid) return;
    try {
      if (xdef['Receive in background'] != 'true') {
        await remove();
        return;
      }
      await trayManager.setIcon(
        Platform.isWindows
            ? 'windows/runner/resources/app_icon.ico'
            : 'assets/icon2.png',
      );
      await trayManager.setContextMenu(
        Menu(
          items: [
            MenuItem(key: 'toggle', label: '${lw('Show')}/${lw('Hide')}'),
            MenuItem.separator(),
            MenuItem(key: 'exit', label: lw('Exit')),
          ],
        ),
      );
      // The Linux side of the plugin has no tooltip.
      if (Platform.isWindows) await trayManager.setToolTip('EasySend');
      if (!_active) trayManager.addListener(this);
      _active = true;
    } catch (e) {
      myPrint('cannot set up the tray icon: $e');
      _active = false;
    }
  }

  Future<void> remove() async {
    if (!_active) return;
    _active = false;
    trayManager.removeListener(this);
    await trayManager.destroy();
  }

  // Brings the window back on screen, from the tray or from being minimized.
  // Does nothing without the tray: then the window was never hidden by us.
  Future<void> showWindow() async {
    if (!_active) return;
    try {
      if (await windowManager.isMinimized()) await windowManager.restore();
      await windowManager.show();
      await windowManager.focus();
    } catch (e) {
      myPrint('cannot show the window: $e');
    }
  }

  Future<void> _toggleWindow() async {
    // Not by focus: the click on the tray has already taken it from the window.
    if (await windowManager.isVisible() && !await windowManager.isMinimized()) {
      await windowManager.hide();
    } else {
      await showWindow();
    }
  }

  // Windows only: on Linux the panel opens the menu on any click by itself,
  // and the menu's first item does the same job there.
  @override
  void onTrayIconMouseDown() => unawaited(_toggleWindow());

  @override
  void onTrayIconRightMouseDown() => unawaited(trayManager.popUpContextMenu());

  @override
  void onTrayMenuItemClick(MenuItem menuItem) {
    switch (menuItem.key) {
      case 'toggle':
        unawaited(_toggleWindow());
      case 'exit':
        onExit?.call();
    }
  }
}

const String _autostartName = 'EasySend';
const String _windowsRunKey =
    r'HKCU\Software\Microsoft\Windows\CurrentVersion\Run';

// An AppImage runs from a temporary mount; the file to start is the image.
String get _launchPath =>
    Platform.environment['APPIMAGE'] ?? Platform.resolvedExecutable;

File get _linuxAutostartFile {
  final String? xdg = Platform.environment['XDG_CONFIG_HOME'];
  final String base = xdg != null && xdg.isNotEmpty
      ? xdg
      : p.join(Platform.environment['HOME'] ?? '', '.config');
  return File(p.join(base, 'autostart', 'easysend.desktop'));
}

// Exec quoting as the Desktop Entry spec has it: reserved characters escaped
// inside the quotes, every backslash doubled again for the string value, and a
// percent sign doubled so it is not read as a field code.
String linuxAutostartEntry(String path) {
  final String quoted = path
      .replaceAllMapped(RegExp(r'["`$\\]'), (m) => '\\${m[0]}')
      .replaceAll(r'\', r'\\')
      .replaceAll('%', '%%');
  return '[Desktop Entry]\n'
      'Type=Application\n'
      'Name=$_autostartName\n'
      'Exec="$quoted" $startHiddenArg\n'
      'Terminal=false\n';
}

// Read from the system itself, not from our settings: the user can remove the
// entry with the desktop's own tools.
Future<bool> autostartEnabled() async {
  try {
    if (Platform.isWindows) {
      final ProcessResult result = await Process.run('reg', [
        'query',
        _windowsRunKey,
        '/v',
        _autostartName,
      ]);
      return result.exitCode == 0;
    }
    return await _linuxAutostartFile.exists();
  } catch (e) {
    myPrint('cannot read the autostart entry: $e');
    return false;
  }
}

// False when the system refused.
Future<bool> setAutostart(bool on) async {
  try {
    if (Platform.isWindows) {
      final ProcessResult result = await Process.run('reg', [
        if (on) ...[
          'add',
          _windowsRunKey,
          '/v',
          _autostartName,
          '/t',
          'REG_SZ',
          '/d',
          '"$_launchPath" $startHiddenArg',
        ] else ...[
          'delete',
          _windowsRunKey,
          '/v',
          _autostartName,
        ],
        '/f',
      ]);
      return result.exitCode == 0;
    }
    final File file = _linuxAutostartFile;
    if (on) {
      await file.parent.create(recursive: true);
      await file.writeAsString(linuxAutostartEntry(_launchPath));
    } else if (await file.exists()) {
      await file.delete();
    }
    return true;
  } catch (e) {
    myPrint('cannot change the autostart entry: $e');
    return false;
  }
}

// An update moves the program (the AppImage carries its version in the name),
// so an entry that exists is pointed at whatever is running now.
Future<void> refreshAutostart() async {
  if (await autostartEnabled()) await setAutostart(true);
}
