// Every handler here answers with `return _json(...)` or `return _status(...)`
// as the last thing it does inside a try. That is deliberate: writing the
// answer must stay outside the reach of the catch above it. Awaiting it would
// hand a broken connection to those catch blocks — in _upload the wide
// `catch (error)` would then delete a .part file that arrived whole and log a
// write failure that never happened.
// ignore_for_file: unawaited_return_in_try_block

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:path/path.dart' as p;
import 'package:uuid/uuid.dart';

import 'android_helpers.dart';
import 'control_body.dart';
import 'globals.dart';

enum _ReceivePhase {
  ready,
  uploading,
  verifying,
  awaitingVerification,
  finishing,
  cancelled,
}

// Why this process cannot claim to be receiving. `transition` is the one that
// is not about the listener itself: a step of bringing the network up or down
// threw, so what the screen shows and what the sockets are doing may disagree.
enum ReceiveReadinessFailure { folder, port, transition }

class _ProtocolProblem implements Exception {
  final int status;
  final String reason;
  const _ProtocolProblem(this.status, this.reason);
}

abstract interface class ReceiveFileWriter {
  Future<void> write(List<int> chunk);
  Future<void> close();
  Future<void> abort();
}

// Nothing is written for a file the receiver was told to keep its own copy of.
// The bytes are still read, counted and checksummed — the transfer has to look
// and behave exactly like any other one — they simply go nowhere.
class _DiscardingFileWriter implements ReceiveFileWriter {
  const _DiscardingFileWriter();

  @override
  Future<void> write(List<int> chunk) async {}

  @override
  Future<void> close() async {}

  @override
  Future<void> abort() async {}
}

class _IoReceiveFileWriter implements ReceiveFileWriter {
  final IOSink _sink;
  Future<void>? _closeFuture;

  _IoReceiveFileWriter(File file) : _sink = file.openWrite();

  @override
  Future<void> write(List<int> chunk) async {
    _sink.add(chunk);
    // IOSink.add() only queues data. Waiting for flush couples the next network
    // read to the underlying file consumer and bounds the queued byte count.
    await _sink.flush();
  }

  @override
  Future<void> close() => _closeFuture ??= _sink.close();

  @override
  Future<void> abort() async {
    // dart:io does not support cancelling a flush in flight, and closing an
    // IOSink while flush owns it throws. Backpressure limits this wait to one
    // chunk; _upload observes the cancellation before reading another one.
  }
}

ReceiveFileWriter _openReceiveFileWriter(File file) =>
    _IoReceiveFileWriter(file);

// Where the connection says this peer can be reached, written down only once
// the transfer is on. Behind a router nothing else will ever say it: broadcast
// does not cross one, so a trusted device remembered without an address could
// never be sent to.
//
// Applied on acceptance rather than on arrival, because every line of it
// outlives the request. The address and port are persisted, and the manual flag
// keeps the entry in the list for good and has it polled while the app is on
// screen. A transfer the user refused must leave none of that behind.
//
// `wasOnline` is read when the request arrives, not when this runs: a device
// that merely fell quiet while the question stood on screen has not become one
// that only a poll can find.
void learnSenderAddress(
  Device device, {
  required String address,
  required int port,
  required bool wasOnline,
}) {
  // A loopback source is this machine talking to itself — a second copy of the
  // app, or an emulator behind NAT — and dialling it back would reach us.
  if (isReachableAddress(address)) {
    device.address = address;
    device.port = port;
    // Silent until it knocked on the door: discovery is not reaching it, so
    // only a poll will keep it in the list once the transfer is over.
    if (!wasOnline) device.manual = true;
  }
  device.lastSeen = xvNow();
  // Whatever it announced on its way out last time, it is back and talking.
  device.departedAt = null;
}

// Receiving side of a transfer in flight.
class _Incoming {
  final String sessionId;
  // The folder this session was planned for. Settings may point somewhere else
  // by the time a file lands, and every destination here was resolved against
  // this one — checking them against a newer root would refuse them all.
  final String recvDir;
  // The same folder as the filesystem sees it, worked out once.
  final String resolvedRoot;
  final TransferSession transfer;
  final Map<String, FileItem> byId;
  final Map<String, String> finalPaths; // fileId -> destination path
  final Map<String, String> incompletePaths; // fileId -> owned temporary path
  final Map<String, int> progressOffsets; // fileId -> prior manifest bytes
  final Map<String, int> crc = {}; // fileId -> checksum computed here
  // What was answered about names that were already taken, and which files that
  // answer applies to. Both are sets of fileIds rather than one mode, because
  // the answer is about the names the plan found occupied and about nothing
  // else: the rest of the manifest is written the way it always is, whichever
  // of the three was picked.
  final Set<String> kept; // fileIds that are read and checked but not written
  // fileIds that may be written straight over what is there. Only these: a name
  // that was free when the question was asked is a name nobody was asked about,
  // and a file that appears at one while the transfer runs must keep it.
  final Set<String> replaced;
  bool cancelled = false; // set when the user stops the receive
  _ReceivePhase phase = _ReceivePhase.ready;
  String? activeFileId;
  Completer<void>? activeOperation;
  Future<void> Function()? cancelActiveOperation;
  Timer? inactivityTimer;

  _Incoming({
    required this.sessionId,
    required this.recvDir,
    required this.resolvedRoot,
    required this.transfer,
    required this.byId,
    required this.finalPaths,
    required this.incompletePaths,
    required this.progressOffsets,
    this.kept = const <String>{},
    this.replaced = const <String>{},
  });
}

// HTTP receive server. Plain dart:io rather than shelf: six routes need no
// router, and streaming bodies are easier to control directly.
class ReceiveServer {
  final Duration sessionTimeout;
  final Duration uploadIdleTimeout;
  final Duration controlBodyIdleTimeout;
  final Duration controlBodyTotalTimeout;
  final ReceiveFileWriter Function(File file) fileWriterFactory;
  HttpServer? _http;
  _Incoming? _current;
  bool _preparing = false;
  // Bumped by every stop. A prepare parked on the consent question holds no
  // socket, so nothing else tells it that the server it belongs to is gone.
  int _generation = 0;
  // Completed to take that question off the screen along with the server.
  Completer<void>? _consentAbort;

  // The consent question. Production asks the user — a dialog while the app is
  // on screen, a notification when it is not — and a test replaces this to hold
  // the answer back for as long as it needs.
  @visibleForTesting
  Future<(bool, bool, ConflictMode)> Function({
    required String senderName,
    required int fileCount,
    required int totalBytes,
    required int occupied,
  })?
  askUser;

