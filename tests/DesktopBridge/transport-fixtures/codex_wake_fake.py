"""Deterministic fake Codex app-server for AiCli.CodexWake and stop-marker tests."""
from __future__ import annotations

import json
import sys
import threading
import time
import uuid

write_lock = threading.Lock()
state_lock = threading.Lock()
threads: dict[str, dict] = {}
history: list[dict] = []
loaded_page_size: int = 100


def send(payload: dict) -> None:
    line = json.dumps(payload, ensure_ascii=False)
    with write_lock:
        sys.stdout.write(line + "\n")
        sys.stdout.flush()


def reply(req_id, result: dict) -> None:
    send({"jsonrpc": "2.0", "id": req_id, "result": result})


def reply_error(req_id, error: dict) -> None:
    send({"jsonrpc": "2.0", "id": req_id, "error": error})


def emit(method: str, params: dict) -> None:
    send({"jsonrpc": "2.0", "method": method, "params": params})


def finish_turn_start(req_id, thread_id: str, delay_ms: int) -> None:
    if delay_ms > 0:
        time.sleep(delay_ms / 1000.0)
    with state_lock:
        t = threads.get(thread_id)
        if t is None:
            reply_error(req_id, {"code": -32000, "message": "Thread not found"})
            return
        start_error = t.get("start_error")
        if start_error is not None:
            reply_error(req_id, start_error)
            return
        new_turn_id = str(uuid.uuid4())
        t["status_type"] = "active"
        t["active_turn_id"] = new_turn_id
        emit_started = t.get("emit_turn_started_on_start", True)
        turn = {"id": new_turn_id, "status": "inProgress"}
    if emit_started:
        emit("turn/started", {"threadId": thread_id, "turn": turn})
    reply(req_id, {"turn": turn})


def main() -> int:
    global loaded_page_size
    for raw_line in sys.stdin:
        raw_line = raw_line.strip()
        if not raw_line:
            continue
        req = json.loads(raw_line)
        method = req.get("method")
        req_id = req.get("id")
        params = req.get("params") or {}
        if not method:
            continue

        if method == "test/configure":
            with state_lock:
                if "loaded_page_size" in params:
                    loaded_page_size = int(params["loaded_page_size"])
                tid = params.get("threadId")
                if tid:
                    cfg = threads.setdefault(
                        tid,
                        {
                            "loaded": True,
                            "archived": False,
                            "path": None,
                            "status_type": "idle",
                            "read_error": None,
                            "steer_error": None,
                            "steer_fail_once": False,
                            "start_error": None,
                            "start_delay_ms": 0,
                            "emit_turn_started_on_read": None,
                            "emit_turn_started_on_start": True,
                            "active_turn_id": None,
                        },
                    )
                    for key, value in params.items():
                        if key != "threadId":
                            cfg[key] = value
            reply(req_id, {"ok": True})
            continue

        if method == "test/emit":
            emit(params["method"], params["params"])
            reply(req_id, {"ok": True})
            continue

        if method == "test/history":
            with state_lock:
                snapshot = list(history)
                if params.get("clear"):
                    history.clear()
            reply(req_id, {"history": snapshot})
            continue

        if method == "turn/steer":
            tid = params.get("threadId", "")
            with state_lock:
                history.append({"method": method, "params": params})
                t = threads.get(tid)
                fail_once = bool(t and t.get("steer_fail_once"))
                if fail_once and t is not None:
                    t["steer_fail_once"] = False
                steer_error = t.get("steer_error") if t is not None else None
            if fail_once:
                reply_error(req_id, {"code": -32000, "message": "expectedTurnId mismatch"})
            elif steer_error is not None:
                reply_error(req_id, steer_error)
            else:
                reply(req_id, {"turnId": params.get("expectedTurnId")})
            continue

        if method == "thread/read":
            tid = params.get("threadId", "")
            with state_lock:
                history.append({"method": method, "params": params})
                t = threads.get(tid)
                emit_turn = t.get("emit_turn_started_on_read") if t is not None else None
                if emit_turn and t is not None:
                    t["emit_turn_started_on_read"] = None
                    t["active_turn_id"] = emit_turn
                read_error = t.get("read_error") if t is not None else {"code": -32000, "message": "Thread not found"}
                if t is None:
                    snapshot = None
                else:
                    snapshot = {
                        "id": tid,
                        "status": {"type": t.get("status_type", "idle")},
                    }
                    if t.get("archived") is not None:
                        snapshot["archived"] = bool(t["archived"])
                    if t.get("path"):
                        snapshot["path"] = t["path"]
            if emit_turn:
                emit("turn/started", {"threadId": tid, "turn": {"id": emit_turn, "status": "inProgress"}})
            if read_error is not None:
                reply_error(req_id, read_error)
            else:
                reply(req_id, {"thread": snapshot})
            continue

        if method == "thread/loaded/list":
            with state_lock:
                history.append({"method": method, "params": params})
                loaded = [tid for tid, cfg in threads.items() if cfg.get("loaded")]
                page_size = loaded_page_size
            cursor = params.get("cursor")
            offset = int(cursor) if cursor is not None else 0
            chunk = loaded[offset : offset + page_size]
            next_cursor = str(offset + page_size) if offset + page_size < len(loaded) else None
            reply(req_id, {"data": chunk, "nextCursor": next_cursor})
            continue

        if method == "turn/start":
            tid = params.get("threadId", "")
            with state_lock:
                history.append({"method": method, "params": params})
                t = threads.get(tid)
                delay_ms = int(t.get("start_delay_ms", 0)) if t is not None else 0
            if delay_ms > 0:
                threading.Thread(
                    target=finish_turn_start,
                    args=(req_id, tid, delay_ms),
                    daemon=True,
                ).start()
            else:
                finish_turn_start(req_id, tid, 0)
            continue

        if method in ("turn/interrupt", "thread/archive", "thread/delete"):
            with state_lock:
                history.append({"method": method, "params": params})
            if req_id is not None:
                reply(req_id, {})
            continue

        if req_id is not None:
            reply(req_id, {})
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
