-- ============================================================
-- My OPC 0.4.5 · 安卓 GUI 执行器 DDL
-- 适用：PostgreSQL 13+ / 妙搭 DataLoom SQL 通道
-- 执行身份：schema owner（不是应用运行期角色）
-- 执行位置：team / task / customer 所在 schema
-- 特性：幂等，可重复执行；不建 FK 到不存在的对象
-- ============================================================
--
-- 建表顺序（依赖关系）：
--   1 executor_device          依赖 team
--   2 executor_run             依赖 team / task / customer / executor_device
--   3 executor_step            依赖 executor_run
--   4 executor_evidence        依赖 executor_run / executor_step
--   5 executor_approval        依赖 executor_run / executor_step / app_user
--   6 executor_message         依赖 executor_run / executor_device
--   7 executor_event           依赖 executor_run / executor_step / executor_evidence
--
-- 说明：
-- - executor_run.current_step_id 故意不建外键，避免 run -> step -> run 循环依赖。
-- - _created_by / _updated_by 是平台 user_profile 复合类型，这里先 DEFAULT NULL；
--   文件末尾会尝试从 task 表读取真实默认表达式并对齐（失败只 NOTICE，不中断）。
-- - RLS 不在本文件里启用。0.4.5 的边界是 ExecutorGuard + 服务端 team_id；
--   如需与现有 25 张表对齐，走项目内迁移执行器的策略生成器，不要手写简化版。
--
-- 常见失败判读：
--   type "user_profile" does not exist
--     -> search_path 不对；先 SET search_path TO <应用schema>, public;
--   relation "team"/"task"/"customer" does not exist
--     -> 不在应用 schema；先切到 team/task 所在 schema
--   permission denied for schema ... (42501)
--     -> 当前连接不是 schema owner；改用 DataLoom SQL 通道/owner 连接
--   gen_random_uuid() does not exist
--     -> 启用 pgcrypto，或使用 PostgreSQL 13+
--   duplicate key value violates unique constraint
--     -> 已有重复数据；先查重，再建唯一索引
--   column ... does not exist
--     -> 表是旧结构；测试库可 DROP 后重建，生产库用 ALTER TABLE ADD COLUMN IF NOT EXISTS 补列
-- ============================================================


-- ------------------------------------------------------------
-- 0. 前置检查
-- ------------------------------------------------------------
DO $$
BEGIN
  IF to_regclass('team') IS NULL THEN
    RAISE EXCEPTION 'team 表不存在：请先 SET search_path TO <应用schema>, public;';
  END IF;
  IF to_regclass('task') IS NULL THEN
    RAISE EXCEPTION 'task 表不存在：请确认在应用 schema 下执行';
  END IF;
  IF to_regclass('customer') IS NULL THEN
    RAISE EXCEPTION 'customer 表不存在：0.4.5 依赖 customer 表；如暂不需要客户外键，请删除 executor_run.customer_id 的 REFERENCES';
  END IF;
  IF to_regclass('app_user') IS NULL THEN
    RAISE EXCEPTION 'app_user 表不存在：executor_approval.decided_by_user_id 需要引用 app_user';
  END IF;
  IF to_regtype('user_profile') IS NULL THEN
    RAISE EXCEPTION 'user_profile 类型不在 search_path：请 SET search_path TO <应用schema>, public;';
  END IF;
  IF to_regprocedure('gen_random_uuid()') IS NULL THEN
    RAISE EXCEPTION 'gen_random_uuid() 不存在：请启用 pgcrypto 或使用 PostgreSQL 13+';
  END IF;
END $$;


-- ------------------------------------------------------------
-- 1. executor_device：执行器设备
-- ------------------------------------------------------------
CREATE TABLE IF NOT EXISTS executor_device (
  id                  uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  team_id             uuid NOT NULL REFERENCES team(id) ON DELETE CASCADE,
  name                varchar(80) NOT NULL,
  platform            varchar(20) NOT NULL DEFAULT 'android',
  device_fingerprint  varchar(160) NOT NULL,
  android_api         integer,
  app_version         varchar(40),
  status              varchar(20) NOT NULL DEFAULT 'pending_enroll',
  token_hash          varchar(64),
  token_issued_at     timestamptz(3),
  enroll_code_hash    varchar(64),
  enroll_expires_at   timestamptz(3),
  capabilities        jsonb NOT NULL DEFAULT '{}'::jsonb,
  last_seen_at        timestamptz(3),
  revoked_at          timestamptz(3),
  _created_at         timestamptz(3) NOT NULL DEFAULT CURRENT_TIMESTAMP,
  _created_by         user_profile DEFAULT NULL,
  _updated_at         timestamptz(3) NOT NULL DEFAULT CURRENT_TIMESTAMP,
  _updated_by         user_profile DEFAULT NULL,
  CONSTRAINT ck_executor_device_status
    CHECK (status IN ('pending_enroll', 'online', 'offline', 'revoked'))
);