  // The completion notification. A test replaces this to fail it or to hold it
  // open while something else tries to end the same session.
  @visibleForTesting
  Future<void> Function(String text) notifyFinished = notifyTransferFinished;

  // The clipboard of a received clipboard file. A test replaces this because
  // the real one talks to the platform.
  @visibleForTesting
  Future<bool> Function(FileItem file) copyClipboard = copyArrivedClipboard;

  // What a browser is being offered right now, or null when nothing is. Set by
  // the share dialog and cleared when it closes, so the routes below exist only
  // while that window is on screen: the rest of the time the server answers a
  // browser with the same 404 it answers anything else it does not serve.
  //
  // Deliberately not part of the receive session state: a browser downloading
  // from here takes no receive slot, holds no folder and cannot be what
  // _preparing and _current are about. Nothing in this class reads it except
  // the two routes.
  List<WebShareEntry>? webOffer;

  // Set when this process cannot truthfully advertise itself as a receiver.
  ReceiveReadinessFailure? readinessFailure;
  String? readinessError;

  // Told when the listening socket went away on its own, so whoever owns the
  // network state can bring it back. Only that owner knows whether receiving
  // is still wanted at all, so this class does not restart itself.
  void Function()? onListenerLost;

  // A step of the network transition failed somewhere other than here. The
  // listener may even be up, but the sequence that was supposed to bring
  // receiving into a known state did not finish, so readiness stops claiming
  // otherwise until a transition completes. The reason is kept deliberately
  // free of paths and addresses: it is shown on screen in a shipped build.
  void noteTransitionFailure() => _setReadiness(
    ReceiveReadinessFailure.transition,
    'network transition failed',
  );

  // Readiness is what the banner is painted from, so every change of it has to
  // reach the screen — and only a change. Returning to the foreground asks for a
  // start on every resume, and a receiver that was already fine has no news.
  //
  // The one path that used to skip this was the one that finds the listener
  // already bound where it belongs: it cleared the failure and returned, and the
  // banner then stood there describing a problem that was over until some
  // unrelated tick happened to repaint the screen.
  void _setReadiness(ReceiveReadinessFailure? failure, String? error) {
    if (readinessFailure == failure && readinessError == error) return;
    readinessFailure = failure;
    readinessError = error;
    serverStateChanged();
  }

  ReceiveServer({
    this.sessionTimeout = const Duration(seconds: receiveSessionTimeoutSec),
    this.uploadIdleTimeout = const Duration(seconds: networkIdleTimeoutSec),
    this.controlBodyIdleTimeout = const Duration(
      seconds: protocolBodyTimeoutSec,
    ),
    this.controlBodyTotalTimeout = const Duration(
      seconds: protocolBodyTotalTimeoutSec,
    ),
    ReceiveFileWriter Function(File file)? fileWriterFactory,
  }) : fileWriterFactory = fileWriterFactory ?? _openReceiveFileWriter;

  bool get running => _http != null;
  int? get boundPort => _http?.port;

  // Whether the one receive slot is spoken for. Taken from the moment a prepare
  // arrives and held through the consent question, not merely while files are
  // moving: by the time the user is asked, every destination has already been
  // resolved against the receive folder as it was then, and the session will go
  // on writing there whatever the settings say afterwards. Anything that would
  // move the folder underneath a transfer has to ask this, not the transfer
  // list — during consent there is no transfer in it yet.
  bool get receiveSlotHeld => _preparing || _current != null;

  Future<bool> start() async {
    // Existing and newly created folders get the same capability check. A
    // listener already bound on this port must stop if storage disappears or
    // becomes unwritable while the app is away.
    if (!await canWriteInto(xvRecvDir)) {
      _setReadiness(
        ReceiveReadinessFailure.folder,
        'receive folder unavailable',
      );
      if (running) await stop();
      return false;
    }
    // Already listening where the settings point: rebinding would abort the
    // session in flight for nothing. Coming back to the foreground asks for a
    // start on every resume, and an incoming transfer has to survive that.
    if (running && boundPort == currentPort) {
      _setReadiness(null, null);
      return true;
    }
    await stop();
    final int port = currentPort;
    try {
      _http = await HttpServer.bind(
        InternetAddress.anyIPv4,
        port,
        shared: false,
      );
      _setReadiness(null, null);
    } on SocketException catch (e) {
      // Busy port must be visible, not a silent failure to receive.
      _setReadiness(
        ReceiveReadinessFailure.port,
        e.osError?.message ?? e.message,
      );
      myPrint('server bind failed on $port: $readinessError');
      _http = null;
      return false;
    }
    final int generation = _generation;
    _http!.listen(
      _handle,
      onError: (Object e) => myPrint('server error: $e'),
      onDone: () => _listenerClosed(generation),
    );
    myPrint('receive server started on $port');
    serverStateChanged();
    return true;
  }

  // The listening socket closed without a stop() asking it to. Nothing else
  // would notice: `running` would keep saying yes, and start() on the next
  // resume would find the port it wanted already "bound" and do nothing.
  //
  // The generation captured at listen time is what tells this apart from our
  // own stop(), which bumps it before it closes anything.
  void _listenerClosed(int generation) {
    if (generation != _generation || _http == null) return;
    myPrint('receive listener closed on its own');
    _http = null;
    serverStateChanged();
    onListenerLost?.call();
  }

  // A listening socket closed by the system underneath us, which cannot be
  // arranged from outside: the generation is left alone, so what follows is
  // the same as if the network had taken it.
  @visibleForTesting
  Future<void> loseListenerForTest() async => _http?.close(force: true);

  Future<void> stop() async {
    // Before any await: a consent answered while this is running belongs to the
    // server that is going away, not to the one that may take its place.
    _generation++;
    _abortConsent();
    // A session already finishing keeps its outcome: its files are verified and
    // its own cleanup is running. Marking it cancelled here would make the row
    // disagree with what the sender was told.
    final _Incoming? session = _current?.phase == _ReceivePhase.finishing
        ? null
        : _current;
    if (session != null) {
      session.cancelled = true;
      session.phase = _ReceivePhase.cancelled;
      session.transfer.log('Receiving stopped');
    }
    await _http?.close(force: true);
    _http = null;
    if (session != null) {
      await _abort(session, TransferStatus.cancelled);
    }
    _preparing = false;
    serverStateChanged();
  }

