"""Offline unit tests for HortusFox task dedupe planning."""

import importlib.util
import os
import unittest
from datetime import date
from pathlib import Path

os.environ.setdefault("HORTUSFOX_URL", "http://127.0.0.1:3020")
os.environ.setdefault("HORTUSFOX_PUBLIC_URL", "https://hortusfox.example")
os.environ.setdefault("STATE_FILE", "/tmp/hortusfox-state.json")
os.environ.setdefault("CREDENTIALS_DIRECTORY", "/tmp")
os.environ.setdefault("MYSQL_BIN", "/bin/false")
os.environ.setdefault("DB_HOST", "127.0.0.1")
os.environ.setdefault("DB_PORT", "3306")
os.environ.setdefault("DB_NAME", "hortusfox")
os.environ.setdefault("DB_USERNAME", "hortusfox")


def load_notify():
    spec = importlib.util.spec_from_file_location(
        "hortusfox_task_notify", Path(__file__).with_name("task-notify.py")
    )
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


notify = load_notify()


class PlanPostsTest(unittest.TestCase):
    def setUp(self):
        self.today = date(2026, 12, 28)
        self.tomorrow = date(2026, 12, 29)

    def task(self, **overrides):
        task = {
            "id": 7,
            "title": "Mist the ferns",
            "description": "",
            "due_date": "2026-12-28 00:00:00",
            "recurring_time": 24,
        }
        task.update(overrides)
        return task

    def test_unchanged_task_is_suppressed(self):
        previous = {"7": {"tier": "today", "due_date": "2026-12-28"}}
        current, pending = notify.plan_posts(
            [self.task()], self.today, self.tomorrow, previous
        )
        self.assertEqual(current, previous)
        self.assertEqual(pending, [])

    def test_recurring_task_posts_again_when_due_date_moves(self):
        previous = {"7": {"tier": "today", "due_date": "2026-12-27"}}
        task = self.task(due_date="2026-12-28 08:00:00")
        current, pending = notify.plan_posts(
            [task], self.today, self.tomorrow, previous
        )
        self.assertEqual(current["7"], {"tier": "today", "due_date": "2026-12-28"})
        self.assertEqual([tid for tid, _, _ in pending], ["7"])

    def test_tier_change_posts_with_same_due_date(self):
        previous = {"7": {"tier": "tomorrow", "due_date": "2026-12-28"}}
        current, pending = notify.plan_posts(
            [self.task()], self.today, self.tomorrow, previous
        )
        self.assertEqual(current["7"]["tier"], "today")
        self.assertEqual([tid for tid, _, _ in pending], ["7"])

    def test_legacy_string_state_reposts_once(self):
        previous = {"7": "today"}
        current, pending = notify.plan_posts(
            [self.task()], self.today, self.tomorrow, previous
        )
        self.assertEqual(current["7"], {"tier": "today", "due_date": "2026-12-28"})
        self.assertEqual([tid for tid, _, _ in pending], ["7"])


if __name__ == "__main__":
    unittest.main()
