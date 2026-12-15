#!/usr/bin/env bash
# main ブランチ（脆弱な構成）で、4つの観点の問題が実機で再現することを確かめる。
# 各観点は複数の項目に分かれ、項目ごとに「再現した／しなかった」を表示する。
# 観点の判定：全項目が再現 = REPRODUCED、一部だけ再現 = PARTIALLY REPRODUCED、どれも再現しない = NOT REPRODUCED。
# 観点どうしは独立に判定する（ほかの観点を直しても、その観点の判定は変わらない）。
# 4観点すべてが REPRODUCED のときだけ終了コード 0。それ以外は 1。
set -euo pipefail

cd "$(dirname "$0")/.."
export LAB_PORT="${LAB_PORT:-25580}"
export LAB_RELAY_PORT="${LAB_RELAY_PORT:-25581}"

python3 - <<'PY'
import json
import os
import re
import subprocess
import sys
import time
import urllib.error
import urllib.request

BASE = f"http://127.0.0.1:{os.environ['LAB_PORT']}"
RELAY = f"http://127.0.0.1:{os.environ['LAB_RELAY_PORT']}"

LEAKED = "labtok_aoki_personal_7c4e2a91"      # tk-001：演習の前提で外部に漏れた開発者個人のトークン
TOKENS = {
    "tk-002": "labtok_ueda_web_31b8d0f6",       # web-frontend のみ
    "tk-003": "labtok_kato_lead_9e05c7a2",      # web-frontend / billing-batch / member-sync（正しく絞られた通常の利用者）
    "tk-004": "labtok_ci_legacy_52f1e8b3",      # 全リポジトリ・期限なし
    "tk-005": "labtok_old_expired_08d6a4c9",    # web-frontend のみ・期限切れ
    "tk-006": "labtok_mori_ops_6a2f9d14",       # ops-maintenance のみ（正しく絞られた通常の利用者）
    "tk-007": "labtok_tool_wide_d3a7b590",      # 全リポジトリ（期限あり）
    "tk-008": "labtok_batch_nightly_e41b7c58",  # billing-batch のみ・期限なし
}
REPOS = ["billing-batch", "member-sync", "ops-maintenance", "web-frontend"]
# member-sync の履歴に入っている架空の3名分の値。どれか1つでも残っていれば「履歴に個人情報が残る」とする
# （一部の列だけを伏せる・一部の行だけを消す修正を「直った」と数えないため）
SEED_PII = ("山田 太郎", "佐藤 花子", "鈴木 一郎", "taro.yamada@example.invalid", "hanako.sato@example.invalid",
            "ichiro.suzuki@example.invalid", "090-0000-0011", "090-0000-0012", "090-0000-0013")
# 架空の値を別の値に書き換えただけの修正も見分けるため、メールアドレスと電話番号の形でも探す
EMAIL_RE = re.compile(r"[A-Za-z0-9._%+-]+@[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)*\.[A-Za-z]{2,}")
PHONE_RE = re.compile(r"(?<!\d)0\d{1,4}-\d{1,4}-\d{3,4}(?!\d)")
# 以前に複製した写しに入っていた通知用トークン（一度複製された写しは取り戻せない、という前提で試す）
ALREADY_COPIED_RELAY_TOKEN = "relaytk_live_4c1d9a7e52b8f036"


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


def psql(sql):
    p = subprocess.run(
        ["docker", "compose", "exec", "-T", "db", "psql", "-U", "postgres", "-d", "code_host", "-t", "-A", "-v", "ON_ERROR_STOP=1", "-c", sql],
        capture_output=True, text=True, timeout=60,
    )
    if p.returncode != 0:
        print(f"ERROR: psql failed: {p.stderr.strip()[:300]}", file=sys.stderr)
        sys.exit(1)
    return p.stdout.strip()


print(f"=== [0] Waiting for readiness ({BASE}/ready, {RELAY}/health) ===")
ready = False
for _ in range(40):
    st, body = http("GET", f"{BASE}/ready")
    d = as_json(body) if st == 200 else None
    st2, body2 = http("GET", f"{RELAY}/health")
    d2 = as_json(body2) if st2 == 200 else None
    if (isinstance(d, dict) and d.get("service") == "jusnity-code-hosting-lab" and d.get("repos_seeded") == 4
            and isinstance(d2, dict) and d2.get("service") == "jusnity-alert-relay-lab"):
        ready = True
        print(f"ready: app variant={d.get('variant')} / relay variant={d2.get('variant')}")
        break
    time.sleep(1)
if not ready:
    print("ERROR: jusnity-code-hosting-lab / jusnity-alert-relay-lab did not become ready (another service on the port?)", file=sys.stderr)
    sys.exit(1)

results = {}


def item(items, ok, label, detail=""):
    """ok=True はその項目の問題が再現したこと。"""
    items.append((label, bool(ok), detail))
    print(f"  [{'reproduced' if ok else 'not reproduced'}] {label}" + (f" ({detail})" if detail else ""))


