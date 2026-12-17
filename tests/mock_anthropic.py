"""Mock of the Claude Messages API streaming endpoint: records each request, streams a reply."""
import json, sys
from http.server import BaseHTTPRequestHandler, HTTPServer
OUT = sys.argv[1]
REPLY = ["```gdscript\n", "func take_hit(dmg):\n\thealth.damage(dmg)\n", "\tprint(dmg)\n", "```"]
class H(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    def log_message(self, *a): pass
    def plain(self, code, b):
        self.send_response(code); self.send_header("Content-Length", str(len(b))); self.end_headers(); self.wfile.write(b)
    def do_GET(self):
        ok = self.headers.get("x-api-key") == "test-key"
        self.plain(200 if ok else 401, b'{"id":"claude-haiku-5-5"}')
    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        json.dump({"path": self.path, "headers": dict(self.headers), "body": body}, open(OUT, "w"), indent=1)
        if self.headers.get("x-api-key") != "test-key":
            self.plain(401, b'{"type":"error","error":{"type":"authentication_error"}}'); return
        self.send_response(200); self.send_header("Content-Type", "text/event-stream"); self.send_header("Transfer-Encoding", "chunked"); self.end_headers()
        def ev(name, data):
            b = f"event: {name}\ndata: {json.dumps(data)}\n\n".encode()
            self.wfile.write(b"%x\r\n" % len(b) + b + b"\r\n"); self.wfile.flush()
        ev("message_start", {"type": "message_start", "message": {"usage": {"input_tokens": 300, "cache_read_input_tokens": 1200, "cache_creation_input_tokens": 0}}})
        ev("content_block_start", {"type": "content_block_start", "index": 0, "content_block": {"type": "thinking", "thinking": ""}})
        ev("content_block_delta", {"type": "content_block_delta", "index": 0, "delta": {"type": "thinking_delta", "thinking": "SHOULD NOT APPEAR"}})
        ev("content_block_start", {"type": "content_block_start", "index": 1, "content_block": {"type": "text", "text": ""}})
        for piece in REPLY:
            ev("content_block_delta", {"type": "content_block_delta", "index": 1, "delta": {"type": "text_delta", "text": piece}})
        ev("message_delta", {"type": "message_delta", "delta": {"stop_reason": "end_turn"}, "usage": {"output_tokens": 25}})
        ev("message_stop", {"type": "message_stop"})
        self.wfile.write(b"0\r\n\r\n"); self.wfile.flush()
HTTPServer(("127.0.0.1", 8765), H).serve_forever()