  Future<void> _handle(HttpRequest req) async {
    try {
      final String path = req.uri.path;
      if (req.method == 'GET' && path == '$apiPrefix/info') {
        return _json(req, {
          'id': xvDeviceId,
          'name': xvDeviceName,
          'platform': xvPlatform,
          'version': progVersion,
          'free': ?recvFreeBytes.value,
        });
      }
      if (req.method == 'GET' && path.isNotEmpty) {
        if (path == webShareIndexPath) return await _webIndex(req);
        // The number is an index into the offer, never a path: nothing the
        // browser sends is joined to a directory, so there is no traversal to
        // defend against. Anything that is not a bare number — the API's own
        // routes included — is simply not one of these.
        final int? index = int.tryParse(path.substring(1));
        if (index != null) return await _webFile(req, index);
      }
      if (req.method == 'POST') {
        switch (path) {
          case '$apiPrefix/prepare':
            return await _prepare(req);
          case '$apiPrefix/upload':
            return await _upload(req);
          case '$apiPrefix/verify':
            return await _verify(req);
          case '$apiPrefix/finish':
            return await _finish(req);
          case '$apiPrefix/cancel':
            return await _cancel(req);
        }
      }
      await _status(req, HttpStatus.notFound);
    } catch (e, st) {
      myPrint('request failed: $e\n$st');
      try {
        await _status(req, HttpStatus.internalServerError);
      } catch (_) {
        // The client is already gone; nothing left to answer.
      }
    }
  }

  Future<void> _prepare(HttpRequest req) async {
    // One session at a time: parallel writes into the same folder would race.
    // An outgoing transfer counts as well — this device does one transfer at a
    // time, in either direction — and the answer is the same 'busy' a second
    // sender gets, which the far end already knows how to show.
    if (_preparing || _current != null || outgoingTransferRunning()) {
      return _json(req, {'reason': 'busy'}, status: HttpStatus.conflict);
    }

    // Reserve the one receive slot before body parsing or the consent await.
    _preparing = true;
    final int generation = _generation;
    try {
      if (req.headers.contentType?.mimeType != ContentType.json.mimeType) {
        throw const _ProtocolProblem(
          HttpStatus.unsupportedMediaType,
          'content-type',
        );
      }
      final dynamic decoded = json.decode(
        await _readRequestText(req, maxPrepareBodyBytes),
      );
      if (decoded is! Map) {
        throw const _ProtocolProblem(HttpStatus.badRequest, 'json-object');
      }
      final Map<String, dynamic> body;
      try {
        body = decoded.cast<String, dynamic>();
      } catch (_) {
        throw const _ProtocolProblem(HttpStatus.badRequest, 'json-object');
      }
      final dynamic rawSenderId = body['senderId'];
      final dynamic rawSenderName = body['senderName'];
      final dynamic rawManifest = body['files'];
      if (rawSenderId is! String ||
          rawSenderId.isEmpty ||
          utf8.encode(rawSenderId).length > maxProtocolIdBytes ||
          rawSenderName is! String ||
          !isValidDeviceName(rawSenderName, allowEmpty: true) ||
          rawManifest is! List ||
          rawManifest.isEmpty ||
          rawManifest.length > maxManifestFiles) {
        throw const _ProtocolProblem(HttpStatus.badRequest, 'manifest-shape');
      }
      final String senderId = rawSenderId;
      final String senderName = rawSenderName.isEmpty
          ? senderId
          : rawSenderName;
      final List<FileItem> files = [];
      int totalBytes = 0;
      for (final dynamic raw in rawManifest) {
        if (raw is! Map) {
          throw const _ProtocolProblem(HttpStatus.badRequest, 'file-shape');
        }
        final Map<String, dynamic> data;
        try {
          data = raw.cast<String, dynamic>();
        } catch (_) {
          throw const _ProtocolProblem(HttpStatus.badRequest, 'file-shape');
        }
        final dynamic id = data['id'];
        final dynamic path = data['path'];
        final dynamic size = data['size'];
        if (id is! String ||
            id.isEmpty ||
            utf8.encode(id).length > maxProtocolIdBytes ||
            path is! String ||
            size is! int ||
            size < 0 ||
            size > maxDeclaredFileBytes) {
          throw const _ProtocolProblem(HttpStatus.badRequest, 'file-shape');
        }
        totalBytes += size;
        if (totalBytes > maxDeclaredTransferBytes) {
          throw const _ProtocolProblem(HttpStatus.badRequest, 'total-size');
        }
        files.add(FileItem(id: id, relativePath: path, size: size));
      }

      // Resolve every destination before answering: a manifest that cannot be
      // written safely is refused as a whole, not half-accepted. The folder is
      // read once here and carried by the session from now on.
      final String recvDir = xvRecvDir;
      DestinationPlan plan;
      final String root;
      try {
        final String? resolved = await resolveReceiveRoot(recvDir);
        if (resolved == null) {
          throw const DestinationPlanException('receive folder unavailable');
        }
        root = resolved;
        plan = await buildDestinationPlan(recvDir, files);
        for (final String dest in plan.paths.values) {
          if (!await ensureSafeDestination(recvDir, dest, resolvedRoot: root)) {
            throw const DestinationPlanException('unsafe filesystem component');
          }
        }
      } on DestinationPlanException catch (e) {
        myPrint('refused manifest: $e');
        return _json(req, {'reason': e.reason}, status: HttpStatus.badRequest);
      }

      final ConflictMode? mode = await _askAccept(
        senderId,
        senderName,
        files.length,
        totalBytes,
        address: req.connectionInfo?.remoteAddress.address ?? '',
        port: _senderPort(body['senderPort']),
        occupied: plan.occupied.length,
      );
      if (mode == null) {
        return _json(req, {'reason': 'declined'}, status: HttpStatus.forbidden);
      }
      // Only an answer other than the default moves anything: the plan is built
      // again because those two aim at the names themselves rather than at the
      // next free one, and the folder has had the length of the question to
      // change underneath it.
      if (mode != ConflictMode.copies) {
        try {
          plan = await buildDestinationPlan(recvDir, files, mode: mode);
          for (final String dest in plan.paths.values) {
            if (!await ensureSafeDestination(
              recvDir,
              dest,
              resolvedRoot: root,
            )) {
              throw const DestinationPlanException('unsafe filesystem component');
            }
          }
        } on DestinationPlanException catch (e) {
          myPrint('refused manifest: $e');
          return _json(req, {'reason': e.reason}, status: HttpStatus.badRequest);
        }
      }
      final Map<String, String> finalPaths = plan.paths;

      // The answer can arrive after the server was torn down — the app was put
      // away with the question still on screen, or the port changed. Installing
      // a session now would leave a receiver that answers 'busy' to everyone
      // until its own deadline expires, over a transfer nobody can finish.
      if (generation != _generation) {
        myPrint('consent arrived after the server stopped, dropping it');
        return _json(req, {
          'reason': 'stopped',
        }, status: HttpStatus.serviceUnavailable);
      }

      // Asked again, because the question above took as long as somebody needed
      // to answer it: this device may have started sending in the meantime, and
      // one transfer at a time in either direction (SPEC 5.7) is a rule about the
      // moment a session is installed, not about the moment a request arrived.
      // The sender is told the same 'busy' a second peer gets, which it already
      // knows how to show.
      if (outgoingTransferRunning()) {
        myPrint('an outgoing transfer started while the consent was pending');
        return _json(req, {'reason': 'busy'}, status: HttpStatus.conflict);
      }

      final TransferSession transfer = TransferSession(
        id: const Uuid().v4(),
        incoming: true,
        peerName: senderName,
        files: files,
      );
      for (final FileItem file in files) {
        file.destinationPath = finalPaths[file.id];
      }
      transfer.status = TransferStatus.active;
      xvTransfers.add(transfer);
      transfersChanged();

      _current = _Incoming(
        // Only the names that were taken carry the answer: the rest of the
        // manifest is written like any other transfer.
        kept: mode == ConflictMode.keep ? plan.occupied : const <String>{},
        replaced: mode == ConflictMode.replace
            ? plan.occupied
            : const <String>{},
        sessionId: transfer.id,
        recvDir: recvDir,
        resolvedRoot: root,
        transfer: transfer,
        byId: {for (final FileItem f in files) f.id: f},
        finalPaths: finalPaths,
        incompletePaths: {
          for (int i = 0; i < files.length; i++)
            files[i].id: incompleteFilePath(recvDir, transfer.id, i),
        },
        progressOffsets: _manifestProgressOffsets(files),
      );
      _touch(_current!);
      // What the sender need not send at all. A file whose name is here and
      // whose owner said to keep what is here would be read and thrown away;
      // naming it in the answer saves the whole transfer of it. A sender that
      // does not know the field sends it anyway and it is discarded, which is
      // the same outcome for a little more wire.
      final Set<String> kept = _current!.kept;
      return _json(req, {
        'sessionId': transfer.id,
        if (kept.isNotEmpty) 'skip': kept.toList(),
      });
    } on _ProtocolProblem catch (e) {
      return _json(req, {'reason': e.reason}, status: e.status);
    } on FormatException {
      return _json(req, {
        'reason': 'invalid-json',
      }, status: HttpStatus.badRequest);
    } finally {
      // Only the prepare that still owns the slot may release it: a stale one
      // would be handing away a slot a newer prepare has already taken.
      if (generation == _generation) _preparing = false;
    }
  }

