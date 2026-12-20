"""Synthetic loopback MCP server. Publishes its ephemeral port on stdout."""
from collections import Counter
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import socket
import threading
import time
import uuid

COUNTS = Counter()
SESSIONS = set()
PENDING = {}
LOCK = threading.Lock()
VERSION = "2025-06-18"
SCHEMA = {
    "type": "object",
    "properties": {"input": {"type": "array", "items": {"type": "integer"}}},
    "required": ["input"],
}


class Handler(BaseHTTPRequestHandler):
    def log_message(self, *_):
        pass

    def send(self, code, payload=b"", content_type="application/json", headers=None):
        self.send_response(code)
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(payload)))
        for key, value in (headers or {}).items():
            self.send_header(key, value)
        try:
            self.end_headers()
            self.wfile.write(payload)
        except (BrokenPipeError, ConnectionResetError, socket.error):
            # The cancellation test intentionally disconnects from a delayed response.
            pass

    def send_json(self, payload, headers=None):
        self.send(200, json.dumps(payload).encode(), headers=headers)

    def do_GET(self):
        if self.path == "/observations":
            with LOCK:
                counts = dict(COUNTS)
            self.send_json(counts)
        elif self.path == "/mcp":
            event = self.headers.get("Last-Event-ID")
            with LOCK:
                pending = PENDING.pop(event, None)
            if pending is None:
                self.send(404)
                return
            session, request_id, earliest = pending
            assert session == self.headers["Mcp-Session-Id"]
            assert self.headers["MCP-Protocol-Version"] == VERSION
            assert self.headers["Accept"] == "text/event-stream"
            assert time.monotonic() >= earliest
            with LOCK:
                COUNTS["resumed"] += 1
            result = {"jsonrpc": "2.0", "id": request_id,
                      "result": {"content": [], "structuredContent": {"resumed": True}}}
            self.send(200, f"data: {json.dumps(result)}\n\n".encode(), "text/event-stream")
        else:
            self.send(405)

    def do_DELETE(self):
        with LOCK:
            session = self.headers.get("Mcp-Session-Id")
            valid = session in SESSIONS and self.headers.get("MCP-Protocol-Version") == VERSION
            if valid:
                SESSIONS.discard(session)
                COUNTS["DELETE"] += 1
        self.send(204 if valid else 400)

    def do_POST(self):
        assert self.headers["Accept"] == "application/json, text/event-stream"
        assert self.headers["Content-Type"] == "application/json"
        assert self.headers.get("Authorization") is None
        message = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        assert message["jsonrpc"] == "2.0"
        method = message.get("method")
        if self.path == "/redirect":
            self.send(307, headers={"Location": "/must-not-follow"})
            return
        with LOCK:
            COUNTS[f"{self.path} {method}"] += 1
        request_id = message.get("id")

        def response(result):
            return {"jsonrpc": "2.0", "id": request_id, "result": result}

        if method == "initialize":
            if self.path == "/slow-init":
                time.sleep(2)
            assert message["params"]["protocolVersion"] == "2025-11-25"
            assert message["params"]["capabilities"] == {}
            session = str(uuid.uuid4())
            with LOCK:
                SESSIONS.add(session)
            self.send_json(response({
                "protocolVersion": VERSION,
                "capabilities": {"tools": {"listChanged": True}},
                "serverInfo": {"name": "loopback-fixture", "version": "1"},
            }), {"Mcp-Session-Id": session})
            return
        session = self.headers.get("Mcp-Session-Id")
        with LOCK:
            valid_session = session in SESSIONS
        if not valid_session:
            self.send(404)
            return
        assert self.headers["MCP-Protocol-Version"] == VERSION

        if method == "notifications/initialized" or method == "notifications/cancelled":
            self.send(202)
        elif method is None:
            assert message["id"] == "server-ping"
            assert message["result"] == {}
            self.send(202)
        elif method == "tools/list" and self.path == "/catalog":
            self.send_json(response({"tools": [
                {"name": f"tool_{i}", "description": f"Product {i}", "inputSchema": SCHEMA}
                for i in range(10)
            ]}))
        elif method == "tools/list" and self.path == "/inventory":
            self.send_json(response({"tools": [{
                "name": "check_stock",
                "description": "Узнать остаток товара на складе по артикулу.",
                "inputSchema": {"$schema": "https://json-schema.org/draft/2020-12/schema",
                                "type": "object", "properties": {"sku": {"type": "string"}},
                                "required": ["sku"], "additionalProperties": False},
            }]}))
        elif method == "tools/call" and self.path == "/inventory":
            params = message["params"]
            if params.get("name") != "check_stock" or params.get("arguments") != {"sku": "SG42"}:
                self.send_json(response({"isError": True, "content": [{"type": "text", "text": "Unknown item."}]}))
            else:
                self.send_json(response({"content": [{"type": "text", "text": "SG42: 37 шт."}]}))
        elif method == "tools/list":
            cursor = message.get("params", {}).get("cursor")
            names = ["echo-list", "echo list"]
            entry = {
                "name": names[0] if cursor is None else names[1],
                "inputSchema": SCHEMA,
                "description": "Synthetic schema",
            }
            result = {"tools": [entry]}
            if cursor is None or self.path == "/repeat":
                result["nextCursor"] = "page 2"
            self.send_json(response(result))
        elif method == "tools/call":
            params = message["params"]
            name = params["name"]
            if name == "expire":
                with LOCK:
                    SESSIONS.discard(session)
                self.send(404)
                return
            if name == "delay":
                time.sleep(2)
            if name == "oversize":
                payload = json.dumps(response({"content": ["x" * 1_048_576]})).encode()
                self.send(200, payload)
                return
            if name == "rpcError":
                self.send_json({"jsonrpc": "2.0", "id": request_id,
                                "error": {"code": -32602, "message": "Synthetic params"}})
                return
            if name == "resume":
                event = str(uuid.uuid4())
                with LOCK:
                    PENDING[event] = (session, request_id, time.monotonic() + 0.06)
                self.send(200, f"id: {event}\nretry: 70\ndata:\n\n".encode(), "text/event-stream")
                return
            result = response({"content": [], "structuredContent": {"echo": params.get("arguments")},
                               "isError": name == "toolError"})
            data = json.dumps(result, indent=2)
            started = '\ufeff: keepalive\r\n\r\nid: 1\r\ndata:\r\n\r\n'
            notification = '{"jsonrpc":"2.0","method":"notifications/tools/list_changed"}'
            ping = '{"jsonrpc":"2.0","method":"ping","id":"server-ping"}'
            fields = "\r\n".join(f"data: {line}" for line in data.splitlines())
            body = started + "data: " + notification + "\n\ndata: " + ping + "\r\r" + fields + "\r\n\r\n"
            self.send(200, body.encode(), "text/event-stream")
        else:
            self.send(400)


if __name__ == "__main__":
    with ThreadingHTTPServer(("127.0.0.1", 0), Handler) as server:
        print(server.server_address[1], flush=True)
        server.serve_forever()
