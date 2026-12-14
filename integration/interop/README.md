# Interop tests

Cross-implementation compatibility (see `SPEC.md` Compatibility and
`benchmarks/README.md`):

- Read our `spec-0.4` exports back with pinned upstream readers
  (strict profile and `upstream-sdk-0.4` audit dialect separately).
- Import upstream-generated databases via validated reconstruction;
  verify content/audit hashes; normalize recognized sparse holes and
  legacy timestamps; reject ambiguous/corrupt/encrypted inputs.
- Old-fixture opens and migration interruption at each publish step.

Phase 1 starts fixture generation + detection probes; Phases 6/8 own
audit-dialect and import/export gates. Matching table names or SQLite
headers do **not** count as interop evidence.
