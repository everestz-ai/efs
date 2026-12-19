# Protocols (future)

Placeholder for the TypeScript worker protocol (see `roadmap.md`):
versioned, length-capped frames over a long-lived compiled Dart worker
(stdout = protocol, stderr = diagnostics), request ids, credit-based
binary streaming, bounded in-flight, capability sessions bound to
grants + epochs. No protocol exists yet; `sdk/typescript/` is created
with that work. Dart 64-bit IDs/counters cross JSON boundaries as
decimal strings (see `AGENTS.md` §5 Compatibility).
