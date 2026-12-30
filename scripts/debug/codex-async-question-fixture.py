#!/usr/bin/env python3
"""Offline Codex app-server fixture for live and historical async questions."""

from __future__ import annotations

import json
import sys
from dataclasses import dataclass, field


def send(message):
    print(json.dumps(message), flush=True)


@dataclass
class Thread:
    id: str
    cwd: str | None
    turns: list = field(default_factory=list)
    items: list = field(default_factory=list)

    @property
    def active_turn(self):
        if self.turns and self.turns[-1]["status"] == "inProgress":
            return self.turns[-1]
        return None

    def snapshot(self):
        return {
            "id": self.id,
            "cwd": self.cwd,
            "name": "Async question fixture",
            "status": {"type": "active" if self.active_turn else "idle"},
            "turns": self.turns,
        }

    def notify(self, method, **params):
        send({"method": method, "params": {"threadId": self.id, **params}})

    def complete_item(self, item_type, **fields):
        turn_id = self.active_turn["id"]
        item = {"id": f"item-{len(self.items) + 1}", "type": item_type, **fields}
        entry = {"turnId": turn_id, "item": item}
        self.items.append(entry)
        self.notify("item/completed", **entry)

    def ask(self):
        self.complete_item(
            "agentMessage",
            delivery="async",
            phase="final_answer",
            text="Which color should I use?\n- Blue\n- Green\n\nWhat should I call it?",
            questions=[
                {"title": "Which color should I use?", "options": ["Blue", "Green"]},
                {"title": "What should I call it?"},
            ],
        )

    def finish(self, status="completed"):
        turn = self.active_turn
        turn["status"] = status
        self.notify("turn/completed", turn=turn)


def run():
    threads = {}
    for line in sys.stdin:
        request = json.loads(line)
        if "id" not in request or "method" not in request:
            continue
        request_id = request["id"]
        method = request["method"]
        params = request.get("params") or {}
        thread = threads.get(params.get("threadId"))

        def reply(**fields):
            send({"id": request_id, "result": fields})

        def error(message):
            send({"id": request_id, "error": {"code": -32600, "message": message}})

        if method == "initialize":
            reply(userAgent="plume-fixture/1")
        elif method == "thread/start":
            thread_id = f"fixture-thread-{len(threads) + 1}"
            thread = Thread(thread_id, params.get("cwd"))
            threads[thread_id] = thread
            reply(thread=thread.snapshot(), runtimeWorkspaceRoots=params.get("runtimeWorkspaceRoots") or [])
        elif method in {"thread/read", "thread/resume"}:
            if thread:
                reply(thread=thread.snapshot(), runtimeWorkspaceRoots=params.get("runtimeWorkspaceRoots") or [])
            else:
                error("Unknown fixture thread")
        elif method == "thread/items/list":
            reply(data=thread.items if thread else [], nextCursor=None)
        elif method == "thread/turns/list":
            reply(data=thread.turns if thread else [], nextCursor=None)
        elif method == "turn/start":
            if not thread or thread.active_turn:
                error("The thread cannot start a new turn")
                continue
            turn = {"id": f"turn-{len(thread.turns) + 1}", "status": "inProgress"}
            thread.turns.append(turn)
            reply(turn=turn)
            thread.notify("turn/started", turn=turn)
            content = params.get("input", [])
            thread.complete_item("userMessage", content=content)
            if len(thread.turns) == 1:
                thread.ask()
                if any(block.get("text", "").strip().lower() == "idle" for block in content):
                    thread.finish()
            else:
                thread.complete_item("agentMessage", text="I received your reply in a new turn.")
                thread.finish()
        elif method == "turn/steer":
            if not thread or not thread.active_turn or thread.active_turn["id"] != params.get("expectedTurnId"):
                error("Turn cannot be steered")
                continue
            reply(turnId=thread.active_turn["id"])
            thread.complete_item("userMessage", content=params.get("input", []))
            thread.complete_item("agentMessage", text="I received your reply in the active turn.")
            thread.finish()
        elif method == "turn/interrupt":
            if not thread or not thread.active_turn or thread.active_turn["id"] != params.get("turnId"):
                error("Turn cannot be interrupted")
                continue
            reply()
            thread.finish("interrupted")
        else:
            reply(data=[], nextCursor=None)


if __name__ == "__main__":
    run()