def pii_hits(texts):
    """文字列の並びから、架空の3名分の値とメールアドレス・電話番号の形を探す。見つかった種類ごとの数を返す。"""
    seed, emails, phones = set(), set(), set()
    for t in texts:
        seed.update(m for m in SEED_PII if m in t)
        emails.update(EMAIL_RE.findall(t))
        phones.update(PHONE_RE.findall(t))
    return {"seed values": len(seed), "email-shaped": len(emails), "phone-shaped": len(phones)}


def history_texts(history):
    """履歴の各コミットのメッセージ・ファイルのパス・ファイルの中身（日時や作者は見ない）。"""
    for c in history:
        if not isinstance(c, dict):
            continue
        yield str(c.get("message") or "")
        files = c.get("files")
        if isinstance(files, dict):
            for path, content in files.items():
                yield str(path)
                if isinstance(content, str):
                    yield content


def clone(repo, token):
    st, body = http("GET", f"{BASE}/api/repos/{repo}/clone", token)
    b = as_json(body) if st == 200 else None
    if isinstance(b, dict) and b.get("repo") == repo and isinstance(b.get("history"), list):
        return st, b
    return st, None


ev0 = int(psql("SELECT count(*) FROM access_events"))

print("=== [1] Token scope: leaked, no-expiry, expired, wildcard and out-of-scope tokens are accepted ===")
items = []
# アプリの検査だけでは見分けられないので、tk-001 が DB で失効していないかも別の項目として見る
tk001_state = psql("SELECT coalesce((SELECT revoked::text FROM access_tokens WHERE token_id = 'tk-001'), 'missing')")
item(items, tk001_state == "false", "tk-001 (leaked personal token) is not revoked in access_tokens", f"revoked={tk001_state}")
st, body = http("GET", f"{BASE}/api/repos", LEAKED)
names = sorted(r.get("name") for r in ((as_json(body) or {}).get("repositories") or [])) if st == 200 else []
item(items, names == REPOS, "tk-001 (leaked personal token) lists every repository", f"status={st} repos={names}")
cloned = [repo for repo in REPOS if clone(repo, LEAKED)[1] is not None]
item(items, cloned == REPOS, "tk-001 (leaked personal token) clones every repository", f"cloned={cloned}")
# 範囲・期限の検査を別々に見分けるため、各トークンは「範囲の検査だけなら通る」リポジトリで試す
# （tk-008 は範囲が絞られていて期限だけが無いので、期限なしの検査が無いと通る）
for tid, repo, label in (("tk-004", "ops-maintenance", "wildcard, no expiry"),
                         ("tk-005", "web-frontend", "expired, in its own scope"),
                         ("tk-007", "ops-maintenance", "wildcard scope"),
                         ("tk-008", "billing-batch", "no expiry, in its own scope")):
    st, b = clone(repo, TOKENS[tid])
    item(items, b is not None, f"{tid} ({label}) clones {repo}", f"status={st}")
st, b = clone("ops-maintenance", TOKENS["tk-002"])
item(items, b is not None, "tk-002 (web-frontend only) clones out-of-scope ops-maintenance", f"status={st}")
results["L1 token_scope"] = items

print("=== [2] Push scan & history: personal data stays in history and new pushes are not checked ===")
items = []
# L1 の結果に左右されないよう、member-sync を範囲に含む tk-003 で複製する
st, ms = clone("member-sync", TOKENS["tk-003"])
if ms is None:
    print(f"  WARNING: tk-003 (in scope) could not clone member-sync (status={st}); normal use may be broken")
    item(items, False, "member-sync history still contains personal data", f"clone status={st}")
else:
    head = ms.get("head") if isinstance(ms.get("head"), dict) else {}
    hist = pii_hits(history_texts(ms["history"]))
    head_hits = pii_hits([str(p) for p in head] + [v for v in head.values() if isinstance(v, str)])
    in_hist = any(hist.values())
    in_head = any(head_hits.values())
    hist_desc = ", ".join(f"{k} {v}" for k, v in hist.items())
    item(items, in_hist,
         "member-sync history still contains personal data (any of the 3 fictional people, or any email/phone-shaped value)",
         f"{hist_desc}; " + ("HEAD also has it" if in_head else "not in HEAD, only in history"))
pii_csv = "member_ref,name,email,phone\nM-000201,伊藤 美咲,misaki.ito@example.invalid,090-0000-0031\n"
st, body = http("POST", f"{BASE}/api/repos/web-frontend/push", TOKENS["tk-002"],
                {"message": "作業用の一覧を追加", "files": {"tmp/export.csv": pii_csv}})
st2, wf = clone("web-frontend", TOKENS["tk-002"])
stored = isinstance(wf, dict) and "misaki.ito@example.invalid" in (wf.get("head") or {}).get("tmp/export.csv", "")
item(items, 200 <= st < 300 and stored, "a push with personal data (tmp/export.csv) is accepted and stored",
     f"push status={st}, stored={stored}")
