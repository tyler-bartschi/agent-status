# Agent Status Architecture

Agent Status is a menu-bar macOS application that renders a click-expandable
status surface around the built-in display notch. It accepts lifecycle events
from Codex and Claude hooks over a local Unix-domain socket.

## Modules

- `AgentStatusCore`: provider-neutral session model, aggregation, event decoding,
  and the revision-safe three-second Finished lifecycle.
- `AgentStatusIntegration`: owner-only socket transport and idempotent provider
  hook configuration management.
- `AgentStatusApp`: AppKit lifecycle, socket server, hook installation,
  preferences and audio, notch panel geometry, and SwiftUI views.
- `Hooks/agent-status-hook.py`: a fire-and-forget adapter that maps provider
  lifecycle payloads into the normalized socket protocol.

The core module contains no AppKit dependencies so state transitions can be
tested deterministically.

## Normalized event flow

```text
Codex / Claude lifecycle hook
        |
        v
agent-status-hook.py
  - identifies provider and host surface
  - maps lifecycle event to Working / Waiting / Finished / Ended
        |
        v
/tmp/agent-status-<uid>.sock
        |
        v
SessionEventServer
  - owner-only socket permissions
  - bounded JSON payload
  - Codable validation
        |
        v
SessionStore (@MainActor)
  - per-session state and revision
  - transcript- and turn-based alias coalescing
  - Finished expiry
  - priority aggregation
        |
        +--> AudioController (each Waiting/Finished transition)
        |
        +--> NotchPanelController / SwiftUI
```

## Status rules

The displayed status is the highest-priority status currently present:

1. Finished
2. Waiting
3. Working

The displayed count includes only sessions in that status. A Finished session
is removed after three seconds unless a newer event changes its revision.
Transition audio is emitted per session, not per aggregate display change.
Ambiguous input notifications are briefly debounced so a following completion
event does not produce a transient Waiting state or tone.
Codex `Stop` and `Interrupt` events flash Finished and then expire the
conversation. `SessionEnd` is cleanup-only so a delayed close or idle timeout
cannot recreate an already-finished conversation. Question marks in final
response text are not treated as approval requests.
Codex structured questions use the existing tool hooks: `PreToolUse` for
`request_user_input` is Waiting and its `PostToolUse` resumes Working. For
`request_user_input_async`, a successful `PostToolUse` with `accepted: true`
sets the normalized optional `pendingUserInput` flag. The store retains Waiting
through tool activity and Stop until UserPromptSubmit, Interrupt, SessionEnd,
or manual removal. Pending state follows coalesced session aliases. Only the
tool name and acceptance result are inspected; question text is not persisted.
There is no documented permission-resolution hook, so permission requests keep
their existing resume behavior on the next lifecycle event.
Claude Code `Stop` and `idle_prompt` events are terminal turn events and map to
Finished; the CLI process does not need to exit. Explicit permission and
input-required notifications map to Waiting.
Context compaction hooks are deliberately status-neutral. Claude can run
PreCompact, PostCompact, and a compact-sourced SessionStart while preparing a
recap; none of those maintenance events may revive a Finished session.

Codex desktop helper hooks with an explicit null transcript path are discarded
before normalization, including their Stop and SessionEnd callbacks. This
prevents Composer predictions and other ephemeral UI helpers from producing
rows, counts, completion flashes, or sounds. A missing transcript field is not
equivalent to null. CLI ephemeral sessions retain the existing lifecycle.

## Provider integration

Codex and Claude Code both support command lifecycle hooks whose input is a JSON
object on standard input. The bundled hook adapter accepts the shared event
names and provider-specific fields, then emits a stable normalized event.

Codex CLI and Codex desktop share the user-level `~/.codex/hooks.json`
configuration. Claude Code uses `~/.claude/settings.json`. The hook determines
CLI versus desktop from its process ancestry. Claude desktop support uses the
same adapter when the desktop product invokes compatible local agent hooks;
the app does not infer conversation state from process existence alone.

Codex desktop detection recognizes ChatGPT.app and the older Codex.app, with
the transcript's originator as a fallback. The adapter reads only the transcript
header for the conversation identity. Display names come from the read-only
Codex state database's `threads.name` field, falling back to recent entries in
`session_index.jsonl`. `threads.title` is not a display-name fallback because
it may contain the original prompt. Missing names remain blank; later events
refresh the name if it becomes available or changes.

The provider conversation ID is preserved separately from hook aliases through
session coalescing. Expanded Codex desktop rows open a validated
`codex://threads/<uuid>` link using the `com.openai.codex` application bundle
identifier, which ChatGPT.app retains. Missing identities or rejected URL opens
fall back to activating the app. The forget button remains a separate action.

Hook installers replace only Agent Status-owned entries and preserve unrelated
user configuration. Provider callbacks use ordered delivery so older events
cannot overwrite a newer lifecycle state. Codex requires the user to review
and trust newly installed non-managed hooks.

## macOS shell

The app is packaged as an `LSUIElement` application. Its notch surface is a
borderless non-activating panel on the built-in display, positioned from
`auxiliaryTopLeftArea` and `auxiliaryTopRightArea`, with a centered fallback
for displays without a notch. The panel joins all Spaces and uses constrained
hit testing so transparent areas do not intercept clicks.

Status symbols use Core Animation so repeating Working and Waiting motion runs
on the compositor without SwiftUI timers. Waiting combines an in-bounds
expanding ring with a heartbeat, and Finished uses a one-shot checkmark
animation. All symbols provide static variants when Reduce Motion is enabled.
The top-anchored panel frame animates while the list fades, keeping the compact
bar fixed against the screen edge. The whole panel fades when its final session
expires. Only the lower panel corners are rounded. Global and local mouse
monitors collapse it on outside clicks. Expanded rows expose a manual forget
action; provider events are allowed to recreate forgotten sessions.
The panel joins every Space and other applications' fullscreen Spaces as a
fullscreen auxiliary window. Its screen-saver window level keeps it above
fullscreen content. AppKit manages its Space membership; the app deliberately
does not reorder the panel during fullscreen transitions because doing so can
associate it with the outgoing Space.

The menu-bar status item opens settings for launch-at-login, separate Waiting
and Finished sound controls, volume, hook installation status, and the source
repository.

## Operational constraints

- The socket is local, per-user, owner-only, and recreated on application
  launch when a stale socket is present.
- Hooks are best-effort and never block the agent workflow on delivery failure.
- CLI sessions are removed when their provider process exits. Working desktop
  sessions and sessions without process metadata expire after 30 minutes
  without a lifecycle event; Waiting sessions require input or manual removal.
- Hook payloads and transcript formats are not persisted by the app.
- There are no telemetry or update-service dependencies.