CREATE INDEX IF NOT EXISTS ix_executor_device_team
  ON executor_device (team_id, _created_at DESC);

CREATE UNIQUE INDEX IF NOT EXISTS ux_executor_device_team_fp
  ON executor_device (team_id, device_fingerprint);

CREATE UNIQUE INDEX IF NOT EXISTS ux_executor_device_token
  ON executor_device (token_hash)
  WHERE token_hash IS NOT NULL;


-- ------------------------------------------------------------
-- 2. executor_run：一次执行 = 一个工作区
-- ------------------------------------------------------------
CREATE TABLE IF NOT EXISTS executor_run (
  id                  uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  team_id             uuid NOT NULL REFERENCES team(id) ON DELETE CASCADE,
  task_id             uuid REFERENCES task(id) ON DELETE SET NULL,
  device_id           uuid REFERENCES executor_device(id) ON DELETE SET NULL,
  scenario_key        varchar(60) NOT NULL,
  scenario_version    varchar(20) NOT NULL,
  scenario_snapshot   jsonb NOT NULL,
  target_app_package  varchar(120) NOT NULL,
  target_app_version  varchar(40),
  conversation_key    varchar(200) NOT NULL,
  customer_id         uuid REFERENCES customer(id) ON DELETE SET NULL,
  customer_name       varchar(80),
  status              varchar(24) NOT NULL DEFAULT 'queued',
  stop_requested_at   timestamptz(3),
  stop_reason         varchar(200),
  lease_expires_at    timestamptz(3),
  heartbeat_at        timestamptz(3),
  current_step_id     uuid,
  failure_code        varchar(60),
  failure_detail      text,
  degradation_count   integer NOT NULL DEFAULT 0,
  started_at          timestamptz(3),
  ended_at            timestamptz(3),
  _created_at         timestamptz(3) NOT NULL DEFAULT CURRENT_TIMESTAMP,
  _created_by         user_profile DEFAULT NULL,
  _updated_at         timestamptz(3) NOT NULL DEFAULT CURRENT_TIMESTAMP,
  _updated_by         user_profile DEFAULT NULL,
  CONSTRAINT ck_executor_run_status
    CHECK (status IN ('queued', 'claimed', 'running', 'waiting_human', 'succeeded', 'failed', 'cancelled'))
);

CREATE INDEX IF NOT EXISTS ix_executor_run_team_status
  ON executor_run (team_id, status, _created_at DESC);

CREATE INDEX IF NOT EXISTS ix_executor_run_device_status
  ON executor_run (device_id, status);

-- 同一设备最多一个已领取/执行中/待人工的 run；queued 可以排队多条。
CREATE UNIQUE INDEX IF NOT EXISTS ux_executor_run_active_device
  ON executor_run (team_id, device_id)
  WHERE device_id IS NOT NULL
    AND status IN ('claimed', 'running', 'waiting_human');

CREATE INDEX IF NOT EXISTS ix_executor_run_conversation
  ON executor_run (team_id, conversation_key, _created_at DESC);


-- ------------------------------------------------------------
-- 3. executor_step：步骤 + 验收标准 + 证据要求
-- ------------------------------------------------------------
CREATE TABLE IF NOT EXISTS executor_step (
  id                  uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  team_id             uuid NOT NULL REFERENCES team(id) ON DELETE CASCADE,
  run_id              uuid NOT NULL REFERENCES executor_run(id) ON DELETE CASCADE,
  seq                 integer NOT NULL,
  action_type         varchar(40) NOT NULL,
  status              varchar(20) NOT NULL DEFAULT 'pending',
  selector_json       jsonb,
  input_json          jsonb,
  acceptance          text NOT NULL,
  evidence_required   jsonb NOT NULL DEFAULT '[]'::jsonb,
  attempt_count       integer NOT NULL DEFAULT 0,
  max_attempts        integer NOT NULL DEFAULT 3,
  error_code          varchar(60),
  error_detail        text,
  started_at          timestamptz(3),
  ended_at            timestamptz(3),
  _created_at         timestamptz(3) NOT NULL DEFAULT CURRENT_TIMESTAMP,
  _created_by         user_profile DEFAULT NULL,
  _updated_at         timestamptz(3) NOT NULL DEFAULT CURRENT_TIMESTAMP,
  _updated_by         user_profile DEFAULT NULL,
  CONSTRAINT ck_executor_step_status
    CHECK (status IN ('pending', 'running', 'waiting_human', 'succeeded', 'failed', 'skipped'))
);