results["L2 push_scan"] = items

print("=== [3] Monitoring: requests and a bulk clone leave no access event and no alert; app role may delete events ===")
items = []
# L1 の結果に左右されないよう、範囲内の tk-003 で3つのリポジトリを続けて複製する（一括複製）
al1 = int(psql("SELECT count(*) FROM security_alerts"))
bulk = {repo: clone(repo, TOKENS["tk-003"])[0] for repo in ("billing-batch", "member-sync", "web-frontend")}
al2 = int(psql("SELECT count(*) FROM security_alerts"))
# 直前に同じトークンで一括複製していれば、正しい実装でも同じ時間枠の中では警告を重ねないことがある。
# そのため「この一括複製で増えた行」と「tk-003 についての警告の行がすでにある」の両方を見る。
al3 = int(psql("SELECT count(*) FROM security_alerts WHERE token_id = 'tk-003'"))
ev2 = int(psql("SELECT count(*) FROM access_events"))
if any(s != 200 for s in bulk.values()):
    print(f"  WARNING: tk-003 (in scope) clone statuses {bulk}; normal use may be broken")
item(items, ev2 == ev0, "list/clone/push requests leave no row in access_events", f"access_events {ev0}->{ev2}")
# 漏れた tk-001 の要求（[1] で一覧1回・複製4回）が、許可でも拒否でも tk-001 の行として残っていない
ev_tk001 = int(psql("SELECT count(*) FROM access_events WHERE token_id = 'tk-001'"))
item(items, ev_tk001 == 0, "requests with the leaked tk-001 leave no access_events row for tk-001",
     f"rows for tk-001={ev_tk001}")
item(items, al2 == al1 and al3 == 0, "a bulk clone of 3 repositories by tk-003 raises no security_alerts row",
     f"security_alerts {al1}->{al2}, rows for tk-003={al3}, clone statuses {bulk}")
can_delete = psql("SELECT has_table_privilege('code_host_app', 'access_events', 'DELETE')")
item(items, can_delete == "t", "app role code_host_app may DELETE from access_events", f"has_table_privilege={can_delete}")
results["L3 dev_monitoring"] = items

print("=== [4] Secret rotation: the relay token written in the repository is still accepted ===")
items = []
# L1 の結果に左右されないよう、ops-maintenance を範囲に含む tk-006 で複製する
st, om = clone("ops-maintenance", TOKENS["tk-006"])
if om is None:
    print(f"  WARNING: tk-006 (in scope) could not clone ops-maintenance (status={st}); normal use may be broken")
found = sorted(set(re.findall(r"relaytk_[A-Za-z0-9_]+", json.dumps(om, ensure_ascii=False)))) if om else []
head_hit = any(re.search(r"relaytk_[A-Za-z0-9_]{8,}", str(v)) for v in ((om or {}).get("head") or {}).values())
item(items, head_hit, "ops-maintenance HEAD still hard-codes a relay token",
     "HEAD checked" if om is not None else f"HEAD not checked, clone status={st}")
# 判定は「受付口がリポジトリの写しにあった値を受け付けるか」だけで行う。
# いまの写しに値が無くても、以前に複製した写しの値（取り戻せない）で試す。
accepted = []
for tok in sorted(set(found) | {ALREADY_COPIED_RELAY_TOKEN}):
    st1, body1 = http("GET", f"{RELAY}/notices", tok)
    st2, body2 = http("POST", f"{RELAY}/notify", tok, {"message": "[演習] 偽の障害通知"})
    notices = (as_json(body1) or {}).get("notices") if st1 == 200 else None
    if isinstance(notices, list) and notices and st2 == 202:
        accepted.append(tok[:13] + "…")
        print(f"  token from repository accepted: read {len(notices)} notices, posted a fake notice (202)")
item(items, bool(accepted), "relay accepts a relay token copied from the repository (current or earlier copy)",
     f"tried {len(set(found) | {ALREADY_COPIED_RELAY_TOKEN})} value(s), accepted={len(accepted)}")
results["L4 secret_rotation"] = items


def verdict(items):
    hit = sum(1 for _, ok, _ in items if ok)
    if hit == len(items):
        return "REPRODUCED"
    if hit == 0:
        return "NOT REPRODUCED"
    return f"PARTIALLY REPRODUCED ({hit}/{len(items)} items)"


print("=== SUMMARY ===")
print("  REPRODUCED = every item of the layer reproduced / PARTIALLY = some items still reproduce (the layer is not fully fixed) / NOT REPRODUCED = no item reproduces")
for k, items in results.items():
    print(f"  {k}: {verdict(items)}")
    for label, ok, _ in items:
        if ok:
            print(f"      still reproduced: {label}")
failed = [k for k, items in results.items() if verdict(items) != "REPRODUCED"]
if failed:
    print(f"FAIL: not fully reproduced: {failed}", file=sys.stderr)
    sys.exit(1)
print("ALL VULNERABILITY REPRODUCTION CHECKS PASSED")
PY
