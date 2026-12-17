#!/usr/bin/env python3
"""Best-effort provider hook adapter for Agent Status."""

import json
import os
from pathlib import Path
import socket
import sqlite3
import subprocess
import sys
import uuid

_PROCESS_CHAIN = None


def argument_value(name):
    try:
        index = sys.argv.index(name)
        return sys.argv[index + 1]
    except (ValueError, IndexError):
        return None


def process_chain():
    global _PROCESS_CHAIN
    if _PROCESS_CHAIN is not None:
        return _PROCESS_CHAIN

    entries = []
    pid = os.getppid()
    for _ in range(12):
        if pid <= 1:
            break
        try:
            result = subprocess.run(
                ["ps", "-o", "ppid=,command=", "-p", str(pid)],
                capture_output=True,
                text=True,
                timeout=0.15,
                check=False,
            )
            parts = result.stdout.strip().split(None, 1)
            if len(parts) != 2:
                break
            entries.append((pid, parts[1].lower()))
            pid = int(parts[0])
        except Exception:
            break
    _PROCESS_CHAIN = entries
    return entries


def process_ancestry():
    return [command for _, command in process_chain()]


def provider_process_id(provider):
    marker = "claude" if provider == "claude" else "codex"
    for pid, command in process_chain():
        executable = os.path.basename(command.split(None, 1)[0]).lower()
        if marker in executable:
            return pid
        if executable in ("node", "bun", "deno") and marker in command:
            return pid
    return None


def provider_for(payload):
    explicit = argument_value("--provider")
    if explicit in ("codex", "claude"):
        return explicit
    value = str(payload.get("provider", "")).lower()
    if "claude" in value:
        return "claude"
    if "codex" in value:
        return "codex"
    ancestry = " ".join(process_ancestry())
    return "claude" if "claude" in ancestry else "codex"


def host_for(provider, payload):
    supplied = str(
        payload.get("host")
        or payload.get("host_application")
        or payload.get("client")
        or ""
    ).lower()
    ancestry = " ".join(process_ancestry())
    if provider == "claude":
        desktop = "desktop" in supplied or "claude.app/contents/" in ancestry
    else:
        # The desktop app is now ChatGPT.app. Merely finding its bundled CLI
        # under Resources is insufficient: that CLI can also run in a terminal.
        desktop = "desktop" in supplied or any(
            marker in ancestry
            for marker in (
                "codex.app/contents/macos/",
                "chatgpt.app/contents/macos/",
            )
        )
    if provider == "claude":
        return "claudeDesktop" if desktop else "claudeCLI"
    return "codexDesktop" if desktop else "codexCLI"


def first_string(payload, keys):
    for key in keys:
        value = payload.get(key)
        if isinstance(value, str) and value:
            return value
    return None


def codex_transcript_metadata(payload):
    path = first_string(payload, ("transcript_path", "transcriptPath"))
    if not path:
        return {}
    try:
        # Read only the session header, never prompts or the rest of the chat.
        with open(path, encoding="utf-8") as stream:
            header = json.loads(stream.readline(64 * 1024))
        if isinstance(header, dict) and header.get("type") == "session_meta":
            metadata = header.get("payload")
            if isinstance(metadata, dict):
                return metadata
    except (OSError, ValueError):
        pass
    return {}


def codex_background_session(payload, host):
    # Verified with Codex 0.177.1: both thread/sample predictions and other
    # ephemeral UI helpers emit lifecycle hooks with transcript_path: null.
    # Persistent conversations (including paginated history) have a path.
    # Require an explicit null; old/missing metadata must not hide real work.
    # CLI --ephemeral is intentional user work, so this rule is desktop-only.
    return host == "codexDesktop" and any(
        key in payload and payload[key] is None
        for key in ("transcript_path", "transcriptPath")
    )


def codex_conversation_id(session_id, metadata):
    candidate = first_string(metadata, ("id",)) or session_id
    try:
        return str(uuid.UUID(candidate))
    except (ValueError, TypeError, AttributeError):
        return None


def display_name(value):
    if isinstance(value, str) and value.strip():
        return " ".join(value.split())[:512]
    return None


def codex_conversation_name(conversation_id):
    if not conversation_id:
        return None
    home = Path(os.environ.get("CODEX_HOME") or Path.home() / ".codex").expanduser()
    try:
        databases = sorted(
            home.glob("state_*.sqlite"),
            key=lambda path: int(path.stem.removeprefix("state_")),
            reverse=True,
        )
    except (OSError, ValueError):
        databases = []
    for database in databases:
        try:
            connection = sqlite3.connect(
                database.resolve().as_uri() + "?mode=ro", uri=True, timeout=0.05
            )
            try:
                row = connection.execute(
                    "SELECT name FROM threads WHERE id = ?", (conversation_id,)
                ).fetchone()
                if row and display_name(row[0]):
                    return display_name(row[0])
            finally:
                connection.close()
        except (OSError, sqlite3.Error):
            pass

    # Older versions store the same display name in an append-only index.
    # Do not use threads.title: it can contain the entire first user prompt.
    try:
        with (home / "session_index.jsonl").open("rb") as stream:
            size = stream.seek(0, os.SEEK_END)
            start = max(0, size - 1024 * 1024)
            stream.seek(start)
            if start:
                stream.readline()
            lines = stream.read().splitlines()
        for line in reversed(lines):
            try:
                entry = json.loads(line)
                if entry.get("id") == conversation_id:
                    return display_name(entry.get("thread_name"))
            except (ValueError, AttributeError):
                continue
    except OSError:
        pass
    return None


