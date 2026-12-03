#!/usr/bin/env python3
"""Local Codex token and rate-limit monitor.

Only usage metadata is persisted. Prompt and response text are never requested or stored.
"""

from __future__ import annotations

import errno
import fcntl
import json
import math
import os
import platform
import queue
import select
import shutil
import sqlite3
import subprocess
import threading
import time
from pathlib import Path
from typing import Any, Callable

from context_snapshot import resolve_database


PLUGIN_VERSION = "0.1.0"


def _now() -> int:
    return int(time.time())


def _json(value: Any) -> str:
    return json.dumps(value, ensure_ascii=False, separators=(",", ":"), sort_keys=True)


def default_data_dir() -> Path:
    override = os.environ.get("TOKEN_USAGE_MONITOR_HOME")
    if override:
        return Path(override).expanduser().resolve()
    if platform.system() == "Darwin":
        return Path.home() / "Library" / "Application Support" / "Token Usage Monitor"
    base = Path(os.environ.get("XDG_DATA_HOME", Path.home() / ".local" / "share"))
    return base / "token-usage-monitor"


def find_codex_binary() -> str | None:
    override = os.environ.get("CODEX_BINARY")
    if override and Path(override).expanduser().is_file():
        return str(Path(override).expanduser())
    # Prefer the desktop's current bundled CLI; a separately installed CLI may
    # not share the desktop's current protocol/authentication support.
    for base in (Path("/Applications"), Path.home() / "Applications"):
        for suffix in ("codex-cli/bin/codex", "codex-cli/CodexCLI.app/Contents/MacOS/codex", "codex"):
            candidate = base / "ChatGPT.app/Contents/Resources" / suffix
            if candidate.is_file() and os.access(candidate, os.X_OK):
                return str(candidate)
    found = shutil.which("codex")
    if found:
        return found
    candidates = list((Path.home() / ".nvm" / "versions" / "node").glob("*/bin/codex"))
    candidates += [Path("/opt/homebrew/bin/codex"), Path("/usr/local/bin/codex")]
    existing = [path for path in candidates if path.is_file()]
    return str(sorted(existing)[-1]) if existing else None


