import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:uuid/uuid.dart';

import 'android_helpers.dart';
import 'globals.dart';

const Uuid _uuid = Uuid();

const int maxPathUtf8Bytes = 4096;
const int maxPathDepth = 64;
// One name, counted twice, because the two ends do not count alike: NTFS caps a
// component at 255 UTF-16 code units, while ext4 and the Android filesystems cap
// it at 255 bytes of UTF-8. A name has to pass both, or it is a name one of the
// two sides cannot create — 255 Cyrillic letters are 255 units and 510 bytes,
// and the write fails with ENAMETOOLONG on the receiver's own disk.
const int maxPathComponentChars = 255;
const int maxPathComponentBytes = 255;
// Incomplete uploads live in a receiver-owned session directory instead of
// borrowing a suffix from the final user name. A valid file is allowed to end
// in `.easysend-part`; startup cleanup must never mistake it for our state.
const String incompleteDirPrefix = '.easysend-incomplete-';
const String _incompleteOwnerFile = '.owner';
const String _incompleteOwnerMagic = 'EasySend incomplete transfer v1\n';
// Ownership is recorded in the app's own config directory and nowhere else.
// Everything inside the receive folder is bytes a peer can send us: a folder
// named like a session, marker file and all, arrives as an ordinary transfer,
// and a name-and-content convention would let it be deleted as if it were ours.
const String _sessionRegistryDir = 'incomplete-sessions';
const String _sessionRecordSuffix = '.dir';
// A session id becomes a directory name in the receive folder and a file name
// in the registry. Ours are UUIDs; anything else is refused, not sanitized.
final RegExp _safeSessionId = RegExp(r'^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$');
// The backslash is in here on every platform: it is a separator on Windows and
// an ordinary character on Linux, so a name carrying one cannot mean the same
// thing at both ends of a transfer (SPEC 5.7).
final RegExp _windowsForbidden = RegExp(r'[<>:"|?*\\\x00-\x1f]');

// The same channel the foreground service talks over.
const MethodChannel _androidChannel = MethodChannel('easysend/service');

// The receive folder is made when the first file lands, which leaves nothing to
// open before that and nothing to see in a file manager. Called at startup and
// again before opening it, since the storage permission may arrive in between.
Future<bool> ensureRecvDir() async {
  try {
    await Directory(xvRecvDir).create(recursive: true);
    return true;
  } catch (e) {
    myPrint('cannot create $xvRecvDir: $e');
    return false;
  }
}

// Whether files can actually land in this folder, asked at the moment somebody
// picks it rather than when the first transfer arrives. Existing is not the
// same as writable: a folder can be listed and still refuse a file.
Future<bool> canWriteInto(String dir) async {
  try {
    await Directory(dir).create(recursive: true);
    final File probe = File(
      p.join(dir, '.easysend-probe-${DateTime.now().microsecondsSinceEpoch}'),
    );
    await probe.writeAsString('', flush: true);
    await probe.delete();
    return true;
  } catch (e) {
    myPrint('cannot write into $dir: $e');
    return false;
  }
}

// Open the receive folder whatever state the storage is in. The folder is made
// first; if that failed for want of permission, Android is asked for it and the
// folder tried again. Should the folder still not open, the nearest parent that
// does open is used instead: landing in the file manager one level up beats an
// error the user cannot do anything about.
Future<bool> openRecvFolder() async {
  if (!await ensureRecvDir() && Platform.isAndroid) {
    if (await ensureStoragePermission()) await ensureRecvDir();
  }

  String path = xvRecvDir;
  while (path.isNotEmpty) {
    if (await Directory(path).exists() &&
        await openExternally(path, folder: true)) {
      return true;
    }
    final String parent = p.dirname(path);
    if (parent == path) return false; // reached the root and it would not open
    path = parent;
  }
  return false;
}

// The free-bytes count is the last line of what `df --output=avail` and the
// PowerShell one-liner print; anything else there means it could not be read.
int? parseFreeBytesOutput(String stdout) {
  final List<String> lines = stdout
      .split('\n')
      .map((l) => l.trim())
      .where((l) => l.isNotEmpty)
      .toList();
  if (lines.isEmpty) return null;
  final int? value = int.tryParse(lines.last);
  return value == null || value < 0 ? null : value;
}

// Measured at the nearest folder that exists: the receive folder itself may
// not have been made yet, and the volume is the same either way.
Future<int?> freeBytesAt(String dir) async {
  String path = dir;
  while (!await Directory(path).exists()) {
    final String parent = p.dirname(path);
    if (parent == path) return null;
    path = parent;
  }
  try {
    if (Platform.isAndroid) {
      return await _androidChannel.invokeMethod<int>('freeBytes', {
        'path': path,
      });
    }
    if (Platform.isLinux) {
      final ProcessResult r = await Process.run('df', [
        '-B1',
        '--output=avail',
        '--',
        path,
      ]);
      return r.exitCode == 0 ? parseFreeBytesOutput('${r.stdout}') : null;
    }
    if (Platform.isWindows) {
      // The path goes through the environment, so no quoting can break it.
      final ProcessResult r = await Process.run(
        'powershell',
        [
          '-NoProfile',
          '-Command',
          r'([System.IO.DriveInfo]::new([System.IO.Path]::GetPathRoot($env:ES_FREE_PATH))).AvailableFreeSpace',
        ],
        environment: {'ES_FREE_PATH': path},
      );
      return r.exitCode == 0 ? parseFreeBytesOutput('${r.stdout}') : null;
    }
  } catch (e) {
    myPrint('cannot read free space at $path: $e');
  }
  return null;
}

Future<void> refreshRecvFreeBytes() async {
  recvFreeBytes.value = await freeBytesAt(xvRecvDir);
}

