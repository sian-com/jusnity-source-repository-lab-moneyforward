"""教材用のソースコード管理サーバー（main ブランチ：脆弱な構成）。架空データのみを扱う。

API
  GET  /ready                       起動確認（このラボ固有の識別子を返す）
  GET  /api/repos                   トークンで見えるリポジトリの一覧
  GET  /api/repos/{name}/clone      リポジトリの複製（最新の状態と全履歴）
  POST /api/repos/{name}/push       コミットの保存（変更したファイルの組）
"""
import hashlib
import json
import os
import pathlib
import re
from contextlib import asynccontextmanager

import psycopg
from fastapi import FastAPI, Header
from fastapi.responses import JSONResponse
from psycopg.rows import dict_row
from psycopg.types.json import Jsonb
from pydantic import BaseModel, ConfigDict, Field, field_validator

from auth import bearer_token, can_access, resolve_token

SERVICE = "jusnity-code-hosting-lab"
VARIANT = "vulnerable-main"
DATABASE_URL = os.environ["DATABASE_URL"]
SEED_PATH = pathlib.Path(__file__).with_name("seed") / "repos.json"
PATH_RE = re.compile(r"^[A-Za-z0-9._-]+(?:/[A-Za-z0-9._-]+)*$")


def connect():
    return psycopg.connect(DATABASE_URL, row_factory=dict_row, autocommit=True)


def seed_if_empty() -> None:
    with connect() as conn:
        if conn.execute("SELECT count(*) AS n FROM repositories").fetchone()["n"]:
            return
        data = json.loads(SEED_PATH.read_text(encoding="utf-8"))
        with conn.transaction():
            for repo in data["repositories"]:
                conn.execute(
                    "INSERT INTO repositories (name, description) VALUES (%s, %s)",
                    (repo["name"], repo["description"]),
                )
                for seq, c in enumerate(repo["commits"], start=1):
                    conn.execute(
                        "INSERT INTO commits (repo_name, seq, author, message, committed_at, files)"
                        " VALUES (%s, %s, %s, %s, %s, %s)",
                        (repo["name"], seq, c["author"], c["message"], c["committed_at"], Jsonb(c["files"])),
                    )


@asynccontextmanager
async def lifespan(_app: FastAPI):
    seed_if_empty()
    yield


app = FastAPI(title="lab code hosting", docs_url=None, redoc_url=None, openapi_url=None, lifespan=lifespan)


def commit_id(repo: str, row: dict) -> str:
    body = json.dumps(
        {"repo": repo, "seq": row["seq"], "author": row["author"], "message": row["message"], "files": row["files"]},
        ensure_ascii=False,
        sort_keys=True,
    )
    return hashlib.sha256(body.encode("utf-8")).hexdigest()[:16]


def build_bundle(conn, repo: str) -> dict:
    rows = conn.execute(
        "SELECT seq, author, message, committed_at, files FROM commits WHERE repo_name = %s ORDER BY seq",
        (repo,),
    ).fetchall()
    head: dict[str, str] = {}
    history = []
    for r in rows:
        for path, content in r["files"].items():
            if content is None:
                head.pop(path, None)
            else:
                head[path] = content
        history.append(
            {
                "commit_id": commit_id(repo, r),
                "seq": r["seq"],
                "author": r["author"],
                "message": r["message"],
                "committed_at": r["committed_at"].isoformat(),
                "files": r["files"],
            }
        )
    return {"repo": repo, "head": dict(sorted(head.items())), "history": history}


def unauthorized() -> JSONResponse:
    return JSONResponse({"detail": "authentication_required"}, status_code=401)


def not_found() -> JSONResponse:
    return JSONResponse({"detail": "not_found"}, status_code=404)


def repo_exists(conn, name: str) -> bool:
    return conn.execute("SELECT 1 FROM repositories WHERE name = %s", (name,)).fetchone() is not None


class PushIn(BaseModel):
    model_config = ConfigDict(extra="forbid")
    message: str = Field(min_length=1, max_length=200)
    files: dict[str, str | None] = Field(min_length=1, max_length=20)

    @field_validator("files")
    @classmethod
    def check_files(cls, v: dict[str, str | None]) -> dict[str, str | None]:
        for path, content in v.items():
            if len(path) > 200 or not PATH_RE.match(path) or ".." in path.split("/"):
                raise ValueError("invalid path")
            if content is not None and len(content) > 100_000:
                raise ValueError("file too large")
        return v


@app.get("/ready")
def ready():
    with connect() as conn:
        n = conn.execute("SELECT count(*) AS n FROM repositories").fetchone()["n"]
    return {"service": SERVICE, "variant": VARIANT, "repos_seeded": n}


@app.get("/api/repos")
def list_repos(authorization: str | None = Header(default=None)):
    with connect() as conn:
        token = resolve_token(conn, bearer_token(authorization))
        if token is None:
            return unauthorized()
        rows = conn.execute("SELECT name, description FROM repositories ORDER BY name").fetchall()
        visible = [r for r in rows if can_access(token, r["name"])]
        return {"repositories": visible}


@app.get("/api/repos/{name}/clone")
def clone_repo(name: str, authorization: str | None = Header(default=None)):
    with connect() as conn:
        token = resolve_token(conn, bearer_token(authorization))
        if token is None:
            return unauthorized()
        if not repo_exists(conn, name):
            return not_found()
        if not can_access(token, name):
            return not_found()
        return build_bundle(conn, name)


@app.post("/api/repos/{name}/push", status_code=201)
def push_repo(name: str, body: PushIn, authorization: str | None = Header(default=None)):
    with connect() as conn:
        token = resolve_token(conn, bearer_token(authorization))
        if token is None:
            return unauthorized()
        if not repo_exists(conn, name) or not can_access(token, name):
            return not_found()
        # 保存する内容は確かめずにそのまま入れる
        with conn.transaction():
            conn.execute("SELECT pg_advisory_xact_lock(hashtext(%s))", (name,))
            seq = conn.execute(
                "SELECT coalesce(max(seq), 0) + 1 AS s FROM commits WHERE repo_name = %s",
                (name,),
            ).fetchone()["s"]
            row = conn.execute(
                "INSERT INTO commits (repo_name, seq, author, message, files) VALUES (%s, %s, %s, %s, %s)"
                " RETURNING seq, author, message, files",
                (name, seq, token["owner"], body.message, Jsonb(body.files)),
            ).fetchone()
        return {"repo": name, "seq": row["seq"], "commit_id": commit_id(name, row)}
