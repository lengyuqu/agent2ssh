"""Trace and optionally delay/refuse isolated audit GETs through the W4 real-daemon relay."""
import http.server
import json
import pathlib
import runpy
import sys
import threading
import urllib.parse

Relay = runpy.run_path(str(pathlib.Path(__file__).with_name("review-fault-proxy.py")))["Relay"]


class AuditRelay(Relay):
    fault = None

    def do_GET(self):
        parsed = urllib.parse.urlsplit(self.path)
        fields = urllib.parse.parse_qs(parsed.query)
        if parsed.path == "/__fixture/audit-fault":
            with self.lock:
                type(self).fault = (fields["route"][0], fields["search"][0], int(fields["status"][0]),
                                    int(fields.get("delay", ["0"])[0]))
            self.reply(200, b'{"ok":true}')
            return
        if parsed.path in ("/audit", "/audit/export"):
            with self.lock:
                with pathlib.Path(sys.argv[3]).open("a", encoding="utf-8") as output:
                    output.write(json.dumps({"route": parsed.path, "query": fields}) + "\n")
                fault = type(self).fault
                if fault is not None and (parsed.path, fields.get("search", [""])[0]) == fault[:2]:
                    type(self).fault = None
                else:
                    fault = None
            if fault is not None:
                if fault[3]:
                    threading.Event().wait(fault[3] / 1000)
                if fault[2] != 200:
                    self.reply(fault[2], b'{"error":"isolated UI fault fixture"}')
                    return
        super().do_GET()


with http.server.ThreadingHTTPServer(("127.0.0.1", 0), AuditRelay) as relay:
    pathlib.Path(sys.argv[2]).write_text(str(relay.server_port), encoding="ascii")
    relay.serve_forever()
