#!/usr/bin/env python3
"""Tests for the Stop-hook context reminder's ceiling.

Run: python3 -m unittest config/claude/skills/handoff/scripts/handoff/test_context_reminder.py
"""

from __future__ import annotations

import io
import json
import os
import sys
import tempfile
import unittest
from contextlib import redirect_stdout
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parents[2]))

from scripts.handoff import constants as C  # noqa: E402
from scripts.handoff import context_reminder as R  # noqa: E402

ENV_KEYS = (C.CONTEXT_WINDOW_ENV, C.CONTEXT_WINDOW_PLUGIN_ENV, C.REMINDER_THRESHOLD_ENV)


class ReminderCeiling(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = tempfile.TemporaryDirectory()
        self.cwd = Path(self.tmp.name)
        (self.cwd / C.HANDOFF_DIR_NAME).mkdir(parents=True)
        self.env = mock.patch.dict(os.environ, {}, clear=False)
        self.env.start()
        for key in ENV_KEYS:
            os.environ.pop(key, None)

    def tearDown(self) -> None:
        self.env.stop()
        self.tmp.cleanup()

    def _run(self, tokens: int, session: str = "s1") -> str:
        # The usage is written out by hand, not built from C.USAGE_FIELDS, so a renamed
        # field in the constants cannot rename both sides of this check.
        usage = {"input_tokens": 10, "cache_creation_input_tokens": 0, "cache_read_input_tokens": tokens - 10, "output_tokens": 0}
        transcript = self.cwd / "t.jsonl"
        transcript.write_text(json.dumps({"type": "assistant", "message": {"usage": usage}}) + "\n", encoding="utf-8")
        out = io.StringIO()
        with redirect_stdout(out):
            R.run({"transcript_path": str(transcript), "cwd": str(self.cwd), "session_id": session})
        return out.getvalue()

    def test_default_ceiling_is_400k_of_the_1m_window(self) -> None:
        self.assertEqual(int(C.context_window() * C.reminder_threshold()), 400_000)

    def test_silent_below_400k(self) -> None:
        self.assertEqual(self._run(399_000), "")

    def test_reminds_at_400k_and_names_the_tokens(self) -> None:
        out = self._run(400_000)
        self.assertIn("/handoff", out)
        self.assertIn("400k tokens", out)

    def test_reminds_once_per_band_then_again_100k_later(self) -> None:
        self.assertNotEqual(self._run(410_000), "")
        self.assertEqual(self._run(450_000), "")
        self.assertNotEqual(self._run(505_000), "")

    def test_no_handoff_dir_is_a_no_op(self) -> None:
        (self.cwd / C.HANDOFF_DIR_NAME).rmdir()
        self.assertEqual(self._run(900_000), "")
        self.assertFalse((self.cwd / C.HANDOFF_DIR_NAME).exists())


if __name__ == "__main__":
    unittest.main()
