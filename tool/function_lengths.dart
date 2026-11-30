// Copyright © 2026 & onwards, Alessandro Di Ronza <ales.drnz@gmail.com>.
// All rights reserved.
// Use of this source code is governed by BSD 3-Clause license that can be found in the LICENSE file.

/// Fails when a function or method in `lib/` is longer than a limit.
///
/// ```sh
/// dart tool/function_lengths.dart [--max N] [--all]
/// ```
///
/// Run as a script, not with `dart run`, which builds the package's hooks
/// first and so needs its libsmb2.
///
/// Counts the lines of every function, method, getter, setter, operator
/// and constructor in `lib/` (generated `*.g.dart` files left out), from
/// its first line after the doc comment and annotations to its last.
/// Lists the ones longer than `--max` (default 120), longest first, and
/// exits 1 when there is any. `--all` lists every one over 60 lines
/// instead, as a report, and still fails only past `--max`.
library;

import 'dart:io';

import 'package:analyzer/dart/analysis/features.dart';
import 'package:analyzer/dart/analysis/utilities.dart';
import 'package:analyzer/dart/ast/ast.dart';
import 'package:analyzer/dart/ast/visitor.dart';
import 'package:analyzer/source/line_info.dart';

/// The length listed by `--all`, for a report below the limit.
const _report = 60;

void main(List<String> args) {
  var limit = 120;
  var all = false;
  for (var i = 0; i < args.length; i++) {
    switch (args[i]) {
      case '--max' when i + 1 < args.length:
        final n = int.tryParse(args[++i]);
        if (n == null || n < 1) _usage();
        limit = n;
      case '--all':
        all = true;
      default:
        _usage();
    }
  }
  final root = File.fromUri(Platform.script).parent.parent;
  final lib = Directory('${root.path}/lib');
  final lengths = <_Length>[];
  final files =
      lib
          .listSync(recursive: true)
          .whereType<File>()
          .where((f) => f.path.endsWith('.dart'))
          .where((f) => !f.path.endsWith('.g.dart'))
          .toList()
        ..sort((a, b) => a.path.compareTo(b.path));
  for (final file in files) {
    final parsed = parseFile(
      path: file.absolute.path,
      featureSet: FeatureSet.latestLanguageVersion(),
    );
    final name = file.path.substring(root.path.length + 1);
    parsed.unit.accept(_Collector(name, parsed.lineInfo, lengths));
  }
  lengths.sort((a, b) => b.lines.compareTo(a.lines));
  final shown = all ? _report : limit;
  final over = lengths.where((l) => l.lines > limit).length;
  for (final l in lengths.where((l) => l.lines > shown)) {
    stdout.writeln('${l.lines.toString().padLeft(5)}  ${l.where}  ${l.name}');
  }
  if (over > 0) {
    stderr.writeln('$over function(s) longer than $limit lines.');
    exit(1);
  }
  stdout.writeln('No function in lib/ is longer than $limit lines.');
}

Never _usage() {
  stderr.writeln('Usage: dart tool/function_lengths.dart [--max N] [--all]');
  exit(64);
}

final class _Length {
  final String name;
  final String where;
  final int lines;

  _Length(this.name, this.where, this.lines);
}

final class _Collector extends RecursiveAstVisitor<void> {
  final String file;
  final LineInfo lineInfo;
  final List<_Length> lengths;

  _Collector(this.file, this.lineInfo, this.lengths);

  void _add(AstNode node, String name) {
    // The doc comment and the annotations are not the function's body.
    final start = switch (node) {
      AnnotatedNode() => node.firstTokenAfterCommentAndMetadata.offset,
      _ => node.offset,
    };
    final first = lineInfo.getLocation(start).lineNumber;
    final last = lineInfo.getLocation(node.end).lineNumber;
    lengths.add(_Length(name, '$file:$first', last - first + 1));
  }

  /// The name of the class, mixin, enum or extension around [node], with a
  /// dot; empty at the top level.
  String _owner(AstNode node) {
    for (AstNode? p = node.parent; p != null; p = p.parent) {
      if (p is ClassDeclaration ||
          p is MixinDeclaration ||
          p is EnumDeclaration ||
          p is ExtensionDeclaration ||
          p is ExtensionTypeDeclaration) {
        return '${_declarationName(p)}.';
      }
    }
    return '';
  }

  /// The name a declaration's source gives it after its keyword: the
  /// analyzer versions this tool runs with (12 to 14, as the SDKs the
  /// package supports resolve them) name the node's parts differently.
  static String _declarationName(AstNode declaration) {
    final m = _keywordAndName.firstMatch(declaration.toSource());
    final name = m?.group(1);
    return name == null || name == 'on' ? '<extension>' : name;
  }

  static final _keywordAndName = RegExp(
    r'\b(?:extension\s+type|class|mixin|enum|extension)\s+(\w+)',
  );

  @override
  void visitFunctionDeclaration(FunctionDeclaration node) {
    // A local function counts as part of the one around it.
    if (node.parent is CompilationUnit) _add(node, node.name.lexeme);
    super.visitFunctionDeclaration(node);
  }

  @override
  void visitMethodDeclaration(MethodDeclaration node) {
    _add(node, '${_owner(node)}${node.name.lexeme}');
    super.visitMethodDeclaration(node);
  }

  @override
  void visitConstructorDeclaration(ConstructorDeclaration node) {
    final named = node.name?.lexeme;
    final owner = _owner(node);
    final type = owner.isEmpty ? '<constructor>' : owner;
    _add(
      node,
      named == null ? type.substring(0, type.length - 1) : '$type$named',
    );
    super.visitConstructorDeclaration(node);
  }
}
