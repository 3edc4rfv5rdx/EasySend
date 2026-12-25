# EasySend

EasySend sends files and folders straight from one device to another over the local
network — Android to desktop, desktop to Android, phone to phone. No account, no cloud,
no internet: the two devices talk to each other and nothing else.

<table>
  <tr>
    <td><img src="docs/images/home.jpg" width="240" alt="Files picked, device chosen, ready to send"></td>
    <td><img src="docs/images/settings.jpg" width="240" alt="Settings grouped under Device, Network and Application"></td>
  </tr>
  <tr>
    <td align="center">Pick, choose, send</td>
    <td align="center">Settings</td>
  </tr>
</table>

## Features

- **One screen** — pick files or folders, choose a device, press Send. Folders keep their
  structure at the far end. On the desktop you can also drop files onto the window; on
  Android the app appears in the system Share menu with the files already filled in.
- **Devices find each other** — a UDP announce every five seconds on the local subnet.
  Anything behind a router does not hear a broadcast, so it is added by hand as `IP` (or
  `IP:port`) and polled over HTTP instead; a device that has sent to you once is
  remembered with the address it came from. Leaving is said out loud: a device that
  exits announces it, and its row is marked *exited* instead of going quietly stale.
- **Names that are already taken** — when what arrives would land on a file the receive
  folder already holds, the incoming dialog says how many and offers three answers: add
  copies (`photo (1).jpg`, what it has always done), replace, or keep what is here. A
  trusted sender is asked too — without the trust question, because trust says who may
  send, not whose files may be written over. Replacing renames over the old file in one
  step and only after the checksum matches; keeping writes nothing and tells the sender so,
  which is what stops a move from deleting an original whose only copy is here. It also
  answers the sender's prepare with the list of files it does not want, so they never
  travel at all.
- **Ask once, then trust** — an unknown sender has to be confirmed on the receiving
  device. "Always trust" binds that answer to the sender's id, and trusted devices are
  listed in the settings, revocable one by one. A device that let your files in is
  trusted back on your side: on a home network that is the same judgement either way.
- **Transfers you can watch** — a progress bar in bytes for the whole transfer, current
  file, speed and time left. Either side can stop a running transfer. Files arrive under a
  private incomplete-session directory and get their real names only after their CRC32
  matches; a mismatch is re-sent automatically twice before it is called a failure. One
  transfer at a time in either direction — a second sender is told *busy* rather than
  quietly queued.
- **Every transfer explains itself** — tap one to open its log: what happened to each file,
  response codes, refusal reasons, a line per failed attempt. One button copies the whole
  thing, build number included, so a bug report does not have to be typed off a phone
  screen. A log holds 500 lines, and the ones it gives up first are the files that simply
  arrived — a failure is never pushed out by a thousand successes, and a trimmed log ends
  with the count of the files it stopped naming. It lives in memory and goes with the app;
  the app keeps no history between runs.
- **Send as one archive** — the latching *ZIP* button in the Selected heading packs the
  whole batch into a single .zip and sends that. The archive is built first and sent after:
  the manifest declares a size before anything moves, and a compressed one is only known at
  the last byte. Packing runs in an isolate of its own, so the screen, discovery and
  receiving carry on; the row counts files while it goes, the main button says *Packing*
  and ends it mid-file when pressed, and the archive is removed from the cache whichever
  way the transfer ended. Big files and already-compressed ones go in stored rather than
  deflated — the encoder compresses a file in memory as a whole, and a video put through
  it would ask for its own size in RAM.
- **Send the clipboard** — the *Clipboard* button beside File and Folder saves what you
  copied as `x.20260831-143007.txt` in a `clipboard` subfolder of the receive folder and
  adds it to the selection like any other file. Nothing about the protocol changes: it
  travels as a file — folder and all, as `clipboard/x.20260831-143007.txt`, since paths
  are the only structure the manifest carries — lands as a file in the same subfolder at
  the far end, and the receiver additionally puts what is inside it into its own
  clipboard. The whole path is the mark: the name without that folder is somebody's text
  file, and the same pair deeper inside a sent folder belongs to that folder. The transfer
  log and the notification say when the clipboard was filled; Android may refuse it to an
  app that is not in front, and then the text is still there as a file. The saved file is
  kept — the app never sweeps that folder. A clipboard sent on its own ignores the latching
  ZIP button — an archive is not something the far end can paste — and the button shows
  pale over such a selection; among other files it is archived like anything else.
