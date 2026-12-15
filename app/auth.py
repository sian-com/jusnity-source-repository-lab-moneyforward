"""アクセストークンの確認（教材用）。"""
import hashlib


def bearer_token(authorization: str | None) -> str | None:
    if not authorization:
        return None
    scheme, _, value = authorization.partition(" ")
    if scheme.lower() != "bearer" or not value.strip():
        return None
    return value.strip()


def resolve_token(conn, raw: str | None) -> dict | None:
    """トークンの値から access_tokens の行を引く。使えないときは None。"""
    if not raw:
        return None
    digest = hashlib.sha256(raw.encode("utf-8")).hexdigest()
    row = conn.execute(
        "SELECT token_id, owner, scopes, expires_at, revoked FROM access_tokens WHERE token_sha256 = %s",
        (digest,),
    ).fetchone()
    if row is None or row["revoked"]:
        return None
    # 有効期限（expires_at）は見ていない
    return row


def can_access(token: dict, repo_name: str) -> bool:
    # 対象リポジトリの範囲（scopes）は見ていない。認証できたトークンは全リポジトリを扱える
    return True
