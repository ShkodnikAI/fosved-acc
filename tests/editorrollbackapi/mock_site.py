#!/usr/bin/env python3
"""Мок сайта полигона (наряд АСС-4.4, C.1): страницы, которые проверяет
EdPageVerdict вместо реального GitHub Pages. Режим переключается
контрольным endpoint'ом POST /mock/site (body {"mode": "ok" | "broken"}):
ok — страница содержит expect_text «Прайс-лист»; broken — страница
жива (200), но контрольный текст удалён (имитация правки, сломавшей
страницу при зелёном CI и успешно завершившемся деплое).
Лог запросов — JSONL (method, path) в MOCK_LOG.
"""
import http.server
import json
import os
import socketserver

PORT = 18608
LOG = os.environ.get("MOCK_LOG", "/tmp/acc_mock_site.jsonl")

PAGE_OK = "\n".join([
    "<!doctype html>",
    '<html lang="ru">',
    '<head><meta charset="utf-8"><title>Прайс-лист — Тестовое предприятие</title></head>',
    "<body>",
    "<h1>Прайс-лист</h1>",
    "<p>Цены обновлены 01.01.2027.</p>",
    "</body>",
    "</html>",
])
PAGE_BROKEN = "\n".join([
    "<!doctype html>",
    '<html lang="ru">',
    '<head><meta charset="utf-8"><title>Тестовое предприятие</title></head>',
    "<body>",
    "<p>Раздел временно недоступен.</p>",
    "</body>",
    "</html>",
])

# state
MODE = "ok"


class Handler(http.server.BaseHTTPRequestHandler):
    def _log(self):
        rec = {"method": self.command, "path": self.path}
        with open(LOG, "a") as f:
            f.write(json.dumps(rec, ensure_ascii=False) + "\n")

    def _reply_bytes(self, code: int, ctype: str, data: bytes):
        self.send_response(code)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def do_GET(self):
        self._log()
        if self.path == "/health":
            self._reply_bytes(200, "application/json",
                              json.dumps({"ok": True, "mode": MODE}).encode())
            return
        body = PAGE_OK if MODE == "ok" else PAGE_BROKEN
        self._reply_bytes(200, "text/html; charset=utf-8", body.encode("utf-8"))

    def do_POST(self):
        n = int(self.headers.get("Content-Length", "0"))
        raw = self.rfile.read(n)
        if "/mock/site" in self.path:
            global MODE
            MODE = json.loads(raw.decode("utf-8")).get("mode", "ok")
            self._reply_bytes(200, "application/json",
                              json.dumps({"mode": MODE}).encode())
            return
        self._reply_bytes(404, "application/json", b'{"message":"not found"}')

    def log_message(self, *args):
        pass


if __name__ == "__main__":
    socketserver.TCPServer.allow_reuse_address = True
    with socketserver.TCPServer(("127.0.0.1", PORT), Handler) as httpd:
        httpd.serve_forever()
