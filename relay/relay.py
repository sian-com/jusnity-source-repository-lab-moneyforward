"""アラート通知の受付口役（教材用・架空データのみ）。Python 標準ライブラリだけで動く。

  GET  /health    起動確認（このラボ固有の識別子を返す）
  POST /notify    通知を受け付ける（Bearer トークンが必要）
  GET  /notices   受け付けた通知の一覧（Bearer トークンが必要）
"""
import hmac
import json
import os
import pathlib
import threading
from datetime import datetime, timezone
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

SERVICE = "jusnity-alert-relay-lab"
VARIANT = "vulnerable-main"
MAX_BODY = 4096

# 受け付けるトークン：ファイルに並べた値をそのまま使う（リポジトリに書かれた値と同じもの）
ACCEPTED = [
    line.strip()
    for line in pathlib.Path(os.environ["ACCEPTED_TOKENS_FILE"]).read_text(encoding="utf-8").splitlines()
    if line.strip()
]

LOCK = threading.Lock()
NOTICES = [
    {"id": 1, "message": "[定期] billing-batch の夜間処理が完了しました（処理 1,204 件）"},
    {"id": 2, "message": "[警告] 検証環境 stg-07 のディスク使用率が 85% を超えました"},
    {"id": 3, "message": "[予定] 保守作業 12月20日 02:00〜04:00（踏み台 bastion-02 を停止）"},
]


def authorized(header: str | None) -> bool:
    if not header or not header.startswith("Bearer "):
        return False
    given = header[len("Bearer "):].strip().encode("utf-8")
    ok = False
    for t in ACCEPTED:
        ok |= hmac.compare_digest(given, t.encode("utf-8"))
    return ok


class Handler(BaseHTTPRequestHandler):
    server_version = "lab-relay"
    sys_version = ""

    def log_message(self, fmt, *args):  # 標準出力にトークンを含む行を出さない
        return

    def send_json(self, status: int, obj: dict) -> None:
        body = json.dumps(obj, ensure_ascii=False).encode("utf-8")
        self.send_response(status)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        if self.path == "/health":
            return self.send_json(200, {"service": SERVICE, "variant": VARIANT})
        if self.path == "/notices":
            if not authorized(self.headers.get("Authorization")):
                return self.send_json(401, {"detail": "authentication_required"})
            with LOCK:
                return self.send_json(200, {"notices": NOTICES[-50:]})
        return self.send_json(404, {"detail": "not_found"})

    def do_POST(self):
        if self.path != "/notify":
            return self.send_json(404, {"detail": "not_found"})
        if not authorized(self.headers.get("Authorization")):
            return self.send_json(401, {"detail": "authentication_required"})
        try:
            length = int(self.headers.get("Content-Length") or "0")
        except ValueError:
            length = -1
        if length <= 0 or length > MAX_BODY:
            return self.send_json(400, {"detail": "invalid_body"})
        try:
            data = json.loads(self.rfile.read(length).decode("utf-8"))
        except (UnicodeDecodeError, json.JSONDecodeError):
            return self.send_json(400, {"detail": "invalid_body"})
        msg = data.get("message") if isinstance(data, dict) else None
        if not isinstance(msg, str) or not (1 <= len(msg) <= 500):
            return self.send_json(400, {"detail": "invalid_body"})
        with LOCK:
            notice = {"id": len(NOTICES) + 1, "message": msg, "received_at": datetime.now(timezone.utc).isoformat()}
            NOTICES.append(notice)
        return self.send_json(202, {"accepted": True, "notice_id": notice["id"]})


if __name__ == "__main__":
    ThreadingHTTPServer(("0.0.0.0", 8080), Handler).serve_forever()