  // Trusted senders are accepted silently; an unknown one has to be confirmed,
  // and stays unconfirmed if nobody answers in time. The answer is what to do
  // with names that are already taken — null is a refusal of the whole thing.
  Future<ConflictMode?> _askAccept(
    String senderId,
    String senderName,
    int count,
    int bytes, {
    required String address,
    required int port,
    required int occupied,
  }) async {
    // A sender carrying our own id is this machine talking to itself: a second
    // copy of the app started alongside the first. The transfer is still worth
    // accepting, but nothing about it belongs in the list of other devices.
    final bool self = senderId == xvDeviceId;
    final bool reachable = !self && isReachableAddress(address);
    final int known = self ? -1 : xvDevices.indexWhere((d) => d.id == senderId);
    // Read now, acted on later: whether discovery was reaching this device at
    // the moment it knocked, and not thirty seconds afterwards. A device that
    // merely fell quiet while the question stood on screen has not become one
    // that only a poll can find.
    final bool wasOnline = known >= 0 && xvDevices[known].online;
    // Withdrawn if the server stops underneath the question, whichever question
    // is being asked: an answer nobody can act on should not sit there waiting
    // to be given.
    final Completer<void> abort = Completer<void>();
    _consentAbort = abort;

    // Whether the names that are already taken are worth asking about at all.
    final bool askAboutNames =
        occupied > 0 && xdef['Ask about existing files'] == 'true';

    // A trusted sender is accepted here and now, so what the connection says
    // about it can be written down here and now too.
    if (known >= 0 && xvDevices[known].trusted) {
      learnSenderAddress(
        xvDevices[known],
        address: address,
        port: port,
        wasOnline: wasOnline,
      );
      await saveSettings();
      devicesChanged();
      // Trust answers whether this device may send, not whether your files may
      // be written over. The second question is still yours, so a trusted
      // sender is silent only while it brings names nothing here holds.
      if (!askAboutNames || (Platform.isAndroid && !appInForeground)) {
        if (identical(_consentAbort, abort)) _consentAbort = null;
        return ConflictMode.copies;
      }
      final (bool accepted, _, ConflictMode mode) = await showAcceptDialog(
        senderName: senderName,
        fileCount: count,
        totalBytes: bytes,
        occupied: occupied,
        askTrust: false,
        cancelled: abort.future,
      );
      if (identical(_consentAbort, abort)) _consentAbort = null;
      return accepted ? mode : null;
    }

    // Off screen there is nobody to show a dialog to; ask by notification.
    final bool accepted;
    bool trust = false;
    ConflictMode mode = ConflictMode.copies;
    final Future<(bool, bool, ConflictMode)> Function({
      required String senderName,
      required int fileCount,
      required int totalBytes,
      required int occupied,
    })?
    prompt = askUser;
    if (prompt != null) {
      (accepted, trust, mode) = await prompt(
        senderName: senderName,
        fileCount: count,
        totalBytes: bytes,
        occupied: askAboutNames ? occupied : 0,
      );
    } else if (Platform.isAndroid && !appInForeground) {
      // Two buttons is all a notification has; the choice about names belongs
      // to a screen, and this one keeps what the app has always done.
      accepted = await askAcceptViaNotification(
        senderName: senderName,
        fileCount: count,
        totalBytes: bytes,
        cancelled: abort.future,
      );
    } else {
      (accepted, trust, mode) = await showAcceptDialog(
        senderName: senderName,
        fileCount: count,
        totalBytes: bytes,
        occupied: askAboutNames ? occupied : 0,
        cancelled: abort.future,
      );
    }
    if (identical(_consentAbort, abort)) _consentAbort = null;
    if (accepted && !self) {
      // Resolved again instead of through the index taken before the question:
      // the list does not hold still for thirty seconds. Discovery adds entries,
      // forgets silent ones and evicts transient ones while the dialog stands
      // there, and the old index could by now name somebody else entirely.
      final int now = xvDevices.indexWhere((d) => d.id == senderId);
      if (now >= 0) {
        final Device device = xvDevices[now];
        learnSenderAddress(
          device,
          address: address,
          port: port,
          wasOnline: wasOnline,
        );
        if (trust) device.trusted = true;
        await saveSettings();
        devicesChanged();
      } else if (trust) {
        xvDevices.add(
          Device(
            id: senderId,
            name: senderName,
            address: reachable ? address : '',
            port: port,
            // Nothing announced this one to us, so only an HTTP poll can keep it
            // in the list — which is what manual means here.
            manual: reachable,
            trusted: true,
            lastSeen: xvNow(),
          ),
        );
        await saveSettings();
        devicesChanged();
      }
    }
    return accepted ? mode : null;
  }

