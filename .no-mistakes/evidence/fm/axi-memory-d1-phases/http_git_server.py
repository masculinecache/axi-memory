#!/usr/bin/env python3
"""Disposable authenticated HTTP git server for the github-mode live test.

Serves a bare repo via `git http-backend` (CGI) over HTTP on 127.0.0.1.
Enforces HTTP Basic auth: returns 401 without correct credentials, so git
invokes the configured credential.helper (!gh auth git-credential) to fill
them. This proves the github-mode wiring routes HTTPS sync through gh auth.

Nothing here touches the operator's real data or credentials. The accepted
credential pair (x-access-token:fake-stub-token) is a throwaway value that
the fake gh stub returns via the git credential protocol.
"""
import os, sys, subprocess, base64
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

REPO_ROOT = os.environ["GIT_PROJECT_ROOT"]
PORT = int(os.environ.get("MEM_HTTP_PORT", "0"))
ACCEPTED = base64.b64encode(b"x-access-token:fake-stub-token").decode()

class Handler(BaseHTTPRequestHandler):
    def log_message(self, *a):
        pass  # silence

    def _handle(self):
        auth = self.headers.get("Authorization", "")
        if auth != "Basic " + ACCEPTED:
            self.send_response(401)
            self.send_header("WWW-Authenticate", 'Basic realm="mem-live-test"')
            self.send_header("Content-Length", "0")
            self.end_headers()
            return
        path = self.path
        path_info = path.split("?", 1)[0]
        query = path.split("?", 1)[1] if "?" in path else ""
        env = os.environ.copy()
        env.update({
            "GIT_PROJECT_ROOT": REPO_ROOT,
            "GIT_HTTP_EXPORT_ALL": "1",
            "PATH_INFO": path_info,
            "QUERY_STRING": query,
            "REQUEST_METHOD": self.command,
            "CONTENT_TYPE": self.headers.get("Content-Type", ""),
            "REMOTE_ADDR": self.client_address[0],
            "REMOTE_USER": "x-access-token",
            "GATEWAY_INTERFACE": "CGI/1.1",
            "SERVER_PROTOCOL": "HTTP/1.1",
        })
        cl = self.headers.get("Content-Length", "")
        body = b""
        if cl:
            body = self.rfile.read(int(cl))
        env["CONTENT_LENGTH"] = str(len(body))
        proc = subprocess.run(["git", "http-backend"], input=body,
                              env=env, capture_output=True)
        out = proc.stdout
        # CGI output: headers (incl optional Status:) \r\n\r\n body
        if b"\r\n\r\n" in out:
            hdr_blob, body_out = out.split(b"\r\n\r\n", 1)
        elif b"\n\n" in out:
            hdr_blob, body_out = out.split(b"\n\n", 1)
        else:
            hdr_blob, body_out = out, b""
        status = 200
        status_line = "200 OK"
        lines = hdr_blob.decode("latin-1", "replace").split("\n")
        sent_headers = []
        for ln in lines:
            ln = ln.strip()
            if not ln:
                continue
            if ln.lower().startswith("status:"):
                status_line = ln.split(":", 1)[1].strip()
                status = int(status_line.split()[0])
            else:
                sent_headers.append(ln)
        self.send_response(status)
        for ln in sent_headers:
            if ":" in ln:
                k, v = ln.split(":", 1)
                self.send_header(k.strip(), v.strip())
        self.send_header("Content-Length", str(len(body_out)))
        self.end_headers()
        if self.command != "HEAD":
            self.wfile.write(body_out)

    do_GET = _handle
    do_POST = _handle
    do_HEAD = _handle

if __name__ == "__main__":
    srv = ThreadingHTTPServer(("127.0.0.1", PORT), Handler)
    print(srv.server_address[1], flush=True)
    sys.stdout.flush()
    srv.serve_forever()
