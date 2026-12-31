#!/usr/bin/env python3
"""Мок GitHub API для Редактора (наряд АСС-4.2, C.1): лог вызовов +
заглушки Git Data API и Contents API. Лог — JSONL в файл из переменной
окружения MOCK_LOG: {"method","path","auth","body"} — body декодируется
тестом. Значение токена НЕ пишется (только факт наличия заголовка
Authorization). По образцу tests/registryapi/mock_github.py; отличия:
GET /contents/{path} возвращает base64-фикстуру prices.html (политика Б
тестируется на синтетике полигона), contacts.html — 404 (новая страница),
pulls отдаёт html_url полигона acc-polygon.

Фикстура PRICES_HTML: "18.50" ровно один раз (happy-карточка), "12.00"
дважды (мутация «old неоднозначен»), таблица цен полигона (синтетика)."""
import base64
import http.server
import json
import os
import socketserver

PORT = 18478
LOG = os.environ.get("MOCK_LOG", "/tmp/acc_mock_ed.jsonl")

PRICES_HTML = "\n".join([
    "<!doctype html>",
    '<html lang="ru">',
    '<head><meta charset="utf-8"><title>Прайс-лист — Тестовое предприятие</title></head>',
    "<body>",
    "<h1>Прайс-лист</h1>",
    "<table>",
    "<tr><td>Цемент М400</td><td>18.50</td></tr>",
    "<tr><td>Песок</td><td>12.00</td></tr>",
    "<tr><td>Щебень</td><td>24.80</td></tr>",
    "<tr><td>Кирпич</td><td>12.00</td></tr>",
    "</table>",
    "<p>Цены розничные с НДС, обновлены 20.12.2026.</p>",
    "</body>",
    "</html>",
])

PRICES_B64 = base64.b64encode(PRICES_HTML.encode("utf-8")).decode("ascii")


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
            self._reply(200, {"ok": True})
            return
        self._log(b"")
        if "/git/ref/heads/main" in self.path:
            self._reply(200, {"ref": "refs/heads/main", "object": {"sha": "basesha000", "type": "commit"}})
        elif "/git/commits/" in self.path:
            self._reply(200, {"sha": "basesha000", "tree": {"sha": "basetree000"}})
        elif "/contents/prices.html" in self.path:
            self._reply(200, {"name": "prices.html", "path": "prices.html", "encoding": "base64", "content": PRICES_B64})
        else:
            # contacts.html и всё остальное — нет файла (новая страница)
            self._reply(404, {"message": "Not Found", "documentation_url": "https://docs.github.com/rest"})
    def do_POST(self):
        n = int(self.headers.get("Content-Length", "0"))
        body = self.rfile.read(n)
        self._log(body)
        if "/git/blobs" in self.path:
            self._reply(201, {"sha": "blobsha111"})
        elif "/git/trees" in self.path:
            self._reply(201, {"sha": "newtree222"})
        elif "/git/commits" in self.path:
            self._reply(201, {"sha": "commitsha333"})
        elif "/git/refs" in self.path:
            self._reply(201, {"ref": "refs/heads/acc-edit-x"})
        elif "/pulls" in self.path:
            self._reply(201, {"html_url": "https://github.com/ShkodnikAI/acc-polygon/pull/42"})
        else:
            self._reply(404, {"message": "not found"})

    def log_message(self, *args):
        pass


if __name__ == "__main__":
    socketserver.TCPServer.allow_reuse_address = True
    with socketserver.TCPServer(("127.0.0.1", PORT), Handler) as httpd:
        httpd.serve_forever()