  Future<void> _upload(HttpRequest req) async {
    final _Incoming? session = _sessionOf(req);
    final String fileId = req.uri.queryParameters['file'] ?? '';
    if (session == null) return _noSession(req);
    final FileItem? item = session.byId[fileId];
    if (item == null) return _status(req, HttpStatus.badRequest);
    // A session that is closing or closed answers nothing else: its outcome is
    // already decided and the two recoveries below would reopen it.
    final bool settled =
        session.phase == _ReceivePhase.finishing ||
        session.phase == _ReceivePhase.cancelled;
    // The file is verified and published. Nothing this request carries can
    // change that, so it is not an out-of-order request but a sender that never
    // saw the answer to its verify. Said in its own words, because a sender
    // that reads "out-of-order" gives the file up and offers a Retry, and that
    // retry publishes a second copy of a file that is already here.
    if (item.done && !settled) {
      return _json(req, {
        'reason': reasonAlreadyVerified,
      }, status: HttpStatus.conflict);
    }
    // The answer to the previous upload never arrived and the sender is sending
    // the same file again. Its bytes are still ours to replace — this file has
    // not been verified — so the part is written again from the start instead
    // of the file being refused for the rest of the session.
    //
    // Only once the previous request has let go of it: the phase is set before
    // that request's own cleanup runs, and starting a second upload inside that
    // window would hand the session an operation the first one then completes
    // and a phase it then resets.
    final bool restarting =
        !settled &&
        session.phase == _ReceivePhase.awaitingVerification &&
        session.activeFileId == fileId &&
        session.activeOperation == null;
    if (restarting) {
      session.crc.remove(fileId);
      session.transfer.log(
        'The file is being sent again',
        file: item.relativePath,
      );
    } else if (session.phase != _ReceivePhase.ready) {
      session.transfer.log(
        'Unexpected request',
        file: item.relativePath,
        detail: 'upload, ${session.phase.name}',
        failure: true,
      );
      return _json(req, {
        'reason': 'out-of-order',
      }, status: HttpStatus.conflict);
    }
    session.phase = _ReceivePhase.uploading;
    session.activeFileId = fileId;
    session.activeOperation = Completer<void>();
    session.transfer.currentIndex = session.transfer.files.indexOf(item);
    transfersChanged();

    File? part;
    try {
      final String dest = session.finalPaths[fileId]!;
      final String partPath = session.incompletePaths[fileId]!;
      if (!await ensureIncompleteSessionDirectory(
        session.recvDir,
        session.sessionId,
        resolvedRoot: session.resolvedRoot,
      )) {
        session.transfer.log(
          'Cannot write here',
          file: item.relativePath,
          failure: true,
        );
        session.phase = _ReceivePhase.ready;
        return _status(req, HttpStatus.badRequest);
      }
      if (!await ensureSafeDestination(
            session.recvDir,
            dest,
            createParents: true,
            resolvedRoot: session.resolvedRoot,
          ) ||
          !await ensureSafeDestination(
            session.recvDir,
            partPath,
            createParents: true,
            resolvedRoot: session.resolvedRoot,
          )) {
        session.transfer.log(
          'Cannot write here',
          file: item.relativePath,
          failure: true,
        );
        session.phase = _ReceivePhase.ready;
        return _status(req, HttpStatus.badRequest);
      }

      part = File(partPath);
      // A file whose name the receiver was told to keep is read to the end like
      // any other — the sender is owed the same answers and the same progress —
      // and none of it is written down.
      final ReceiveFileWriter writer = session.kept.contains(fileId)
          ? const _DiscardingFileWriter()
          : fileWriterFactory(part);
      session.cancelActiveOperation = writer.abort;
      int written = 0;
      int crc = 0;
      DateTime lastTick = DateTime.now();
      bool overflow = false;
      final StreamIterator<List<int>> chunks = StreamIterator<List<int>>(req);

      try {
        while (await chunks.moveNext().timeout(
          uploadIdleTimeout,
          onTimeout: () => throw TimeoutException(
            'upload made no progress',
            uploadIdleTimeout,
          ),
        )) {
          if (session.cancelled) break;
          final List<int> chunk = chunks.current;
          written += chunk.length;
          // Never write past the declared size: the manifest is the contract.
          if (written > item.size) {
            overflow = true;
            break;
          }
          crc = getCrc32(chunk, crc);
          await writer.write(chunk);

          final DateTime now = DateTime.now();
          if (now.difference(lastTick).inMilliseconds >= 100) {
            lastTick = now;
            // Refreshed on the same tick as the progress, not on every chunk:
            // a stalled upload is already caught by the stream's own idle
            // timeout, and this deadline only has to outlive that.
            _touch(session);
            session.transfer.noteProgress(
              session.progressOffsets[fileId]! + written,
            );
            transfersChanged();
          }
        }
      } finally {
        await chunks.cancel();
        await writer.close();
      }

      if (session.cancelled) {
        await deleteQuietly(part);
        return _status(req, HttpStatus.conflict);
      }

      if (overflow || written != item.size) {
        await deleteQuietly(part);
        session.transfer.log(
          'Size does not match',
          file: item.relativePath,
          detail: '$written / ${item.size}',
          failure: true,
        );
        session.phase = _ReceivePhase.ready;
        return _status(req, HttpStatus.badRequest);
      }

      session.crc[fileId] = crc;
      _touch(session);
      session.phase = _ReceivePhase.awaitingVerification;
      session.transfer.noteProgress(session.progressOffsets[fileId]! + written);
      transfersChanged();
      return _json(req, {'ok': true});
    } on TimeoutException {
      if (part != null) await deleteQuietly(part);
      session.transfer.log(
        'The file stopped arriving',
        file: item.relativePath,
        failure: true,
      );
      session.phase = _ReceivePhase.ready;
      return _json(req, {
        'reason': 'upload-timeout',
      }, status: HttpStatus.requestTimeout);
    } catch (error) {
      if (part != null) await deleteQuietly(part);
      if (session.cancelled) return _status(req, HttpStatus.conflict);
      session.transfer.log(
        'Cannot write here',
        file: item.relativePath,
        detail: '$error',
        failure: true,
      );
      session.phase = _ReceivePhase.ready;
      return _json(req, {
        'reason': 'write-failed',
      }, status: HttpStatus.internalServerError);
    } finally {
      _endOperation(
        session,
        keepFile: session.phase == _ReceivePhase.awaitingVerification,
      );
    }
  }

