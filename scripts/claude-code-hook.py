#!/usr/bin/env python3
"""StudioLamp hook bridge for Claude Code.

Reads a Claude Code hook payload from stdin and updates the StudioLamp
events file (~/Library/Application Support/StudioLamp/events.json),
which the StudioLamp app watches as a declarative snapshot of active
session states.

Always exits 0 and prints nothing, so it can never affect hook decisions.
"""
import fcntl
import json
import os
import sys
import tempfile
from datetime import datetime

APP_DIR = os.path.expanduser("~/Library/Application Support/StudioLamp")
EVENTS_PATH = os.path.join(APP_DIR, "events.json")
LOCK_PATH = os.path.join(APP_DIR, "events.json.lock")
SOURCE = "claude-code"
# Response-wait timer input for the app (see StudioLamp ResponseTimer.swift).
WAITS_PATH = os.path.join(APP_DIR, "waits.json")
WAITS_LOCK_PATH = os.path.join(APP_DIR, "waits.json.lock")
WAITS_MAX_AGE = 24 * 3600

# (hook_event_name, notification_type) -> (state, ttl seconds)
# notification_type None means "any".
SET_RULES = {
    ("Notification", "permission_prompt"): ("waiting_permission", 600),
    ("Notification", "agent_needs_input"): ("waiting_input", 600),
    ("Notification", "elicitation_dialog"): ("waiting_input", 600),
    ("Notification", "idle_prompt"): ("idle", 60),
    ("PermissionRequest", None): ("waiting_permission", 600),
    ("Stop", None): ("finished", 30),
}
CLEAR_EVENTS = {"UserPromptSubmit", "SessionEnd"}


def now_iso():
    return datetime.now().astimezone().isoformat(timespec="seconds")


def load_events():
    try:
        with open(EVENTS_PATH, "r", encoding="utf-8") as f:
            data = json.load(f)
        if not isinstance(data, dict):
            raise ValueError("events root is not an object")
        sessions = data.get("sessions")
        if not isinstance(sessions, dict):
            sessions = {}
        return {"version": 1, "sessions": sessions}
    except FileNotFoundError:
        return {"version": 1, "sessions": {}}
    except Exception:
        # Corrupt file: treat as empty and overwrite (the app reads the
        # file as a declarative snapshot, so this is safe).
        return {"version": 1, "sessions": {}}


def save_events(data):
    fd, tmp_path = tempfile.mkstemp(dir=APP_DIR, prefix=".events-", suffix=".tmp")
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as f:
            json.dump(data, f, ensure_ascii=False)
            f.flush()
            os.fsync(f.fileno())
        os.rename(tmp_path, EVENTS_PATH)
    except BaseException:
        try:
            os.unlink(tmp_path)
        except OSError:
            pass
        raise


def atomic_write_json(path, prefix, data):
    fd, tmp_path = tempfile.mkstemp(dir=APP_DIR, prefix=prefix, suffix=".tmp")
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as f:
            json.dump(data, f, ensure_ascii=False)
            f.flush()
            os.fsync(f.fileno())
        os.rename(tmp_path, path)
    except BaseException:
        try:
            os.unlink(tmp_path)
        except OSError:
            pass
        raise


def load_waits():
    try:
        with open(WAITS_PATH, "r", encoding="utf-8") as f:
            data = json.load(f)
        sessions = data.get("sessions") if isinstance(data, dict) else None
        if not isinstance(sessions, dict):
            sessions = {}
        return {"version": 1, "sessions": sessions}
    except Exception:
        return {"version": 1, "sessions": {}}


def prune_waits(sessions):
    """Drop entries older than WAITS_MAX_AGE (sessions that never sent SessionEnd)."""
    now = datetime.now().astimezone()
    for sid in list(sessions.keys()):
        item = sessions.get(sid)
        try:
            since = datetime.fromisoformat(item["since"])
            if (now - since).total_seconds() > WAITS_MAX_AGE:
                sessions.pop(sid, None)
        except Exception:
            sessions.pop(sid, None)


def update_waits(event, session_id, cwd):
    """Response-wait timer: start on Stop, cancel on UserPromptSubmit / SessionEnd."""
    if event == "Stop":
        start = True
    elif event in CLEAR_EVENTS:
        start = False
    else:
        return
    os.makedirs(APP_DIR, exist_ok=True)
    with open(WAITS_LOCK_PATH, "a+") as lock:
        fcntl.flock(lock.fileno(), fcntl.LOCK_EX)
        try:
            data = load_waits()
            sessions = data["sessions"]
            if start:
                sessions[session_id] = {
                    "cwd": cwd if isinstance(cwd, str) and cwd else "/",
                    "since": now_iso(),
                }
            elif session_id not in sessions:
                return
            else:
                sessions.pop(session_id, None)
            prune_waits(sessions)
            atomic_write_json(WAITS_PATH, ".waits-", data)
        finally:
            fcntl.flock(lock.fileno(), fcntl.LOCK_UN)


def main():
    raw = sys.stdin.read()
    payload = json.loads(raw)
    if not isinstance(payload, dict):
        return
    session_id = payload.get("session_id")
    if not session_id or not isinstance(session_id, str):
        return
    event = payload.get("hook_event_name")
    ntype = payload.get("notification_type")

    # The timer file is independent of events.json: a failure here must not
    # affect the existing lamp states.
    try:
        update_waits(event, session_id, payload.get("cwd"))
    except Exception:
        pass

    rule = None
    if (event, ntype) in SET_RULES:
        rule = SET_RULES[(event, ntype)]
    elif (event, None) in SET_RULES and event not in ("Notification",):
        rule = SET_RULES[(event, None)]
    is_clear = event in CLEAR_EVENTS
    if rule is None and not is_clear:
        return

    os.makedirs(APP_DIR, exist_ok=True)
    with open(LOCK_PATH, "a+") as lock:
        fcntl.flock(lock.fileno(), fcntl.LOCK_EX)
        try:
            data = load_events()
            sessions = data["sessions"]
            if is_clear:
                sessions.pop(session_id, None)
            else:
                state, ttl = rule
                sessions[session_id] = {
                    "state": state,
                    "source": SOURCE,
                    "updatedAt": now_iso(),
                    "ttl": ttl,
                }
            save_events(data)
        finally:
            fcntl.flock(lock.fileno(), fcntl.LOCK_UN)


if __name__ == "__main__":
    try:
        main()
    except Exception:
        pass
    sys.exit(0)