- **Move instead of copy** — the *delete originals* tick beside Send removes each source
  once that file has been received and verified at the far end. The file is the unit: what
  did not get there stays where it is, a cancelled transfer deletes nothing, and the tick
  clears itself afterwards so the next send has to ask for it again. While the originals
  go the button says *Deleting* and turns light amber, the same colour packing uses: each
  one is checked against the size and timestamps it was sent with, and that pass cannot be
  stopped halfway.
- **Receiving with the screen off** (Android) — an optional foreground service keeps the
  port open and puts an incoming request in a notification you can accept from the
  lock screen. The ongoing notification carries Stop and Exit, so a transfer can be
  stopped and the app closed without opening it.
- **The screen stays lit** (Android) — a transfer always holds the screen awake, and the
  *Keep the screen on* switch, on by default, holds it while the app is open as well.
  One lock with two owners: whichever lets go first does not take the screen from the
  other, and leaving the app never darkens a transfer in progress.
- **Share over a plain link** — the globe button offers the program itself, or the files you
  picked, over an ordinary HTTP address: the other device scans the QR or types the address into a
  browser and downloads. It works while the dialog is open, and the screen stays lit for as long as
  it is. Nothing resumes and nobody is asked for consent on the far end — that is the trade for
  needing no app there at all.
- **Received pictures in the gallery** — a switch in the settings, off by default. The files stay
  where they landed; only the media index is told about them.
- **Themes and languages** — five palettes (Light, Dark, Sand, Slate, Olive) plus System,
  and English, Russian and Ukrainian. Both are data, not code: add a palette to
  `assets/colors.json` or a locale to `assets/locales.json` and it shows up in the
  settings. `palette-preview.html` renders the home screen in every palette with WCAG
  contrast ratios beside each colour, so a theme can be judged without a build.

## About and updates

The **i** button in the Settings app bar opens the About screen the shared module draws for every
project here: the version, the build date, the GitHub page, the mailbox, and a button that asks for
a newer build there and then. Beyond that the Android build asks GitHub for the newest release of
this repository at launch, at most every six hours, and offers the split built for the device's own
ABI out of the `latest.json` that `23-ToUpdate.sh` uploads beside the APKs — the one thing the app
ever sends outside the local network. The *Check for updates* switch in the settings turns that
launch check off; the About screen's button stays. Both belong to the shared module and are reached
over the service channel, so the flag means the same thing here as in the sibling apps. On Linux
there is no updater and no About screen: the channel answers false.

On Linux and Windows *Receive in background* makes the close button hide the window to the tray,
and *Start at login* starts the app there. Only one copy runs: a second launch opens the first.
On GNOME the tray icon needs the AppIndicator extension, which Ubuntu ships enabled.

## Where files land

A subfolder `EasySend` inside the system downloads folder — `Download/EasySend` on
Android, the XDG downloads folder on Linux. It is created on the first transfer and can be
changed in the settings. The app keeps one subfolder of its own in there, `clipboard`,
holding the text the Clipboard button sends and the clipboards other devices send you —
they arrive under that same path. Everything else received lands in the receive folder
itself.

## Network

Two ports, and they are not the same one. Discovery always listens on 15353 — a multicast
announce to `239.255.53.53` with a limited broadcast behind it for anything that filters
multicast. The transfer port is what the settings change; it travels inside the announce,
so two devices set to different transfer ports still find each other and connect to the
port each one named. 15353 is the default for both, which is why they look like one.

