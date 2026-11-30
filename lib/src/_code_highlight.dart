part of re_editor;

class _CodeHighlighter extends ValueNotifier<_HighlightResults> {

  final BuildContext _context;
  final _CodeParagraphProvider _provider;
  final _CodeHighlightEngine _engine;

  CodeLineEditingController _controller;
  CodeHighlightTheme? _theme;

  // Latest-wins coalescing + viewport state for windowed highlighting.
  static const int _kHighlightMargin = 50;
  int _firstVisible = 0;
  int _lastVisible = 0;
  CodeLines? _sentCodeLines; // buffer last shipped to the worker (null = none)
  bool _running = false; // a worker run is in flight
  bool _dirty = false; // a (re)highlight is requested
  bool _docDirty = false; // document changed since the last shipped run
  // Last good highlight per line text. An unchanged line that only shifted
  // index (newline above, paste, line move) reuses these colours instead of
  // flashing while the worker recomputes the viewport window.
  Map<String, _HighlightResult> _byText = const <String, _HighlightResult>{};

  /// The application pushed semantic (LSP) colours merged over the grammar
  /// layer, or null when the editor has no overlay channel.
  CodeSemanticOverlayController? _semanticOverlay;

  _CodeHighlighter({
    required BuildContext context,
    required CodeLineEditingController controller,
    CodeHighlightTheme? theme,
    CodeSemanticOverlayController? semanticOverlay,
  }) : _context = context,
    _provider = _CodeParagraphProvider(),
    _controller = controller,
    _theme = theme,
    _semanticOverlay = semanticOverlay,
    _engine = _CodeHighlightEngine(theme),
    super(_HighlightResults.empty) {
    _controller.addListener(_onCodesChanged);
    _semanticOverlay?.addListener(_onSemanticOverlayChanged);
    _docDirty = true;
    _dirty = true;
    _pump();
  }

  set controller(CodeLineEditingController value) {
    if (_controller == value) {
      return;
    }
    _controller.removeListener(_onCodesChanged);
    _controller = value;
    _controller.addListener(_onCodesChanged);
    _sentCodeLines = null;
    _docDirty = true;
    _dirty = true;
    _pump();
  }

  set theme(CodeHighlightTheme? value) {
    if (_theme == value) {
      return;
    }
    _theme = value;
    _engine.theme = value;
    _sentCodeLines = null;
    _docDirty = value != null;
    _dirty = true;
    _pump();
  }

  /// Points the merge at another overlay channel (or none).
  ///
  /// Swapping the controller repaints with the new colours; like a change to
  /// the controller's own value it never re-runs the grammar worker.
  set semanticOverlay(CodeSemanticOverlayController? value) {
    if (identical(_semanticOverlay, value)) {
      return;
    }
    _semanticOverlay?.removeListener(_onSemanticOverlayChanged);
    _semanticOverlay = value;
    _semanticOverlay?.addListener(_onSemanticOverlayChanged);
    _onSemanticOverlayChanged();
  }

  IParagraph build({
    required int index,
    required TextStyle style,
    required double maxWidth,
    int? maxLengthSingleLineRendering,
  }) {
    _provider.updateBaseStyle(style);
    _provider.updateMaxLengthSingleLineRendering(maxLengthSingleLineRendering);
    return _provider.build(_controller.buildTextSpan(
      context: _context,
      index: index,
      textSpan: _buildSpan(index, style),
      style: style
    ), maxWidth);
  }

  void clearCache() {
    _provider.clearCache();
  }

  @override
  void dispose() {
    _controller.removeListener(_onCodesChanged);
    _semanticOverlay?.removeListener(_onSemanticOverlayChanged);
    _engine.dispose();
    super.dispose();
  }

  /// The overlay changed: every cached paragraph was built from the previous
  /// colours, so they are dropped and the render object is told to lay out
  /// again — which rebuilds the visible spans through [_buildSpan]. The
  /// highlight worker is deliberately not woken: its answer, the grammar layer,
  /// did not change.
  void _onSemanticOverlayChanged() {
    _provider.clearCache();
    notifyListeners();
  }

