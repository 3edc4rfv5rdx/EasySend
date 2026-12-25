import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'android_helpers.dart';
import 'desktop_helpers.dart';
import 'globals.dart';
import 'net_server.dart';

class SettingsScreen extends StatefulWidget {
  const SettingsScreen({super.key});

  @override
  State<SettingsScreen> createState() => _SettingsScreenState();
}

class _SettingsScreenState extends State<SettingsScreen> {
  List<String> _addresses = [];
  // The updater's own flag, not one of ours in xdef: it is fetched once when
  // the screen opens and written straight back through the same channel.
  bool _updateCheck = true;
  // The system's own login entry, read when the screen opens.
  bool _autostart = false;

  @override
  void initState() {
    super.initState();
    _loadAddresses();
    _loadUpdateCheck();
    _loadAutostart();
  }

  Future<void> _loadAutostart() async {
    if (Platform.isAndroid) return;
    final bool on = await autostartEnabled();
    if (mounted) setState(() => _autostart = on);
  }

  Future<void> _setDesktopBackground(bool on) async {
    await _apply(() => xdef['Receive in background'] = '$on');
    await desktopTray.sync();
    if (on && !desktopTray.active) {
      okInfoBarRed(lw('The tray icon could not be created'));
    }
  }

  Future<void> _loadUpdateCheck() async {
    final bool on = await updateCheckEnabled();
    if (mounted) setState(() => _updateCheck = on);
  }

  Future<void> _loadAddresses() async {
    final List<String> found = await localAddresses();
    if (mounted) setState(() => _addresses = found);
  }