Transfers are plain HTTP under `/api/v1`: `prepare` announces a manifest, `upload` streams
one file, `verify` checks its checksum, `finish` closes the session. `SPEC.md` (in
Russian) describes it in full.

**Traffic is not encrypted.** That is a deliberate trade for simplicity on a home or
office network, and it has a price: anyone on the same network can read what is being
transferred, and a sender's identity is not proven by anything cryptographic. Do not use
it on public or guest Wi-Fi.

## Build

Flutter, one codebase for Android, Linux and Windows. Two shared modules are compiled into the
Android build from source rather than pulled in as packages — `../shared/updater` (the update check and
its dialogs) and `../shared/about` (the About screen, drawn in code so the resource shrinker cannot drop
its strings); the `sourceSets` block in `android/app/build.gradle.kts` wires them, and one copy of
each serves every project here. The Windows build is a portable zip made by the
`Windows build` workflow in GitHub Actions (Actions tab, Run workflow), since Flutter
cannot build for Windows from Linux.

The numbered scripts do the work:

```
./05-Lint.sh           # flutter analyze
./06-Test.sh           # flutter test
./00-MakeAll.sh        # everything: APK, both installs, AppImage
./19-LinkOut.sh        # link the newest build into OUT/ under its own names
./10-MakeRelease.sh    # release APKs, one build number up
./11-EmulRELEASE.sh    # install the freshest APK on the emulator
./12-PhoneRELEASE.sh   # install it on the phone
./13-MakeLinux.sh      # Linux desktop release
./14-MakeAppImage.sh   # pack that release into one AppImage
```

`20-MakeTag.sh`, `21-PushTag.sh` and `22-RelUpload.sh` tag a release and upload it; `23-ToUpdate.sh`
writes the `latest.json` beside it that the in-app updater reads, and `99-CopyToAPKX.sh` copies the
arm64 APK under an `.apkx` name, for messengers that mangle `.apk`.
`tools/make_icon.py` draws the app icon as geometry and writes the masters into `assets/`.
`bash 02-MakeIcons.sh` carries those masters into `android/.../res/` with
`flutter_launcher_icons`, and only when the resources are older than them; it says what it
rewrote. A release build never touches those files — the generated resources are committed
on their own.

The Linux build needs `clang cmake ninja-build pkg-config libgtk-3-dev libayatana-appindicator3-dev` and a linker
beside clang (`lld`); `13-MakeLinux.sh` checks for both and says what is missing.

### Versions

`major.minor.build` — the build number is the version's own last component, so nothing repeats it,
and the build date it used to carry is kept for the About screen alone. `10-MakeRelease.sh` raises
the number and it never goes backwards: Android refuses an update whose build number is not larger
than the installed one. The tag is `v<version>`, and an artifact `easysend-<version>-<abi>.apk`.

The line — `major.minor` — is decided by the changelog, and moves on its own: a
release carrying an `N:` entry under `Unreleased` since the last tag takes the
minor up by one, and everything else — fixes, tweaks, refactors, plumbing —
keeps the line and just moves the date. So the decision is made once, when the
entry is written as `N:` rather than `E:`; there is nothing to remember at build
time and no flag to pass.

`1.0` is not a mood either: it is the twelve readiness criteria in `SPEC.md`
§13, all met, with the "not in v1" list of §12 still out.

### Signing

The Android release is signed with a key kept outside the repository:
`~/.my-safe/key.properties`, read by `android/app/build.gradle.kts` at configuration
time. It is an ordinary Gradle properties file:

```properties
storeFile=/home/you/.my-safe/my-release-key.jks
storePassword=…
keyAlias=…
keyPassword=…
```

Without that file the release build stops before it starts. `bash 77-MakeMyKey.sh` makes
both the keystore and the properties file for you — it carries no execute bit, since it
is a once-in-a-project step and not part of any build, and it refuses to run when either
file already exists. To build without signing at all, drop the `signingConfigs` block and
the `signingConfig` line from `android/app/build.gradle.kts`. The Linux build needs none
of this.

## Note

This codebase was developed with the help of artificial intelligence tools.