  /// Builds one line's span: the grammar nodes, with the overlay merged over
  /// them where this line carries any.
  ///
  /// The overlay is applied **here**, to the node list, and is never written
  /// into either highlight cache. That is what keeps the text-keyed cache
  /// below honest: it holds pure grammar results, so two byte-identical lines
  /// may still share an entry — while their semantic colours, which are keyed
  /// by absolute line index and can differ for the very same text (two
  /// `build();` lines resolving to different symbols), are applied per line
  /// after the lookup. Baking the merged colours into the caches instead would
  /// alias those two lines onto whichever was seen first.
  TextSpan _buildSpan(int index, TextStyle style) {
    final String text = _controller.codeLines[index].text;
    final List<CodeSemanticSpan>? overlay = _semanticOverlay?.spansForLine(index);
    final List<_HighlightNode>? nodes = _grammarNodes(index, text);
    if (overlay == null || overlay.isEmpty) {
      return nodes == null
        ? TextSpan(text: text, style: style)
        : _buildSpanFromNodes(nodes, style);
    }
    return _buildSpanFromNodes(_mergeSemanticOverlay(
      nodes ?? <_HighlightNode>[_HighlightNode(text)],
      overlay
    ), style);
  }

  /// The grammar nodes covering [text], or null when the line has none and
  /// renders as plain text.
  List<_HighlightNode>? _grammarNodes(int index, String text) {
    final _HighlightResult? result = value[index];
    if (result != null && result.nodes.isNotEmpty && result.source == text) {
      return result.nodes;
    }
    // A line that only shifted index (newline inserted/removed above, paste,
    // line move) keeps its exact colours via the text-keyed cache, so it never
    // flashes plain/mis-coloured for the frame(s) before the worker recomputes.
    final _HighlightResult? cached = _byText[text];
    if (cached != null) {
      return cached.nodes;
    }
    if (result == null || result.nodes.isEmpty) {
      return null;
    }
    // Diff the changes and reuse node to avoid style blink.
    final List<_HighlightNode> startNodes = [];
    int start = 0;
    int end = text.length;
    for (int i = 0; i < result.nodes.length && start < end; i++) {
      final String value = result.nodes[i].value;
      if (text.startsWith(value, start)) {
        startNodes.add(result.nodes[i]);
        start += value.length;
      } else {
        break;
      }
    }
    final List<_HighlightNode> endNodes = [];
    for (int i = result.nodes.length - 1; i >= 0 && start < end; i--) {
      final String value = result.nodes[i].value;
      if (text.substring(start, end).endsWith(value)) {
        endNodes.insert(0, result.nodes[i]);
        end -= value.length;
      } else {
        break;
      }
    }
    final _HighlightNode? midNode;
    if (startNodes.isEmpty) {
      midNode = _HighlightNode(text.substring(start, end), result.nodes[0].className);
    } else if (startNodes.length < result.nodes.length) {
      midNode = _HighlightNode(text.substring(start, end), result.nodes[startNodes.length].className);
    } else if (end > start){
      midNode = _HighlightNode(text.substring(start, end), result.nodes.last.className);
    } else {
      midNode = null;
    }
    return <_HighlightNode>[
      ...startNodes,
      if (midNode != null)
        midNode,
      ...endNodes
    ];
  }

  /// Splices [overlay] over [nodes], keeping the grammar style everywhere the
  /// overlay does not reach.
  ///
  /// A grammar node partly covered by a span is split; a span reaching across
  /// several nodes swallows all of them; a span running past the end of the
  /// text is clipped by the nodes themselves, since they cover exactly the
  /// line. [overlay] is disjoint and start-ordered (the controller guarantees
  /// it), so both sides are walked once: O(nodes + spans).
  static List<_HighlightNode> _mergeSemanticOverlay(
      List<_HighlightNode> nodes, List<CodeSemanticSpan> overlay) {
    final List<_HighlightNode> merged = <_HighlightNode>[];
    int nodeStart = 0;
    int next = 0;
    for (final _HighlightNode node in nodes) {
      final int nodeEnd = nodeStart + node.value.length;
      int cursor = nodeStart;
      // Spans wholly above this node were consumed by an earlier one.
      while (next < overlay.length && overlay[next].end <= cursor) {
        next++;
      }
      while (cursor < nodeEnd &&
          next < overlay.length &&
          overlay[next].start < nodeEnd) {
        final CodeSemanticSpan span = overlay[next];
        final int start = span.start < cursor ? cursor : span.start;
        final int end = span.end > nodeEnd ? nodeEnd : span.end;
        if (start > cursor) {
          merged.add(_HighlightNode(
            node.value.substring(cursor - nodeStart, start - nodeStart),
            node.className,
          ));
        }
        merged.add(_HighlightNode(
          node.value.substring(start - nodeStart, end - nodeStart),
          span.style,
        ));
        cursor = end;
        if (span.end <= nodeEnd) {
          next++;
        } else {
          break; // continues into the next node
        }
      }
      if (cursor < nodeEnd) {
        merged.add(_HighlightNode(
          node.value.substring(cursor - nodeStart),
          node.className,
        ));
      }
      nodeStart = nodeEnd;
    }
    return merged;
  }

