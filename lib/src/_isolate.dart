part of re_editor;

typedef IsolateRunnable<Req, Res> = Res Function(Req req);
typedef IsolateCallback<Res> = void Function(Res res);

/// Runs one owner's tasks on one of the [workers] [_SharedWorker]s of
/// [name]: the least busy when it first runs, then always that one, since a
/// worker may keep state per owner. Closing it drops the replies still on
/// their way; the worker stays for the next owner.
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
      (_SharedWorker a, _SharedWorker b) => b._pending < a._pending ? b : a,
    );
    unawaited(
      worker.run(req).then((Object? res) {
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

  void close() {
    _closed = true;
  }
}

/// One isolate per kind of task for the whole process, spawned on first use
/// and kept: an editor that mounts (a workspace switch mounts several) starts
/// no isolate, and what a worker caches (compiled highlight queries) outlives
/// the editors. Tasks run one at a time in arrival order. Between them the
/// worker waits in its event loop, never in native code.
class _SharedWorker {
  _SharedWorker._(this.name, this._runnable);

  static final Map<String, List<_SharedWorker>> _pools =
      <String, List<_SharedWorker>>{};

  final String name;
  final Function _runnable;
  SendPort? _requests;
  Future<SendPort>? _spawning;

  /// Tasks sent and not answered yet.
  int _pending = 0;

  /// The result of the runnable on [req]. The spawn runs in the root zone and
  /// each reply port opens in the caller's: a worker started under one test's
  /// fake async zone still answers the next test.
  Future<Object?> run(Object? req) async {
    final SendPort requests = _requests ??= await (_spawning ??= Zone.root
        .run<Future<SendPort>>(_spawn));
    final ReceivePort reply = ReceivePort();
    _pending++;
    requests.send((req, reply.sendPort));
    final Object? result = await reply.first;
    _pending--;
    if (result is RemoteError) {
      throw result;
    }
    return result;
  }

  Future<SendPort> _spawn() async {
    final ReceivePort ready = ReceivePort();
    await Isolate.spawn(_serve, (_runnable, ready.sendPort), debugName: name);
    return await ready.first as SendPort;
  }

  static void _serve((Function, SendPort) start) {
    final (Function runnable, SendPort ready) = start;
    final ReceivePort requests = ReceivePort();
    ready.send(requests.sendPort);
    requests.listen((Object? message) {
      final (Object? req, SendPort reply) = message! as (Object?, SendPort);
      try {
        reply.send(Function.apply(runnable, <Object?>[req]));
      } catch (error, stackTrace) {
        reply.send(RemoteError('$error', '$stackTrace'));
      }
    });
  }
}