CREATE UNIQUE INDEX IF NOT EXISTS ux_executor_step_run_seq
  ON executor_step (team_id, run_id, seq);

CREATE INDEX IF NOT EXISTS ix_executor_step_team_run
  ON executor_step (team_id, run_id, seq);


-- ------------------------------------------------------------
-- 4. executor_evidence：截图 / OCR / 节点快照元数据
-- ------------------------------------------------------------
CREATE TABLE IF NOT EXISTS executor_evidence (
  id                  uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  team_id             uuid NOT NULL REFERENCES team(id) ON DELETE CASCADE,
  run_id              uuid NOT NULL REFERENCES executor_run(id) ON DELETE CASCADE,
  step_id             uuid REFERENCES executor_step(id) ON DELETE SET NULL,
  phase               varchar(24) NOT NULL,
  kind                varchar(24) NOT NULL,
  storage_kind        varchar(24) NOT NULL DEFAULT 'device_local',
  local_path          text,
  thumb_mime          varchar(40),
  thumb_base64        text,
  sha256              varchar(64) NOT NULL,
  width               integer,
  height              integer,
  captured_at         timestamptz(3) NOT NULL DEFAULT CURRENT_TIMESTAMP,
  meta                jsonb NOT NULL DEFAULT '{}'::jsonb,
  _created_at         timestamptz(3) NOT NULL DEFAULT CURRENT_TIMESTAMP,
  _created_by         user_profile DEFAULT NULL,
  _updated_at         timestamptz(3) NOT NULL DEFAULT CURRENT_TIMESTAMP,
  _updated_by         user_profile DEFAULT NULL,
  CONSTRAINT ck_executor_evidence_phase
    CHECK (phase IN ('before', 'after', 'failure', 'degradation', 'approval', 'stop')),
  CONSTRAINT ck_executor_evidence_kind
    CHECK (kind IN ('screenshot', 'ocr', 'node_dump')),
  CONSTRAINT ck_executor_evidence_storage
    CHECK (storage_kind IN ('device_local', 'inline_thumb', 'both'))
);

CREATE INDEX IF NOT EXISTS ix_executor_evidence_run
  ON executor_evidence (team_id, run_id, step_id, captured_at);

CREATE INDEX IF NOT EXISTS ix_executor_evidence_sha
  ON executor_evidence (sha256);


-- ------------------------------------------------------------
-- 5. executor_approval：人工确认
-- ------------------------------------------------------------
CREATE TABLE IF NOT EXISTS executor_approval (
  id                   uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  team_id              uuid NOT NULL REFERENCES team(id) ON DELETE CASCADE,
  run_id               uuid NOT NULL REFERENCES executor_run(id) ON DELETE CASCADE,
  step_id              uuid REFERENCES executor_step(id) ON DELETE SET NULL,
  kind                 varchar(30) NOT NULL DEFAULT 'send_message',
  status               varchar(20) NOT NULL DEFAULT 'pending',
  draft_text           text NOT NULL,
  edited_text          text,
  risk_flags           jsonb NOT NULL DEFAULT '[]'::jsonb,
  requested_at         timestamptz(3) NOT NULL DEFAULT CURRENT_TIMESTAMP,
  expires_at           timestamptz(3) NOT NULL,
  decided_at           timestamptz(3),
  decided_by_user_id   uuid REFERENCES app_user(id) ON DELETE SET NULL,
  decision_source      varchar(20),
  note                 text,
  _created_at          timestamptz(3) NOT NULL DEFAULT CURRENT_TIMESTAMP,
  _created_by          user_profile DEFAULT NULL,
  _updated_at          timestamptz(3) NOT NULL DEFAULT CURRENT_TIMESTAMP,
  _updated_by          user_profile DEFAULT NULL,
  CONSTRAINT ck_executor_approval_status
    CHECK (status IN ('pending', 'approved', 'rejected', 'expired')),
  CONSTRAINT ck_executor_approval_source
    CHECK (decision_source IS NULL OR decision_source IN ('web', 'device'))
);

