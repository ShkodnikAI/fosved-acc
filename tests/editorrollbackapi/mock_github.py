#!/usr/bin/env python3
"""Мок GitHub API для автоотката Редактора (наряд АСС-4.4, C.1): лог
вызовов + заглушки pulls / commits / git data / merge / check-runs.
Лог — JSONL в файл из переменной окружения MOCK_LOG:
{"method","path","auth","body"} — body декодируется тестом. Значение
токена НЕ пишется (только факт наличия заголовка Authorization).
По образцу tests/editormergeapi/mock_github.py (4.3).

Фикстуры (детерминированная цепочка коммитов):
  PR 42 — конвейерный (title "editor: prices.html", head sha
          headsha4242424242, parent p1sha4242424242, дерево p1tree4242424242);
  PR 43 — конвейерный (title "editor: prices.html", sha headsha4343434343,
          parent p1sha4343434343, дерево p1tree4343434343) — сценарий
          broken → откат;
  PR 44 — revert-запись ПОСЛЕ мержа (title "editor: revert prices.html",
          sha revertsha4444444444, parent prevsha44444444444) — сценарий
          «контроль отката»;
  PR 45 — вне паспорта (title "editor: contacts.html") — сценарий skip;
  PR 46 — revert-запись (title "editor: revert prices.html", sha
          revertsha4666666666) — сценарий «сломалась даже после отката».

POST /pulls отвечает revert-PR №49 (номер для журнала editor_rollback).
POST /mock/mode {"mode": "green"|"pending"|"failure"} — режим check-runs
(нужен merge-тику полигона C.2); успешный merge убирает PR из открытых.
"""
import base64
import http.server
import json
import os
import socketserver

PORT = 18598
LOG = os.environ.get("MOCK_LOG", "/tmp/acc_mock_edr.jsonl")

PR42 = {
    "number": 42,
    "title": "editor: prices.html",
    "state": "open",
    "head": {"ref": "acc-edit/prices-html-1735700000", "sha": "headsha4242424242"},
}
PR43 = {
    "number": 43,
    "title": "editor: prices.html",
    "state": "open",
    "head": {"ref": "acc-edit/prices-html-1735700300", "sha": "headsha4343434343"},
}
PR44 = {
    "number": 44,
    "title": "editor: revert prices.html",
    "state": "open",
    "head": {"ref": "acc-edit/revert-prices-html-1735700400", "sha": "revertsha4444444444"},
}
PR45 = {
    "number": 45,
    "title": "editor: contacts.html",
    "state": "open",
    "head": {"ref": "acc-edit/contacts-html-1735700500", "sha": "contactsha455555555"},
}
PR46 = {
    "number": 46,
    "title": "editor: revert prices.html",
    "state": "open",
    "head": {"ref": "acc-edit/revert-prices-html-1735700600", "sha": "revertsha4666666666"},
}
PRS = {42: PR42, 43: PR43, 44: PR44, 45: PR45, 46: PR46}

# дерево коммитов: sha → {"tree": …, "parent": …} (parent[0])
COMMITS = {
    "headsha4242424242": {"tree": "headtree4242424242", "parent": "p1sha4242424242"},
    "p1sha4242424242": {"tree": "p1tree4242424242", "parent": "older1sha"},
    "headsha4343434343": {"tree": "headtree4343434343", "parent": "p1sha4343434343"},
    "p1sha4343434343": {"tree": "p1tree4343434343", "parent": "older3sha"},
    "revertsha4444444444": {"tree": "reverttree444444444", "parent": "prevsha44444444444"},
    "prevsha44444444444": {"tree": "prevtree4444444444", "parent": "older4sha"},
    "revertsha4666666666": {"tree": "reverttree466666666", "parent": "prevsha46666666666"},
    "prevsha46666666666": {"tree": "prevtree4666666666", "parent": "older6sha"},
    "contactsha455555555": {"tree": "contacttree45555555", "parent": "older5sha"},
}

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

# state
MODE = "green"
OPEN = [dict(PR42), dict(PR43), dict(PR44), dict(PR45), dict(PR46)]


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
        if "/mock/mode" in self.path:
            self._reply(200, {"mode": MODE})
            return
        if "/pulls?" in self.path:
            self._reply(200, OPEN)
            return
        if "/pulls/" in self.path and self.path.endswith("/merge"):
            num = int(self.path.split("/pulls/")[1].split("/")[0])
            self._reply(404, {"message": "Not Found", "merged": False})
            return
        if "/check-runs" in self.path:
            self._reply(200, CHECKS[MODE])
            return
        if "/pulls/" in self.path:
            num = int(self.path.split("/pulls/")[1].split("?")[0])
            pr = PRS.get(num)
            if pr is None:
                self._reply(404, {"message": "Not Found"})
            else:
                self._reply(200, pr)
            return
        if "/commits/" in self.path:
            sha = self.path.split("/commits/")[1].split("?")[0]
            c = COMMITS.get(sha)
            if c is None:
                self._reply(404, {"message": "Not Found"})
                return
            self._reply(200, {
                "sha": sha,
                "tree": {"sha": c["tree"]},
                "parents": [{"sha": c["parent"]}],
            })
            return
        self._reply(404, {"message": "Not Found"})

    def do_POST(self):
        global MODE, OPEN
        n = int(self.headers.get("Content-Length", "0"))
        body = self.rfile.read(n)
        if "/mock/mode" in self.path:
            MODE = json.loads(body.decode("utf-8")).get("mode", "green")
            OPEN = [dict(PR42), dict(PR43), dict(PR44), dict(PR45), dict(PR46)]
            self._reply(200, {"mode": MODE})
            return
        if "/mock/open-set" in self.path:
            # заменить список открытых PR заданными номерами (полигон:
            # конвейер видит ровно один PR за сценарий)
            nums = json.loads(body.decode("utf-8")).get("nums", [])
            OPEN = [dict(PRS[n]) for n in nums if n in PRS]
            self._reply(200, {"open": len(OPEN)})
            return
        if "/mock/open" in self.path:
            # посадка PR в список открытых (сценарий замыкания полигона:
            # revert-PR появился после отката — конвейер 4.3 его мержит)
            pr = json.loads(body.decode("utf-8"))
            num = int(pr["number"])
            PRS[num] = pr
            if num not in [p["number"] for p in OPEN]:
                OPEN.append(pr)
            self._reply(200, {"open": len(OPEN)})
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
        elif "/git/commits" in self.path:
            self._reply(201, {"sha": "revertcommit5555555"})
        elif "/git/refs" in self.path:
            try:
                ref = json.loads(body.decode("utf-8")).get("ref", "refs/heads/unknown")
            except Exception:
                ref = "refs/heads/unknown"
            self._reply(201, {"ref": ref})
        elif "/pulls" in self.path:
            self._reply(201, {"number": 49,
                              "html_url": "https://github.com/ShkodnikAI/acc-polygon/pull/49"})
        else:
            self._reply(404, {"message": "not found"})

    def log_message(self, *args):
        pass


if __name__ == "__main__":
    socketserver.TCPServer.allow_reuse_address = True
    with socketserver.TCPServer(("127.0.0.1", PORT), Handler) as httpd:
        httpd.serve_forever()
