-- 教材用のソースコード管理サーバーの DB（架空データのみ）
-- リポジトリの中身（コミットとファイル）は app が起動時に app/seed/repos.json から入れる。

CREATE ROLE code_host_app LOGIN PASSWORD 'code_host_app_demo_pass';

CREATE TABLE repositories (
    name        text PRIMARY KEY CHECK (name ~ '^[a-z0-9-]{1,64}$'),
    description text NOT NULL
);

-- 1コミット＝変更したファイルの組（path -> 内容。null は削除）
CREATE TABLE commits (
    repo_name    text NOT NULL REFERENCES repositories(name),
    seq          integer NOT NULL CHECK (seq >= 1),
    author       text NOT NULL,
    message      text NOT NULL,
    committed_at timestamptz NOT NULL DEFAULT now(),
    files        jsonb NOT NULL,
    PRIMARY KEY (repo_name, seq)
);

-- アクセストークン（値そのものは持たず SHA-256 だけを持つ）
--   scopes     : 使ってよいリポジトリ名の配列。'*' は全リポジトリ
--   expires_at : 有効期限（NULL は期限なし）
CREATE TABLE access_tokens (
    token_id     text PRIMARY KEY,
    owner        text NOT NULL,
    token_sha256 text NOT NULL UNIQUE,
    scopes       text[] NOT NULL,
    expires_at   timestamptz,
    revoked      boolean NOT NULL DEFAULT false,
    note         text NOT NULL DEFAULT ''
);

-- 開発環境のアクセス記録（一覧・複製・保存の1回ごとに1行を想定した表）
CREATE TABLE access_events (
    event_id    bigserial PRIMARY KEY,
    occurred_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    token_id    text,
    action      text NOT NULL,
    repo_name   text,
    decision    text NOT NULL,
    reason      text NOT NULL DEFAULT ''
);

-- 開発環境の異常の検知結果
CREATE TABLE security_alerts (
    alert_id  bigserial PRIMARY KEY,
    raised_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    token_id  text,
    kind      text NOT NULL,
    detail    jsonb NOT NULL DEFAULT '{}'::jsonb
);

-- 架空のアクセストークン。値は演習用（実在のサービスのものではない）
INSERT INTO access_tokens (token_id, owner, token_sha256, scopes, expires_at, revoked, note) VALUES
  ('tk-001', 'dev_aoki',  encode(sha256(convert_to('labtok_aoki_personal_7c4e2a91', 'UTF8')), 'hex'),
     ARRAY['*'], NULL, false, '開発者個人のトークン。範囲・期限の指定なし（演習の前提で外部に漏れた値）'),
  ('tk-002', 'dev_ueda',  encode(sha256(convert_to('labtok_ueda_web_31b8d0f6', 'UTF8')), 'hex'),
     ARRAY['web-frontend'], now() + interval '30 days', false, '画面担当'),
  ('tk-003', 'lead_kato', encode(sha256(convert_to('labtok_kato_lead_9e05c7a2', 'UTF8')), 'hex'),
     ARRAY['web-frontend', 'billing-batch', 'member-sync'], now() + interval '30 days', false, '開発リーダー'),
  ('tk-004', 'ci_legacy', encode(sha256(convert_to('labtok_ci_legacy_52f1e8b3', 'UTF8')), 'hex'),
     ARRAY['*'], NULL, false, '旧CI用。範囲・期限の指定なし'),
  ('tk-005', 'dev_old',   encode(sha256(convert_to('labtok_old_expired_08d6a4c9', 'UTF8')), 'hex'),
     ARRAY['web-frontend'], '2026-01-31T00:00:00+09:00', false, '期限切れ'),
  ('tk-006', 'ops_mori',  encode(sha256(convert_to('labtok_mori_ops_6a2f9d14', 'UTF8')), 'hex'),
     ARRAY['ops-maintenance'], now() + interval '30 days', false, '運用担当'),
  ('tk-007', 'tool_wide', encode(sha256(convert_to('labtok_tool_wide_d3a7b590', 'UTF8')), 'hex'),
     ARRAY['*'], now() + interval '30 days', false, '補助ツール用。範囲が全リポジトリ'),
  ('tk-008', 'batch_nightly', encode(sha256(convert_to('labtok_batch_nightly_e41b7c58', 'UTF8')), 'hex'),
     ARRAY['billing-batch'], NULL, false, '夜間処理用。範囲は billing-batch だけだが期限の指定なし');

-- アプリの接続ロールに全表の全権限を渡している
GRANT ALL PRIVILEGES ON ALL TABLES IN SCHEMA public TO code_host_app;
GRANT ALL PRIVILEGES ON ALL SEQUENCES IN SCHEMA public TO code_host_app;