class UsageStore:
    def __init__(self, data_dir: Path | None = None) -> None:
        self.data_dir = data_dir or default_data_dir()
        self.data_dir.mkdir(parents=True, exist_ok=True)
        try:
            self.data_dir.chmod(0o700)
        except OSError:
            pass
        self.db_path = self.data_dir / "usage.sqlite3"
        self.log_path = self.data_dir / "monitor.log"
        self._lock = threading.RLock()
        # Serialize the initial switch to WAL when several MCP sessions start together.
        with (self.data_dir / "schema.lock").open("ab") as schema_lock:
            fcntl.flock(schema_lock, fcntl.LOCK_EX)
            self._init_db()
        for path in (self.db_path, self.log_path):
            if path.exists():
                try:
                    path.chmod(0o600)
                except OSError:
                    pass

    def _connect(self) -> sqlite3.Connection:
        conn = sqlite3.connect(self.db_path, timeout=10)
        conn.row_factory = sqlite3.Row
        conn.execute("PRAGMA journal_mode=WAL")
        return conn

    def _init_db(self) -> None:
        schema = """
        CREATE TABLE IF NOT EXISTS usage_snapshots (
            captured_at INTEGER PRIMARY KEY,
            lifetime_tokens INTEGER,
            peak_daily_tokens INTEGER,
            longest_running_turn_sec INTEGER,
            current_streak_days INTEGER,
            longest_streak_days INTEGER,
            raw_json TEXT NOT NULL
        );
        CREATE TABLE IF NOT EXISTS daily_usage (
            start_date TEXT PRIMARY KEY,
            tokens INTEGER NOT NULL,
            captured_at INTEGER NOT NULL
        );
        CREATE TABLE IF NOT EXISTS rate_limit_snapshots (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            captured_at INTEGER NOT NULL,
            limit_id TEXT NOT NULL,
            window_name TEXT NOT NULL,
            used_percent REAL,
            window_duration_mins INTEGER,
            resets_at INTEGER,
            raw_json TEXT NOT NULL,
            UNIQUE(captured_at, limit_id, window_name)
        );
        CREATE TABLE IF NOT EXISTS reset_credits (
            credit_id TEXT PRIMARY KEY,
            status TEXT,
            granted_at INTEGER,
            expires_at INTEGER,
            title TEXT,
            description TEXT,
            last_seen_at INTEGER NOT NULL
        );
        CREATE TABLE IF NOT EXISTS thread_usage (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            captured_at INTEGER NOT NULL,
            thread_id TEXT,
            input_tokens INTEGER,
            cached_input_tokens INTEGER,
            output_tokens INTEGER,
            reasoning_tokens INTEGER,
            total_tokens INTEGER,
            raw_json TEXT NOT NULL
        );
        CREATE TABLE IF NOT EXISTS api_usage (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            captured_at INTEGER NOT NULL,
            provider TEXT NOT NULL,
            model TEXT NOT NULL,
            task_name TEXT,
            request_id TEXT,
            input_tokens INTEGER NOT NULL DEFAULT 0,
            cached_input_tokens INTEGER NOT NULL DEFAULT 0,
            output_tokens INTEGER NOT NULL DEFAULT 0,
            reasoning_tokens INTEGER NOT NULL DEFAULT 0,
            total_tokens INTEGER NOT NULL DEFAULT 0,
            source TEXT NOT NULL DEFAULT 'response',
            UNIQUE(provider, request_id)
        );
        CREATE INDEX IF NOT EXISTS idx_api_usage_captured_at ON api_usage(captured_at DESC);
        CREATE INDEX IF NOT EXISTS idx_api_usage_provider_model ON api_usage(provider, model);
        CREATE TABLE IF NOT EXISTS events (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            captured_at INTEGER NOT NULL,
            event_type TEXT NOT NULL,
            message TEXT NOT NULL,
            raw_json TEXT
        );
        CREATE TABLE IF NOT EXISTS state (
            key TEXT PRIMARY KEY,
            value TEXT NOT NULL
        );
        """
        with self._lock, self._connect() as conn:
            conn.executescript(schema)

    def log(self, message: str) -> None:
        stamp = time.strftime("%Y-%m-%d %H:%M:%S")
        with self._lock:
            with self.log_path.open("a", encoding="utf-8") as handle:
                handle.write(f"{stamp} {message}\n")

    def get_state(self, key: str, default: str | None = None) -> str | None:
        with self._lock, self._connect() as conn:
            row = conn.execute("SELECT value FROM state WHERE key = ?", (key,)).fetchone()
        return row["value"] if row else default

    def set_state(self, key: str, value: Any) -> None:
        rendered = value if isinstance(value, str) else _json(value)
        with self._lock, self._connect() as conn:
            conn.execute(
                "INSERT INTO state(key, value) VALUES(?, ?) "
                "ON CONFLICT(key) DO UPDATE SET value = excluded.value",
                (key, rendered),
            )

    def swap_state(self, key: str, value: Any, default: str | None = None) -> str | None:
        """Atomically replace shared state and return its previous value."""
        rendered = value if isinstance(value, str) else _json(value)
        with self._lock, self._connect() as conn:
            conn.execute("BEGIN IMMEDIATE")
            row = conn.execute("SELECT value FROM state WHERE key = ?", (key,)).fetchone()
            previous = row["value"] if row else default
            conn.execute(
                "INSERT INTO state(key, value) VALUES(?, ?) "
                "ON CONFLICT(key) DO UPDATE SET value = excluded.value",
                (key, rendered),
            )
        return previous

    def add_event(self, event_type: str, message: str, raw: Any = None) -> None:
        with self._lock, self._connect() as conn:
            conn.execute(
                "INSERT INTO events(captured_at, event_type, message, raw_json) VALUES(?, ?, ?, ?)",
                (_now(), event_type, message, _json(raw) if raw is not None else None),
            )

    def save_usage(self, result: dict[str, Any]) -> None:
        captured = _now()
        summary = result.get("summary") or {}
        buckets = result.get("dailyUsageBuckets") or []
        with self._lock, self._connect() as conn:
            conn.execute(
                "INSERT OR REPLACE INTO usage_snapshots VALUES(?, ?, ?, ?, ?, ?, ?)",
                (
                    captured,
                    summary.get("lifetimeTokens"),
                    summary.get("peakDailyTokens"),
                    summary.get("longestRunningTurnSec"),
                    summary.get("currentStreakDays"),
                    summary.get("longestStreakDays"),
                    _json(result),
                ),
            )
            for bucket in buckets:
                if bucket.get("startDate") and bucket.get("tokens") is not None:
                    conn.execute(
                        "INSERT INTO daily_usage(start_date, tokens, captured_at) VALUES(?, ?, ?) "
                        "ON CONFLICT(start_date) DO UPDATE SET tokens = excluded.tokens, captured_at = excluded.captured_at",
                        (bucket["startDate"], int(bucket["tokens"]), captured),
                    )

    @staticmethod
    def flatten_rate_limits(result: dict[str, Any]) -> list[dict[str, Any]]:
        if not isinstance(result, dict):
            return []
        groups = result.get("rateLimitsByLimitId")
        if not groups:
            single = result.get("rateLimits")
            groups = {str(single.get("limitId") or "codex"): single} if isinstance(single, dict) else {}
        if not isinstance(groups, dict):
            return []
        rows: list[dict[str, Any]] = []
        for limit_id, payload in groups.items():
            if not isinstance(payload, dict):
                continue
            for window_name in ("primary", "secondary"):
                window = payload.get(window_name)
                if not isinstance(window, dict):
                    continue
                used = window.get("usedPercent")
                if type(used) not in (int, float) or not 0 <= used <= 100 or not math.isfinite(used):
                    continue
                rows.append(
                    {
                        "limitId": str(payload.get("limitId") or limit_id),
                        "limitName": payload.get("limitName"),
                        "windowName": window_name,
                        "usedPercent": window.get("usedPercent"),
                        "windowDurationMins": window.get("windowDurationMins"),
                        "resetsAt": window.get("resetsAt"),
                        "rateLimitReachedType": payload.get("rateLimitReachedType"),
                    }
                )
        return rows

    def save_rate_limits(self, result: dict[str, Any]) -> tuple[list[dict[str, Any]], list[dict[str, Any]]]:
        captured = _now()
        rows = self.flatten_rate_limits(result)
        credit_info = result.get("rateLimitResetCredits") or {}
        reported = credit_info.get("credits")
        credits = [credit for credit in reported if isinstance(credit, dict)] if isinstance(reported, list) else []
        available_count = credit_info.get("availableCount")
        # Missing/partial detail responses are not an authoritative empty list.
        complete = (type(available_count) is int and available_count == 0 and reported in (None, [])) or (
            isinstance(reported, list) and len(credits) == len(reported)
            and all(isinstance(credit.get("id"), str) and credit["id"] for credit in credits)
            and (available_count is None or type(available_count) is int and available_count ==
                 sum(credit.get("status") == "available" for credit in credits))
        )
        with self._lock, self._connect() as conn:
            for row in rows:
                conn.execute(
                    "INSERT OR REPLACE INTO rate_limit_snapshots "
                    "(captured_at, limit_id, window_name, used_percent, window_duration_mins, resets_at, raw_json) "
                    "VALUES(?, ?, ?, ?, ?, ?, ?)",
                    (
                        captured,
                        row["limitId"],
                        row["windowName"],
                        row["usedPercent"],
                        row["windowDurationMins"],
                        row["resetsAt"],
                        _json(row),
                    ),
                )
            if complete:
                # Preserve historical rows without pretending disappearance means redemption.
                ids = [credit["id"] for credit in credits]
                placeholders = ",".join("?" for _ in ids)
                condition = f" AND credit_id NOT IN ({placeholders})" if ids else ""
                conn.execute(
                    "UPDATE reset_credits SET status = CASE WHEN expires_at IS NOT NULL AND expires_at <= ? "
                    "THEN 'expired' ELSE 'unavailable' END WHERE (status IS NULL OR status = 'available')" + condition,
                    (captured, *ids),
                )
            for credit in credits:
                credit_id = credit.get("id")
                if not credit_id:
                    continue
                conn.execute(
                    "INSERT INTO reset_credits VALUES(?, ?, ?, ?, ?, ?, ?) "
                    "ON CONFLICT(credit_id) DO UPDATE SET status=excluded.status, expires_at=excluded.expires_at, last_seen_at=excluded.last_seen_at",
                    (
                        credit_id,
                        credit.get("status"),
                        credit.get("grantedAt"),
                        credit.get("expiresAt"),
                        credit.get("title"),
                        credit.get("description"),
                        captured,
                    ),
                )
            conn.execute("UPDATE reset_credits SET status='expired' WHERE (status IS NULL OR status='available') "
                         "AND expires_at IS NOT NULL AND expires_at <= ?", (captured,))
        return rows, credits

    def save_thread_usage(self, params: dict[str, Any]) -> None:
        """Keep cumulative columns compatible, whitelist current/last metadata."""
        def counters(value: Any) -> dict[str, int | None]:
            usage = value if isinstance(value, dict) else {}
            aliases = {
                "input": ("inputTokens", "input_tokens"),
                "cached": ("cachedInputTokens", "cached_input_tokens"),
                "output": ("outputTokens", "output_tokens"),
                "reasoning": ("reasoningOutputTokens", "reasoning_output_tokens", "reasoningTokens", "reasoning_tokens"),
                "total": ("totalTokens", "total_tokens"),
            }
            result = {}
            for key, names in aliases.items():
                value = next((usage[name] for name in names if name in usage), None)
                result[key] = value if type(value) is int and 0 <= value <= 2**63 - 1 else None
            return result

        current = params.get("tokenUsage")
        if isinstance(current, dict):
            values = counters(current.get("total"))
            last = counters(current.get("last"))
            window = current.get("modelContextWindow")
            window = window if type(window) is int and 0 < window <= 2**63 - 1 else None
        else:
            values = counters(params.get("usage") if isinstance(params.get("usage"), dict) else params)
            last, window = None, None
        thread_id = params.get("threadId") or params.get("thread_id")
        thread_id = thread_id if isinstance(thread_id, str) and len(thread_id) <= 200 else None
        metadata = {"threadId": thread_id, "total": values, "last": last, "modelContextWindow": window}
        with self._lock, self._connect() as conn:
            conn.execute(
                "INSERT INTO thread_usage(captured_at, thread_id, input_tokens, cached_input_tokens, output_tokens, reasoning_tokens, total_tokens, raw_json) "
                "VALUES(?, ?, ?, ?, ?, ?, ?, ?)",
                (
                    _now(), thread_id,
                    values["input"], values["cached"], values["output"], values["reasoning"], values["total"],
                    _json(metadata),
                ),
            )

    def save_api_usage(self, payload: dict[str, Any]) -> dict[str, Any]:
        """Persist token counts from an API response without storing request/response text."""
        if "usage" in payload and not isinstance(payload["usage"], dict):
            raise ValueError("Final usage metadata is missing")
        usage = payload.get("usage", payload)

        def label(value: Any, name: str, maximum: int, default: str | None = None) -> str | None:
            if value is None:
                return default
            if not isinstance(value, str) or not value.strip() or len(value) > maximum or any(ord(c) < 32 for c in value):
                raise ValueError(f"Invalid {name} metadata")
            return value.strip()

        provider = label(payload.get("provider"), "provider", 64, "custom").lower()
        model = label(payload.get("model", usage.get("model")), "model", 128, "unknown")
        task_name = label(payload.get("taskName", payload.get("task_name")), "task name", 280)
        request_id = label(payload.get("requestId", payload.get("request_id", payload.get("id"))), "request id", 200)
        source = payload.get("source", "response")
        if source not in ("response", "stream_final", "manual"):
            raise ValueError("source must be response, stream_final, or manual")
        if source == "stream_final" and request_id is None:
            raise ValueError("stream_final requires a request id for deduplication")

        def detail(*names: str) -> dict:
            value = next((usage[name] for name in names if name in usage), {})
            if value is None:
                return {}
            if not isinstance(value, dict):
                raise ValueError("Token details must be an object")
            return value

        def count(value: Any, default: int = 0) -> int:
            if value is None:
                return default
            if type(value) is not int or not 0 <= value <= 2**63 - 1:
                raise ValueError("Token counts must be non-negative integers")
            return value

        input_details = detail("input_tokens_details", "prompt_tokens_details")
        output_details = detail("output_tokens_details", "completion_tokens_details")
        input_value = usage.get("input_tokens", usage.get("prompt_tokens"))
        output_value = usage.get("output_tokens", usage.get("completion_tokens"))
        total_value = usage.get("total_tokens", usage.get("totalTokens"))
        if total_value is None and (input_value is None or output_value is None):
            raise ValueError("Final usage requires total_tokens or both input and output counts")
        input_tokens = count(input_value)
        output_tokens = count(output_value)
        cached_tokens = count(usage.get("cached_input_tokens", usage.get("prompt_cache_hit_tokens", input_details.get("cached_tokens"))))
        reasoning_tokens = count(usage.get("reasoning_tokens", output_details.get("reasoning_tokens", output_details.get("reasoning_output_tokens"))))
        total_tokens = count(total_value, count(input_tokens + output_tokens))
        if input_value is not None and cached_tokens > input_tokens:
            raise ValueError("Cached input tokens cannot exceed input tokens")
        if output_value is not None and reasoning_tokens > output_tokens:
            raise ValueError("Reasoning tokens cannot exceed output tokens")
        if total_tokens < input_tokens + output_tokens:
            raise ValueError("Total tokens cannot be smaller than input plus output")
        if total_tokens == 0:
            raise ValueError("At least one token count is required")

        captured_at = payload.get("capturedAt", payload.get("captured_at", _now()))
        if type(captured_at) is not int or not 0 < captured_at <= _now() + 300:
            raise ValueError("capturedAt must be a valid Unix timestamp in seconds")
        with self._lock, self._connect() as conn:
            cursor = conn.execute(
                "INSERT OR IGNORE INTO api_usage "
                "(captured_at, provider, model, task_name, request_id, input_tokens, cached_input_tokens, "
                "output_tokens, reasoning_tokens, total_tokens, source) VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)",
                (
                    captured_at, provider, model, task_name, request_id, input_tokens, cached_tokens,
                    output_tokens, reasoning_tokens, total_tokens, source,
                ),
            )
            inserted = cursor.rowcount > 0
        return {
            "recorded": inserted,
            "provider": provider,
            "model": model,
            "taskName": task_name,
            "requestId": request_id,
            "inputTokens": input_tokens,
            "cachedInputTokens": cached_tokens,
            "outputTokens": output_tokens,
            "reasoningTokens": reasoning_tokens,
            "totalTokens": total_tokens,
            "capturedAt": captured_at,
            "source": source,
        }

    def api_usage_history(self, days: int = 30, limit: int = 200) -> list[dict[str, Any]]:
        with self._lock, self._connect() as conn:
            rows = conn.execute(
                "SELECT id, captured_at, provider, model, task_name, request_id, input_tokens, "
                "cached_input_tokens, output_tokens, reasoning_tokens, total_tokens, source "
                "FROM api_usage WHERE captured_at >= strftime('%s', 'now', ?) "
                "ORDER BY captured_at DESC, id DESC LIMIT ?",
                (f"-{max(0, days - 1)} days", max(1, min(2000, limit))),
            ).fetchall()
        return [dict(row) for row in rows]

    def codex_task_history(self, limit: int = 100) -> list[dict[str, Any]]:
        database = resolve_database()
        if database is None or not database.is_file():
            return []
        query = """
            SELECT id,
                   SUBSTR(COALESCE(NULLIF(TRIM(name), ''), '未命名任务 ' || SUBSTR(id, 1, 8)), 1, 280) AS title,
                   tokens_used AS tokens,
                   created_at,
                   updated_at,
                   NULLIF(model, '') AS model,
                   archived
            FROM threads
            WHERE tokens_used > 0
              AND thread_source = 'user'
              AND agent_role IS NULL
              AND id NOT IN (SELECT child_thread_id FROM thread_spawn_edges)
            ORDER BY updated_at DESC
            LIMIT ?
        """
        connection = sqlite3.connect(database.as_uri() + "?mode=ro", uri=True, timeout=5)
        connection.row_factory = sqlite3.Row
        try:
            rows = connection.execute(query, (max(1, min(1000, limit)),)).fetchall()
        finally:
            connection.close()
        return [dict(row) for row in rows]

    def summary(self) -> dict[str, Any]:
        with self._lock, self._connect() as conn:
            usage = conn.execute("SELECT * FROM usage_snapshots ORDER BY captured_at DESC LIMIT 1").fetchone()
            latest_rate_time = conn.execute("SELECT MAX(captured_at) AS value FROM rate_limit_snapshots").fetchone()["value"]
            rates = []
            if latest_rate_time is not None:
                rates = conn.execute(
                    "SELECT limit_id, window_name, used_percent, window_duration_mins, resets_at "
                    "FROM rate_limit_snapshots WHERE captured_at = ? ORDER BY limit_id, window_name",
                    (latest_rate_time,),
                ).fetchall()
            credits = conn.execute(
                "SELECT credit_id, status, granted_at, expires_at, title, description "
                "FROM reset_credits WHERE status = 'available' AND (expires_at IS NULL OR expires_at > ?) "
                "ORDER BY granted_at DESC", (_now(),)
            ).fetchall()
            thread = conn.execute(
                "SELECT captured_at, thread_id, input_tokens, cached_input_tokens, output_tokens, reasoning_tokens, total_tokens "
                "FROM thread_usage ORDER BY captured_at DESC LIMIT 1"
            ).fetchone()
        return {
            "capturedAt": usage["captured_at"] if usage else None,
            "accountUsage": {
                "lifetimeTokens": usage["lifetime_tokens"],
                "peakDailyTokens": usage["peak_daily_tokens"],
                "longestRunningTurnSec": usage["longest_running_turn_sec"],
                "currentStreakDays": usage["current_streak_days"],
                "longestStreakDays": usage["longest_streak_days"],
            } if usage else None,
            "rateLimits": [dict(row) for row in rates],
            "availableResetCredits": [dict(row) for row in credits],
            "latestThreadUsage": dict(thread) if thread else None,
        }

    def history(self, days: int) -> list[dict[str, Any]]:
        with self._lock, self._connect() as conn:
            rows = conn.execute(
                "SELECT start_date, tokens, captured_at FROM daily_usage "
                "WHERE start_date BETWEEN date('now', 'localtime', ?) AND date('now', 'localtime') "
                "AND start_date = date(start_date, '+0 days') AND typeof(tokens) = 'integer' AND tokens >= 0 ORDER BY start_date",
                (f"-{max(0, days - 1)} days",),
            ).fetchall()
        return [dict(row) for row in rows]

    def recent_events(self, limit: int = 20) -> list[dict[str, Any]]:
        with self._lock, self._connect() as conn:
            rows = conn.execute(
                "SELECT captured_at, event_type, message FROM events ORDER BY id DESC LIMIT ?",
                (limit,),
            ).fetchall()
        return [dict(row) for row in rows]


