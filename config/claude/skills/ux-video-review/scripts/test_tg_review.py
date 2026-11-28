"""Tests for tg_review.py's `replies --via duda` chat field. Stdlib only, no ssh, no database:
subprocess.run is faked with the text the remote command would print.

Run: python3 -m unittest -v test_tg_review   (from this directory)"""
import argparse, contextlib, io, json, os, sys, unittest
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


if __name__ == "__main__":
    unittest.main()