  TextSpan _buildSpanFromNodes(List<_HighlightNode> nodes, TextStyle baseStyle) {
    return TextSpan(
      children: nodes.map((e) => TextSpan(
          text: e.value,
          style: _findStyle(e.className)
        )).toList(),
      style: baseStyle
    );
  }

  TextStyle? _findStyle(String? className) {
    String? name = className;
    while (name != null && name.isNotEmpty) {
      final TextStyle? style = _theme?.theme[name];
      if (style != null) {
        return style;
      }
      // tree-sitter capture names nest with '.':
      // `string.escape` -> `string`, `function.method.call` -> `function`.
      final int dot = name.lastIndexOf('.');
      if (dot >= 0) {
        name = name.substring(0, dot);
        continue;
      }
      // hl.js class names nest with '-': `title-function_` -> `function_`.
      final int dash = name.indexOf('-');
      if (dash < 0) {
        break;
      }
      name = name.substring(dash + 1);
    }
    return null;
  }

  void _onCodesChanged() {
    if (_controller.preValue?.codeLines == _controller.codeLines) {
      return;
    }
    _docDirty = true;
    _dirty = true;
    _pump();
  }

  /// Called by the render object each layout with the strict visible line
  /// range. Widens the highlight window if it changed; a no-op otherwise.
  void setViewport(int first, int last) {
    if (first == _firstVisible && last == _lastVisible) {
      return;
    }
    _firstVisible = first;
    _lastVisible = last;
    _dirty = true;
    _pump();
  }

  // Dispatches at most one worker run at a time, always against the latest
  // viewport, shipping the full buffer only when the document changed since the
  // last shipped run. Collapses bursts of scroll/edit notifications into one
  // trailing run (the isolate tasker is FIFO and does not coalesce).
  void _pump() {
    if (_running || !_dirty) {
      return;
    }
    _dirty = false;
    if (_theme == null) {
      _docDirty = false;
      _byText = const <String, _HighlightResult>{};
      value = _HighlightResults.empty;
      return;
    }
    final CodeLines codeLines = _controller.codeLines;
    final bool ship = _docDirty || _sentCodeLines == null;
    _docDirty = false;
    if (ship) {
      _sentCodeLines = codeLines;
    }
    final int lineCount = codeLines.length;
    final int first = max(0, _firstVisible - _kHighlightMargin);
    final int last = min(lineCount - 1, _lastVisible + _kHighlightMargin);
    _running = true;
    _engine.run(ship ? codeLines : null, first, last, _onResult);
  }

  void _onResult(_HighlightResults result) {
    value = result;
    final Map<String, _HighlightResult> byText = <String, _HighlightResult>{};
    for (final _HighlightResult r in result.results) {
      if (r.nodes.isNotEmpty) {
        byText[r.source] = r;
      }
    }
    _byText = byText;
    _running = false;
    _pump();
  }

}

class _CodeHighlightEngine {

  late final _IsolateTasker<_HighlightPayload, _HighlightResults> _tasker;

  CodeHighlightTheme? _theme;

  /// This editor's key in its worker.
  final int _editor = _nextEditor++;
  static int _nextEditor = 0;

  /// The grammar map this editor's worker was last sent: sent with the
  /// editor's first request and again only when the theme brings another,
  /// not with every request.
  Map<String, Grammar>? _shipped;

  _CodeHighlightEngine(final CodeHighlightTheme? theme) {
    _theme = theme;
    // Two workers: a long first parse (a 100k-line file, about 700 ms) on
    // one leaves the other free for the editors beside it.
    _tasker = _IsolateTasker<_HighlightPayload, _HighlightResults>(
        'CodeHighlightEngine', _run,
        workers: 2);
  }

  // A null theme disables highlighting (the editor renders plain text).
  set theme(CodeHighlightTheme? value) {
    _theme = value;
  }

  void dispose() {
    _tasker.run(_HighlightPayload.release(_editor), (_) {});
    _tasker.close();
  }

  void run(CodeLines? codes, int firstLine, int lastLine,
      IsolateCallback<_HighlightResults> callback) {
    final String? languageId = _theme?.languageId;
    final Map<String, Grammar> grammars =
        _theme?.grammars ?? const <String, Grammar>{};
    final Grammar? grammar = grammars[languageId];
    if (languageId == null || grammar == null) {
      callback(_HighlightResults.empty);
      return;
    }
    final bool ship = !identical(grammars, _shipped);
    _shipped = grammars;
    _tasker.run(
      _HighlightPayload(_editor, codes, firstLine, lastLine, languageId,
          ship ? grammars : null),
      callback,
    );
  }