def codex_question_tool(payload):
    name = first_string(payload, ("tool_name", "toolName")) or ""
    # Built-ins may be exposed in the functions or message_user namespace.
    for prefix in ("functions.", "message_user.", "message_user__"):
        if name.startswith(prefix):
            name = name[len(prefix):]
            break
    return name if name in ("request_user_input", "request_user_input_async") else None


def accepted_async_question(payload):
    response = payload.get("tool_response")
    if isinstance(response, str):
        try:
            response = json.loads(response)
        except ValueError:
            return False
    return isinstance(response, dict) and response.get("accepted") is True


def activity_for(event, payload, provider=None):
    normalized = event.lower().replace("_", "").replace("-", "")
    if provider == "codex":
        question_tool = codex_question_tool(payload)
        if normalized == "pretooluse" and question_tool == "request_user_input":
            return "waiting"
        # Async calls return when the question is displayed, before an answer.
        if (normalized == "posttooluse"
                and question_tool == "request_user_input_async"
                and accepted_async_question(payload)):
            return "waiting"
    if normalized in ("stop", "stopfailure"):
        return "finished"
    if normalized == "interrupt":
        return "ended"
    if normalized == "sessionend":
        return "idle"
    if normalized == "permissionrequest":
        return "waiting"
    if normalized == "notification":
        notification = str(
            payload.get("notification_type")
            or payload.get("notificationType")
            or payload.get("type")
            or ""
        ).lower().replace("_", "").replace("-", "")
        if provider == "claude" and notification == "idleprompt":
            return "finished"
        if notification in (
            "permissionprompt",
            "elicitationdialog",
            "inputrequired",
            "approvalrequired",
        ):
            return "waiting"
        return None
    if normalized == "sessionstart":
        source = str(payload.get("source") or "").lower()
        if source == "compact":
            return None
        return "idle"
    if normalized in ("precompact", "postcompact"):
        return None
    if normalized in (
        "userpromptsubmit",
        "pretooluse",
        "posttooluse",
        "posttoolusefailure",
        "subagentstart",
        "subagentstop",
    ):
        return "working"
    return None


def socket_path():
    return "/tmp/agent-status-{}.sock".format(os.getuid())


def send_event(event):
    payload = json.dumps(event, separators=(",", ":")).encode("utf-8")
    try:
        connection = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        connection.settimeout(0.15)
        try:
            connection.connect(socket_path())
            connection.sendall(payload)
            connection.shutdown(socket.SHUT_WR)
        finally:
            connection.close()
    except (OSError, ValueError):
        pass


def main():
    codex_stop = False
    try:
        payload = json.load(sys.stdin)
        if not isinstance(payload, dict):
            return

        event_name = first_string(
            payload,
            ("hook_event_name", "hookEventName", "event_name", "eventName", "event"),
        )
        if not event_name:
            return
        provider = provider_for(payload)
        codex_stop = (
            provider == "codex"
            and event_name.lower().replace("_", "").replace("-", "") == "stop"
        )
        host = host_for(provider, payload)
        if provider == "codex" and codex_background_session(payload, host):
            return
        activity = activity_for(event_name, payload, provider)
        if activity is None:
            return

        session_id = first_string(
            payload,
            (
                "session_id",
                "sessionId",
                "thread_id",
                "threadId",
                "conversation_id",
                "conversationId",
            ),
        )
        if not session_id:
            return

        metadata = codex_transcript_metadata(payload) if provider == "codex" else {}
        if provider == "codex" and metadata.get("originator") == "Codex Desktop":
            host = "codexDesktop"
        normalized = {
            "sessionID": session_id,
            "host": host,
            "activity": activity,
            "sourceEvent": event_name,
        }
        if (provider == "codex" and activity == "waiting"
                and codex_question_tool(payload) == "request_user_input_async"):
            normalized["pendingUserInput"] = True
        name = first_string(
            payload,
            ("session_name", "sessionName", "thread_name", "threadName", "title"),
        )
        if provider == "codex":
            conversation_id = codex_conversation_id(session_id, metadata)
            if conversation_id:
                normalized["conversationID"] = conversation_id
            name = codex_conversation_name(conversation_id) or display_name(name)
        if name:
            normalized["name"] = name
        turn_id = first_string(payload, ("turn_id", "turnId"))
        if turn_id:
            normalized["turnID"] = turn_id
        transcript_path = first_string(
            payload,
            ("transcript_path", "transcriptPath"),
        )
        if transcript_path:
            normalized["transcriptPath"] = transcript_path
        working_directory = first_string(
            payload,
            ("cwd", "working_directory", "workingDirectory"),
        )
        if working_directory:
            normalized["workingDirectory"] = working_directory
        process_id = provider_process_id(provider)
        if process_id is not None:
            normalized["processID"] = process_id
        send_event(normalized)
    except Exception:
        # Hooks must never alter or delay the provider workflow.
        pass
    finally:
        # Even suppressed helper Stops require a valid hook result.
        if codex_stop:
            sys.stdout.write("{}")


if __name__ == "__main__":
    main()
