"""Post HortusFox task due tiers to Discord, then run the recurring reset.

HortusFox's task cronjobs only send email, and the recurring reset aborts
when SMTP delivery throws. Once a day this reads open tasks over the API,
posts tasks that entered the due-tomorrow, due-today or overdue tier since
the last run, clears every user's recurring-email preference, and then
POSTs the recurring cronjob so past-due recurring tasks roll forward.
"""

import json
import os
import subprocess
import sys
import tempfile
import time
import urllib.error
import urllib.parse
import urllib.request
from datetime import date, timedelta
from pathlib import Path

BASE = os.environ["HORTUSFOX_URL"].rstrip("/")
PUBLIC_URL = os.environ["HORTUSFOX_PUBLIC_URL"].rstrip("/")
STATE_FILE = Path(os.environ["STATE_FILE"])
CREDS = Path(os.environ["CREDENTIALS_DIRECTORY"])
MYSQL_BIN = os.environ["MYSQL_BIN"]

TIMEOUT = 30
READY_WAIT = 300

# Discord rejects a message with more than 10 embeds, a title over 256
# characters, or embeds totalling over 6000 characters.
EMBEDS_PER_MESSAGE = 10
TITLE_MAX = 100
DESCRIPTION_MAX = 400

TIERS = {
    "overdue": ("Overdue", 0xE74C3C, 0),
    "today": ("Due today", 0xE67E22, 1),
    "tomorrow": ("Due tomorrow", 0xF1C40F, 2),
}


def secret(name):
    return (CREDS / name).read_text().strip()


def sql(statement):
    env = dict(os.environ, MYSQL_PWD=secret("db_password"))
    cmd = [
        MYSQL_BIN,
        "--protocol=TCP",
        "-h",
        os.environ["DB_HOST"],
        "-P",
        os.environ["DB_PORT"],
        "-u",
        os.environ["DB_USERNAME"],
        os.environ["DB_NAME"],
    ]
    result = subprocess.run(
        cmd, input=statement, text=True, capture_output=True, env=env, check=False
    )
    if result.returncode != 0:
        raise RuntimeError(
            f"mariadb exited {result.returncode}: {result.stderr.strip()}"
        )


def wait_ready():
    # Apache starts only after the entrypoint's migrations and initial rows;
    # a persistent timer can fire while a slow container is still booting.
    deadline = time.monotonic() + READY_WAIT
    while True:
        try:
            with urllib.request.urlopen(f"{BASE}/manifest.json", timeout=TIMEOUT):
                return
        except (urllib.error.URLError, ConnectionError) as e:
            if time.monotonic() > deadline:
                raise SystemExit(f"HortusFox not ready after {READY_WAIT}s: {e}")
            time.sleep(5)


def api_get(path, params):
    query = urllib.parse.urlencode({**params, "token": secret("api_token")})
    req = urllib.request.Request(
        f"{BASE}{path}?{query}", headers={"Accept": "application/json"}
    )
    with urllib.request.urlopen(req, timeout=TIMEOUT) as resp:
        body = json.load(resp)
    if body.get("code") != 200:
        raise RuntimeError(
            f"HortusFox API {path} returned {body.get('code')}: {body.get('msg', '')}"
        )
    return body.get("data") or []


def post_discord(webhook, embeds):
    body = json.dumps({"username": "HortusFox", "embeds": embeds}).encode()
    req = urllib.request.Request(
        webhook,
        data=body,
        headers={
            "Content-Type": "application/json",
            # Discord's edge rejects urllib's default User-Agent.
            "User-Agent": "hortusfox-task-notify",
        },
        method="POST",
    )
    with urllib.request.urlopen(req, timeout=TIMEOUT):
        pass


def task_entry(task, today, tomorrow):
    raw = task.get("due_date")
    if not raw:
        return None
    due_text = str(raw)[:10]
    try:
        due = date.fromisoformat(due_text)
    except ValueError:
        return None
    if due < today:
        tier = "overdue"
    elif due == today:
        tier = "today"
    elif due == tomorrow:
        tier = "tomorrow"
    else:
        return None
    return {"tier": tier, "due_date": due_text}


