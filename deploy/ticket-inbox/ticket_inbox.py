"""Stands in for a ticket system in the local stack: keeps approved tickets in memory and shows them.

It answers the way the agent runner's README asks of a ticket system: one
ticket per Idempotency-Key, and its address in the answer.
"""

import json
import os
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

PUBLIC_ADDRESS = os.environ["PUBLIC_ADDRESS"]
TICKETS: dict[str, dict] = {}


class Handler(BaseHTTPRequestHandler):
    """POST /tickets creates one, GET /tickets/<id> shows it."""

    def do_POST(self) -> None:
        key = self.headers["Idempotency-Key"]
        ticket = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        TICKETS.setdefault(key, ticket)
        self.answer(201, "application/json", json.dumps({"url": PUBLIC_ADDRESS + key}))

    def do_GET(self) -> None:
        ticket = TICKETS.get(self.path.removeprefix("/tickets/"))
        if ticket is None:
            return self.answer(404, "text/plain", "no such ticket")
        sources = "\n".join(f"[{s['id']}] {s['document']}, {s['section']}: {s['quote']}" for s in ticket["sources"])
        return self.answer(200, "text/plain", f"{ticket['title']}\n\n{ticket['body']}\n\n{sources}\n")

    def answer(self, status: int, kind: str, text: str) -> None:
        self.send_response(status)
        self.send_header("Content-Type", f"{kind}; charset=utf-8")
        self.send_header("X-Content-Type-Options", "nosniff")
        self.end_headers()
        self.wfile.write(text.encode())


# Plain HTTP will do: only the local stack and this computer can reach it.
ThreadingHTTPServer(("", 8080), Handler).serve_forever()  # NOSONAR