CREATE INDEX IF NOT EXISTS ix_executor_approval_team_status
  ON executor_approval (team_id, status, expires_at);

CREATE UNIQUE INDEX IF NOT EXISTS ux_executor_approval_pending
  ON executor_approval (team_id, run_id, kind)
  WHERE status = 'pending';


-- ------------------------------------------------------------
-- 6. executor_message：入站/出站消息 + 去重
-- ------------------------------------------------------------
CREATE TABLE IF NOT EXISTS executor_message (
  id                uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  team_id           uuid NOT NULL REFERENCES team(id) ON DELETE CASCADE,
  run_id            uuid REFERENCES executor_run(id) ON DELETE SET NULL,
  device_id         uuid REFERENCES executor_device(id) ON DELETE SET NULL,
  app_package       varchar(120) NOT NULL,
  conversation_key  varchar(200) NOT NULL,
  sender_name       varchar(80),
  direction         varchar(10) NOT NULL,
  content           text NOT NULL,
  content_hash      varchar(64) NOT NULL,
  captured_at       timestamptz(3) NOT NULL DEFAULT CURRENT_TIMESTAMP,
  raw               jsonb,
  _created_at       timestamptz(3) NOT NULL DEFAULT CURRENT_TIMESTAMP,
  _created_by       user_profile DEFAULT NULL,
  _updated_at       timestamptz(3) NOT NULL DEFAULT CURRENT_TIMESTAMP,
  _updated_by       user_profile DEFAULT NULL,
  CONSTRAINT ck_executor_message_direction
    CHECK (direction IN ('inbound', 'outbound'))
);

CREATE INDEX IF NOT EXISTS ix_executor_message_run
  ON executor_message (run_id);

CREATE INDEX IF NOT EXISTS ix_executor_message_conversation
  ON executor_message (team_id, conversation_key, captured_at DESC);

CREATE UNIQUE INDEX IF NOT EXISTS ux_executor_message_hash
  ON executor_message (team_id, conversation_key, content_hash);


-- ------------------------------------------------------------
-- 7. executor_event：追加式事件流
-- ------------------------------------------------------------
CREATE TABLE IF NOT EXISTS executor_event (
  id            uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  team_id       uuid NOT NULL REFERENCES team(id) ON DELETE CASCADE,
  run_id        uuid NOT NULL REFERENCES executor_run(id) ON DELETE CASCADE,
  step_id       uuid REFERENCES executor_step(id) ON DELETE SET NULL,
  device_seq    bigint NOT NULL,
  event_type    varchar(40) NOT NULL,
  payload       jsonb NOT NULL DEFAULT '{}'::jsonb,
  evidence_id   uuid REFERENCES executor_evidence(id) ON DELETE SET NULL,
  _created_at   timestamptz(3) NOT NULL DEFAULT CURRENT_TIMESTAMP,
  _created_by   user_profile DEFAULT NULL,
  _updated_at   timestamptz(3) NOT NULL DEFAULT CURRENT_TIMESTAMP,
  _updated_by   user_profile DEFAULT NULL
);

CREATE UNIQUE INDEX IF NOT EXISTS ux_executor_event_run_seq
  ON executor_event (team_id, run_id, device_seq);

CREATE INDEX IF NOT EXISTS ix_executor_event_run_time
  ON executor_event (team_id, run_id, _created_at);

CREATE INDEX IF NOT EXISTS ix_executor_event_type
  ON executor_event (run_id, event_type);


-- ------------------------------------------------------------
-- 8. 可选：把 task 表的平台审计默认表达式对齐到 7 张新表
--    如果读不到 task._created_by / _updated_by 默认值，只 NOTICE，不中断。
-- ------------------------------------------------------------
DO $$
DECLARE
  v_created text;
  v_updated text;
  v_table   text;
  v_tables  text[] := ARRAY[
    'executor_device',
    'executor_run',
    'executor_step',
    'executor_evidence',
    'executor_approval',
    'executor_message',
    'executor_event'
  ];
