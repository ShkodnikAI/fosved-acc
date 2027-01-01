#!/usr/bin/env python3
"""Мок GitHub API для авто-мержа Редактора (наряд АСС-4.3, C.1): лог
вызовов + заглушки pulls / check-runs / merge. Лог — JSONL в файл из
переменной окружения MOCK_LOG: {"method","path","auth","body"} — body
декодируется тестом. Значение токена НЕ пишется (только факт наличия
заголовка Authorization). По образцу tests/editorapi/mock_github.py.

Отличия от 4.2: мок STATEFUL — режим check-runs переключается
контрольным endpoint'ом POST /mock/mode (body {"mode": "green" |
"pending" | "failure"}), успешный merge УБИРАЕТ PR из списка открытых
(повторный тик не видит PR — сценарий s2 полигона C.2).

Фикстуры:
  PR 42 — конвейерный (title "editor: prices.html", head
          acc-edit/prices-html-…, sha headsha4242424242);
  PR 43 — чужой (title "Update README", head patch-1) — конвейерный
          фильтр обязан его пропустить молча: ни check-runs на его sha,
          ни merge."""
import base64
import http.server
import json
import os
import socketserver

PORT = 18498
LOG = os.environ.get("MOCK_LOG", "/tmp/acc_mock_edm.jsonl")

PR42 = {
    "number": 42,
    "title": "editor: prices.html",
    "state": "open",
    "head": {"ref": "acc-edit/prices-html-1735700000", "sha": "headsha4242424242"},
}
PR43 = {
    "number": 43,
    "title": "Update README",
    "state": "open",
    # чужой PR в конвейерной ветке (кто-то завёл acc-edit/… руками) —
    # отсечь обязан именно фильтр title "editor:", иначе мержим чужое
    "head": {"ref": "acc-edit/manual-1735700100", "sha": "othersha00000001"},
}

# state
MODE = "green"  # green | pending | failure
OPEN = [dict(PR42), dict(PR43)]

CHECKS = {
    "green": {"total_count": 1, "check_runs": [
        {"name": "check", "status": "completed", "conclusion": "success"},
    ]},
    "pending": {"total_count": 1, "check_runs": [
        {"name": "check", "status": "in_progress", "conclusion": None},
    ]},
    "failure": {"total_count": 1, "check_runs": [
        {"name": "check", "status": "completed", "conclusion": "failure"},
    ]},
}


class Handler(http.server.BaseHTTPRequestHandler):
    def _log(self, body: bytes):
        auth = self.headers.get("Authorization", "")
        rec = {
            "method": self.command,
            "path": self.path,
            "auth": "yes" if auth.startswith("Bearer ") else "no",
            "body": body.decode("utf-8", "replace"),
        }
        with open(LOG, "a") as f:
            f.write(json.dumps(rec, ensure_ascii=False) + "\n")

    def _reply(self, code: int, obj: dict):
        data = json.dumps(obj).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def do_GET(self):
        if self.path == "/health":
            self._reply(200, {"ok": True, "mode": MODE, "open": len(OPEN)})
            return
        self._log(b"")
        if "/pulls?" in self.path:
            # список открытых PR (base=main уже в query)
            self._reply(200, OPEN)
        elif "/check-runs" in self.path:
            self._reply(200, CHECKS[MODE])
        else:
            self._reply(404, {"message": "Not Found"})

    def do_POST(self):
        global MODE, OPEN
        n = int(self.headers.get("Content-Length", "0"))
        body = self.rfile.read(n)
        if "/mock/mode" in self.path:
            MODE = json.loads(body.decode("utf-8")).get("mode", "green")
            # смена режима — тестовый «новый цикл»: список открытых PR
            # восстанавливается (после merge 42 убран; pending/failure
            # сценарии снова должны видеть конвейерный PR)
            OPEN = [dict(PR42), dict(PR43)]
            self._reply(200, {"mode": MODE})
            return
        self._log(body)
        if "/pulls/" in self.path and self.path.endswith("/merge"):
            num = int(self.path.split("/pulls/")[1].split("/")[0])
            if num not in [p["number"] for p in OPEN]:
                self._reply(404, {"message": "Not Found", "merged": False})
                return
            OPEN = [p for p in OPEN if p["number"] != num]
            self._reply(200, {"sha": "mergesha7777777777", "merged": True,
                              "message": "Pull Request successfully merged"})
        else:
            self._reply(404, {"message": "not found"})

    def log_message(self, *args):
        pass


if __name__ == "__main__":
    socketserver.TCPServer.allow_reuse_address = True
    with socketserver.TCPServer(("127.0.0.1", PORT), Handler) as httpd:
        httpd.serve_forever()
