// Copyright 2026 the Efs authors
// SPDX-License-Identifier: Apache-2.0

/// Virtual-path validation (plan §4).
///
/// This is deliberately *lexical validation only*: it checks that a path
/// is absolute, well-formed UTF-8, and within size limits, and splits it
/// into raw components. It performs **no** resolution — `.`/`..` and
/// symlink expansion happen component-by-component inside the using
/// transaction (Phase 3 resolver), because lexical normalization changes
/// the meaning of paths such as `link/../x`.
///
/// Rules enforced here:
/// * absolute, `/`-separated, rooted at `/`; `\` is an ordinary character;
/// * no NUL/control characters, no unpaired surrogates, no empty
///   components (`//` is rejected rather than collapsed);
/// * component byte length <= [maxVirtualNameBytes];
/// * total encoded byte length <= [maxVirtualPathBytes].
library;

import 'dart:convert';

import '../errors.dart';

/// Maximum UTF-8 byte length of a single virtual name.
const int maxVirtualNameBytes = 255;

/// Maximum UTF-8 byte length of a complete virtual path.
const int maxVirtualPathBytes = 4096;

/// A validated virtual path, split into raw (unresolved) components.
///
/// [value] is the canonical stored form: `/` for the root, otherwise
/// `/` + components joined by `/`, without any trailing slash. The
/// trailing-slash requirement ("must name a directory") is preserved
/// separately in [trailingSlash] and participates in equality.
final class VirtualPath {
  const VirtualPath._(
    this._value,
    this.components, {
    this.trailingSlash = false,
  });

  /// Parses and validates [raw].
  ///
  /// Throws [EfsException] with code `invalidPath` on any violation.
  /// `.` and `..` components are accepted verbatim; they are interpreted
  /// by the resolver in the using transaction, never here.
  factory VirtualPath.parse(String raw) {
    EfsException invalid(String reason) =>
        EfsException(EfsErrorCode.invalidPath, reason);

    if (raw.isEmpty) throw invalid('virtual path must not be empty');
    if (!raw.startsWith('/')) {
      throw invalid('virtual path must be absolute (start with /)');
    }
    if (!_isWellFormedUnicode(raw)) {
      throw invalid('virtual path is not valid Unicode');
    }
    for (final unit in raw.codeUnits) {
      if (unit < 0x20 || unit == 0x7F) {
        throw invalid('virtual path contains a control character');
      }
    }
    if (utf8.encode(raw).length > maxVirtualPathBytes) {
      throw invalid('virtual path exceeds $maxVirtualPathBytes bytes');
    }

    var body = raw.substring(1);
    var trailingSlash = false;
    if (body.endsWith('/')) {
      trailingSlash = true;
      body = body.substring(0, body.length - 1);
    }
    if (body.isEmpty) {
      // Raw was "/" (root). "//" leaves an empty body with a trailing
      // slash and total length > 1: that is an empty-component error.
      if (raw.length > 1) {
        throw invalid('virtual path contains an empty component');
      }
      return const VirtualPath._('/', [], trailingSlash: false);
    }

    final components = body.split('/');
    for (final component in components) {
      if (component.isEmpty) {
        throw invalid('virtual path contains an empty component (//)');
      }
      if (component == '.' || component == '..') continue; // resolver handles
      if (utf8.encode(component).length > maxVirtualNameBytes) {
        throw invalid(
          'virtual name exceeds $maxVirtualNameBytes bytes: ${component.length} chars',
        );
      }
    }
    return VirtualPath._(
      '/${components.join('/')}',
      List.unmodifiable(components),
      trailingSlash: trailingSlash,
    );
  }

  /// Whether [raw] passes [VirtualPath.parse] validation.
  static bool isValid(String raw) {
    try {
      VirtualPath.parse(raw);
      return true;
    } on EfsException {
      return false;
    }
  }

  static bool _isWellFormedUnicode(String value) {
    final units = value.codeUnits;
    for (var i = 0; i < units.length; i++) {
      final unit = units[i];
      if (unit >= 0xD800 && unit <= 0xDBFF) {
        // High surrogate must be followed by a low surrogate.
        if (i + 1 >= units.length) {
          return false;
        }
        final next = units[i + 1];
        if (next < 0xDC00 || next > 0xDFFF) return false;
        i++;
      } else if (unit >= 0xDC00 && unit <= 0xDFFF) {
        return false; // unpaired low surrogate
      }
    }
    return true;
  }

  /// Canonical stored form (no trailing slash; `/` for the root).
  final String _value;

  /// Raw components in order. `.` and `..` appear verbatim — this list is
  /// the resolver's input, not a resolved path.
  final List<String> components;

  /// Whether the input ended with `/`, requiring the result to be a
  /// directory (plan §4 trailing-slash rule).
  final bool trailingSlash;

  /// Canonical stored form of this path.
  String get value => _value;

  /// Whether this is the virtual root `/`.
  bool get isRoot => components.isEmpty;

  /// Number of raw components.
  int get depth => components.length;

  /// Final raw component, or `/` for the root.
  String get name => components.isEmpty ? '/' : components.last;

  @override
  bool operator ==(Object other) =>
      other is VirtualPath &&
      other._value == _value &&
      other.trailingSlash == trailingSlash;

  @override
  int get hashCode => Object.hash(_value, trailingSlash);

  @override
  String toString() => _value;
}