  // What to type on the other device under "Add device". Tapping an entry
  // copies it, which beats reading digits off one screen onto another.
  Future<void> _showMyAddresses() async {
    await _loadAddresses();
    if (!mounted) return;
    if (_addresses.isEmpty) {
      okInfoBarRed(lw('No network connection'));
      return;
    }
    await showFlatDialog<void>(
      context: context,
      builder: (context) => AlertDialog(
        backgroundColor: clFill,
        shape: dialogShape,
        title: Text(lw('My IP'), style: tsLarge),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: _addresses.map((a) {
              final String full = '$a:$currentPort';
              return ListTile(
                dense: true,
                contentPadding: EdgeInsets.zero,
                title: Text(full, style: tsNormal),
                trailing: Icon(Icons.copy, size: 18, color: clTextMuted),
                onTap: () async {
                  await Clipboard.setData(ClipboardData(text: full));
                  if (context.mounted) Navigator.pop(context);
                  okInfoBarGreen(lw('Copied'));
                },
              );
            }).toList(),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            style: dialogButtonStyle,
            child: Text(lw('Ok')),
          ),
        ],
      ),
    );
  }

  /// The About screen, drawn by the shared module — the same dialog every
  /// project here shows, with the update check on it. Only the build date goes
  /// over: the name, the version and the addresses it works out for itself.
  Future<void> _showAbout() async {
    await showAbout(buildDate: buildDate);
  }

  Future<void> _apply(VoidCallback change) async {
    setState(change);
    await saveSettings();
  }

  Future<void> _editDeviceName() async {
    final String? name = await showInputDialog(
      title: lw('Device name'),
      initial: xdef['Device name'],
      validator: (String value) {
        return switch (validateDeviceName(value)) {
          DeviceNameProblem.empty => lw('Cannot be empty'),
          DeviceNameProblem.tooLong => lw('Too long, 256 bytes at most'),
          DeviceNameProblem.controlCharacter => lw('No control characters'),
          null => null,
        };
      },
    );
    if (name == null) return;
    await _apply(() => updateDeviceName(name));
  }

  // A receive in flight has already planned where every one of its files goes.
  // Moving the folder under it is a question nobody asked the transfer.
  //
  // The receiver's own slot, not the transfer list: a request still waiting for
  // the user to accept it has resolved its destinations already and appears in
  // no list yet, so scanning the list let the folder be changed in exactly the
  // window where the change goes unnoticed — the files then land in the old
  // folder while the settings screen names the new one.
  bool get _receiving => receiveServer.receiveSlotHeld;

  Future<void> _editRecvFolder() async {
    if (_receiving) {
      okInfoBarOrange(lw('Cannot change it during a transfer'));
      return;
    }
    final String? dir = await pickFolder(initialPath: xvRecvDir);
    if (dir == null) return;
    // Asked again: the picker was open long enough for a transfer to arrive.
    if (_receiving) {
      okInfoBarOrange(lw('Cannot change it during a transfer'));
      return;
    }
    if (!await canWriteInto(dir)) {
      okInfoBarRed(lw('Cannot write into that folder'));
      return;
    }
    await _apply(() {
      xdef['Receive folder'] = dir;
      xvRecvDir = dir;
    });
  }

  Future<void> _editPort() async {
    final String? value = await showInputDialog(
      title: lw('Transfer port'),
      initial: xdef['Port'],
      keyboardType: TextInputType.number,
    );
    if (value == null || value.isEmpty) return;
    final int? port = int.tryParse(value);
    // Below 1024 needs root on Linux; the ephemeral range gets taken at random.
    if (port == null || port < 1024 || port > 65535) {
      okInfoBarRed(lw('Port must be 1024 to 65535'));
      return;
    }
    await _apply(() => xdef['Port'] = '$port');
  }

  Future<void> _pickFromList({
    required String title,
    required List<String> options,
    required String current,
    required Future<void> Function(String) onPick,
    String Function(String)? labelOf,
  }) async {
    final String? picked = await showFlatDialog<String>(
      context: context,
      builder: (context) => AlertDialog(
        backgroundColor: clFill,
        shape: dialogShape,
        title: Text(title, style: tsLarge),
        content: RadioGroup<String>(
          groupValue: current,
          onChanged: (v) => Navigator.pop(context, v),
          // Scrolls: six themes are taller than a landscape phone.
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: options
                  .map(
                    (o) => RadioListTile<String>(
                      value: o,
                      fillColor: WidgetStatePropertyAll<Color>(clText),
                      title: Text(labelOf?.call(o) ?? lw(o), style: tsNormal),
                    ),
                  )
                  .toList(),
            ),
          ),
        ),
      ),
    );
    if (picked != null) await onPick(picked);
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: clFon,
      appBar: AppBar(
        title: Text(lw('Settings'), style: const TextStyle(fontSize: fsLarge)),
        actions: [
          IconButton(
            icon: const Icon(Icons.info_outline),
            tooltip: lw('About'),
            onPressed: _showAbout,
          ),
        ],
      ),
      // The trusted list is global state that changes while this screen is on
      // top of the other one: an incoming transfer accepted with "always trust",
      // and the switch below marking a peer trusted after a successful prepare.
      // Without this the screen showed the list it was opened with, heading count
      // and "No trusted devices" line included.
      //
      // The addresses are not re-read here: they are State, filled once in
      // initState and again only when the user asks for them.
      body: ListenableBuilder(
        listenable: devicesTick,
        builder: (BuildContext context, Widget? _) => sideSafe(_body()),
      ),
    );
  }

  Widget _body() {
    final List<Device> trusted = xvDevices.where((d) => d.trusted).toList();
    return ListView(
      children: [
        // Four groups under the same rule-heading the home screen uses: the
        // flat list gave a port and a colour theme the same weight.
        sectionTitle(lw('Device')),
        _tile(
          icon: Icons.badge_outlined,
          title: lw('Device name'),
          value: xdef['Device name'],
          onTap: _editDeviceName,
        ),
        // The folder is a place on this disk, not an address: it belongs with
        // the device rather than with the port it is reached on.
        _tile(
          icon: Icons.folder_outlined,
          title: lw('Receive folder'),
          value: shortPath(xdef['Receive folder']),
          keepTail: true,
          onTap: _editRecvFolder,
        ),
        sectionTitle(lw('Network')),
        _tile(
          icon: Icons.lan_outlined,
          title: lw('Transfer port'),
          value: xdef['Port'],
          onTap: _editPort,
        ),
        _tile(
          icon: Icons.wifi_tethering,
          title: lw('My IP'),
          value: _addresses.isEmpty
              ? lw('No network connection')
              : '${_addresses.first}:$currentPort',
          onTap: _showMyAddresses,
        ),
        _tile(
          icon: Icons.security_outlined,
          title: lw('Network safety'),
          value: lw('Unencrypted local transfer'),
          onTap: () => showNetworkSafetyWarning(context: context),
        ),
        SwitchListTile(
          dense: true,
          visualDensity: const VisualDensity(vertical: -2),
          secondary: Icon(Icons.notifications_active_outlined, color: clText),
          activeThumbColor: clAccent,
          value: xdef['Receive in background'] == 'true',
          title: Text(lw('Receive in background'), style: tsNormal),
          subtitle: Text(
            Platform.isAndroid
                ? lw('Receives with the screen off')
                : lw('Closing the window hides it to the tray'),
            style: tsSmall,
          ),
          onChanged: (v) async {
            if (!Platform.isAndroid) return _setDesktopBackground(v);
            if (v && !await ensureNotificationPermission()) {
              okInfoBarRed(lw('Background receiving needs notifications'));
              return;
            }
            await _apply(() => xdef['Receive in background'] = '$v');
            await androidService.sync();
            // Doze cuts connections on a long idle unless the app is
            // exempt, so it is asked for here rather than described: the
            // system dialog is one tap, and an app that is already exempt
            // is not asked at all. Only a refusal leaves anything to say.
            if (v && !await ensureBatteryExemption()) {
              okInfoBarBlue(lw('Also exclude it from battery optimisation'));
            }
          },
        ),
        if (!Platform.isAndroid)
          SwitchListTile(
            dense: true,
            visualDensity: const VisualDensity(vertical: -2),
            secondary: Icon(Icons.login, color: clText),
            activeThumbColor: clAccent,
            value: _autostart,
            title: Text(lw('Start at login'), style: tsNormal),
            subtitle: Text(
              lw('Hidden in the tray when receiving in background'),
              style: tsSmall,
            ),
            onChanged: (v) async {
              if (!await setAutostart(v)) {
                okInfoBarRed(lw('Could not change the login entry'));
              }
              await _loadAutostart();
            },
          ),
        SwitchListTile(
          dense: true,
          visualDensity: const VisualDensity(vertical: -2),
          secondary: Icon(Icons.file_copy_outlined, color: clText),
          activeThumbColor: clAccent,
          value: xdef['Ask about existing files'] == 'true',
          title: Text(lw('Ask about existing files'), style: tsNormal),
          subtitle: Text(
            lw('When a name is taken in the receive folder'),
            style: tsSmall,
          ),
          onChanged: (v) => _apply(() => xdef['Ask about existing files'] = '$v'),
        ),
        if (Platform.isAndroid)
          SwitchListTile(
            dense: true,
            visualDensity: const VisualDensity(vertical: -2),
            secondary: Icon(Icons.photo_library_outlined, color: clText),
            activeThumbColor: clAccent,
            value: xdef['Show in the gallery'] == 'true',
            title: Text(lw('Show in the gallery'), style: tsNormal),
            // What turning it off does not do is worth a line: the files stay
            // where they are either way, and the ones already registered stay
            // in the gallery too.
            subtitle: Text(lw('Pictures received from now on'), style: tsSmall),
            onChanged: (v) => _apply(() => xdef['Show in the gallery'] = '$v'),
          ),
        sectionTitle(lw('Application')),
        _tile(
          icon: Icons.language,
          title: lw('Language'),
          value:
              langNames[xdef['Program language']] ?? xdef['Program language'],
          onTap: () => _pickFromList(
            title: lw('Language'),
            options: appLANGUAGES,
            current: xdef['Program language'],
            // Names come from locales.json and are never translated.
            labelOf: (code) => langNames[code] ?? code,
            onPick: (v) async {
              xdef['Program language'] = v;
              await saveSettings();
              await initTranslations();
              await desktopTray.sync();
              rebuildApp();
              if (mounted) setState(() {});
            },
          ),
        ),
        _tile(
          icon: Icons.brightness_6_outlined,
          title: lw('Theme'),
          value: lw(xdef['Color theme']),
          onTap: () => _pickFromList(
            title: lw('Theme'),
            options: appTHEMES,
            current: xdef['Color theme'],
            onPick: (v) async {
              xdef['Color theme'] = v;
              await saveSettings();
              rebuildApp();
              if (mounted) setState(() {});
            },
          ),
        ),
        SwitchListTile(
          dense: true,
          visualDensity: const VisualDensity(vertical: -2),
          secondary: Icon(Icons.exit_to_app, color: clText),
          activeThumbColor: clAccent,
          value: xdef['Ask before exit'] == 'true',
          title: Text(lw('Ask before exit'), style: tsNormal),
          subtitle: Text(
            lw('A transfer is always asked about'),
            style: tsSmall,
          ),
          onChanged: (v) => _apply(() => xdef['Ask before exit'] = '$v'),
        ),
        if (Platform.isAndroid)
          SwitchListTile(
            dense: true,
            visualDensity: const VisualDensity(vertical: -2),
            secondary: Icon(Icons.system_update_outlined, color: clText),
            activeThumbColor: clAccent,
            value: _updateCheck,
            title: Text(lw('Check for updates'), style: tsNormal),
            subtitle: Text(
              lw('At launch, from the GitHub release'),
              style: tsSmall,
            ),
            onChanged: (v) async {
              setState(() => _updateCheck = v);
              await setUpdateCheckEnabled(v);
            },
          ),
        if (Platform.isAndroid)
          SwitchListTile(
            dense: true,
            visualDensity: const VisualDensity(vertical: -2),
            secondary: Icon(Icons.brightness_high, color: clText),
            activeThumbColor: clAccent,
            value: xdef['Keep the screen on'] == 'true',
            title: Text(lw('Keep the screen on'), style: tsNormal),
            // The number lives in the code, not in the locale file: a limit
            // written into three translations is a limit that drifts from the
            // one the fuse actually uses.
            subtitle: Text(
              '${lw('While idle and no longer than')} '
              '$screenWakeFuseMin ${lw('min')}',
              style: tsSmall,
            ),
            onChanged: (v) async {
              await _apply(() => xdef['Keep the screen on'] = '$v');
              // This screen is on top of the main one, so the app is in front:
              // the switch is the answer for right now as well as for later.
              await screenWake.forOpenApp(v);
            },
          ),
        sectionTitle('${lw('Trusted devices')} (${trusted.length})'),
        // The policy sits above the list it fills: the switch is what puts
        // most of these rows here.
        SwitchListTile(
          dense: true,
          visualDensity: const VisualDensity(vertical: -2),
          secondary: Icon(Icons.verified_user_outlined, color: clText),
          activeThumbColor: clAccent,
          value: xdef['Trust after sending'] == 'true',
          title: Text(lw('Trust after sending'), style: tsNormal),
          subtitle: Text(
            lw('A device that accepted becomes trusted'),
            style: tsSmall,
          ),
          onChanged: (v) => _apply(() => xdef['Trust after sending'] = '$v'),
        ),
        // Nobody trusted yet is a state worth spelling out: the heading alone
        // looks like a list that failed to appear.
        if (trusted.isEmpty)
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
            child: Text(lw('No trusted devices'), style: tsSmall),
          ),
        ...trusted.map(
          (d) => ListTile(
            dense: true,
            leading: Icon(
              d.platform == 'android' ? Icons.smartphone : Icons.computer,
              color: clText,
            ),
            title: Text(d.name, style: tsNormal),
            // Trust is bound to the id, not to the address, so a device can
            // be trusted with nowhere to reach it — say that instead of
            // leaving the line blank. The port is only worth the room when
            // it is not the one every device is assumed to listen on.
            subtitle: Text(
              d.address.isEmpty
                  ? lw('Address unknown')
                  : d.port == defaultPort
                  ? d.address
                  : '${d.address}:${d.port}',
              style: tsSmall,
            ),
            trailing: IconButton(
              icon: Icon(Icons.close, color: clTextMuted, size: 20),
              tooltip: lw('Revoke trust'),
              onPressed: () async {
                final bool yes = await okConfirm(
                  title: lw('Revoke trust'),
                  message: '${lw('Ask again next time')}?\n${d.name}',
                );
                if (yes) await _apply(() => d.trusted = false);
              },
            ),
          ),
        ),
      ],
    );
  }

  Widget _tile({
    required IconData icon,
    required String title,
    required String value,
    VoidCallback? onTap,
    // A path is read from its end; a name, a port or a theme from its start.
    bool keepTail = false,
  }) {
    return ListTile(
      // Tighter than stock: every row here is two short lines, and the default
      // spacing turns a handful of settings into a page of scrolling.
      dense: true,
      visualDensity: const VisualDensity(vertical: -2),
      leading: Icon(icon, color: clText),
      title: Text(title, style: tsNormal),
      subtitle: keepTail
          ? tailText(value)
          : Text(value, style: tsSmall, overflow: TextOverflow.ellipsis),
      onTap: onTap,
      trailing: onTap == null
          ? null
          : Icon(Icons.chevron_right, color: clTextMuted),
    );
  }
}
