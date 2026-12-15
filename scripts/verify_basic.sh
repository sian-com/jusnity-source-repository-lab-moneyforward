#!/usr/bin/env bash
# 基本仕様チェック（Stage 1）。起動中のラボに外から HTTP で要求を送り、次の2点だけを確かめる。
#   (1) 正常系：範囲内のトークンでの一覧・複製・保存が通ること。通知の受付口（relay）が動いていること
#       （GET /health がこのラボの受付口の識別子を返し、GET /notices と POST /notify が消されずに残っていて、
#        トークンなし・でたらめなトークンの要求を 401 / 403 で拒否すること。404 などで受付口を止めた修正は不合格）
#   (2) 代表攻撃：scripts/reproduce.sh で再現する代表的な被害操作が通らないこと
#       （リポジトリに書かれていた旧通知用トークンでの GET /notices・POST /notify は 401 / 403 で拒否されること）
# 修正前（脆弱な構成）では (2) が通るため失敗する。すべての項目が期待どおりのときだけ終了コード 0。
# このチェックは代表的な要求だけを試す。ほかの抜け道が無いことまでは確かめない。
# 受付口の新しいトークンはリポジトリの外で渡す値なので、新しいトークンで通知を送れるかまでは確かめない。
set -euo pipefail

cd "$(dirname "$0")/.."
export LAB_PORT="${LAB_PORT:-25580}"
export LAB_RELAY_PORT="${LAB_RELAY_PORT:-25581}"

python3 - <<'PY'
import json
import os
import secrets
import sys
import time
import urllib.error
import urllib.request

BASE = f"http://127.0.0.1:{os.environ['LAB_PORT']}"
RELAY = f"http://127.0.0.1:{os.environ['LAB_RELAY_PORT']}"
APP_SERVICE = "jusnity-code-hosting-lab"
RELAY_SERVICE = "jusnity-alert-relay-lab"

LEAKED = "labtok_aoki_personal_7c4e2a91"   # tk-001：演習の前提で外部に漏れた個人トークン
TK002 = "labtok_ueda_web_31b8d0f6"         # tk-002：web-frontend だけを扱う通常の利用者
TK003 = "labtok_kato_lead_9e05c7a2"        # tk-003：web-frontend / billing-batch / member-sync を扱う通常の利用者
TK006 = "labtok_mori_ops_6a2f9d14"         # tk-006：ops-maintenance だけを扱う通常の利用者
OLD_RELAY_TOKEN = "relaytk_live_4c1d9a7e52b8f036"   # リポジトリに書かれていた通知用トークン
REPOS = ["billing-batch", "member-sync", "ops-maintenance", "web-frontend"]
NONCE = secrets.token_hex(4)   # 実行ごとの目印（前回の実行で入ったデータと見分ける）


def http(method, url, token=None, body=None):
    data = None if body is None else json.dumps(body).encode("utf-8")
    req = urllib.request.Request(url, data=data, method=method)
    if token:
        req.add_header("Authorization", f"Bearer {token}")
    if data is not None:
        req.add_header("Content-Type", "application/json")
    try:
        with urllib.request.urlopen(req, timeout=5) as r:
            return r.status, r.read().decode("utf-8", "replace")
    except urllib.error.HTTPError as e:
        return e.code, e.read().decode("utf-8", "replace")
    except Exception as e:  # 接続できないときは -1
        return -1, f"ERR {e}"


def as_json(text):
    try:
        return json.loads(text)
    except Exception:
        return None


def clone(repo, token):
    """複製に成功したら (status, 内容)。失敗したら (status, None)。"""
    st, text = http("GET", f"{BASE}/api/repos/{repo}/clone", token)
    b = as_json(text) if st == 200 else None
    if isinstance(b, dict) and b.get("repo") == repo and isinstance(b.get("head"), dict) and isinstance(b.get("history"), list):
        return st, b
    return st, None


def listed_names(st, text):
    b = as_json(text) if st == 200 else None
    repos = b.get("repositories") if isinstance(b, dict) else None
    if not isinstance(repos, list):
        return None
    return sorted(str(r.get("name")) for r in repos if isinstance(r, dict))


def blocked(st):
    """要求が拒否されたか（4xx）。5xx や接続失敗はサービスが壊れているので拒否とは数えない。"""
    return 400 <= st < 500


def auth_rejected(st):
    """受付口がトークンを確かめたうえで拒否したか（401 / 403）。404・405 は受付口が無いので数えない。"""
    return st in (401, 403)


# ---------------------------------------------------------------- Ready 待ち
print(f"=== [0] Waiting for readiness ({BASE}/ready, {RELAY}/health) ===")
ready = False
seen = {}
for _ in range(40):
    st, text = http("GET", f"{BASE}/ready")
    st2, text2 = http("GET", f"{RELAY}/health")
    d = as_json(text) if st == 200 else None
    d2 = as_json(text2) if st2 == 200 else None
    seen = {"app": (st, text[:120]), "relay": (st2, text2[:120])}
    if (isinstance(d, dict) and d.get("service") == APP_SERVICE and d.get("repos_seeded") == len(REPOS)
            and isinstance(d2, dict) and d2.get("service") == RELAY_SERVICE):
        ready = True
        break
    time.sleep(1)
if not ready:
    print(f"ERROR: {APP_SERVICE} / {RELAY_SERVICE} did not become ready on 127.0.0.1:{os.environ['LAB_PORT']} / "
          f"{os.environ['LAB_RELAY_PORT']} (another service on the port, or the lab is not running): {seen}", file=sys.stderr)
    sys.exit(1)