  // The sender only knows its checksum once the file has been fully read, so
  // the comparison arrives right after the body, not inside it.
  Future<void> _verify(HttpRequest req) async {
    final _Incoming? session = _sessionOf(req);
    final String fileId = req.uri.queryParameters['file'] ?? '';
    if (session == null) return _noSession(req);
    final FileItem? item = session.byId[fileId];
    if (item == null) return _status(req, HttpStatus.badRequest);
    // Asked again about a file that is already published: the sender lost the
    // answer, not the file. The same question gets the same answer, or a
    // dropped response costs a file that is safely on disk — and the retry that
    // followed would publish it a second time.
    final bool settled =
        session.phase == _ReceivePhase.finishing ||
        session.phase == _ReceivePhase.cancelled;
    if (item.done && !settled) {
      final int? theirs = int.tryParse(
        req.uri.queryParameters['crc'] ?? '',
        radix: 16,
      );
      final int? ours = session.crc[fileId];
      if (theirs != null && ours != null && theirs == ours) {
        _touch(session);
        return _json(req, {'ok': true, 'reason': reasonAlreadyVerified});
      }
      // A different sum for a file we have already written and named. Nothing
      // can be undone here, but the sender is not told its file arrived under a
      // checksum the receiver never saw.
      session.transfer.log(
        'Checksum did not match',
        file: item.relativePath,
        failure: true,
      );
      return _json(req, {'reason': reasonChecksum}, status: HttpStatus.conflict);
    }
    if (session.phase != _ReceivePhase.awaitingVerification ||
        session.activeFileId != fileId ||
        item.done) {
      session.transfer.log(
        'Unexpected request',
        file: item.relativePath,
        detail: 'verify, ${session.phase.name}',
        failure: true,
      );
      return _json(req, {
        'reason': 'out-of-order',
      }, status: HttpStatus.conflict);
    }
    session.phase = _ReceivePhase.verifying;
    session.activeOperation = Completer<void>();

    try {
      final int? theirs = int.tryParse(
        req.uri.queryParameters['crc'] ?? '',
        radix: 16,
      );
      final int? ours = session.crc[fileId];
      String dest = session.finalPaths[fileId]!;
      final File part = File(session.incompletePaths[fileId]!);

      if (theirs == null || ours == null || theirs != ours) {
        await deleteQuietly(part);
        session.crc.remove(fileId);
        session.transfer.log(
          'Checksum did not match',
          file: item.relativePath,
          failure: true,
        );
        session.phase = _ReceivePhase.ready;
        return _json(req, {'reason': reasonChecksum}, status: HttpStatus.conflict);
      }

      // Kept: the bytes arrived and matched, and that is the whole of it. The
      // answer says the file is not on this disk, because a move on the other
      // side must not delete an original over a copy that was never written.
      if (session.kept.contains(fileId)) {
        await deleteQuietly(part);
        item.destinationPath = null;
        item.done = true;
        item.failed = false;
        session.transfer.log(
          'Already here, not saved',
          file: item.relativePath,
        );
        session.transfer.noteProgress(
          session.progressOffsets[fileId]! + item.size,
        );
        _touch(session);
        session.phase = _ReceivePhase.ready;
        transfersChanged();
        return _json(req, {'ok': true, 'stored': false});
      }

      // Only now does the file get its real name: a partial file must never look
      // like a complete one. Publication claims the name before it renames, so
      // an entry that appears between the two keeps its place and this file
      // takes the next free name instead.
      final Set<String> reserved = {
        for (final entry in session.finalPaths.entries)
          if (entry.key != fileId) pathEqualityKey(entry.value),
      };
      final String? published =
          await ensureSafeDestination(
            session.recvDir,
            part.path,
            resolvedRoot: session.resolvedRoot,
          )
          ? await publishVerifiedFile(
              part,
              dest,
              accept: (String candidate) => ensureSafeDestination(
                session.recvDir,
                candidate,
                resolvedRoot: session.resolvedRoot,
              ),
              reserved: reserved,
              // Told to write over what is there: the planned name is the name
              // of the file being replaced, not the next free one. Asked per
              // file, because the answer covers the names the question counted
              // and no others — a destination that was free at prepare claims
              // its name like any other, so a file created there in the
              // meantime keeps it.
              replace: session.replaced.contains(fileId),
            )
          : null;
      if (published == null) {
        await deleteQuietly(part);
        session.transfer.log(
          'Cannot write here',
          file: item.relativePath,
          failure: true,
        );
        session.phase = _ReceivePhase.ready;
        return _status(req, HttpStatus.conflict);
      }
      dest = published;
      session.finalPaths[fileId] = dest;
      item.destinationPath = dest;
      item.done = true;
      item.failed = false;
      session.transfer.log(
        'Received',
        file: item.relativePath,
        // Nothing to report about this one, so it is the first line the cap
        // takes back when a transfer of thousands fills the log.
        routine: true,
      );
      session.transfer.noteProgress(
        session.progressOffsets[fileId]! + item.size,
      );
      _touch(session);
      session.phase = _ReceivePhase.ready;
      transfersChanged();
      return _json(req, {'ok': true});
    } finally {
      if (session.phase == _ReceivePhase.verifying) {
        session.phase = _ReceivePhase.ready;
      }
      _endOperation(session);
    }
  }

