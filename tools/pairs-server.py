#!/usr/bin/env python3
"""Serves a blind-pairs page (build/wb-pairs by default) to phones on the local network, and
saves the answers it posts when finished as answers-<time>.json beside it.

    python3 tools/pairs-server.py [folder] [port]
"""
import http.server, os, sys, time

folder = os.path.abspath(sys.argv[1] if len(sys.argv) > 1 else os.path.join(os.path.dirname(__file__), '..', 'build', 'wb-pairs'))
port = int(sys.argv[2]) if len(sys.argv) > 2 else 8765

class Handler(http.server.SimpleHTTPRequestHandler):
    def __init__(self, *a, **k): super().__init__(*a, directory=folder, **k)
    def do_POST(self):
        if self.path.rstrip('/') != '/answers': return self.send_error(404)
        body = self.rfile.read(min(int(self.headers.get('Content-Length', 0)), 10_000_000))
        name = time.strftime('answers-%Y%m%d-%H%M%S.json')
        with open(os.path.join(folder, name), 'wb') as f: f.write(body)
        print('saved', name, flush=True)
        self.send_response(200); self.end_headers()

print(f'Serving {folder} on port {port}', flush=True)
http.server.ThreadingHTTPServer(('0.0.0.0', port), Handler).serve_forever()
