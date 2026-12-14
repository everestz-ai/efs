// Copyright 2026 the Efs authors
// SPDX-License-Identifier: Apache-2.0

/// Chunk-level content access for `fs_data` (plan §5.1 dense profile).
///
/// Chunks are addressed by `(ino, chunk_index)`. Reads tolerate missing
/// chunks inside the logical size as zeros (recognized sparse legacy
/// dialects on import); writes maintain the dense invariant — every
/// chunk below the logical size exists and the last chunk ends exactly
/// at the size. Callers always invoke these inside a transaction (or a
/// pinned read transaction on a snapshot connection).
library;

import 'dart:math';
import 'dart:typed_data';

import '../db/system_database.dart';

/// Stored bytes of one chunk, or null when the row is absent.
Uint8List? readChunk(Database db, int ino, int chunkIndex) {
  final rows = db.select(
    'SELECT data FROM fs_data WHERE ino = ? AND chunk_index = ?',
    [ino, chunkIndex],
  );
  if (rows.isEmpty) return null;
  final data = rows.first['data'];
  if (data is Uint8List) return data;
  if (data is List<int>) return Uint8List.fromList(data);
  return null;
}

/// Upserts one chunk row.
void writeChunk(Database db, int ino, int chunkIndex, Uint8List data) {
  db.execute(
    'INSERT OR REPLACE INTO fs_data (ino, chunk_index, data) VALUES (?, ?, ?)',
    [ino, chunkIndex, data],
  );
}

/// Deletes all chunks of [ino] at index >= [fromIndex].
void deleteChunksFrom(Database db, int ino, int fromIndex) {
  db.execute('DELETE FROM fs_data WHERE ino = ? AND chunk_index >= ?', [
    ino,
    fromIndex,
  ]);
}

/// Reads `[start, start + length)` clamped to [size] as one bounded
/// buffer. Missing/short stored chunks read as zeros. Callers bound
/// [length] (<= 1 MiB windows; `readFile` accumulates its own cap).
/// [resolveChunk], when given, supplies chunk bytes instead of the
/// raw local row (COW inherited-range resolution in the FS engine).
Uint8List readChunkRange(
  Database db,
  int chunkSize,
  int ino,
  int size,
  int start,
  int length, {
  Uint8List? Function(int ino, int chunkIndex)? resolveChunk,
}) {
  if (start >= size || length <= 0) return Uint8List(0);
  final end = min(size, start + length);
  final builder = BytesBuilder(copy: false);
  var pos = start;
  while (pos < end) {
    final index = pos ~/ chunkSize;
    final inChunk = pos % chunkSize;
    final want = min(chunkSize - inChunk, end - pos);
    final stored = resolveChunk != null
        ? resolveChunk(ino, index)
        : readChunk(db, ino, index);
    if (stored == null || stored.length <= inChunk) {
      builder.add(Uint8List(want));
    } else {
      final available = min(want, stored.length - inChunk);
      builder.add(Uint8List.sublistView(stored, inChunk, inChunk + available));
      if (available < want) builder.add(Uint8List(want - available));
    }
    pos += want;
  }
  return builder.toBytes();
}

/// Writes zero chunks covering `[from, to)` (dense gap fill). Both
/// bounds are logical byte offsets within the (new) file size.
void fillZeroRange(
  Database db,
  int chunkSize,
  int ino,
  int from,
  int to,
) {
  var pos = from;
  while (pos < to) {
    final index = pos ~/ chunkSize;
    final inChunk = pos % chunkSize;
    final want = min(chunkSize - inChunk, to - pos);
    if (inChunk == 0 && want == chunkSize) {
      writeChunk(db, ino, index, Uint8List(chunkSize));
    } else {
      // Combine with any stored bytes so a later splice sees dense data.
      final buffer = Uint8List(chunkSize);
      final stored = readChunk(db, ino, index);
      if (stored != null) {
        buffer.setRange(0, min(chunkSize, stored.length), stored);
      }
      buffer.fillRange(inChunk, inChunk + want, 0);
      writeChunk(
        db,
        ino,
        index,
        Uint8List.sublistView(buffer, 0, inChunk + want),
      );
    }
    pos += want;
  }
}
