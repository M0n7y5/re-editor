part of re_editor;

typedef IsolateRunnable<Req, Res> = Res Function(Req req);
typedef IsolateCallback<Res> = void Function(Res res);

/// Runs one owner's tasks on one of the [workers] [_SharedWorker]s of
/// [name]: the least busy when it first runs, then always that one, since a
/// worker may keep state per owner. Closing it drops the replies still on
/// their way and the tasks not sent yet; the worker stays for the next owner.
class _IsolateTasker<Req, Res> {
  final String name;
  final List<_SharedWorker> _workers;
  _SharedWorker? _worker;
  bool _closed = false;

  /// [runnable] must be a static or top-level function: it is sent to the
  /// worker isolates.
  _IsolateTasker(
    this.name,
    IsolateRunnable<Req, Res> runnable, {
    int workers = 1,
  }) : _workers = _SharedWorker._pools[name] ??= <_SharedWorker>[
         for (int i = 0; i < workers; i++)
           _SharedWorker._('$name-$i', runnable),
       ];

  /// [onError], when given, takes a failed task's error instead of the zone.
  void run(Req req, IsolateCallback<Res> callback,
      {void Function(Object error, StackTrace stackTrace)? onError}) {
    if (_closed) {
      return;
    }
    final _SharedWorker worker = _worker ??= _workers.reduce(
      (_SharedWorker a, _SharedWorker b) => b._load < a._load ? b : a,
    );
    unawaited(
      worker.run(this, req).then((Object? res) {
        if (!_closed) {
          callback(res as Res);
        }
      }, onError: (Object error, StackTrace stackTrace) {
        if (onError == null) {
          Error.throwWithStackTrace(error, stackTrace);
        }
        if (!_closed) {
          onError(error, stackTrace);
        }
      }),
    );
  }

  /// Drops this owner's tasks not sent yet, then queues [release], which
  /// frees what the worker keeps for this owner and runs after the owner's
  /// task in progress, if any.
  void close([Req? release]) {
    _closed = true;
    final _SharedWorker? worker = _worker;
    if (worker == null) {
      return;
    }
    worker._drop(this);
    if (release != null) {
      unawaited(worker.run(this, release));
    }
  }
}

/// One isolate per kind of task for the whole process, spawned on first use
/// and kept: an editor that mounts (a workspace switch mounts several) starts
/// no isolate, and what a worker caches (compiled highlight queries) outlives
/// the editors. Between tasks the worker waits in its event loop, never in
/// native code.
///
/// Tasks wait here, on the caller's isolate, and go to the worker in arrival
/// order with at most [_sendAhead] on it at once, so a closed owner's waiting
/// tasks are dropped before their payloads are copied or run (a closed
/// 100k-line editor left about 2 s of work and a copy of its text per task
/// behind).
class _SharedWorker {
  _SharedWorker._(this.name, this._runnable);

  static final Map<String, List<_SharedWorker>> _pools =
      <String, List<_SharedWorker>>{};

  final String name;
  final Function _runnable;
  SendPort? _requests;
  bool _spawning = false;
  final Queue<_WorkerTask> _waiting = Queue<_WorkerTask>();
  final Queue<_WorkerTask> _sent = Queue<_WorkerTask>();

  /// Tasks on the worker at once: the second is sent before the first
  /// answers, so the worker starts it without waiting for this isolate to
  /// take the reply (with one, the third editor of a switch into four got
  /// its first reply 37 to 49 ms after asking instead of 21 to 29).
  static const int _sendAhead = 2;

  /// Tasks queued or sent.
  int get _load => _waiting.length + _sent.length;

  /// The result of the runnable on [req], for [owner]. Replies arrive in the
  /// root zone and complete the future in the caller's: a worker started
  /// under one test's fake async zone still answers the next test.
  Future<Object?> run(Object owner, Object? req) {
    final _WorkerTask task = _WorkerTask(owner, req);
    _waiting.add(task);
    _sendNext();
    return task.result.future;
  }

  void _drop(Object owner) {
    _waiting.removeWhere((_WorkerTask task) => identical(task.owner, owner));
  }

  void _sendNext() {
    final SendPort? requests = _requests;
    if (requests == null) {
      _spawn();
      return;
    }
    while (_sent.length < _sendAhead && _waiting.isNotEmpty) {
      final _WorkerTask task = _waiting.removeFirst();
      _sent.add(task);
      requests.send(task.req);
    }
  }

  void _spawn() {
    if (_spawning) {
      return;
    }
    _spawning = true;
    final RawReceivePort replies = RawReceivePort(null, name);
    replies.handler = (Object? message) {
      if (_requests == null) {
        _requests = message! as SendPort;
      } else {
        final _WorkerTask task = _sent.removeFirst();
        if (message is RemoteError) {
          task.result.completeError(message);
        } else {
          task.result.complete(message);
        }
      }
      _sendNext();
    };
    Zone.root.run<void>(() => unawaited(Isolate.spawn(
        _serve, (_runnable, replies.sendPort),
        debugName: name)));
  }

  static void _serve((Function, SendPort) start) {
    final (Function runnable, SendPort replies) = start;
    final ReceivePort requests = ReceivePort();
    replies.send(requests.sendPort);
    requests.listen((Object? req) {
      try {
        replies.send(Function.apply(runnable, <Object?>[req]));
      } catch (error, stackTrace) {
        replies.send(RemoteError('$error', '$stackTrace'));
      }
    });
  }
}

class _WorkerTask {
  _WorkerTask(this.owner, this.req);

  final Object owner;
  final Object? req;
  final Completer<Object?> result = Completer<Object?>();
}