// Hand a file or a folder over to whatever the system has for it. Android goes
// through the native side: a file needs a FileProvider URI, and a folder needs
// a documents URI, since a plain file:// intent is no longer allowed to leave
// the app. Returns false when nothing on the device can open it.
Future<bool> openExternally(String path, {bool folder = false}) async {
  if (path.isEmpty) return false;
  try {
    if (Platform.isAndroid) {
      final bool? ok = await _androidChannel.invokeMethod<bool>(
        folder ? 'openFolder' : 'openFile',
        {'path': path},
      );
      return ok ?? false;
    }
    if (Platform.isLinux) {
      final ProcessResult r = await Process.run('xdg-open', [path]);
      return r.exitCode == 0;
    }
    if (Platform.isWindows) {
      // explorer.exe reports a non-zero exit code even when it worked.
      await Process.run('explorer', [path.replaceAll('/', r'\')]);
      return true;
    }
  } catch (e) {
    myPrint('cannot open $path: $e');
  }
  return false;
}

// Windows device names are unusable as file names even on other platforms,
// because the transfer may land on Windows.
const Set<String> _reservedNames = {
  'con',
  'prn',
  'aux',
  'nul',
  'com1',
  'com2',
  'com3',
  'com4',
  'com5',
  'com6',
  'com7',
  'com8',
  'com9',
  'lpt1',
  'lpt2',
  'lpt3',
  'lpt4',
  'lpt5',
  'lpt6',
  'lpt7',
  'lpt8',
  'lpt9',
};

// Directories a finished move is allowed to take with it, deepest first: the
// folders inside a picked folder, and the picked folder itself.
//
// A file picked on its own contributes nothing. Its relative path is a bare
// name, so the directory holding it is the user's, not part of what was sent,
// and emptying it is no reason to remove it. Depth comes from the relative path
// rather than from the source, which is what keeps the walk from ever stepping
// above the folder the user actually chose.
//
// Being a candidate is not being deleted: the caller removes only the ones that
// are empty by the time it looks.
List<String> prunableSourceDirs(Iterable<FileItem> items) {
  final Set<String> dirs = <String>{};
  for (final FileItem item in items) {
    final String? source = item.sourcePath;
    if (source == null) continue;
    // Relative paths are built with '/' on every platform (see collectFiles),
    // so they are split by that rather than by the platform separator.
    final int depth = item.relativePath.split('/').length - 1;
    String dir = p.dirname(source);
    for (int i = 0; i < depth; i++) {
      dirs.add(dir);
      dir = p.dirname(dir);
    }
  }
  // A folder can only be empty once the folders under it are gone.
  return dirs.toList()
    ..sort((a, b) => p.split(b).length.compareTo(p.split(a).length));
}

// What a pick produced, and whether the walk was cut short by a limit.
class CollectedFiles {
  final List<FileItem> items;
  final bool tooManyFiles;
  final bool tooLarge;

  const CollectedFiles(
    this.items, {
    this.tooManyFiles = false,
    this.tooLarge = false,
  });

  bool get overflowed => tooManyFiles || tooLarge;
}

// Build the transfer manifest out of picked files and folders. A folder keeps
// its own name as the top level, so the structure arrives intact.
//
// The limits are enforced here, while walking, and not by the caller afterwards.
// A cache or dependency folder holds hundreds of thousands of files: collecting
// all of them to then refuse the selection means the stat of every one of them,
// a FileItem per file held in memory, and a UI that cannot answer until the
// whole tree has been read.
//
// `maxFiles` bounds what is collected, not what is finally selected. One item
// past it is enough to know no selection can fit: a collected file that is
// already selected is dropped as a duplicate later, and there can be no more of
// those than the selection holds.
Future<CollectedFiles> collectFiles(
  List<String> paths, {
  int maxFiles = maxManifestFiles,
  int maxBytes = maxDeclaredTransferBytes,
}) async {
  final List<FileItem> items = [];
  int totalBytes = 0;
  bool tooManyFiles = false;
  bool tooLarge = false;
  bool room() => !tooManyFiles && !tooLarge;

  void take(FileItem item) {
    items.add(item);
    totalBytes += item.size;
    if (items.length > maxFiles) tooManyFiles = true;
    if (totalBytes > maxBytes) tooLarge = true;
  }

  for (final String path in paths) {
    if (!room()) break;
    final FileSystemEntityType type = await FileSystemEntity.type(path);
    if (type == FileSystemEntityType.file) {
      final File f = File(path);
      final FileStat stat = await f.stat();
      take(
        FileItem(
          id: _uuid.v4(),
          relativePath: p.basename(path),
          size: stat.size,
          sourcePath: path,
          modified: stat.modified,
        ),
      );
    } else if (type == FileSystemEntityType.directory) {
      final String parent = p.dirname(path);
      try {
        await for (final FileSystemEntity entity in Directory(
          path,
        ).list(recursive: true, followLinks: false)) {
          if (entity is! File) continue;
          try {
            final FileStat stat = await entity.stat();
            take(
              FileItem(
                id: _uuid.v4(),
                // Relative to the folder's parent, so the folder itself is
                // included. Split by the platform's own rule rather than by
                // replacing backslashes: on Linux a backslash is an ordinary
                // character in a name, and replacing it would turn one file into
                // a folder before the manifest was even built.
                relativePath: p
                    .split(p.relative(entity.path, from: parent))
                    .join('/'),
                size: stat.size,
                sourcePath: entity.path,
                modified: stat.modified,
              ),
            );
          } catch (e) {
            myPrint('skipping unreadable ${entity.path}: $e');
          }
          // Breaking out of `await for` cancels the directory subscription, so
          // the rest of the tree is never read.
          if (!room()) break;
        }
      } catch (e) {
        // A folder that cannot be listed loses that folder, not the selection.
        myPrint('cannot walk $path: $e');
      }
    }
  }
  return CollectedFiles(
    items,
    tooManyFiles: tooManyFiles,
    tooLarge: tooLarge,
  );
}

// What stops a set of freshly picked files from joining the selection. Every
// path that adds files asks this one question against the selection as it
// stands: an ordinary pick, a drop, a share, and the backslash repair, which
// used to check the count alone and could build a selection the receiver is
// guaranteed to refuse for its size.
enum SelectionLimit { files, bytes, names }

// What the manifest for these files will weigh on the wire, without building
// it: the paths are the only part that varies, and everything around each one
// is bounded. Estimated rather than encoded, because this is asked on every
// pick and a folder can hold three thousand files.
int manifestBodyBytes(Iterable<FileItem> files) {
  int total = manifestEnvelopeBytes;
  for (final FileItem file in files) {
    total += manifestEntryOverheadBytes + utf8.encode(file.relativePath).length;
  }
  return total;
}

SelectionLimit? selectionLimitBroken(
  Iterable<FileItem> selected,
  Iterable<FileItem> fresh,
) {
  if (selected.length + fresh.length > maxManifestFiles) {
    return SelectionLimit.files;
  }
  int total = 0;
  for (final FileItem f in selected) {
    total += f.size;
  }
  for (final FileItem f in fresh) {
    total += f.size;
  }
  if (total > maxDeclaredTransferBytes) return SelectionLimit.bytes;
  // The third limit the receiver enforces, asked here with the other two. A
  // path may be 4 KB deep, so three thousand legal ones can outgrow the body
  // the manifest travels in — and that came back as a bare HTTP 413, which
  // names nothing the user can act on.
  final int body =
      manifestBodyBytes(selected) +
      manifestBodyBytes(fresh) -
      manifestEnvelopeBytes;
  return body > maxPrepareBodyBytes ? SelectionLimit.names : null;
}

class FileSnapshot {
  final String sourcePath;
  final String relativePath;

  const FileSnapshot({required this.sourcePath, required this.relativePath});
}

List<FileSnapshot> snapshotFiles(Iterable<FileItem> files) => files
    .where((file) => file.sourcePath != null)
    .map(
      (file) => FileSnapshot(
        sourcePath: file.sourcePath!,
        relativePath: file.relativePath,
      ),
    )
    .toList(growable: false);

Future<({List<FileItem> files, int missing})> restoreFileSnapshot(
  Iterable<FileSnapshot> snapshot,
) async {
  final List<FileItem> restored = [];
  int missing = 0;
  for (final FileSnapshot saved in snapshot) {
    final File file = File(saved.sourcePath);
    try {
      final FileStat stat = await file.stat();
      if (stat.type != FileSystemEntityType.file) {
        missing++;
        continue;
      }
      restored.add(
        FileItem(
          id: _uuid.v4(),
          relativePath: saved.relativePath,
          size: stat.size,
          sourcePath: saved.sourcePath,
          modified: stat.modified,
        ),
      );
    } catch (e) {
      missing++;
      myPrint('cannot restore ${saved.sourcePath}: $e');
    }
  }
  return (files: restored, missing: missing);
}

// Make a manifest path safe to write. Returns null when the path cannot be
// trusted at all — absolute paths and any '..' are refused outright rather than
// stripped, because a mangled path is a broken transfer, not a fixed one.
String? sanitizeRelPath(String raw) {
  if (raw.isEmpty || utf8.encode(raw).length > maxPathUtf8Bytes) return null;
  if (raw.startsWith('/') || RegExp(r'^[a-zA-Z]:').hasMatch(raw)) {
    return null;
  }

  final List<String> parts = [];
  // '/' is the separator on the wire, whatever the two ends run. A backslash is
  // refused below with the rest of the non-portable characters, not quietly
  // turned into a second separator.
  for (final String segment in raw.split('/')) {
    if (segment.isEmpty || segment == '.') continue;
    if (segment == '..') return null;
    // Reject lossy or non-portable names instead of silently mapping two
    // different manifest entries onto the same destination.
    if (_windowsForbidden.hasMatch(segment) ||
        endsBlank(segment) ||
        isComponentTooLong(segment)) {
      return null;
    }
    if (isReservedName(segment)) return null;
    parts.add(segment);
    if (parts.length > maxPathDepth) return null;
  }
  return parts.isEmpty ? null : parts.join('/');
}

// Windows drops a trailing dot or space when it creates the file, so the name
// that arrives is not the name in the manifest, and two entries that differ
// only there would land on one file.
bool endsBlank(String segment) => segment.endsWith('.') || segment.endsWith(' ');

// A device name is taken whatever follows it, so 'con.txt' is reserved too.
bool isReservedName(String segment) =>
    _reservedNames.contains(segment.split('.').first.toLowerCase());

// One name against both limits. Whichever end of the transfer is stricter for
// this particular name is the one that decides.
bool isComponentTooLong(String segment) =>
    segment.length > maxPathComponentChars ||
    utf8.encode(segment).length > maxPathComponentBytes;

// The name of the archive a batch is packed into. A folder gives its own name,
// because "Photos.zip" is the thing the user picked and the thing they will
// look for; anything else is stamped with the moment it was made, which is all
// that tells two archives of loose files apart. A folder name with no room left
// for ".zip" takes the stamp as well — the name has to reach the far end, and
// the far end measures it like any other.
String zipArchiveName(List<FileItem> files, DateTime now) {
  final Set<String> tops = {
    for (final FileItem file in files)
      if (file.relativePath.contains('/'))
        file.relativePath.split('/').first
      else
        '',
  };
  if (tops.length == 1 && tops.first.isNotEmpty) {
    final String named = '${tops.first}.zip';
    if (!isComponentTooLong(named)) return named;
  }
  return 'EasySend-${stampName(now)}.zip';
}

// Files that are already compressed, by the only thing an archiver has to go
// on. Deflating a JPEG or an MP4 again costs minutes of processor and gives
// back a percent or two, and on a phone those minutes are battery.
const Set<String> alreadyCompressedTypes = {
  '.jpg', '.jpeg', '.png', '.gif', '.webp', '.heic', '.heif', '.avif',
  '.mp4', '.mov', '.mkv', '.avi', '.m4v', '.webm', '.3gp',
  '.mp3', '.aac', '.m4a', '.ogg', '.opus', '.flac', '.wma',
  '.zip', '.gz', '.bz2', '.xz', '.7z', '.rar', '.zst', '.apk', '.jar',
  '.docx', '.xlsx', '.pptx', '.odt', '.ods', '.odp', '.epub',
};

// The kinds of file a gallery shows, by the only thing the receiving end has to
// go on.
//
// Deliberately its own set rather than a slice of alreadyCompressedTypes, which
// looks close enough to share: that one answers what an archiver may as well
// store as it is, and holds documents and archives no gallery has a use for.
// The two must be free to disagree, and '.bmp' is where they already do — a
// gallery shows it, an archiver still gets a third off it.
const Set<String> galleryMediaTypes = {
  '.jpg', '.jpeg', '.png', '.gif', '.webp', '.bmp', '.heic', '.heif', '.avif',
  '.mp4', '.mov', '.mkv', '.avi', '.m4v', '.webm', '.3gp',
};

// Where the pictures and videos of a finished transfer actually landed, for the
// media scan to register.
//
// Only files this transfer wrote itself. A file kept because its name was taken
// already belongs to the user — it carries no destination of its own (see the
// finish path in net_server) — and one that never arrived has nothing to scan.
List<String> receivedMediaPaths(Iterable<FileItem> files) {
  final List<String> paths = <String>[];
  for (final FileItem file in files) {
    final String? destination = file.destinationPath;
    if (!file.done || destination == null || destination.isEmpty) continue;
    if (galleryMediaTypes.contains(p.extension(destination).toLowerCase())) {
      paths.add(destination);
    }
  }
  return paths;
}

// Let a gallery see the pictures and videos that just arrived. Android only:
// nothing else has a media index to tell.
//
// Best-effort by design. The files are on disk whichever way this goes, and a
// scan that fails must not cost a transfer its outcome.
Future<void> scanReceivedMedia(Iterable<FileItem> files, {bool? android}) async {
  if (!(android ?? Platform.isAndroid)) return;
  if (xdef['Show in the gallery'] != 'true') return;
  final List<String> paths = receivedMediaPaths(files);
  if (paths.isEmpty) return;
  try {
    await _androidChannel.invokeMethod<bool>('scanMedia', {'paths': paths});
  } catch (e) {
    myPrint('cannot add the received files to the gallery: $e');
  }
}

// Whether a file goes into the archive as it is instead of being compressed.
// Two reasons, and either is enough: it is a kind of file that will not get
// smaller, or it is large enough that compressing it would have to be done in
// memory (see zipDeflateMaxBytes).
bool zipStoresAsIs(String name, int size) =>
    size > zipDeflateMaxBytes ||
    alreadyCompressedTypes.contains(p.extension(name).toLowerCase());

// Why a path was refused, when the answer is worth telling the user apart from
// the rest. Length is the one refusal that is nobody's mistake — a name simply
// grew past what a filesystem will hold — so it gets said in those words.
bool isPathTooLong(String raw) {
  if (utf8.encode(raw).length > maxPathUtf8Bytes) return true;
  final List<String> parts = raw
      .split('/')
      .where((String segment) => segment.isNotEmpty && segment != '.')
      .toList();
  return parts.length > maxPathDepth || parts.any(isComponentTooLong);
}

// Which of the rules above a name broke, asked only once the name is known to
// be refused. Order matters: length cannot be repaired by anything, so it wins
// over a backslash that could otherwise have been offered a dash.
PickProblem classifyRefusal(String raw, {int size = 0}) {
  if (size > maxDeclaredFileBytes) return PickProblem.tooLarge;
  if (isPathTooLong(raw)) return PickProblem.tooLong;
  if (raw.contains(r'\')) return PickProblem.backslash;
  if (_blamed(raw, isReservedName) != null) return PickProblem.reserved;
  if (_blamed(raw, endsBlank) != null) return PickProblem.trailingBlank;
  return PickProblem.notPortable;
}

// Which part of the path is the one to rename. A folder carries its own name
// into every file under it, so one bad folder refuses a whole album and the
// list alone does not say which of the names on it is at fault. Null when the
// path as a whole is what broke, and nothing narrower can be pointed at.
String? blamedSegment(String raw, PickProblem problem) => switch (problem) {
  PickProblem.tooLarge || PickProblem.backslash => null,
  PickProblem.tooLong => _blamed(raw, isComponentTooLong),
  PickProblem.reserved => _blamed(raw, isReservedName),
  PickProblem.trailingBlank => _blamed(raw, endsBlank),
  PickProblem.notPortable => _blamed(raw, _windowsForbidden.hasMatch),
};

// The first segment a rule refuses, skipping the ones sanitizeRelPath drops
// before it ever asks: they are not what the name was refused for.
String? _blamed(String raw, bool Function(String segment) refuses) {
  for (final String segment in raw.split('/')) {
    if (segment.isEmpty || segment == '.' || segment == '..') continue;
    if (refuses(segment)) return segment;
  }
  return null;
}

// The one refusal worth offering a repair for. Everything else on that list is
// either dangerous or genuinely impossible; a backslash is only ambiguous, and
// a dash carries the name across without inventing a folder. Offered, never
// applied on its own: the file arrives under a name its owner did not choose.
String repairBackslashes(String relativePath) =>
    relativePath.replaceAll(r'\', '-');

// Full lexical destination for a manifest entry. Filesystem containment is
// checked separately immediately before any directory/file operation.
Future<String?> resolveInside(String baseDir, String relPath) async {
  final String? safe = sanitizeRelPath(relPath);
  if (safe == null) return null;
  final String full = p.normalize(p.join(baseDir, safe));
  final String base = p.normalize(baseDir);
  if (!p.isWithin(base, full)) return null;
  return full;
}

String pathEqualityKey(String path, {bool? windows}) {
  final String normalized = p.normalize(path);
  return (windows ?? Platform.isWindows)
      ? normalized.toLowerCase()
      : normalized;
}

class DestinationPlanException implements Exception {
  final String reason;
  const DestinationPlanException(this.reason);

  @override
  String toString() => reason;
}

// Where a manifest is going to land, and which of its names are already taken.
//
// The occupied set is what the incoming question is asked about: it is the
// files whose own name is on disk already, whatever the mode does about that.
class DestinationPlan {
  final Map<String, String> paths;
  final Set<String> occupied;

  const DestinationPlan({required this.paths, required this.occupied});
}

// Reserve every destination before consent. Names already on disk and names
// allocated earlier in this same manifest participate in one collision set.
//
// `mode` decides what a taken name means. Copies step aside and take the next
// free ' (n)'; the other two aim at the name itself — one to write over it, one
// not to write at all — and only fall back to a free name when this very
// manifest has already claimed it, because two entries of one transfer must
// never be planned onto one path.
Future<DestinationPlan> buildDestinationPlan(
  String baseDir,
  List<FileItem> files, {
  ConflictMode mode = ConflictMode.copies,
  bool? windows,
}) async {
  final Set<String> ids = {};
  final List<String> safePaths = [];
  for (final FileItem file in files) {
    if (file.id.isEmpty || !ids.add(file.id)) {
      throw const DestinationPlanException('duplicate or empty file id');
    }
    final String? safe = sanitizeRelPath(file.relativePath);
    if (safe == null || file.size < 0) {
      throw const DestinationPlanException('invalid file path or size');
    }
    safePaths.add(safe);
  }

  // A file cannot also be the directory required by another entry. Manifest
  // paths always carry '/', so the comparison must not go through the host's
  // separator: normalizing them would give '\' on Windows and match nothing.
  //
  // Asked as a prefix lookup, not pairwise. Comparing every entry with every
  // other one cost nine million comparisons at the manifest limit — with the
  // case folding recomputed inside the inner loop — and all of it runs
  // synchronously inside the prepare handler, before the consent question is
  // even shown. Each entry now only asks whether one of its own parents is
  // itself an entry, which is the same question.
  final bool foldCase = windows ?? Platform.isWindows;
  final List<String> keys = foldCase
      ? [for (final String path in safePaths) path.toLowerCase()]
      : safePaths;
  final Set<String> keySet = keys.toSet();
  for (final String key in keys) {
    for (
      int cut = key.indexOf('/');
      cut >= 0;
      cut = key.indexOf('/', cut + 1)
    ) {
      if (keySet.contains(key.substring(0, cut))) {
        throw const DestinationPlanException('file/directory path conflict');
      }
    }
  }

  final Set<String> reserved = {};
  final Map<String, String> result = {};
  final Set<String> occupied = {};
  for (int i = 0; i < files.length; i++) {
    final String? full = await resolveInside(baseDir, safePaths[i]);
    if (full == null) {
      throw const DestinationPlanException('path escapes receive directory');
    }
    final String key = pathEqualityKey(full, windows: windows);
    // A name this very manifest has already claimed is not a name that was
    // here before: the transfer is colliding with itself, and that is what the
    // ' (n)' fallback below is for whatever the mode.
    final bool mine = reserved.contains(key);
    if (mode != ConflictMode.copies && !mine) {
      final FileSystemEntityType holder = await FileSystemEntity.type(
        full,
        followLinks: false,
      );
      // Only a plain file is a name the question was about. All three answers
      // talk about the user's *files* — put beside, written over, left alone —
      // and none of them can be carried out against a folder or a link: a
      // rename will not go over a directory, and "keep what is here" would be
      // keeping something this transfer was never going to touch. Such a name
      // steps aside to the next free one in every mode, exactly as `copies`
      // does, instead of being aimed at and refused later by the containment
      // check, which used to take the whole manifest down with it.
      if (holder == FileSystemEntityType.notFound ||
          holder == FileSystemEntityType.file) {
        if (holder == FileSystemEntityType.file) occupied.add(files[i].id);
        reserved.add(key);
        result[files[i].id] = full;
        continue;
      }
    }
    final String? free = await uniquePath(
      full,
      reserved: reserved,
      windows: windows,
    );
    if (free == null) {
      throw const DestinationPlanException('no free destination name');
    }
    // Whether something holds the name is asked without a second look at the
    // disk: uniquePath returns the name it was given when nothing does, and
    // anything else means something does. A stat per file is what this loop is
    // careful about — 3000 of them cost 281 ms before the question is even
    // shown. What holds it is only asked when something does, which is rare and
    // costs one stat per collision rather than one per file: a folder or a link
    // is not a file the user can be asked about (see the branch above).
    if (!mine && free != full && await _fileHolds(full)) {
      occupied.add(files[i].id);
    }
    result[files[i].id] = free;
  }
  return DestinationPlan(paths: result, occupied: occupied);
}

// The receive root, made and canonicalized once so that every destination in a
// session can be measured against the same answer. Asking the filesystem again
// for every file cost 46 us a call — 281 ms on a manifest of 3000 files, spent
// before the consent dialog even appeared.
Future<String?> resolveReceiveRoot(String baseDir) async {
  try {
    await Directory(baseDir).create(recursive: true);
    return await Directory(baseDir).resolveSymbolicLinks();
  } catch (e) {
    myPrint('cannot resolve $baseDir: $e');
    return null;
  }
}

// Reject links below the configured root and verify the resolved parent stays
// inside it. Dart has no portable atomic O_NOFOLLOW open; callers therefore
// invoke this at prepare and immediately before open/rename. A hostile local
// process can still race those calls on platforms without a no-follow API.
Future<bool> ensureSafeDestination(
  String baseDir,
  String destination, {
  bool createParents = false,
  // The root as resolved once for this session. Passing it also makes the
  // check stricter: a root swapped underneath a running transfer no longer
  // matches, and every destination below it is refused.
  String? resolvedRoot,
}) async {
  final String? root = resolvedRoot ?? await resolveReceiveRoot(baseDir);
  if (root == null) return false;
  final String relative = p.relative(destination, from: baseDir);
  if (relative == '.' ||
      p.isAbsolute(relative) ||
      relative == '..' ||
      relative.startsWith('..${p.separator}')) {
    return false;
  }

  String cursor = root;
  final List<String> components = p.split(relative);
  for (int i = 0; i < components.length - 1; i++) {
    cursor = p.join(cursor, components[i]);
    FileSystemEntityType type = await FileSystemEntity.type(
      cursor,
      followLinks: false,
    );
    if (type == FileSystemEntityType.link ||
        type == FileSystemEntityType.file) {
      return false;
    }
    if (type == FileSystemEntityType.notFound) {
      if (!createParents) return true;
      await Directory(cursor).create();
      type = await FileSystemEntity.type(cursor, followLinks: false);
      if (type != FileSystemEntityType.directory) return false;
    }
    final String resolved = await Directory(cursor).resolveSymbolicLinks();
    if (resolved != root && !p.isWithin(root, resolved)) return false;
  }

  // Below the resolved parent, not below the root: a nested destination has to
  // be checked where it actually lands.
  final String finalPath = p.join(cursor, components.last);
  final FileSystemEntityType finalType = await FileSystemEntity.type(
    finalPath,
    followLinks: false,
  );
  if (finalType == FileSystemEntityType.link ||
      finalType == FileSystemEntityType.directory) {
    return false;
  }
  final String parent = await Directory(
    p.dirname(finalPath),
  ).resolveSymbolicLinks();
  return parent == root || p.isWithin(root, parent);
}

// Where the Android side puts a copy of a picked document it could not hand
// over as a plain file. Kept in step with `MainActivity.copyToCache` by name:
// getTemporaryDirectory() is that Activity's `cacheDir`, and `picked` is the
// subdirectory it makes inside it. Every copy gets a directory of its own under
// that — two documents may share a display name — so this is the root of a
// tree, not the folder the copies sit in.
const String pickedCopiesDirName = 'picked';

Future<String?> pickedCopiesRoot() async {
  if (!Platform.isAndroid) return null;
  try {
    final Directory temporary = await getTemporaryDirectory();
    return p.join(temporary.path, pickedCopiesDirName);
  } catch (e) {
    myPrint('cannot resolve the picked copies directory: $e');
    return null;
  }
}

// Where a ZIP send builds its archive: the temporary directory, on every
// platform this time — the archive is the app's file from the moment it is
// created until the transfer that made it is over.
//
// Named after the app, because off Android that temporary directory is /tmp and
// belongs to everyone. A plain 'zip' there would be a name anybody could be
// using, and the once-a-launch sweep deletes this directory whole.
const String zipStagingDirName = 'easysend-zip';

Future<String?> zipStagingRoot() async {
  try {
    final Directory temporary = await getTemporaryDirectory();
    return p.join(temporary.path, zipStagingDirName);
  } catch (e) {
    myPrint('cannot resolve the archive directory: $e');
    return null;
  }
}

// The clipboard travels as a file and nothing else: the protocol carries files,
// so the only thing the two ends have to agree on is the name. Anything named
// like this arrives as an ordinary text file wherever files land, and the
// receiver additionally puts what is inside it into its own clipboard.
//
// Saved beside the received files, in a subfolder of its own, and kept: what
// was in the clipboard is often the only copy of it, and a folder the user can
// open is where it stays findable after the send. Nothing sweeps this one.
const String clipboardDirName = 'clipboard';

Future<String?> clipboardSaveRoot() async {
  if (xvRecvDir.isEmpty) return null;
  return p.join(xvRecvDir, clipboardDirName);
}

// x.20260807-143007.txt — one letter and the moment it was taken, so two of
// them in one selection are told apart by the only thing that differs. Short on
// purpose: it is read off a phone screen.
String clipboardFileName(DateTime now) => 'x.${stampName(now)}.txt';

// What it is called inside the transfer. The folder travels with the file — a
// path is the only structure this protocol has — and it is the better half of
// the mark: a file of somebody's own would have to sit in a top-level folder
// named exactly this to be taken for a clipboard.
String clipboardSendPath(String fileName) => '$clipboardDirName/$fileName';

final RegExp _clipboardName = RegExp(r'^x\.\d{8}-\d{6}\.txt$');

// A file this app made out of somebody's clipboard, by its path alone. Only at
// the top of a transfer: the same thing deeper inside a sent folder belongs to
// that folder and is none of the receiver's business.
bool isClipboardFile(String relativePath) {
  final int slash = relativePath.indexOf('/');
  return slash > 0 &&
      relativePath.substring(0, slash) == clipboardDirName &&
      _clipboardName.hasMatch(relativePath.substring(slash + 1));
}

// A batch that is nothing but clipboard files. A transfer of one is a clipboard
// and is treated as one; a batch that merely carries one among other files is a
// batch of files, and nothing about it changes.
bool isClipboardOnly(Iterable<FileItem> files) =>
    files.isNotEmpty &&
    files.every((FileItem file) => isClipboardFile(file.relativePath));

// The clipboard file of a finished receive, if one landed here. The last one
// wins: a batch with two of them ends with the newer text in the clipboard,
// which is the same answer as copying them one after the other.
//
// Landing here is more than being done. A file whose name was already taken and
// whose owner said to keep what is here counts as done — the transfer has
// nothing left to do about it — and nothing of it was written: its destination
// is the user's own file, or none at all. Reading that one would paste the
// receiver's existing file over its own clipboard on the strength of a transfer
// that never delivered anything.
FileItem? clipboardArrival(Iterable<FileItem> files) {
  FileItem? found;
  for (final FileItem file in files) {
    if (file.done &&
        file.destinationPath != null &&
        isClipboardFile(file.relativePath)) {
      found = file;
    }
  }
  return found;
}

// How far the stamp may be walked forward to find a name nothing holds. A
// second per attempt, so this is a minute of taps in the same second.
const int _clipboardNameTries = 60;

final RegExp _contentUri = RegExp(r'^content://\S+$');

// Whether what came back from the clipboard is not text at all.
//
// Android does not answer "no text": asked for text/plain it coerces whatever
// is there, and a copied image comes back as the string "content://media/…" —
// the URI of the picture, not the picture and not text anybody meant to send.
// A link the user actually copied is http(s) and is text; only Android's own
// scheme, on its own line and with nothing around it, is this.
bool isNonTextClipboard(String text) => _contentUri.hasMatch(text.trim());

// Whether this very text is already in the selection as a clipboard file.
//
// A double tap on the button is one clipboard and not two: the second file
// would be an identical copy, sent twice and then kept in the folder for good,
// since nothing sweeps that one. Different text is a second clipboard and goes
// in as one — copy a link, add it, copy another, add that too.
Future<bool> clipboardAlreadyPicked(
  String text,
  Iterable<FileItem> selected,
) async {
  final int length = utf8.encode(text).length;
  for (final FileItem item in selected) {
    final String? source = item.sourcePath;
    if (source == null || !isClipboardFile(item.relativePath)) continue;
    // The size is free and settles it nearly every time; the file is only read
    // when it could still be the same text.
    if (item.size != length) continue;
    try {
      if (await File(source).readAsString() == text) return true;
    } catch (e) {
      // Unreadable or no longer there: it cannot be shown to be the same text,
      // and refusing the new one on that would lose what the user just copied.
      myPrint('cannot compare $source with the clipboard: $e');
    }
  }
  return false;
}

// Texts a press is in the middle of saving. The duplicate check above reads the
// selection, and until a press has got as far as adding its item there is
// nothing in there to recognise: a second press meanwhile would write an
// identical file, send it twice and leave it in the folder for good, which is
// the very thing that check exists to prevent. The button shows nothing while
// it works, so a second press is the natural thing to do.
final Set<String> _clipboardBeingPicked = <String>{};

// Whether this press may go on and save the text. False means the same text is
// already in the selection or already on its way there, which is one clipboard
// either way and gets the one answer: duplicates skipped.
//
// The claim is what makes this right; taking it before the first await is only
// thrift, saving the second press a disk read it would answer the same way.
Future<bool> claimClipboardText(
  String text,
  Iterable<FileItem> selected,
) async {
  if (!_clipboardBeingPicked.add(text)) return false;
  if (await clipboardAlreadyPicked(text, selected)) {
    _clipboardBeingPicked.remove(text);
    return false;
  }
  return true;
}

// Let the text go once it is in the selection — or once the press has failed,
// so that a save nobody could write is not locked out for the rest of the run.
void releaseClipboardText(String text) => _clipboardBeingPicked.remove(text);

// Text on its way out: the clipboard as a file the send can pick up. Returns
// the path, or null when there is nowhere to write it.
//
// Never over a file that is already there. The stamp counts in seconds and two
// taps fit inside one: the second write would replace text the selection is
// still pointing at — silently sending something else under an entry the user
// added for the first one, or failing the transfer on "A file changed on disk"
// when the two texts differ in length. The name walks forward a second at a
// time until it is free; being a second ahead of the clock is a label, not a
// claim about when it was copied.
Future<String?> writeClipboardFile(
  String text,
  DateTime now, {
  Future<String?> Function() rootOf = clipboardSaveRoot,
}) async {
  final String? root = await rootOf();
  if (root == null) return null;
  try {
    await Directory(root).create(recursive: true);
    DateTime stamp = now;
    File file = File(p.join(root, clipboardFileName(stamp)));
    for (int tries = 0; tries < _clipboardNameTries; tries++) {
      if (!await file.exists()) break;
      stamp = stamp.add(const Duration(seconds: 1));
      file = File(p.join(root, clipboardFileName(stamp)));
    }
    // A minute of them and every name taken: overwriting the oldest of the run
    // is better than refusing to send what the user just copied.
    await file.writeAsString(text, flush: true);
    return file.path;
  } catch (e) {
    myPrint('cannot save the clipboard: $e');
    return null;
  }
}

// Text that arrived: the file is already published under its own name, and this
// is the second half of the promise — it is in the clipboard as well. Says
// whether it got there, because that is what the user is told afterwards.
Future<bool> copyArrivedClipboard(FileItem file) async {
  final String? path = file.destinationPath;
  if (path == null) return false;
  try {
    final File arrived = File(path);
    final int length = await arrived.length();
    // A file that is only named like a clipboard copy: it stays on disk as the
    // plain file it is, and nothing is read into memory for it. An empty one is
    // refused for the opposite reason — pasting it would wipe whatever the user
    // has in the clipboard and put nothing in its place.
    if (length == 0 || length > maxClipboardBytes) return false;
    final String text = utf8.decode(
      await arrived.readAsBytes(),
      allowMalformed: true,
    );
    await Clipboard.setData(ClipboardData(text: text));
    return true;
  } catch (e) {
    // Android may refuse the clipboard to an app that is not in front. The file
    // is already where it belongs, so this is a line in the log and no more.
    myPrint('cannot put the received text in the clipboard: $e');
    return false;
  }
}

// Whether all the app ever had of this file is a copy of its own.
//
// A document on internal storage arrives as a plain path and is the user's own
// file. Anything else — a cloud provider, an SD card, a share from another app —
// only comes as a stream, and the native side copies it into the app's cache to
// have something dart:io can read. Deleting that after a move would remove the
// app's own scratch file, leave the user's file exactly where it was, and report
// it as the original being gone.
bool isAppOwnedCopy(String sourcePath, String? copiesRoot) =>
    copiesRoot != null && p.isWithin(copiesRoot, sourcePath);

// Those copies are nobody's afterwards: a couple of picked videos leave
// gigabytes in the cache for good. Swept once per run rather than after each
// transfer, because a copy may still be sitting in the picked list — and that
// list does not survive a restart, so by the next one nothing refers to them.
//
// "Once per run" means once per launch of the app, not once per process: on
// Android the process outlives an exit, so both flags are cleared on the way
// out and the next launch sweeps again.
//
// The archives a ZIP send builds go the same way and for the same reason: a
// transfer removes its own, and a process that was killed mid-send leaves one
// behind that nothing else will ever ask about.
bool _copiesSwept = false;

Future<void> sweepScratchOnce() async {
  if (_copiesSwept) return;
  _copiesSwept = true;
  for (final String? root in [
    await pickedCopiesRoot(),
    await zipStagingRoot(),
  ]) {
    if (root == null) continue;
    try {
      final Directory scratch = Directory(root);
      if (await scratch.exists()) await scratch.delete(recursive: true);
    } catch (e) {
      myPrint('cannot sweep $root: $e');
    }
  }
}

// Remove a file without making a failure anyone's problem. Says whether it is
// gone: a file that was already missing counts as gone, since the point is the
// state afterwards and not who removed it.
Future<bool> deleteQuietly(File file) async {
  try {
    if (await file.exists()) await file.delete();
    return true;
  } catch (e) {
    myPrint('cannot delete ${file.path}: $e');
    return false;
  }
}

String incompleteSessionDirectory(String baseDir, String sessionId) =>
    p.join(baseDir, '$incompleteDirPrefix$sessionId');

String incompleteFilePath(String baseDir, String sessionId, int index) =>
    p.join(incompleteSessionDirectory(baseDir, sessionId), '$index.part');

// Where this run states, outside anything a transfer can write to, that a
// session directory is its own. Null when the config directory is not resolved
// yet: without a place to record ownership there is no safe way to create
// state we would later have to recognise.
String? _sessionRecordPath(String sessionId) {
  if (xvConfigDir.isEmpty || !_safeSessionId.hasMatch(sessionId)) return null;
  return p.join(
    xvConfigDir,
    _sessionRegistryDir,
    '$sessionId$_sessionRecordSuffix',
  );
}

// Written before the directory exists. A crash in between leaves a record
// pointing at nothing, which the next sweep drops; the other order would leave
// a directory nobody claims and nobody ever deletes.
Future<bool> _recordIncompleteSession(
  String sessionId,
  String directory,
) async {
  final String? recordPath = _sessionRecordPath(sessionId);
  if (recordPath == null) {
    myPrint('cannot own an incomplete session for id "$sessionId"');
    return false;
  }
  final File record = File(recordPath);
  try {
    if (await record.exists() &&
        (await record.readAsString()).trim() == directory) {
      return true;
    }
    await record.parent.create(recursive: true);
    await record.writeAsString('$directory\n', flush: true);
    return true;
  } catch (e) {
    myPrint('cannot record incomplete session $directory: $e');
    return false;
  }
}

Future<bool> ensureIncompleteSessionDirectory(
  String baseDir,
  String sessionId, {
  required String resolvedRoot,
}) async {
  final String directory = incompleteSessionDirectory(baseDir, sessionId);
  if (!await _recordIncompleteSession(sessionId, directory)) return false;
  final String markerPath = p.join(directory, _incompleteOwnerFile);
  if (!await ensureSafeDestination(
    baseDir,
    markerPath,
    createParents: true,
    resolvedRoot: resolvedRoot,
  )) {
    return false;
  }
  // The marker only ever refuses: it stops us writing parts into a directory
  // that is not the one this session made. It never authorises a deletion —
  // the registry record does that, and a sender cannot reach the registry.
  final File marker = File(markerPath);
  try {
    if (await marker.exists()) {
      return await marker.readAsString() == _incompleteOwnerMagic;
    }
    await marker.writeAsString(_incompleteOwnerMagic, flush: true);
    return true;
  } catch (e) {
    myPrint('cannot mark incomplete session $directory: $e');
    return false;
  }
}

// Whether the directory is gone afterwards. A record we cannot act on yet —
// storage permission missing, folder unmounted — keeps its entry so a later
// run tries again.
Future<bool> _removeOwnedSessionDirectory(String directory) async {
  if (!p.basename(directory).startsWith(incompleteDirPrefix)) return true;
  try {
    final FileSystemEntityType type = await FileSystemEntity.type(
      directory,
      followLinks: false,
    );
    // Anything but a real directory at our own path is not ours to delete: a
    // link is never followed, and a file there is not the state we wrote.
    if (type != FileSystemEntityType.directory) return true;
    await Directory(directory).delete(recursive: true);
    return true;
  } catch (e) {
    myPrint('cannot delete orphan session $directory: $e');
    return false;
  }
}

// The receiver's own cleanup when a session ends: the same removal, and the
// ownership record goes with it.
Future<void> discardIncompleteSession(String baseDir, String sessionId) async {
  final String? recordPath = _sessionRecordPath(sessionId);
  if (recordPath == null) return;
  if (await _removeOwnedSessionDirectory(
    incompleteSessionDirectory(baseDir, sessionId),
  )) {
    await deleteQuietly(File(recordPath));
  }
}

// Once per run, which is what SPEC 7 asks for: a killed process leaves owned
// incomplete-session directories behind and nothing else will remove them.
// Tying it to the receive server instead meant a full recursive walk of the
// user's Downloads folder every time the app came back to the screen.
bool _orphansSwept = false;

Future<void> sweepOrphanSessionsOnce() async {
  if (_orphansSwept) return;
  _orphansSwept = true;
  await cleanupOrphanSessions();
}

// Whether this launch has already done its once-a-launch cleaning.
@visibleForTesting
bool get sweepsDone => _copiesSwept && _orphansSwept;

// Everything an exit is supposed to take with it. On the desktop the process
// ends and this costs nothing; on Android the Activity goes and the engine
// stays in Application, so without this the next launch inherits the finished
// transfers of the last one and never sweeps the cache again.
void clearSessionState() {
  _copiesSwept = false;
  _orphansSwept = false;
  // Finished ones only. An outgoing send is not cancelled by an exit — on
  // Android the process carries it on — and a transfer still writing progress
  // into a session nothing lists any more would be work with no way to see it
  // or stop it. It leaves with its own last tick, like any other.
  xvTransfers.removeWhere((TransferSession t) => !t.isRunning);
  transfersChanged();
}

// Startup recovery deletes the session directories this run's predecessors
// recorded as their own, wherever they are: the record holds an absolute path,
// so a folder that has since stopped being the receive folder is still swept.
// Must run before the receive server can open a session — a live session's
// directory is recorded too, and here that is indistinguishable from a leftover.
Future<void> cleanupOrphanSessions() async {
  if (xvConfigDir.isEmpty) return;
  final Directory registry = Directory(
    p.join(xvConfigDir, _sessionRegistryDir),
  );
  try {
    if (!await registry.exists()) return;
    await for (final FileSystemEntity entity in registry.list(
      recursive: false,
      followLinks: false,
    )) {
      if (entity is! File || !entity.path.endsWith(_sessionRecordSuffix)) {
        continue;
      }
      final String directory = (await entity.readAsString()).trim();
      if (directory.isNotEmpty &&
          !await _removeOwnedSessionDirectory(directory)) {
        continue;
      }
      await deleteQuietly(entity);
    }
  } catch (e) {
    // An unreadable registry is not a reason to fail startup.
    myPrint('cannot sweep incomplete sessions: $e');
  }
}

// A collision suffix must not push a name that only just fitted over the limit
// the sender validated it against. The stem gives up whole characters — code
// points, so a surrogate pair is never cut in half — until the finished name
// fits both counts again. Null when even an empty stem does not help — the
// extension alone is oversized — and then there is no such name to offer.
String? _fitComponent(String stem, String suffix, String ext) {
  String candidate = '$stem$suffix$ext';
  if (!isComponentTooLong(candidate)) return candidate;
  final List<int> runes = stem.runes.toList();
  for (int end = runes.length - 1; end >= 0; end--) {
    candidate = '${String.fromCharCodes(runes.take(end))}$suffix$ext';
    if (!isComponentTooLong(candidate)) return candidate;
  }
  return null;
}

// 'photo.jpg' -> 'photo (1).jpg' when taken. Null when nothing is free: every
// name this returns has been checked and reserved, so a caller may act on it.
// Handing back an unchecked fallback was the same bug in miniature — a name the
// caller believes is free while something already sits there.
Future<String?> uniquePath(
  String fullPath, {
  Set<String>? reserved,
  bool? windows,
}) async {
  Future<bool> unavailable(String candidate) async {
    final String key = pathEqualityKey(candidate, windows: windows);
    return (reserved?.contains(key) ?? false) || await _taken(candidate);
  }

  if (!await unavailable(fullPath)) {
    reserved?.add(pathEqualityKey(fullPath, windows: windows));
    return fullPath;
  }
  final String dir = p.dirname(fullPath);
  final String ext = p.extension(fullPath);
  final String stem = p.basenameWithoutExtension(fullPath);
  for (int i = 1; i < 10000; i++) {
    final String? name = _fitComponent(stem, ' ($i)', ext);
    if (name == null) break;
    final String candidate = p.join(dir, name);
    if (!await unavailable(candidate)) {
      reserved?.add(pathEqualityKey(candidate, windows: windows));
      return candidate;
    }
  }
  // Ten thousand ' (n)' names are all taken. A timestamp is the last thing to
  // try, and it is checked like everything else.
  for (int i = 0; i < 16; i++) {
    // The attempt index keeps two allocations in the same microsecond apart,
    // so a retry can never hand back the name it was just refused.
    final int micros = DateTime.now().microsecondsSinceEpoch;
    final String? name = _fitComponent(
      stem,
      ' ${i == 0 ? micros : '$micros-$i'}',
      ext,
    );
    if (name == null) break;
    final String candidate = p.join(dir, name);
    if (!await unavailable(candidate)) {
      reserved?.add(pathEqualityKey(candidate, windows: windows));
      return candidate;
    }
  }
  myPrint('no free name left for $fullPath');
  return null;
}

// How many times publication may lose the name to somebody else before the
// file is refused. Each loss means an entry appeared between the check and the
// claim, which on a normal machine does not happen twice.
const int _publishAttempts = 8;

// Give a verified part its real name without ever replacing an entry that
// appeared while we were looking. `File.rename` is a clobbering operation: it
// removes whatever holds the destination (documented Dart behaviour), so a
// 'is it free?' check followed by a rename can still destroy a file created in
// between. The name is claimed first with an exclusive create, which fails if
// anybody else already holds it; the rename then only ever replaces our own
// empty placeholder. Returns the name the file actually got, or null when it
// could not be published — the part is left alone for the caller to deal with.
Future<String?> publishVerifiedFile(
  File part,
  String planned, {
  // Containment check for a name this function picks by itself; the caller owns
  // the receive root, so it owns the rule.
  required Future<bool> Function(String candidate) accept,
  Set<String>? reserved,
  bool? windows,
  // Take the planned name whether or not something holds it. Only ever reached
  // with a verified file, and rename() puts it there in one step, so the old
  // file is never gone before the new one is in its place.
  bool replace = false,
}) async {
  if (replace) {
    if (!await accept(planned)) return null;
    try {
      await part.rename(planned);
      return planned;
    } catch (e) {
      // A directory under that name, or a filesystem that will not do it: take
      // a free name below rather than lose a file that already travelled.
      myPrint('cannot write over $planned: $e');
    }
  }
  String? candidate = planned;
  for (int attempt = 0; attempt < _publishAttempts; attempt++) {
    if (candidate == null) return null;
    if (!await accept(candidate)) return null;
    if (await _claimName(candidate)) {
      try {
        await part.rename(candidate);
        return candidate;
      } catch (e) {
        myPrint('cannot publish ${part.path} as $candidate: $e');
        // The placeholder is ours and nothing landed in it.
        await deleteQuietly(File(candidate));
        return null;
      }
    }
    // Lost the race for this name: it belongs to whoever created it.
    reserved?.add(pathEqualityKey(candidate, windows: windows));
    candidate = await uniquePath(planned, reserved: reserved, windows: windows);
  }
  myPrint('no name could be claimed for ${part.path}');
  return null;
}

// The only no-clobber primitive dart:io has. Whoever wins the exclusive create
// owns the name; everybody else sees the entry and picks another. It fails on a
// directory or a link there too, which is exactly the answer we want.
Future<bool> _claimName(String path) async {
  try {
    await File(path).create(exclusive: true);
    return true;
  } catch (e) {
    return false;
  }
}

Future<bool> _taken(String path) async =>
    await FileSystemEntity.type(path, followLinks: false) !=
    FileSystemEntityType.notFound;

// Whether a plain file sits on this name, as against a folder, a link or
// nothing at all. What the incoming question counts: the answers are about the
// user's files and can only be carried out against one.
Future<bool> _fileHolds(String path) async =>
    await FileSystemEntity.type(path, followLinks: false) ==
    FileSystemEntityType.file;