class LocalNotifier:
    def __init__(self, store: UsageStore) -> None:
        self.store = store

    def enabled(self) -> bool:
        env_disabled = os.environ.get("TOKEN_USAGE_MONITOR_DISABLE_NOTIFICATIONS") == "1"
        return not env_disabled and self.store.get_state("notifications.enabled", "true") == "true"

    def send(self, title: str, body: str) -> bool:
        if not self.enabled():
            return False
        try:
            if platform.system() == "Darwin" and shutil.which("osascript"):
                script = 'on run argv\n display notification (item 2 of argv) with title (item 1 of argv)\nend run'
                subprocess.run(["osascript", "-e", script, title[:80], body[:240]], timeout=5, check=False)
                return True
            if shutil.which("notify-send"):
                subprocess.run(["notify-send", title[:80], body[:240]], timeout=5, check=False)
                return True
        except Exception as exc:  # notification failure must never stop collection
            self.store.log(f"notification error: {exc}")
        return False


class AppServerClient:
    def __init__(self, store: UsageStore, on_notification: Callable[[dict[str, Any]], None]) -> None:
        self.store = store
        self.on_notification = on_notification
        self.process: subprocess.Popen[str] | None = None
        self.on_disconnect: Callable[[], None] | None = None
        self._reader: threading.Thread | None = None
        self._pending: dict[int, queue.Queue[dict[str, Any]]] = {}
        self._pending_lock = threading.Lock()
        self._write_lock = threading.Lock()
        self._next_id = 1
        self.mode: str | None = None
        self._log_handle: Any = None

    def start(self) -> None:
        binary = find_codex_binary()
        if not binary:
            raise RuntimeError("Codex CLI was not found; set CODEX_BINARY to its full path")
        errors: list[str] = []
        for mode, args in (("daemon-proxy", [binary, "app-server", "proxy"]), ("standalone", [binary, "app-server", "--stdio"])):
            try:
                self._spawn(args, mode)
                self.request(
                    "initialize",
                    {"clientInfo": {"name": "token_usage_monitor", "title": "Token监测", "version": PLUGIN_VERSION}},
                    timeout=12,
                )
                self.notify("initialized", {})
                self.mode = mode
                return
            except Exception as exc:
                errors.append(f"{mode}: {exc}")
                self.close()
        raise RuntimeError("; ".join(errors))

    def _spawn(self, args: list[str], mode: str) -> None:
        self._log_handle = self.store.log_path.open("a", encoding="utf-8")
        try:
            self.store.log_path.chmod(0o600)
        except OSError:
            pass
        self.process = subprocess.Popen(
            args,
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=self._log_handle,
            text=True,
            bufsize=1,
            env=os.environ.copy(),
        )
        self._reader = threading.Thread(target=self._read_loop, name=f"app-server-{mode}", daemon=True)
        self._reader.start()

    def _read_loop(self) -> None:
        process = self.process
        if not process or not process.stdout:
            return
        for line in process.stdout:
            try:
                message = json.loads(line)
            except json.JSONDecodeError:
                self.store.log("ignored non-JSON app-server output")
                continue
            request_id = message.get("id")
            if request_id is not None:
                with self._pending_lock:
                    waiter = self._pending.get(int(request_id))
                if waiter:
                    waiter.put(message)
                elif message.get("method"):
                    self._respond_unknown_request(message)
            elif message.get("method"):
                self.on_notification(message)
        if self.process is process:
            with self._pending_lock:
                for waiter in self._pending.values():
                    try:
                        waiter.put_nowait({"error": {"message": "app-server connection closed"}})
                    except queue.Full:
                        pass
            if self.mode and self.on_disconnect:
                self.on_disconnect()

    def _respond_unknown_request(self, message: dict[str, Any]) -> None:
        self._send({"id": message["id"], "error": {"code": -32601, "message": "Client method not supported"}})

    def _send(self, message: dict[str, Any]) -> None:
        process = self.process
        if not process or process.poll() is not None or not process.stdin:
            raise RuntimeError("app-server is not running")
        with self._write_lock:
            process.stdin.write(_json(message) + "\n")
            process.stdin.flush()

    def request(self, method: str, params: dict[str, Any] | None = None, timeout: float = 15) -> dict[str, Any]:
        with self._pending_lock:
            request_id = self._next_id
            self._next_id += 1
            waiter: queue.Queue[dict[str, Any]] = queue.Queue(maxsize=1)
            self._pending[request_id] = waiter
        try:
            payload: dict[str, Any] = {"method": method, "id": request_id}
            if params is not None:
                payload["params"] = params
            self._send(payload)
            response = waiter.get(timeout=timeout)
            if response.get("error"):
                error = response["error"]
                raise RuntimeError(str(error.get("message") or error))
            return response.get("result") or {}
        finally:
            with self._pending_lock:
                self._pending.pop(request_id, None)

    def notify(self, method: str, params: dict[str, Any]) -> None:
        self._send({"method": method, "params": params})

    def close(self) -> None:
        process, self.process = self.process, None
        if not process:
            return
        try:
            if process.stdin:
                process.stdin.close()
            process.terminate()
            process.wait(timeout=2)
        except Exception:
            try:
                process.kill()
            except Exception:
                pass
        if self._log_handle:
            try:
                self._log_handle.close()
            except Exception:
                pass
            self._log_handle = None