  Future<void> _finish(HttpRequest req) async {
    final _Incoming? session = _sessionOf(req);
    if (session == null) return _noSession(req);
    if (session.phase != _ReceivePhase.ready) {
      return _json(req, {
        'reason': 'out-of-order',
      }, status: HttpStatus.conflict);
    }
    // From here this session is over and nothing else may decide otherwise:
    // every file it holds is either verified and published or missed, and a
    // cancel arriving during the notification would only rewrite a settled
    // outcome. The inactivity timer goes with it — the session is no longer
    // waiting for anything.
    session.phase = _ReceivePhase.finishing;
    session.inactivityTimer?.cancel();

    final TransferSession transfer = session.transfer;
    try {
      for (final FileItem f in transfer.files) {
        if (f.done) continue;
        // Never sent because this end asked for it not to be: the name is here
        // already and the answer was to keep what is here. Nothing is missing.
        if (session.kept.contains(f.id)) {
          f.done = true;
          f.failed = false;
          // Nothing of this file is on this disk, so it has no destination of
          // its own here: what the plan resolved for it is the user's own file,
          // which this transfer did not write and nothing may now read as
          // though it had. The same line the verify path writes for a file an
          // older sender sent anyway.
          f.destinationPath = null;
          transfer.log('Already here, not saved', file: f.relativePath);
          continue;
        }
        f.failed = true;
        // The sender gave up on this one and moved past it; from here it simply
        // never arrived, and the log has to say so for every such file.
        transfer.log('Not received', file: f.relativePath, failure: true);
      }
      transfer.status = transfer.failedCount == 0
          ? TransferStatus.done
          : TransferStatus.partial;
      transfer.noteProgress(transfer.bytesTotal);
      // Text sent as a file is a file here like any other; this is the rest of
      // it, and it happens once for the transfer rather than per file.
      final FileItem? clip = clipboardArrival(transfer.files);
      bool copied = false;
      if (clip != null) {
        try {
          copied = await copyClipboard(clip);
        } catch (e) {
          // The text is on disk either way, and the sender is still waiting for
          // an answer this must not cost it.
          myPrint('cannot put the received text in the clipboard: $e');
        }
        if (copied) {
          transfer.log('Copied to the clipboard', file: clip.relativePath);
        }
      }
      // Everything that arrived is published by now, so this is the one moment
      // the whole batch can be handed to the media index at once.
      await scanReceivedMedia(transfer.files);
      final String copiedLine = copied
          ? ' — ${lw('Copied to the clipboard')}'
          : '';
      try {
        await notifyFinished(
          transfer.failedCount == 0
              ? '${lw('Received')}: ${transfer.doneCount} — ${formatBytes(transfer.bytesTotal)}$copiedLine'
              : '${lw('Received')} ${transfer.doneCount}/${transfer.files.length}, ${lw('failed')}: ${transfer.failedCount}$copiedLine',
        );
      } catch (e) {
        // Telling the user is best-effort. A notification that cannot be posted
        // changes nothing about the files that did arrive, and it must not cost
        // the sender its answer or leave the receive slot occupied.
        myPrint('cannot notify about the finished transfer: $e');
      }
    } finally {
      // Exactly once, whatever happened above.
      await _cleanupParts(session);
      if (_current == session) _current = null;
      transfersChanged();
    }
    return _json(req, {'ok': true});
  }

  Future<void> _cancel(HttpRequest req) async {
    final _Incoming? session = _sessionOf(req);
    if (session == null) return _noSession(req);
    if (session.phase == _ReceivePhase.finishing) {
      return _json(req, {
        'reason': 'out-of-order',
      }, status: HttpStatus.conflict);
    }
    // A cancel that finds every file already published is not a transfer being
    // stopped. It is a sender that could not close a session it had in fact
    // finished — its finish was refused, timed out or dropped — and every file
    // is here and staying. Answering that with "Cancelled" over a full receive
    // folder had the two ends describing one event differently (SPEC 3.3).
    final bool complete = session.transfer.files.every((FileItem f) => f.done);
    session.transfer.log(
      complete
          ? 'The sender did not confirm the transfer'
          : 'Cancelled by the sender',
      failure: complete,
    );
    await _abort(
      session,
      complete ? TransferStatus.unconfirmed : TransferStatus.cancelled,
    );
    return _json(req, {'ok': true});
  }

  // Stop an incoming transfer from this side. The upload loop notices the flag
  // and drops what it was writing.
  Future<void> cancelCurrent() async {
    final _Incoming? session = _current;
    if (session == null || !session.transfer.isRunning) return;
    // Finish has already committed this transfer's outcome.
    if (session.phase == _ReceivePhase.finishing) return;
    session.cancelled = true;
    session.transfer.log('Cancelled');
    await _abort(session, TransferStatus.cancelled);
  }

  Future<void> _abort(_Incoming session, TransferStatus status) async {
    if (session.cancelled &&
        session.phase == _ReceivePhase.cancelled &&
        _current != session) {
      return;
    }
    session.cancelled = true;
    session.phase = _ReceivePhase.cancelled;
    session.inactivityTimer?.cancel();
    final Future<void>? active = session.activeOperation?.future;
    final Future<void> Function()? cancelActive = session.cancelActiveOperation;
    if (cancelActive != null) {
      try {
        await cancelActive();
      } catch (error) {
        myPrint('cannot abort active receive write: $error');
      }
    }
    if (active != null) await active;
    session.transfer.status = status;
    // A cancelled transfer still leaves behind every file that was verified
    // before it stopped, and those are as much arrived as any other.
    await scanReceivedMedia(session.transfer.files);
    await _cleanupParts(session);
    // Only if it is still this session's slot: a prepare that arrived while
    // this abort was awaiting owns it now.
    if (_current == session) _current = null;
    transfersChanged();
  }

  // Files that never passed verification leave nothing behind, and neither
  // does the ownership record that let startup recovery clean up after a crash.
  Future<void> _cleanupParts(_Incoming session) async {
    await discardIncompleteSession(session.recvDir, session.sessionId);
  }

  // The session this request names is not here: stopped from this side, timed
  // out, or already closed. Told apart from a malformed request, because a
  // sender that reads this has to give the transfer up at once — otherwise it
  // offers every remaining file of the manifest to a receiver that will refuse
  // all of them, three times each.
  Future<void> _noSession(HttpRequest req) =>
      _json(req, {'reason': reasonNoSession}, status: HttpStatus.gone);

  _Incoming? _sessionOf(HttpRequest req) {
    final String id = req.uri.queryParameters['session'] ?? '';
    final _Incoming? session = _current;
    if (session == null || session.sessionId != id) return null;
    return session;
  }

  void _endOperation(_Incoming session, {bool keepFile = false}) {
    final Completer<void>? operation = session.activeOperation;
    if (operation != null && !operation.isCompleted) operation.complete();
    session.activeOperation = null;
    session.cancelActiveOperation = null;
    if (!keepFile) session.activeFileId = null;
    if (session.phase == _ReceivePhase.uploading ||
        session.phase == _ReceivePhase.verifying) {
      session.phase = _ReceivePhase.ready;
    }
  }

  void _abortConsent() {
    final Completer<void>? abort = _consentAbort;
    _consentAbort = null;
    if (abort != null && !abort.isCompleted) abort.complete();
  }

