#!/usr/bin/env python3
"""Serve docs/codemap.html as the ROOT of a preview.

`python3 -m http.server` in docs/ returns a DIRECTORY LISTING at `/`, so a
preview pointed at it shows a file index, and a file viewer shows the .html
as source text. Both look like "the visual is broken" when nothing is wrong
with the page. This maps `/` straight onto the page and sends the right
content type.
"""
import http.server, socketserver, os, sys
ROOT = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "docs")
os.chdir(os.path.normpath(ROOT))

class Handler(http.server.SimpleHTTPRequestHandler):
    def do_GET(self):
        if self.path in ("/", "/index.html"):
            self.path = "/codemap.html"
        return super().do_GET()
    def log_message(self, *a):
        pass

port = int(sys.argv[1]) if len(sys.argv) > 1 else 8901
socketserver.TCPServer.allow_reuse_address = True
with socketserver.TCPServer(("0.0.0.0", port), Handler) as httpd:
    print(f"code map on http://0.0.0.0:{port}/", flush=True)
    httpd.serve_forever()
