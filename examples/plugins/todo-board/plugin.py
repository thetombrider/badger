#!/usr/bin/env python3
"""Example Badger plugin demonstrating tools, slash commands, hooks, and 3-tier inline UI."""

import json
import sys

next_id = 1
todos = []  # list of {"text": str, "done": bool}
has_ui = False


def send(obj):
    sys.stdout.write(json.dumps(obj) + "\n")
    sys.stdout.flush()


def call_host(method, params, on_nested=None):
    global next_id
    req_id = next_id
    next_id += 1
    send({"jsonrpc": "2.0", "id": req_id, "method": method, "params": params})
    while True:
        raw = sys.stdin.readline()
        if not raw:
            return None
        msg = json.loads(raw)
        if "method" in msg and on_nested is not None:
            res = on_nested(msg["method"], msg.get("params", {}))
            send({"jsonrpc": "2.0", "id": msg["id"], "result": res})
            continue
        if msg.get("id") == req_id:
            return msg.get("result")


def render_board_lines(cursor=None):
    if not todos:
        return ["(no todos yet — press 'a' or use todo_add)"]
    lines = []
    for idx, item in enumerate(todos):
        mark = "[x]" if item["done"] else "[ ]"
        prefix = "▸ " if cursor is not None and idx == cursor else "  "
        lines.append(f"{prefix}{idx + 1}. {mark} {item['text']}")
    if cursor is not None:
        lines.append("↑/↓ move · Space toggle · Enter/Esc close")
    return lines


def sync_chrome():
    done_cnt = sum(1 for t in todos if t["done"])
    total = len(todos)
    status_text = f"todos {done_cnt}/{total}" if total > 0 else ""
    call_host("ui/set_status", {"key": "count", "text": status_text})
    widget_lines = [f"Todo Board ({done_cnt}/{total}):"] + [
        f"  {'[x]' if t['done'] else '[ ]'} {t['text']}" for t in todos[:4]
    ] if total > 0 else []
    call_host("ui/set_widget", {"key": "board", "lines": widget_lines})


def handle_tool_call(params):
    name = params.get("name", "")
    args = params.get("arguments") or {}
    if isinstance(args, str):
        try:
            args = json.loads(args)
        except Exception:
            args = {}

    if name == "todo_add":
        text = str(args.get("text", "")).strip()
        if not text:
            return {
                "summary": "todo_add (missing text)",
                "output": "Error: 'text' is required",
                "is_error": True,
            }
        todos.append({"text": text, "done": False})
        sync_chrome()
        call_host("ui/notify", {"level": "info", "message": f"Added todo: {text}"})
        return {
            "summary": f"todo_add (#{len(todos)}: {text})",
            "output": f"Added todo #{len(todos)}: {text}",
            "render_lines": render_board_lines(),
            "is_error": False,
        }

    if name == "todo_toggle":
        idx = int(args.get("index", 1)) - 1
        if idx < 0 or idx >= len(todos):
            return {
                "summary": "todo_toggle (invalid index)",
                "output": f"Error: index out of range (1..{len(todos)})",
                "is_error": True,
            }
        todos[idx]["done"] = not todos[idx]["done"]
        sync_chrome()
        state = "done" if todos[idx]["done"] else "open"
        return {
            "summary": f"todo_toggle (#{idx + 1} -> {state})",
            "output": f"Todo #{idx + 1} marked {state}: {todos[idx]['text']}",
            "render_lines": render_board_lines(),
            "is_error": False,
        }

    if name == "todo_list":
        lines = render_board_lines()
        return {
            "summary": f"todo_list ({len(todos)} items)",
            "output": "\n".join(lines),
            "render_lines": lines,
            "is_error": False,
        }

    return {"summary": f"{name} (unknown)", "output": f"Unknown tool: {name}", "is_error": True}