def plan_posts(tasks, today, tomorrow, previous):
    current = {}
    pending = []
    for task in tasks:
        tid = str(task.get("id"))
        entry = task_entry(task, today, tomorrow)
        if entry is None:
            continue
        current[tid] = entry
        if previous.get(tid) == entry:
            continue
        pending.append((tid, entry, task))
    return current, pending


def describe(task, tier):
    label, color, _ = TIERS[tier]
    raw = str(task.get("due_date") or "")[:10]
    desc = str(task.get("description") or "").strip()
    if desc:
        desc += "\n\n"
    desc += f"Due: {raw}"
    if task.get("recurring_time"):
        desc += " (recurring)"
    return {
        "title": f"{label}: {task.get('title') or 'Task'}"[:TITLE_MAX],
        "description": desc[:DESCRIPTION_MAX],
        "color": color,
        "url": f"{PUBLIC_URL}/tasks#task-anchor-{task.get('id')}",
    }


def load_state():
    try:
        return json.loads(STATE_FILE.read_text())
    except FileNotFoundError:
        return {}


def save_state(state):
    STATE_FILE.parent.mkdir(parents=True, exist_ok=True)
    fd, tmp = tempfile.mkstemp(dir=STATE_FILE.parent, prefix=".state.")
    with os.fdopen(fd, "w") as f:
        json.dump(state, f, indent=2, sort_keys=True)
    os.replace(tmp, STATE_FILE)


def reset_recurring():
    # The reset emails every user with notify_tasks_recurring set and aborts
    # the loop when SMTP fails, so clear the preference before calling it.
    sql(
        "UPDATE UserModel SET notify_tasks_recurring = 0 "
        "WHERE notify_tasks_recurring <> 0;"
    )
    body = urllib.parse.urlencode({"cronpw": secret("cronjob_token")}).encode()
    req = urllib.request.Request(
        f"{BASE}/cronjob/tasks/recurring",
        data=body,
        headers={
            "Content-Type": "application/x-www-form-urlencoded",
            "Accept": "application/json",
        },
        method="POST",
    )
    with urllib.request.urlopen(req, timeout=TIMEOUT) as resp:
        result = json.load(resp)
    if result.get("code") != 200:
        raise RuntimeError(
            "HortusFox recurring reset returned "
            f"{result.get('code')}: {result.get('msg', '')}"
        )


def main():
    wait_ready()
    tasks = api_get("/api/tasks/fetch", {"done": "0", "limit": "1000"})

    today = date.today()
    tomorrow = today + timedelta(days=1)
    previous = load_state()
    current, pending = plan_posts(tasks, today, tomorrow, previous)

    # Keep only current entries, and advance an entry only after its message
    # posts so a failed batch retries without repeating sent ones.
    delivered = {tid: previous[tid] for tid in current if tid in previous}
    save_state(delivered)
    pending.sort(
        key=lambda item: (
            TIERS[item[1]["tier"]][2],
            str(item[2].get("title") or ""),
        )
    )
    for i in range(0, len(pending), EMBEDS_PER_MESSAGE):
        batch = pending[i : i + EMBEDS_PER_MESSAGE]
        post_discord(
            secret("webhook"),
            [describe(task, entry["tier"]) for _, entry, task in batch],
        )
        delivered.update({tid: entry for tid, entry, _ in batch})
        save_state(delivered)

    print(
        f"{len(tasks)} open task(s), {len(pending)} newly due, "
        f"{len(set(previous) - set(current))} cleared"
    )
    reset_recurring()


if __name__ == "__main__":
    try:
        main()
    except urllib.error.HTTPError as e:
        # The URL can carry the API or cronjob token; report status only.
        print(
            f"HTTP {e.code} from {urllib.parse.urlsplit(e.url).netloc}",
            file=sys.stderr,
        )
        sys.exit(1)
