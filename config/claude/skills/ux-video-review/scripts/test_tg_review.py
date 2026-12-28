"""Tests for tg_review.py's `replies --via duda` chat field and its `api` command. Stdlib only, no ssh, no database:
subprocess.run is faked with the text the remote command would print.

Run: python3 -m unittest -v test_tg_review   (from this directory)"""
import argparse, contextlib, io, json, os, subprocess, sys, tempfile, unittest, urllib.parse
from unittest import mock

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import tg_review  # noqa: E402

# Hand-written on purpose, not read from tg_review: a fake dev-group id and other chats.
GROUP = -1001234567890
OTHER_GROUP = -1009999999999
JEFF_DM = 123456789


def row(rid, chat_id, **kw):
    r = {"id": rid, "created_at": "2026-11-28T12:00:00.000Z", "message_text": "ok", "tag": "si",
         "replied_to_message_id": 42, "media_kind": None, "sender_first_name": "Jeff",
         "sender_telegram_id": JEFF_DM, "chat_id": chat_id}
    r.update(kw)
    return r


def remote_output(group_line, rows):
    """What the ssh call prints: the group-id marker line, then psql -At's json_agg, which psql
    splits over several lines."""
    body = json.dumps(rows, indent=1)
    return (group_line + "\n" if group_line is not None else "") + body + "\n"


def fake_run(stdout, returncode=0):
    return mock.patch.object(tg_review.subprocess, "run",
                             return_value=mock.Mock(returncode=returncode, stdout=stdout, stderr=""))


class ChatKind(unittest.TestCase):
    def test_dev_group_id_is_group(self):
        self.assertEqual(tg_review.chat_kind(GROUP, GROUP), "group")

    def test_other_negative_is_other(self):
        self.assertEqual(tg_review.chat_kind(OTHER_GROUP, GROUP), "other")

    def test_positive_is_dm(self):
        self.assertEqual(tg_review.chat_kind(JEFF_DM, GROUP), "dm")

    def test_zero_is_dm(self):  # D1: migration 0044 stores DM rows as chat_id = 0
        self.assertEqual(tg_review.chat_kind(0, GROUP), "dm")

    def test_null_has_no_kind(self):
        self.assertIsNone(tg_review.chat_kind(None, GROUP))

    def test_unknown_group_id_never_group(self):
        self.assertEqual(tg_review.chat_kind(GROUP, None), "other")


class FetchSinceDuda(unittest.TestCase):
    ROWS = [row(1, GROUP), row(2, OTHER_GROUP), row(3, JEFF_DM), row(4, 0), row(5, None)]

    def fetch(self, group_line):
        with fake_run(remote_output(group_line, self.ROWS)) as run:
            got = tg_review.fetch_since_duda("2026-11-28T00:00:00Z")
        return got, run

    def test_rows_carry_chat(self):
        got, _ = self.fetch(f"DUDA_GROUP_ID={GROUP}")
        self.assertEqual([r.get("chat") for r in got], ["group", "other", "dm", "dm", None])
        self.assertNotIn("chat", got[4])

    def test_existing_keys_unchanged(self):
        got, _ = self.fetch(f"DUDA_GROUP_ID={GROUP}")
        for before, after in zip(self.ROWS, got):
            self.assertEqual({k: after[k] for k in before}, before)
            self.assertLessEqual(set(after) - set(before), {"chat"})

    def test_unreadable_group_id_fails_closed(self):
        for line in ("DUDA_GROUP_ID=", None, "DUDA_GROUP_ID=not-a-number"):
            with self.subTest(line=line):
                got, _ = self.fetch(line)
                self.assertNotIn("group", [r.get("chat") for r in got])
                self.assertEqual(got[0]["chat"], "other")
                self.assertEqual(got[2]["chat"], "dm")

    def test_quoted_group_id_is_read(self):
        got, _ = self.fetch(f"DUDA_GROUP_ID='{GROUP}'")
        self.assertEqual(got[0]["chat"], "group")

    def test_sql_selects_chat_id_and_remote_reads_only_the_group_line(self):
        _, run = self.fetch(f"DUDA_GROUP_ID={GROUP}")
        remote = run.call_args.args[0][-1]
        self.assertIn("pct exec 205", remote)
        self.assertIn("pct exec 206", remote)
        b64s = [w for w in remote.replace("'", " ").replace('"', " ").split() if len(w) > 40]
        decoded = "\n".join(tg_review.base64.b64decode(w).decode() for w in b64s)
        self.assertIn("chat_id", decoded)
        self.assertIn("OPS_ALERT_CHAT_ID", decoded)
        self.assertNotIn(". /opt/duda/.env", decoded)
        self.assertNotIn("cat /opt/duda/.env", decoded)

    def test_failure_message_never_prints_group_id(self):
        with fake_run(f"DUDA_GROUP_ID={GROUP}\npsql: connection refused\n", returncode=2):
            with self.assertRaises(SystemExit) as e:
                tg_review.fetch_since_duda("2026-11-28T00:00:00Z")
        self.assertIn("connection refused", str(e.exception))
        self.assertNotIn(str(GROUP), str(e.exception))

    def test_empty_result(self):
        with fake_run(f"DUDA_GROUP_ID={GROUP}\n[]\n"):
            self.assertEqual(tg_review.fetch_since_duda("2026-11-28T00:00:00Z"), [])