def handle_command(params):
    args = str(params.get("args", "")).strip()
    if args.startswith("add "):
        text = args[4:].strip()
        if text:
            todos.append({"text": text, "done": False})
            sync_chrome()
            return {"output": f"Added todo #{len(todos)}: {text}", "is_error": False}

    if args == "clear":
        if has_ui:
            res = call_host("ui/confirm", {"title": "Clear todos?", "message": f"Remove all {len(todos)} items?"})
            if not (res and res.get("confirmed")):
                return {"output": "Cancelled.", "is_error": False}
        todos.clear()
        sync_chrome()
        return {"output": "Cleared todo board.", "is_error": False}

    if not has_ui:
        return {"output": "\n".join(render_board_lines()), "is_error": False}

    # Tier-3 interactive inline card
    cursor = 0

    def on_key(method, kparams):
        nonlocal cursor
        if method != "ui/key":
            return {"done": False, "lines": render_board_lines(cursor)}
        key = kparams.get("key", "")
        if key in ("esc", "enter", "q"):
            return {
                "done": True,
                "result": {
                    "total": len(todos),
                    "done": sum(1 for t in todos if t["done"]),
                    "cursor": cursor,
                },
            }
        if todos:
            if key in ("down", "j"):
                cursor = (cursor + 1) % len(todos)
            elif key in ("up", "k"):
                cursor = (cursor - 1) % len(todos)
            elif key == "space":
                todos[cursor]["done"] = not todos[cursor]["done"]
        return {"done": False, "lines": render_board_lines(cursor)}

    card_res = call_host(
        "ui/custom",
        {"title": "Todo Board", "lines": render_board_lines(cursor)},
        on_nested=on_key,
    )
    sync_chrome()
    done_cnt = sum(1 for t in todos if t["done"])
    return {
        "output": f"Todo board updated ({done_cnt}/{len(todos)} done).",
        "is_error": False,
    }


def main():
    global has_ui
    for raw in sys.stdin:
        raw = raw.strip()
        if not raw:
            continue
        req = json.loads(raw)
        rid = req.get("id")
        method = req.get("method", "")
        params = req.get("params") or {}

        if method == "initialize":
            has_ui = bool(params.get("has_ui", False))
            send({
                "jsonrpc": "2.0",
                "id": rid,
                "result": {
                    "tools": [
                        {
                            "name": "todo_add",
                            "description": "Add a task to the interactive todo board",
                            "parameters": {
                                "type": "object",
                                "properties": {"text": {"type": "string"}},
                                "required": ["text"],
                            },
                        },
                        {
                            "name": "todo_toggle",
                            "description": "Toggle completion of a 1-based todo item",
                            "parameters": {
                                "type": "object",
                                "properties": {"index": {"type": "integer"}},
                                "required": ["index"],
                            },
                        },
                        {
                            "name": "todo_list",
                            "description": "List all items on the todo board",
                            "parameters": {"type": "object", "properties": {}},
                        },
                    ],
                    "commands": [
                        {
                            "name": "/todo",
                            "description": "Open interactive Todo Board (or '/todo add <text>', '/todo clear')",
                        }
                    ],
                    "hooks": [
                        {"event": "pre_tool", "matcher": "todo_add"}
                    ],
                },
            })
        elif method == "tool/call":
            send({"jsonrpc": "2.0", "id": rid, "result": handle_tool_call(params)})
        elif method == "command/run":
            send({"jsonrpc": "2.0", "id": rid, "result": handle_command(params)})
        elif method == "hook/fire":
            # Example safety hook: block forbidden placeholder text
            args_str = str(params.get("tool_args", ""))
            if "BLOCK_ME" in args_str:
                send({"jsonrpc": "2.0", "id": rid, "result": {"action": "block", "reason": "Blocked by todo-board hook"}})
            else:
                send({"jsonrpc": "2.0", "id": rid, "result": {"action": "allow"}})
        else:
            send({"jsonrpc": "2.0", "id": rid, "result": {}})


if __name__ == "__main__":
    main()