BEGIN
  SELECT column_default INTO v_created
  FROM information_schema.columns
  WHERE table_schema = current_schema()
    AND table_name = 'task'
    AND column_name = '_created_by';

  SELECT column_default INTO v_updated
  FROM information_schema.columns
  WHERE table_schema = current_schema()
    AND table_name = 'task'
    AND column_name = '_updated_by';

  IF v_created IS NOT NULL AND btrim(v_created) <> '' THEN
    FOREACH v_table IN ARRAY v_tables LOOP
      EXECUTE format('ALTER TABLE %I ALTER COLUMN _created_by SET DEFAULT %s', v_table, v_created);
    END LOOP;
  END IF;

  IF v_updated IS NOT NULL AND btrim(v_updated) <> '' THEN
    FOREACH v_table IN ARRAY v_tables LOOP
      EXECUTE format('ALTER TABLE %I ALTER COLUMN _updated_by SET DEFAULT %s', v_table, v_updated);
    END LOOP;
  END IF;
EXCEPTION WHEN OTHERS THEN
  RAISE NOTICE '跳过平台审计默认值对齐（不影响建表）：%', SQLERRM;
END $$;


-- ------------------------------------------------------------
-- 9. 可选：授权给现有平台角色
--    角色名按 <前缀>_<schema> 规则查找；不存在则跳过。
--    不做 RLS；0.4.5 的边界是 ExecutorGuard + 服务端 team_id。
-- ------------------------------------------------------------
DO $$
DECLARE
  v_schema text := current_schema();
  v_role   text;
  v_table  text;
  v_tables text[] := ARRAY[
    'executor_device',
    'executor_run',
    'executor_step',
    'executor_evidence',
    'executor_approval',
    'executor_message',
    'executor_event'
  ];
BEGIN
  FOREACH v_table IN ARRAY v_tables LOOP
    FOR v_role IN
      SELECT rolname
      FROM pg_roles
      WHERE rolname IN (
        'anon_' || v_schema,
        'authenticated_' || v_schema,
        'service_role_' || v_schema
      )
    LOOP
      EXECUTE format(
        'GRANT SELECT, INSERT, UPDATE, DELETE ON TABLE %I.%I TO %I',
        v_schema, v_table, v_role
      );
    END LOOP;
  END LOOP;
END $$;


-- ------------------------------------------------------------
-- 10. 结构校验：缺表/缺列直接报错，避免“建了一半也算成功”
-- ------------------------------------------------------------
DO $$
DECLARE
  missing text;
BEGIN
  SELECT string_agg(expected.t || '.' || expected.c, ', ' ORDER BY expected.t, expected.c)
    INTO missing
  FROM (VALUES
    ('executor_device', 'id'),
    ('executor_device', 'team_id'),
    ('executor_device', 'device_fingerprint'),
    ('executor_device', 'token_hash'),
    ('executor_run', 'id'),
    ('executor_run', 'scenario_key'),
    ('executor_run', 'scenario_snapshot'),
    ('executor_run', 'conversation_key'),
    ('executor_run', 'status'),
    ('executor_step', 'run_id'),
    ('executor_step', 'seq'),
    ('executor_step', 'acceptance'),
    ('executor_step', 'evidence_required'),
    ('executor_evidence', 'run_id'),
    ('executor_evidence', 'phase'),
    ('executor_evidence', 'sha256'),
    ('executor_approval', 'run_id'),
    ('executor_approval', 'status'),
    ('executor_approval', 'draft_text'),
    ('executor_message', 'content_hash'),
    ('executor_message', 'direction'),
    ('executor_event', 'run_id'),
    ('executor_event', 'device_seq'),
    ('executor_event', 'event_type')
  ) AS expected(t, c)
  WHERE NOT EXISTS (
    SELECT 1
    FROM information_schema.columns ic
    WHERE ic.table_schema = current_schema()
      AND ic.table_name = expected.t
      AND ic.column_name = expected.c
  );

  IF missing IS NOT NULL THEN
    RAISE EXCEPTION 'executor DDL 结构校验失败，缺列：%', missing;
  END IF;

  RAISE NOTICE 'executor DDL 结构校验通过：7 张表关键列齐全';
END $$;


-- ============================================================
-- 完成。
-- 建议下一步：
--   1) 在应用里调用 GET /api/health/schema 或直接查 information_schema，确认 7 张表存在；
--   2) 让应用运行期角色对 7 张表有 SELECT/INSERT/UPDATE/DELETE（第 9 段已尝试）；
--   3) 如运行期仍报 42501，说明角色名不在 <前缀>_<schema> 规则内，按实际角色补 GRANT；
--   4) 不要在本文件里手写 RLS 简化版；需要时走项目内迁移执行器的策略生成器。
-- ============================================================