class CmdReplies(unittest.TestCase):
    def run_replies(self, rows, as_json):
        a = argparse.Namespace(since="2026-11-28T00:00:00Z", wait=0, via="duda", json=as_json)
        out = io.StringIO()
        with fake_run(remote_output(f"DUDA_GROUP_ID={GROUP}", rows)), contextlib.redirect_stdout(out):
            tg_review.cmd_replies(a)
        return out.getvalue()

    def test_json_prints_chat(self):
        got = json.loads(self.run_replies([row(1, GROUP), row(2, None)], True))
        self.assertEqual(got[0]["chat"], "group")
        self.assertNotIn("chat", got[1])

    def test_json_never_prints_group_id_outside_its_row(self):
        out = self.run_replies([row(3, JEFF_DM)], True)
        self.assertNotIn(str(GROUP), out)

    def test_text_line_shows_chat(self):
        lines = self.run_replies([row(1, GROUP), row(3, JEFF_DM), row(5, None)], False).splitlines()
        self.assertIn("[row 1, tag si, reply to #42, chat group]", lines[0])
        self.assertIn("[row 3, tag si, reply to #42, chat dm]", lines[1])
        self.assertIn("[row 5, tag si, reply to #42]", lines[2])


class Api(unittest.TestCase):
    TEXT = "AjudaDuda: um item\n\n\"aspas\", 'aspas', $HOME `x` & = @arquivo ção"

    def run_api(self, req, stdout='{"ok":true,"result":{"message_id":7}}', side_effect=None):
        """-> (exit code, stdout, stderr, the faked subprocess.run, logged lines)"""
        raw = req if isinstance(req, str) else json.dumps(req)
        ran = mock.Mock(return_value=mock.Mock(returncode=0, stdout=stdout + "\n", stderr="bot123:SECRET"),
                        side_effect=side_effect)
        out, err, code, logged = io.StringIO(), io.StringIO(), 0, []
        with mock.patch.object(tg_review.subprocess, "run", ran), \
                mock.patch.object(tg_review, "log", lambda d, t: logged.append(t)), \
                mock.patch.object(sys, "stdin", io.StringIO(raw)), \
                mock.patch.object(sys, "argv", ["tg_review.py", "api", "--via", "duda"]), \
                contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
            try:
                tg_review.main()
            except SystemExit as e:
                code = e.code
        return code, out.getvalue(), err.getvalue(), ran, logged

    def send(self, **params):
        return {"method": "sendMessage", "chat": "group", "params": {"text": self.TEXT, **params}}

    def test_text_travels_whole_by_stdin_only(self):
        code, out, _, ran, logged = self.run_api(self.send(disable_notification="true"))
        self.assertEqual(code, 0)
        self.assertEqual(out, '{"ok":true,"result":{"message_id":7}}\n')
        form = urllib.parse.parse_qs(ran.call_args.kwargs["input"], strict_parsing=True)
        self.assertEqual(form, {"text": [self.TEXT], "disable_notification": ["true"]})
        self.assertNotIn("aspas", " ".join(ran.call_args.args[0]))
        self.assertEqual(len(logged), 1)

    def test_4000_characters_are_not_cut(self):
        req = {"method": "editMessageText", "chat": "dm", "params": {"message_id": 7, "text": "ã" * 4000}}
        _, _, _, ran, logged = self.run_api(req)
        form = urllib.parse.parse_qs(ran.call_args.kwargs["input"])
        self.assertEqual((len(form["text"][0]), form["message_id"]), (4000, ["7"]))
        self.assertTrue(ran.call_args.args[0][-1].endswith(" editMessageText dm"))
        self.assertEqual(logged, [])

    def test_a_refusal_by_telegram_is_an_answer(self):
        no = '{"ok":false,"error_code":400,"description":"Bad Request: message to pin not found"}'
        code, out, _, _, logged = self.run_api(self.send(), stdout=no)
        self.assertEqual((code, out, logged), (0, no + "\n", []))

    def test_no_answer_exits_1_and_repeats_nothing_remote(self):
        late = tg_review.subprocess.TimeoutExpired("ssh", 14)
        for kw in ({"stdout": ""}, {"stdout": "curl bot123:SECRET"}, {"stdout": "[]"}, {"side_effect": late}):
            code, out, err, _, _ = self.run_api(self.send(), **kw)
            self.assertEqual((code, out), (1, ""), kw)
            self.assertNotIn("SECRET", err)

    def test_everything_outside_the_contract_is_refused_before_the_network(self):
        ok = self.send()
        for req in ("not json", "[]", {**ok, "method": "getUpdates"}, {**ok, "method": "deleteMessage"},
                    {**ok, "method": "sendMessage; id"}, {**ok, "chat": "-100123"}, {**ok, "chat": None},
                    {**ok, "params": "x"}, {**ok, "extra": 1}, self.send(chat_id="1")):
            code, out, _, ran, _ = self.run_api(req)
            self.assertEqual((code, out, ran.call_count), (2, "", 0), req)

    def test_remote_script_sends_the_body_and_picks_the_chat(self):
        """The real remote script under a real sh, with curl and the .env file replaced."""
        with tempfile.TemporaryDirectory() as d:
            with open(f"{d}/env", "w") as f:
                f.write("TELEGRAM_BOT_TOKEN='tok'\nOPS_ALERT_CHAT_ID=-5\nTELEGRAM_ADMIN_ID=\"9\"\n")
            with open(f"{d}/curl", "w") as f:
                f.write('#!/bin/sh\nfor a in "$@"; do echo "$a"; done; echo "body=$(cat)"\n')
            os.chmod(f"{d}/curl", 0o755)
            script = tg_review.DUDA_API.replace("/opt/duda/.env", f"{d}/env")
            for chat, chat_id in (("group", "-5"), ("dm", "9")):
                p = subprocess.run(["sh", "-c", script, "pinChatMessage", chat], input="message_id=7", text=True,
                                   capture_output=True, env={**os.environ, "PATH": f"{d}:{os.environ['PATH']}"})
                lines = p.stdout.splitlines()
                self.assertIn("https://api.telegram.org/bottok/pinChatMessage", lines, p.stderr)
                self.assertIn(f"chat_id={chat_id}", lines)
                self.assertEqual(lines[-1], "body=message_id=7")
            open(f"{d}/env", "w").close()
            p = subprocess.run(["sh", "-c", script, "pinChatMessage", "dm"], input="", text=True, capture_output=True)
            self.assertEqual((p.returncode, p.stdout.strip()), (3, "NO-DUDA-CREDS"))


if __name__ == "__main__":
    unittest.main()
