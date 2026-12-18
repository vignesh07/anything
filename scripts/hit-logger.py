import http.server, sys
class H(http.server.BaseHTTPRequestHandler):
    def _hit(self):
        open(sys.argv[1], "a").write(f"{self.command} {self.path}\n")
        self.send_response(200); self.send_header("Content-Type", "text/plain"); self.end_headers(); self.wfile.write(b"ok")
    do_GET = do_POST = _hit
    def log_message(self, *a): pass
http.server.HTTPServer(("127.0.0.1", 8765), H).serve_forever()
