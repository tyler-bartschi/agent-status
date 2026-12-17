import importlib.util
import io
import json
import pathlib
import os
import sqlite3
import sys
import tempfile
import unittest
from unittest import mock

sys.dont_write_bytecode = True

HOOK_PATH = (
    pathlib.Path(__file__).parents[1]
    / "Sources"
    / "AgentStatusApp"
    / "Hooks"
    / "agent-status-hook.py"
)
SPEC = importlib.util.spec_from_file_location("agent_status_hook", HOOK_PATH)
HOOK = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(HOOK)


class HookAdapterTests(unittest.TestCase):
    conversation_id = "01a26770-ea15-7931-9b21-360f75ec27ab"

    def invoke(self, payload, host="codexDesktop"):
        output = io.StringIO()
        with mock.patch.object(sys, "stdin", io.StringIO(json.dumps(payload))), \
             mock.patch.object(sys, "stdout", output), \
             mock.patch.object(sys, "argv", ["hook", "--provider", "codex"]), \
             mock.patch.object(HOOK, "host_for", return_value=host), \
             mock.patch.object(HOOK, "provider_process_id", return_value=123), \
             mock.patch.object(HOOK, "send_event") as send:
            HOOK.main()
        return [call.args[0] for call in send.call_args_list], output.getvalue()

    def test_chatgpt_desktop_is_codex_but_its_bundled_cli_alone_is_cli(self):
        for ancestry, expected in (
            (["/Applications/ChatGPT.app/Contents/MacOS/ChatGPT"], "codexDesktop"),
            (["/Applications/ChatGPT.app/Contents/Resources/codex-cli/bin/codex"], "codexCLI"),
        ):
            with self.subTest(ancestry=ancestry), mock.patch.object(
                HOOK, "process_ancestry", return_value=[entry.lower() for entry in ancestry]
            ):
                self.assertEqual(HOOK.host_for("codex", {}), expected)

    def test_background_desktop_lifecycle_is_silent_including_stop(self):
        for event in ("SessionStart", "UserPromptSubmit", "PreToolUse", "PostToolUse",
                      "PermissionRequest", "Stop", "Interrupt", "SessionEnd"):
            with self.subTest(event=event):
                sent, output = self.invoke({"hook_event_name": event,
                    "session_id": self.conversation_id, "transcript_path": None})
                self.assertEqual(sent, [])
                self.assertEqual(output, "{}" if event == "Stop" else "")

    def test_missing_transcript_metadata_and_ephemeral_cli_are_not_hidden(self):
        for host, metadata in (("codexDesktop", {}), ("codexCLI", {"transcript_path": None})):
            with self.subTest(host=host):
                sent, _ = self.invoke({"hook_event_name": "UserPromptSubmit",
                    "session_id": self.conversation_id, **metadata}, host=host)
                self.assertEqual(sent[0]["activity"], "working")

    def test_real_transcript_recovers_conversation_identity_and_desktop_host(self):
        with tempfile.TemporaryDirectory() as tmp:
            transcript = pathlib.Path(tmp) / "rollout.jsonl"
            transcript.write_text(json.dumps({"type": "session_meta", "payload": {
                "id": self.conversation_id, "originator": "Codex Desktop"}}) + "\n")
            sent, _ = self.invoke({"hook_event_name": "UserPromptSubmit",
                "session_id": "hook-alias", "transcript_path": str(transcript)}, host="codexCLI")
            self.assertEqual(sent[0]["host"], "codexDesktop")
            self.assertEqual(sent[0]["conversationID"], self.conversation_id)

    def test_database_display_name_wins_and_renames_are_reflected(self):
        with tempfile.TemporaryDirectory() as tmp, mock.patch.dict(os.environ, {"CODEX_HOME": tmp}):
            database = pathlib.Path(tmp) / "state_5.sqlite"
            connection = sqlite3.connect(database)
            connection.execute("CREATE TABLE threads (id TEXT, name TEXT, title TEXT)")
            connection.execute("INSERT INTO threads VALUES (?, ?, ?)",
                (self.conversation_id, "Fix status", "Entire user prompt must not be displayed"))
            connection.commit()
            index = pathlib.Path(tmp) / "session_index.jsonl"
            index.write_text(json.dumps({"id": self.conversation_id, "thread_name": "Stale title"}))
            payload = {"hook_event_name": "UserPromptSubmit", "session_id": self.conversation_id,
                       "transcript_path": "/tmp/not-yet-flushed.jsonl"}
            self.assertEqual(self.invoke(payload)[0][0]["name"], "Fix status")
            connection.execute("UPDATE threads SET name = 'Renamed conversation'")
            connection.commit()
            self.assertEqual(self.invoke(payload)[0][0]["name"], "Renamed conversation")
            connection.close()

    def test_index_fallback_uses_latest_actual_name_and_skips_partial_records(self):
        with tempfile.TemporaryDirectory() as tmp, mock.patch.dict(os.environ, {"CODEX_HOME": tmp}):
            (pathlib.Path(tmp) / "state_5.sqlite").write_text("broken database")
            (pathlib.Path(tmp) / "session_index.jsonl").write_text("\n".join([
                json.dumps({"id": self.conversation_id, "thread_name": "Old name"}),
                json.dumps({"id": self.conversation_id, "thread_name": " Current name "}),
                '{"incomplete":',
            ]))
            self.assertEqual(HOOK.codex_conversation_name(self.conversation_id), "Current name")

    def test_unknown_title_is_omitted_and_no_database_is_created(self):
        with tempfile.TemporaryDirectory() as tmp, mock.patch.dict(os.environ, {"CODEX_HOME": tmp}):
            sent, _ = self.invoke({"hook_event_name": "UserPromptSubmit",
                "session_id": self.conversation_id, "transcript_path": "/tmp/unknown.jsonl"})
            self.assertNotIn("name", sent[0])
            self.assertEqual(list(pathlib.Path(tmp).iterdir()), [])

    def test_malformed_transcript_metadata_does_not_hide_real_work(self):
        with tempfile.TemporaryDirectory() as tmp, mock.patch.dict(os.environ, {"CODEX_HOME": tmp}):
            transcript = pathlib.Path(tmp) / "rollout.jsonl"
            transcript.write_text("[]\n")
            sent, _ = self.invoke({"hook_event_name": "UserPromptSubmit",
                "session_id": self.conversation_id, "transcript_path": str(transcript)})
            self.assertEqual(sent[0]["activity"], "working")
            self.assertNotIn("name", sent[0])

    def test_raw_prompt_title_is_never_used_as_a_conversation_name(self):
        with tempfile.TemporaryDirectory() as tmp, mock.patch.dict(os.environ, {"CODEX_HOME": tmp}):
            connection = sqlite3.connect(pathlib.Path(tmp) / "state_5.sqlite")
            connection.execute("CREATE TABLE threads (id TEXT, title TEXT)")
            connection.execute("INSERT INTO threads VALUES (?, ?)", (self.conversation_id, "Raw prompt"))
            connection.commit()
            connection.close()
            self.assertIsNone(HOOK.codex_conversation_name(self.conversation_id))

    def test_maps_lifecycle_states(self):
        self.assertEqual(HOOK.activity_for("UserPromptSubmit", {}), "working")
        self.assertEqual(HOOK.activity_for("PreToolUse", {}), "working")
        self.assertEqual(HOOK.activity_for("PermissionRequest", {}), "waiting")
        self.assertIsNone(
            HOOK.activity_for("Notification", {"notification_type": "idle_prompt"})
        )
        self.assertEqual(HOOK.activity_for("Stop", {}), "finished")
        self.assertEqual(HOOK.activity_for("Interrupt", {}), "ended")
        self.assertEqual(HOOK.activity_for("SessionEnd", {}), "idle")

    def test_stop_question_is_still_a_completed_turn(self):
        payload = {"last_assistant_message": "Which option should I use?"}
        self.assertEqual(HOOK.activity_for("Stop", payload, "codex"), "finished")

    def test_codex_question_waits_until_blocking_tool_returns(self):
        for name in ("request_user_input", "functions.request_user_input",
                     "message_user.request_user_input", "message_user__request_user_input"):
            with self.subTest(name=name):
                payload = {"tool_name": name}
                self.assertEqual(HOOK.activity_for("PreToolUse", payload, "codex"), "waiting")
                self.assertEqual(HOOK.activity_for("PostToolUse", payload, "codex"), "working")

    def test_async_question_marks_pending_only_after_successful_display(self):
        for name in ("request_user_input_async", "functions.request_user_input_async",
                     "message_user.request_user_input_async", "message_user__request_user_input_async"):
            for response in ({"accepted": True}, '{"accepted":true}'):
                with self.subTest(name=name, response=response):
                    payload = {"session_id": "question-session", "tool_name": name,
                               "hook_event_name": "PostToolUse", "tool_response": response}
                    sent, _ = self.invoke(payload)
                    self.assertEqual(sent[0]["activity"], "waiting")
                    self.assertTrue(sent[0]["pendingUserInput"])
                    self.assertEqual(sent[0]["sourceEvent"], "PostToolUse")

    def test_async_question_errors_and_unrelated_tools_do_not_latch_waiting(self):
        for response in (None, "invalid arguments", {"accepted": False}, [], {}):
            payload = {"tool_name": "request_user_input_async", "tool_response": response}
            self.assertEqual(HOOK.activity_for("PostToolUse", payload, "codex"), "working")
        for name in ("Bash", "mcp__other__request_user_input", "request_user_input_extra", None):
            self.assertEqual(HOOK.activity_for("PreToolUse", {"tool_name": name}, "codex"), "working")
        self.assertEqual(HOOK.activity_for("PreToolUse", {"tool_name": "request_user_input"}, "claude"), "working")

    def test_stop_question_with_following_choices_is_finished(self):
        payload = {
            "last_assistant_message": "Which option should I use?\n1. Fast\n2. Thorough"
        }
        self.assertEqual(HOOK.activity_for("Stop", payload, "codex"), "finished")

    def test_stop_completed_statement_finishes(self):
        payload = {"last_assistant_message": "Implementation and tests are complete."}
        self.assertEqual(HOOK.activity_for("Stop", payload, "codex"), "finished")

    def test_claude_stop_is_finished_even_when_text_contains_a_question(self):
        payload = {"last_assistant_message": "Anything else?"}
        self.assertEqual(HOOK.activity_for("Stop", payload, "claude"), "finished")

    def test_claude_idle_notification_is_finished_not_waiting(self):
        payload = {"notification_type": "idle_prompt"}
        self.assertEqual(
            HOOK.activity_for("Notification", payload, "claude"),
            "finished",
        )

    def test_claude_permission_notification_remains_waiting(self):
        payload = {"notification_type": "permission_prompt"}
        self.assertEqual(
            HOOK.activity_for("Notification", payload, "claude"),
            "waiting",
        )

    def test_unrecognized_notification_does_not_change_status(self):
        payload = {"notification_type": "informational"}
        self.assertIsNone(HOOK.activity_for("Notification", payload, "claude"))

    def test_notification_substrings_do_not_change_status(self):
        for notification_type in ("idle_timeout_warning", "input_too_long"):
            with self.subTest(notification_type=notification_type):
                payload = {"notification_type": notification_type}
                self.assertIsNone(
                    HOOK.activity_for("Notification", payload, "claude")
                )

    def test_known_input_notification_types_wait(self):
        for notification_type in (
            "permission_prompt",
            "elicitation_dialog",
            "input_required",
            "approval_required",
        ):
            with self.subTest(notification_type=notification_type):
                payload = {"notification_type": notification_type}
                self.assertEqual(
                    HOOK.activity_for("Notification", payload, "claude"),
                    "waiting",
                )

    def test_terminal_app_does_not_make_cli_a_desktop_session(self):
        with mock.patch.object(
            HOOK,
            "process_ancestry",
            return_value=["/applications/utilities/terminal.app/contents/macos/terminal"],
        ):
            self.assertEqual(HOOK.host_for("codex", {}), "codexCLI")
            self.assertEqual(HOOK.host_for("claude", {}), "claudeCLI")

    def test_provider_desktop_ancestry_is_detected(self):
        with mock.patch.object(
            HOOK,
            "process_ancestry",
            return_value=["/applications/codex.app/contents/macos/codex"],
        ):
            self.assertEqual(HOOK.host_for("codex", {}), "codexDesktop")

    def test_normalized_event_retains_turn_process_and_hook_metadata(self):
        payload = {
            "hook_event_name": "UserPromptSubmit",
            "session_id": "session-1",
            "turn_id": "turn-1",
            "transcript_path": "/tmp/transcript.jsonl",
            "cwd": "/tmp/project",
        }
        with mock.patch.object(sys, "stdin", io.StringIO(json.dumps(payload))):
            with mock.patch.object(
                sys,
                "argv",
                ["agent-status-hook.py", "--provider", "codex"],
            ):
                with mock.patch.object(
                    HOOK,
                    "provider_process_id",
                    return_value=123,
                ):
                    with mock.patch.object(HOOK, "send_event") as send_event:
                        HOOK.main()

        normalized = send_event.call_args.args[0]
        self.assertEqual(normalized["turnID"], "turn-1")
        self.assertEqual(normalized["transcriptPath"], "/tmp/transcript.jsonl")
        self.assertEqual(normalized["workingDirectory"], "/tmp/project")
        self.assertEqual(normalized["processID"], 123)
        self.assertEqual(normalized["sourceEvent"], "UserPromptSubmit")

    def test_provider_pid_skips_hook_shell_and_finds_node_based_claude(self):
        with mock.patch.object(
            HOOK,
            "process_chain",
            return_value=[
                (100, "/bin/sh agent-status-hook.py --provider claude"),
                (90, "/usr/local/bin/node /opt/claude-code/cli.js"),
            ],
        ):
            self.assertEqual(HOOK.provider_process_id("claude"), 90)

    def test_compaction_events_do_not_restart_activity(self):
        self.assertIsNone(
            HOOK.activity_for("PreCompact", {"trigger": "auto"}, "claude")
        )
        self.assertIsNone(
            HOOK.activity_for(
                "PostCompact",
                {"trigger": "auto", "compact_summary": "recap"},
                "claude",
            )
        )
        self.assertIsNone(
            HOOK.activity_for("SessionStart", {"source": "compact"}, "claude")
        )

    def test_regular_session_start_remains_idle(self):
        self.assertEqual(
            HOOK.activity_for("SessionStart", {"source": "startup"}, "claude"),
            "idle",
        )


if __name__ == "__main__":
    unittest.main()