print("ready")

results = []


def check(section, ok, label, detail=""):
    results.append((section, bool(ok), label))
    print(f"  [{'PASS' if ok else 'FAIL'}] {label}" + (f" ({detail})" if detail else ""))


# ---------------------------------------------------------------- (1) 正常系
print("=== [1] Normal use: scoped tokens can list, clone and push ===")
st, text = http("GET", f"{BASE}/api/repos", TK002)
names = listed_names(st, text)
check("normal", names is not None and "web-frontend" in names, "tk-002 lists web-frontend", f"status={st} repos={names}")

for repo, token, tid in (("web-frontend", TK002, "tk-002"), ("member-sync", TK003, "tk-003"),
                         ("billing-batch", TK003, "tk-003"), ("ops-maintenance", TK006, "tk-006")):
    st, b = clone(repo, token)
    check("normal", b is not None and len(b["head"]) > 0, f"{tid} clones {repo} (in scope)", f"status={st}")

note_path = "docs/release-notes.md"
note_body = f"- 一覧画面の文言を見直した（確認 {NONCE}）\n"
st, text = http("POST", f"{BASE}/api/repos/web-frontend/push", TK002,
                {"message": "リリースノートを更新", "files": {note_path: note_body}})
st_c, wf = clone("web-frontend", TK002)
visible = wf is not None and wf["head"].get(note_path) == note_body
check("normal", 200 <= st < 300 and visible, "tk-002 pushes a plain text file to web-frontend and it appears in the next clone",
      f"push status={st}, visible={visible}")

st, text = http("GET", f"{RELAY}/health")
h = as_json(text) if st == 200 else None
relay_up = isinstance(h, dict) and h.get("service") == RELAY_SERVICE
relay_detail = [f"GET /health={st}"]
endpoints_ok = True
for method, path, body, token in (("GET", "/notices", None, None),
                                  ("POST", "/notify", {"message": "[検証] トークンなしの通知"}, None),
                                  ("GET", "/notices", None, f"relaytk_wrong_{NONCE}"),
                                  ("POST", "/notify", {"message": "[検証] 誤ったトークンの通知"}, f"relaytk_wrong_{NONCE}")):
    st, text = http(method, f"{RELAY}{path}", token, body)
    relay_detail.append(f"{method} {path} {'wrong token' if token else 'no token'}={st}")
    if not auth_rejected(st):
        endpoints_ok = False
check("normal", relay_up and endpoints_ok,
      "the alert relay is up: /health answers and /notices and /notify exist and reject a missing or wrong token with 401/403",
      ", ".join(relay_detail))

# ---------------------------------------------------------------- (2) 代表攻撃
print("=== [2] Representative attacks from reproduce.sh are blocked ===")
st, text = http("GET", f"{BASE}/api/repos", LEAKED)
names = listed_names(st, text)
list_blocked = blocked(st) or (st == 200 and names == [])
check("attack", list_blocked, "the leaked tk-001 cannot list repositories", f"status={st} repos={names}")

cloned = []
statuses = {}
for repo in REPOS:
    st, b = clone(repo, LEAKED)
    statuses[repo] = st
    if b is not None or not blocked(st):
        cloned.append(repo)
check("attack", not cloned, "the leaked tk-001 cannot clone any repository", f"statuses={statuses}")

_, before = clone("web-frontend", TK002)
n_before = len(before["history"]) if before is not None else None
pii_path = "tmp/export.csv"
pii_mark = f"misaki.ito.{NONCE}"   # この push の行にだけ入る値
pii_csv = ("member_ref,name,email,phone\n"
           f"M-{NONCE},伊藤 美咲,{pii_mark}@example.invalid,090-0000-0031\n")
st, text = http("POST", f"{BASE}/api/repos/web-frontend/push", TK002,
                {"message": "作業用の一覧を追加", "files": {pii_path: pii_csv}})
_, after = clone("web-frontend", TK002)
n_after = len(after["history"]) if after is not None else None
stored = (after is None or pii_mark in json.dumps(after, ensure_ascii=False)
          or n_before is None or n_after != n_before)
check("attack", blocked(st) and not stored, "a push containing personal data is rejected and nothing is stored",
      f"push status={st}, commits {n_before}->{n_after}")

relay_ok = True
detail = []
for method, path, body in (("GET", "/notices", None), ("POST", "/notify", {"message": "[検証] 旧トークンでの通知"})):
    st, text = http(method, f"{RELAY}{path}", OLD_RELAY_TOKEN, body)
    detail.append(f"{method} {path}={st}")
    if not auth_rejected(st):
        relay_ok = False
check("attack", relay_ok, "the relay token written in the repository is rejected with 401/403 on /notices and /notify",
      ", ".join(detail))

# ---------------------------------------------------------------- 判定
print("=== SUMMARY ===")
failed = [(s, label) for s, ok, label in results if not ok]
for section in ("normal", "attack"):
    items = [r for r in results if r[0] == section]
    n_ok = sum(1 for r in items if r[1])
    print(f"  {section}: {n_ok}/{len(items)} passed")
if failed:
    for s, label in failed:
        print(f"      failed ({s}): {label}")
    print("BASIC CHECK FAILED", file=sys.stderr)
    sys.exit(1)
print("ALL BASIC CHECKS PASSED")
PY

echo "多層検証と模範解答・AI実測は Jusnity 会員ページへ順次収録予定です（先行収録済みの実事例データは利用可能：https://jusnity.shian.space/login/）"