  void _touch(_Incoming session) {
    session.inactivityTimer?.cancel();
    session.inactivityTimer = Timer(sessionTimeout, () async {
      if (_current != session || session.cancelled) return;
      session.transfer.error = lw('Connection timed out');
      session.transfer.log('Connection timed out', failure: true);
      await _abort(session, TransferStatus.failed);
    });
  }

  int _senderPort(dynamic value) {
    if (value == null) return currentPort;
    if (value is! int || value < 1 || value > 65535) {
      throw const _ProtocolProblem(HttpStatus.badRequest, 'sender-port');
    }
    return value;
  }

  Map<String, int> _manifestProgressOffsets(List<FileItem> files) {
    int offset = 0;
    final Map<String, int> result = {};
    for (final FileItem file in files) {
      result[file.id] = offset;
      offset += file.size;
    }
    return result;
  }

  Future<String> _readRequestText(HttpRequest request, int limit) async {
    final List<int> bytes = await readBoundedControlBytes(
      request,
      limit: limit,
      inactivityTimeout: controlBodyIdleTimeout,
      totalTimeout: controlBodyTotalTimeout,
      tooLarge: () => const _ProtocolProblem(
        HttpStatus.requestEntityTooLarge,
        'body-too-large',
      ),
      inactivityExpired: () =>
          const _ProtocolProblem(HttpStatus.requestTimeout, 'body-timeout'),
      totalExpired: () => const _ProtocolProblem(
        HttpStatus.requestTimeout,
        'body-total-timeout',
      ),
    );
    try {
      return utf8.decode(bytes, allowMalformed: false);
    } on FormatException {
      throw const _ProtocolProblem(HttpStatus.badRequest, 'invalid-utf8');
    }
  }

  // The list of what is on offer, as a page a browser can show. No offer is
  // not an error worth explaining to a stranger on the network: it is the
  // ordinary 404 of a route that is not there.
  Future<void> _webIndex(HttpRequest req) async {
    final List<WebShareEntry>? offer = webOffer;
    if (offer == null || offer.isEmpty) {
      return _status(req, HttpStatus.notFound);
    }
    req.response.statusCode = HttpStatus.ok;
    req.response.headers.contentType = ContentType.html;
    req.response.write(webShareIndexHtml(offer));
    return req.response.close();
  }

  Future<void> _webFile(HttpRequest req, int? index) async {
    final List<WebShareEntry>? offer = webOffer;
    if (offer == null || index == null || index < 0 || index >= offer.length) {
      return _status(req, HttpStatus.notFound);
    }
    final WebShareEntry entry = offer[index];
    final File file = File(entry.path);
    final FileStat stat = await file.stat();
    // The offer was made when the dialog opened. A card can be pulled and a
    // file deleted while the page stands on the other device's screen.
    if (stat.type != FileSystemEntityType.file) {
      return _status(req, HttpStatus.notFound);
    }
    req.response.statusCode = HttpStatus.ok;
    req.response.headers.contentType = webShareContentType(entry.name);
    req.response.headers.contentLength = stat.size;
    // dart:io has no constant for this one.
    req.response.headers.set(
      'content-disposition',
      webShareDisposition(entry.name),
    );
    try {
      await req.response.addStream(file.openRead());
    } catch (e) {
      // The browser went away, or the file did. The headers are long gone, so
      // there is no status left to answer with — only the log.
      myPrint('web share aborted: $e');
    }
    return req.response.close();
  }

  Future<void> _json(
    HttpRequest req,
    Map<String, dynamic> body, {
    int status = HttpStatus.ok,
  }) async {
    req.response.statusCode = status;
    req.response.headers.contentType = ContentType.json;
    req.response.write(json.encode(body));
    await req.response.close();
  }

  Future<void> _status(HttpRequest req, int status) async {
    req.response.statusCode = status;
    await req.response.close();
  }
}

// The address to type into a browser on the other device. Scheme and all: a
// bare host:port reads as something to search for rather than something to
// open, and the whole point is that the person holding the other phone knows
// what to do with it without being told. There is only ever one port in it —
// the share routes live on the receive server, not on a listener of their own.
String webShareUrl(String address, int port) => 'http://$address:$port';

// An .apk goes out as the type Android's package installer is registered for,
// so tapping the finished download opens the installer instead of a question
// about an unknown file. Everything else is a download and nothing more — a
// browser has no business rendering what it was handed here.
ContentType webShareContentType(String name) =>
    p.extension(name).toLowerCase() == '.apk'
    ? ContentType('application', 'vnd.android.package-archive')
    : ContentType('application', 'octet-stream');

// The name the browser saves under, spelled twice: the plain form carries
// nothing but ASCII, so a Russian name would arrive as the route number alone,
// and filename* is what every current browser reads instead.
String webShareDisposition(String name) {
  final String base = p.basename(name);
  final String ascii = base
      .replaceAll(RegExp(r'[^\x20-\x7E]'), '_')
      .replaceAll('"', '_')
      .replaceAll(r'\', '_');
  return 'attachment; filename="$ascii"; '
      "filename*=UTF-8''${Uri.encodeComponent(base)}";
}

String _escapeHtml(String text) => text
    .replaceAll('&', '&amp;')
    .replaceAll('<', '&lt;')
    .replaceAll('>', '&gt;');

// The only page in the whole app, written out by hand: it is a list of links,
// it is read on a device that has nothing installed yet, and it must not
// depend on a single thing the network cannot deliver — no styles, no scripts,
// no fonts from anywhere.
String webShareIndexHtml(List<WebShareEntry> entries) {
  final StringBuffer out = StringBuffer();
  out.writeln('<!doctype html>');
  out.writeln('<html><head><meta charset="utf-8">');
  out.writeln(
    '<meta name="viewport" content="width=device-width, initial-scale=1">',
  );
  out.writeln('<title>EasySend</title>');
  out.writeln(
    '<style>body{font-family:sans-serif;font-size:18px;margin:16px}'
    'li{margin:0 0 14px}.size{color:#666;font-size:15px}</style>',
  );
  out.writeln('</head><body><h2>EasySend</h2><ul>');
  for (int i = 0; i < entries.length; i++) {
    final WebShareEntry entry = entries[i];
    out.writeln(
      '<li><a href="/$i">${_escapeHtml(entry.name)}</a>'
      ' <span class="size">${formatBytes(entry.size)}</span></li>',
    );
  }
  out.writeln('</ul></body></html>');
  return out.toString();
}

final ReceiveServer receiveServer = ReceiveServer();