  @pragma('vm:entry-point')
  static _HighlightResults _run(_HighlightPayload payload) {
    final String? languageId = payload.languageId;
    if (languageId == null) {
      for (final Highlighter highlighter
          in _isoEditors.remove(payload.editor)?.values ?? const <Highlighter>[]) {
        highlighter.dispose();
      }
      return _HighlightResults.empty;
    }
    payload.grammars?.forEach(_register);
    final Grammar? grammar = _isoGrammars[languageId];
    if (grammar == null) {
      return _HighlightResults.empty;
    }
    final Highlighter highlighter =
        (_isoEditors[payload.editor] ??= <String, Highlighter>{})[languageId] ??=
            Highlighter(grammar,
                grammars: _isoGrammars, resources: _isoResources);
    final CodeLines? codes = payload.codes;
    if (codes != null) {
      highlighter.update(codes.asString(TextLineBreak.lf, false));
    }
    final WindowHighlight window =
        highlighter.highlightWindow(payload.firstLine, payload.lastLine);
    final List<_HighlightResult> results = <_HighlightResult>[
      for (final LineHighlight line in window.lines)
        _buildLineResult(line.text, line.ranges),
    ];
    return _HighlightResults(window.firstLine, results);
  }

}

class _HighlightPayload {

  final int editor;
  final CodeLines? codes;
  final int firstLine;
  final int lastLine;

  /// Null asks the worker to free [editor]'s highlighters.
  final String? languageId;

  /// Every grammar the editor knows, so a grammar's injections can resolve
  /// the languages they name. Null when the worker holds this map already.
  final Map<String, Grammar>? grammars;

  const _HighlightPayload(this.editor, this.codes, this.firstLine,
      this.lastLine, this.languageId, this.grammars);

  const _HighlightPayload.release(this.editor)
      : codes = null,
        firstLine = 0,
        lastLine = 0,
        languageId = null,
        grammars = null;

}

/// Inside a highlight worker isolate, shared by the editors it serves: each
/// editor's tree-sitter highlighters by language id (its documents' trees),
/// the grammars by language id, and one parser and compiled query set per
/// grammar, so a query compiles once per worker, not once per editor mount.
final Map<int, Map<String, Highlighter>> _isoEditors =
    <int, Map<String, Highlighter>>{};
final Map<String, Grammar> _isoGrammars = <String, Grammar>{};
final HighlightResources _isoResources = HighlightResources();

/// Keeps the grammar the worker holds for [id] when [grammar] is the same
/// one sent again, so its compiled resources stay in use.
void _register(String id, Grammar grammar) {
  final Grammar? known = _isoGrammars[id];
  if (known == null ||
      known.id != grammar.id ||
      known.language != grammar.language ||
      known.highlightsScm != grammar.highlightsScm ||
      known.injectionsScm != grammar.injectionsScm) {
    _isoGrammars[id] = grammar;
  }
}

/// Converts one line's [ranges] into a full-coverage [_HighlightResult]: gap
/// nodes (no class) fill the unstyled stretches so the node values concatenate
/// to exactly [text], letting `_buildSpan` take its `source == text` fast path.
/// A line with no ranges yields empty nodes (plain text).
_HighlightResult _buildLineResult(String text, List<StyledRange> ranges) {
  if (ranges.isEmpty) {
    return _HighlightResult(const []);
  }
  final List<_HighlightNode> nodes = <_HighlightNode>[];
  int cursor = 0;
  for (final StyledRange r in ranges) {
    final int start = r.start < 0 ? 0 : r.start;
    final int end = r.end > text.length ? text.length : r.end;
    if (start >= end) {
      continue;
    }
    if (start > cursor) {
      nodes.add(_HighlightNode(text.substring(cursor, start)));
    }
    nodes.add(_HighlightNode(text.substring(start, end), r.capture));
    cursor = end;
  }
  if (cursor < text.length) {
    nodes.add(_HighlightNode(text.substring(cursor)));
  }
  return _HighlightResult(nodes);
}

class _HighlightResult {
  final List<_HighlightNode> nodes;

  _HighlightResult(this.nodes);

  String get source => nodes.map((e) => e.value).join();
}

/// A windowed batch of per-line highlight results: [results] are the styled
/// lines starting at absolute line index [start]. Indexing by an absolute line
/// outside the window yields null, so the consumer falls back to plain text.
class _HighlightResults {
  const _HighlightResults(this.start, this.results);

  final int start;
  final List<_HighlightResult> results;

  static const _HighlightResults empty =
      _HighlightResults(0, <_HighlightResult>[]);

  _HighlightResult? operator [](int index) {
    final int i = index - start;
    return (i < 0 || i >= results.length) ? null : results[i];
  }
}

class _HighlightNode {

  final String? className;
  final String value;

  const _HighlightNode(this.value, [this.className]);
}
