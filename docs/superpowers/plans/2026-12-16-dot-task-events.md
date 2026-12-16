# AgentDesk Dot task events implementation plan

**Goal:** Show the last verified lifecycle status of explicitly opted-in Dot tasks on the same AgentDesk timeline as WorkBuddy and Codex.

**Architecture:** Keep same-user authenticated local socket and one-event publishing. Gate a distinct Dot journal mode so v1 snapshots cannot impersonate v2 Dot task events. Journal writes are small, atomic, owner-only and never contain raw conversation contents. Don't create a network endpoint or heartbeat. A terminal notification persists; stale active rows are neutral.

**Tech stack:** macOS 13+, Swift Foundation/SwiftUI, HMAC, Unix socket, standard library Python.

1. Test the unauthenticated default, actual v2 socket ACK, scope, timestamps, strict field schema, out-of-order revisions, duplicate event IDs, persistent terminal row, stale active row, revocation.
2. Implement the minimal authenticated journal, small read bounds and local audit records; port receiver/UI against the test contract.
3. Implement and test the disposable local producer with a 500 ms total budget and no retries; verify offline/blackhole returns without blocking main work.
4. Build and test the Mac candidate, then actual native isolated window with synthetic current Dot events; run legacy WorkBuddy/Codex suite and real expiry/restart. Stage only intended source changes; governed replacement and rollback only if verified.
5. Keep ChatGPT native/cloud unconnected absent a source. Treat ChatGPT Work as a separate explicit authorization and execution verification, not an automatically inferred status, and don't request access to private conversation contents.