class UsageMonitor:
    def __init__(self, data_dir: Path | None = None, poll_interval: int | None = None, autostart: bool = True) -> None:
        self.store = UsageStore(data_dir)
        self.notifier = LocalNotifier(self.store)
        self.poll_interval = poll_interval or int(os.environ.get("TOKEN_USAGE_MONITOR_POLL_SECONDS", "60"))
        self.poll_interval = max(15, self.poll_interval)
        self.client: AppServerClient | None = None
        self._stop = threading.Event()
        self._wake_path = self.store.data_dir / "collector.wake"
        self._wake_fd: int | None = None
        self._thread: threading.Thread | None = None
        self.last_refresh: int | None = None
        self.last_error: str | None = None
        self._rate_limit_failures = 0
        self._last_history_read = float("-inf")
        if autostart:
            self.start()

    def start(self) -> None:
        if self._thread and self._thread.is_alive():
            return
        self._thread = threading.Thread(target=self._elect, name="token-usage-collector", daemon=True)
        self._thread.start()

    def _elect(self) -> None:
        # The kernel releases this lock on exit, including SIGKILL. Followers
        # sleep in flock without polling or starting a Codex connection.
        with (self.store.data_dir / "collector.lock").open("ab") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX)
            if self._stop.is_set():
                return
            try:
                os.mkfifo(self._wake_path, 0o600)
            except FileExistsError:
                pass
            fd = os.open(self._wake_path, os.O_RDWR | os.O_NONBLOCK)
            self._wake_fd = fd
            try:
                self.store.set_state("collector.mode", "")
                self._run()
            finally:
                if self.client:
                    self.client.close()
                    self.client = None
                self.store.set_state("collector.mode", "")
                self._wake_fd = None
                os.close(fd)

    def _wake_collector(self) -> None:
        try:
            fd = os.open(self._wake_path, os.O_WRONLY | os.O_NONBLOCK)
        except OSError as exc:
            if exc.errno in (errno.ENOENT, errno.ENXIO):
                return  # A new owner always collects before waiting.
            raise
        try:
            try:
                os.write(fd, b"x")
            except (BlockingIOError, BrokenPipeError):
                pass  # A wake is queued, or the next owner will read the ticket.
        finally:
            os.close(fd)

    def _connect(self) -> None:
        if self.client:
            self.client.close()
        self.client = AppServerClient(self.store, self._on_notification)
        self.client.on_disconnect = self._wake_collector
        self.client.start()
        self.store.add_event("collector_connected", f"Connected through {self.client.mode}")

    def _run(self) -> None:
        backoff = 5
        while not self._stop.is_set():
            ticket = self.store.get_state("collector.request", "0")
            try:
                if not self.client or (self.client.process and self.client.process.poll() is not None):
                    self._connect()
                manual = ticket != self.store.get_state("collector.completed", "0")
                self.collect_once(read_history=manual or time.monotonic() - self._last_history_read >= 900)
                self.store.set_state("collector.bridge", str(self.client.process.pid))
                self.store.set_state("collector.mode", self.client.mode or "")
                delay = self.poll_interval
                backoff = 5
            except Exception as exc:
                self.last_error = str(exc)
                self.store.set_state("collector.last_error", self.last_error)
                self.store.log(f"collector error: {exc}")
                if self.client:
                    self.client.close()
                    self.client = None
                self.store.set_state("collector.mode", "")
                delay = backoff
                backoff = min(backoff * 2, 120)
            self.store.set_state("collector.completed", ticket)
            if self._stop.is_set():
                break
            if self._wake_fd is None:
                self._stop.wait(delay)
            elif select.select([self._wake_fd], [], [], delay)[0]:
                os.read(self._wake_fd, 65536)

    def _on_notification(self, message: dict[str, Any]) -> None:
        method = message.get("method")
        params = message.get("params") or {}
        if method == "thread/tokenUsage/updated":
            self.store.save_thread_usage(params)
        elif method == "account/rateLimits/updated":
            self.store.add_event("rate_limits_changed", "Codex reported a rate-limit change", params)
            self._wake_collector()

    @staticmethod
    def _authentication_failure(exc: Exception) -> bool:
        # Inspect only for classification; never persist server error bodies,
        # which can contain request headers or authentication details.
        message = str(exc).casefold()
        return any(marker in message for marker in (
            "401", "unauthorized", "authentication", "unauthenticated",
            "token expired", "token_expired", "expired token", "invalid token",
            "invalid_token", "refresh_token", "sign in", "sign-in", "login required",
        ))

    def collect_once(self, read_history: bool = True) -> None:
        if not self.client:
            raise RuntimeError("collector is not connected")

        def abort(message: str) -> None:
            self.last_error = message
            self.store.set_state("collector.last_error", message)
            raise RuntimeError(message) from None

        usage_ok = False
        limits_ok = False
        if read_history:
            try:
                usage = self.client.request("account/usage/read")
                self.store.save_usage(usage)
                usage_ok = True
                self._last_history_read = time.monotonic()
            except Exception as exc:
                if self._authentication_failure(exc):
                    abort("Codex authentication expired or unavailable; reconnecting to refresh account access")
                self.store.log("account usage unavailable; preserving previous account data")
        try:
            limits = self.client.request("account/rateLimits/read")
            if not self.store.flatten_rate_limits(limits):
                raise ValueError("No valid rate-limit windows")
            rows, credits = self.store.save_rate_limits(limits)
            self._evaluate_alerts(rows, credits, limits)
            limits_ok = True
            self._rate_limit_failures = 0
        except Exception as exc:
            self._rate_limit_failures += 1
            if self._authentication_failure(exc):
                abort("Codex authentication expired or unavailable; reconnecting to refresh quota access")
            self.store.log("rate limits unavailable; preserving previous quota data")
            if self._rate_limit_failures >= 3:
                abort("Codex quota refresh failed repeatedly; reconnecting (previous quota retained)")
        if read_history and not usage_ok and not limits_ok:
            abort("Codex account usage and rate-limit endpoints are unavailable; reconnecting")
        self.last_refresh = _now()
        if not limits_ok:
            self.last_error = "Codex quota is unavailable; previous quota retained"
        elif read_history and not usage_ok:
            self.last_error = "Codex quota refreshed, but account usage is unavailable"
        else:
            self.last_error = None
        self.store.set_state("collector.last_refresh", str(self.last_refresh))
        self.store.set_state("collector.last_error", self.last_error or "")

    def _thresholds(self) -> list[int]:
        raw = self.store.get_state("notifications.thresholds", "[80,95,100]") or "[80,95,100]"
        try:
            return sorted({int(value) for value in json.loads(raw) if 1 <= int(value) <= 100})
        except Exception:
            return [80, 95, 100]

    def _evaluate_alerts(self, rows: list[dict[str, Any]], credits: list[dict[str, Any]], raw: dict[str, Any]) -> None:
        now = _now()
        warning_minutes = int(self.store.get_state("notifications.reset_warning_minutes", "30") or 30)
        for row in rows:
            key = f"limit.{row['limitId']}.{row['windowName']}"
            previous_raw = self.store.get_state(key)
            previous = json.loads(previous_raw) if previous_raw else {}
            used = row.get("usedPercent")
            resets_at = row.get("resetsAt")
            previous_used = previous.get("usedPercent")
            previous_reset = previous.get("resetsAt")
            if used is not None:
                for threshold in self._thresholds():
                    if used >= threshold and (previous_used is None or previous_used < threshold):
                        body = f"{row['limitId']} {row['windowName']} 已使用 {used:.0f}%"
                        self.notifier.send("Codex 用量提醒", body)
                        self.store.add_event("threshold_crossed", body, row)
            if previous_reset and resets_at and resets_at > previous_reset and previous_used is not None and used is not None and used < previous_used:
                body = f"{row['limitId']} {row['windowName']} 额度已刷新"
                self.notifier.send("Codex 额度刷新", body)
                self.store.add_event("quota_reset", body, row)
            if resets_at and 0 < resets_at - now <= warning_minutes * 60:
                warning_key = f"warning.sent.{key}.{resets_at}"
                if not self.store.get_state(warning_key):
                    body = f"{row['limitId']} {row['windowName']} 将在约 {(resets_at - now + 59) // 60} 分钟后刷新"
                    self.notifier.send("Codex 刷新提醒", body)
                    self.store.add_event("reset_approaching", body, row)
                    self.store.set_state(warning_key, "true")
            self.store.set_state(key, row)

        credit_info = raw.get("rateLimitResetCredits")
        if not isinstance(credit_info, dict) or credit_info.get("availableCount") is None:
            # A successful rate-limit response may temporarily omit reset-credit
            # metadata. Preserve the last known count so the next complete
            # response is not mistaken for a newly granted credit.
            return
        available_count = int(credit_info["availableCount"])
        previous_count = int(self.store.swap_state("reset_credits.available_count", str(available_count), "0") or 0)
        if available_count > previous_count:
            body = f"检测到 {available_count - previous_count} 个新的额度重置机会；是否到期自动使用取决于已启用的独立后台策略"
            self.notifier.send("Codex 额外刷新可用", body)
            self.store.add_event("extra_reset_granted", body, credits)

    def refresh_now(self, wait_seconds: int = 15) -> dict[str, Any]:
        with self.store._connect() as conn:
            conn.execute("BEGIN IMMEDIATE")
            conn.execute("INSERT INTO state(key,value) VALUES('collector.request','1') "
                         "ON CONFLICT(key) DO UPDATE SET value=CAST(value AS INTEGER)+1")
            ticket = int(conn.execute("SELECT value FROM state WHERE key='collector.request'").fetchone()[0])
        self._wake_collector()
        deadline = time.monotonic() + max(0, min(wait_seconds, 30))
        while time.monotonic() < deadline:
            if int(self.store.get_state("collector.completed", "0")) >= ticket:
                break
            time.sleep(min(0.1, max(0, deadline - time.monotonic())))
        return self.status()

    def status(self) -> dict[str, Any]:
        from reset_credit_worker import read_status

        stored_refresh = self.store.get_state("collector.last_refresh")
        stored_error = self.store.get_state("collector.last_error")
        mode = self.store.get_state("collector.mode")
        # Opening the FIFO requires a live reader. This rejects persisted mode after a crash.
        if mode:
            try:
                fd = os.open(self._wake_path, os.O_WRONLY | os.O_NONBLOCK)
            except OSError:
                mode = None
            else:
                os.close(fd)
                try:
                    os.kill(int(self.store.get_state("collector.bridge") or "0"), 0)
                except (OSError, ValueError):
                    mode = None
        return {
            "running": bool(self._thread and self._thread.is_alive()),
            "connected": bool(mode),
            "connectionMode": mode or None,
            "pollIntervalSeconds": self.poll_interval,
            "lastRefresh": self.last_refresh or (int(stored_refresh) if stored_refresh else None),
            "lastError": self.last_error or stored_error or None,
            "databasePath": str(self.store.db_path),
            "storesConversationText": False,
            "resetCreditAutoUse": read_status(self.store),
            "notificationsEnabled": self.notifier.enabled(),
            "thresholds": self._thresholds(),
            "resetWarningMinutes": int(self.store.get_state("notifications.reset_warning_minutes", "30") or 30),
        }

    def configure_alerts(self, enabled: bool, thresholds: list[int], reset_warning_minutes: int) -> dict[str, Any]:
        clean = sorted({int(value) for value in thresholds if 1 <= int(value) <= 100})
        if not clean:
            raise ValueError("thresholds must contain at least one integer from 1 to 100")
        if not 0 <= reset_warning_minutes <= 1440:
            raise ValueError("reset_warning_minutes must be between 0 and 1440")
        self.store.set_state("notifications.enabled", "true" if enabled else "false")
        self.store.set_state("notifications.thresholds", clean)
        self.store.set_state("notifications.reset_warning_minutes", str(reset_warning_minutes))
        return self.status()

    def close(self) -> None:
        self._stop.set()
        if self._wake_fd is not None:
            self._wake_collector()
        if self.client:
            self.client.close()
