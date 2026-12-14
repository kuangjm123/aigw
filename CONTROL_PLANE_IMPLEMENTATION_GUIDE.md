# AI Gateway 控制面（aigw-control-plane）实现文档

> **状态**：可执行架构与实现指南（面向控制面研发、前端研发、运维及后续开发 Agent）  
> **日期**：2026-12-12  
> **上游数据面基线**：[`go-voy`](go-voy)（M0–M6 已完成，无状态 AI 网关数据面）  
> **对齐契约**：  
> - [`go-voy/docs/CONTROL_PLANE_INTERACTION.md`](go-voy/docs/CONTROL_PLANE_INTERACTION.md)  
> - [`go-voy/docs/AIGW_M0_DECISIONS.md`](go-voy/docs/AIGW_M0_DECISIONS.md)  
> - [`go-voy/api/aigw/v1/config.proto`](go-voy/api/aigw/v1/config.proto)  
> - [`go-voy/api/aigw/v1/report.proto`](go-voy/api/aigw/v1/report.proto)  
> - [`go-voy/api/aigw/v1/validate.go`](go-voy/api/aigw/v1/validate.go)

---

## 1. 总体定位与架构设计

### 1.1 核心定位与已冻结架构决策

`aigw-control-plane` 是与 [`go-voy`](go-voy) 数据面平行演进的**独立控制面仓库**，采用 **Go + PostgreSQL + `go-control-plane`** 技术栈，以**模块化单体**形态构建，并支持按组件开关拆分为独立工作负载水平扩缩容。

| 维度 | 冻结决策 |
|---|---|
| **代码仓库** | 独立仓库 `aigw-control-plane`（与 `go-voy` 平行），共享 `api/aigw/v1` Proto 与校验逻辑 |
| **部署形态** | 模块化单体进程，通过 `--components=api,ads,ingest,reconciler,crd` 按需组合启用 |
| **权威存储** | PostgreSQL 单一权威源：承载配置模型、加密密钥库、多团队 RBAC、审计日志与账务/用量账本 |
| **下发协议** | Envoy v3 SotW ADS（端口 `18010`，gRPC/mTLS），下发 CDS / EDS / RDS / SDS 及 6 类 `govoy.aigw.v1` 资源 |
| **上行接入** | `UsageIngest/Report`（端口 `18011`）与 `BillingIngest/Publish`（端口 `18012`），独立 gRPC 通道与故障域 |
| **密钥托管** | 厂商 API Key、VirtualKey HMAC Key、上下游 TLS 证书均以 **单主密钥 AES-256-GCM 加密**存于 PostgreSQL，经 **xDS SDS** 按最小权限内存解密下发 |
| **配置入口** | REST/OpenAPI 管理接口 + Web 控制台 + 声明式 YAML/GitOps（`aigwctl`）+ Kubernetes CRD Controller（可插拔） |
| **管理权限** | 多团队 RBAC（平台超管 + 团队 Owner/Admin/Member/Viewer），首版支持 JWT + API Token，预留 OIDC/SSO 接口 |

### 1.2 系统全景架构图

```mermaid
flowchart TB
    subgraph Entry["配置与管理入口"]
        WEB["Web 控制台<br/>React + TypeScript"]
        CLI["aigwctl CLI / GitOps CI<br/>YAML Plan & Apply"]
        K8S["Kubernetes API Server<br/>CRD (aigw.govoy.io/v1alpha1)"]
    end

    subgraph CP["aigw-control-plane（模块化单体，支持按 --components 拆分部署）"]
        direction TB
        subgraph APIMod["api 模块 (:18080)"]
            AUTH["AuthN (JWT / API Token / OIDC 扩展)<br/>+ 多团队 RBAC + 审计中间件"]
            REST["REST / OpenAPI 管理接口<br/>+ GitOps Plan/Apply/Export"]
            SVC["Domain Services<br/>团队/Key/上游/策略/定价/账务"]
        end

        subgraph CRDMod["crd 模块（可选）"]
            CTRL["controller-runtime Reconciler<br/>CRD & K8s Secret 桥接"]
        end

        subgraph CoreMod["核心引擎"]
            VAL["Pre-flight Validator<br/>语法 + 引用图 + 防环 + SSRF"]
            KMS["Crypto Engine<br/>AES-256-GCM 单主密钥加解密"]
            COMP["Snapshot Compiler<br/>按 NodeGrant 最小权限裁剪"]
            NOTIFY["HA Config Broadcaster<br/>PG LISTEN/NOTIFY + 兜底轮询"]
        end

        subgraph ADSMod["ads 模块 (:18010)"]
            CACHE["NodeSnapshotCache<br/>标准 Envoy + 6类全量 SotW"]
            ADSSRV["Envoy v3 ADS gRPC Server<br/>mTLS + NACK 熔断 + 状态观测"]
        end

        subgraph IngMod["ingest & reconciler 模块 (:18011 / :18012)"]
            UING["UsageIngest Server (:18011)"]
            BING["BillingIngest Server (:18012)"]
            SWEEP["Sweeper & Reconciler<br/>PG Advisory Lock 单活"]
        end

        AUTH --> REST --> SVC
        CTRL --> SVC
        SVC --> VAL
        SVC --> KMS
        SVC --> NOTIFY
        NOTIFY --> COMP
        COMP --> KMS
        COMP --> CACHE --> ADSSRV
    end

    PG[("PostgreSQL<br/>配置库 / 密文库 / 账本库 / 审计库")]

    subgraph DP["go-voy 数据面集群（无状态、零 DB 直连）"]
        N1["govoy-node-01<br/>mTLS Client Cert"]
        N2["govoy-node-02<br/>mTLS Client Cert"]
        REDIS[("Redis<br/>QPM/TPM/Concurrency/Quota 热状态")]
        N1 <--> REDIS
        N2 <--> REDIS
    end

    WEB --> AUTH
    CLI --> AUTH
    K8S <--> CTRL

    SVC <--> PG
    COMP <--> PG
    UING --> PG
    BING --> PG
    SWEEP <--> PG

    ADSSRV <-- "18010 gRPC/mTLS<br/>SotW ADS (CDS/EDS/RDS/SDS + 6 AI)" --> N1
    ADSSRV <-- "18010 gRPC/mTLS" --> N2
    N1 -- "18011 UsageBatch" --> UING
    N1 -- "18012 BillingBatch (Outbox)" --> BING
    N2 -- "18011 / 18012" --> UING
```

### 1.3 不可违背的六条架构铁律

1. **数据面零数据库直连**：`go-voy` 永远不连接 PostgreSQL；配置、密钥与账本全部通过 gRPC 契约与控制面交互。
2. **严守已冻结 Proto 契约**：所有下发资源严格符合 [`config.proto`](go-voy/api/aigw/v1/config.proto) 与 [`validate.go`](go-voy/api/aigw/v1/validate.go)，所有上行数据严格符合 [`report.proto`](go-voy/api/aigw/v1/report.proto)；记账全程使用 `int64` micros（`1e-6` 币种单位），严禁 `float64`。
3. **密钥最小暴露面**：PostgreSQL 中不存任何明文密钥或明文 VirtualKey；管理 API 永不回显 Secret 明文；VirtualKey 明文仅在创建/轮换瞬间返回一次；SDS 仅使用 `InlineBytes`，严禁 `Filename`。
4. **mTLS 强节点隔离**：ADS、UsageIngest、BillingIngest 生产环境强制 mTLS，从证书 SAN/CN 解析节点身份并绑定 `NodeGrant`，禁止数据面自报 `node_id` 或 `team_id` 越权拉取密钥或伪造账单。
5. **配置先校验后落库，NACK 严禁死循环**：任意配置写操作必须通过单资源语法 + 跨资源引用完整性 + Fallback 环检测 + SSRF 域名/IP 防护校验后才允许提交；对数据面 NACK 的版本立刻停止重复推送并触发告警。
6. **PostgreSQL 建连 Fail-Fast**：生产配置 `storage.postgres.require: true` 或配置了 DSN 环境变量时，建连或迁移失败必须非零退出，绝不静默降级为内存模式。

---

## 2. 仓库结构与依赖分层

### 2.1 推荐仓库目录结构（`aigw-control-plane`）

```text
aigw-control-plane/
├── cmd/
│   ├── aigw-control-plane/         # 主进程入口（--components, -c, -healthcheck, migrate, rotate-master-key）
│   └── aigwctl/                    # 运维与 GitOps CLI 工具
├── api/
│   ├── proto/                      # 从 go-voy 同步或通过 Go Module 引用的 govoy.aigw.v1 proto & validate
│   ├── openapi/
│   │   └── openapi.yaml            # OpenAPI 3.1 权威契约（前后端与 CLI 共用）
│   └── crd/
│       └── v1alpha1/               # Kubernetes CRD Go 类型与 kubebuilder 生成清单
├── internal/
│   ├── app/                        # 进程生命周期、组件开关装配、优雅停机编排
│   ├── config/                     # 控制面启动配置 YAML 加载与默认值校验
│   ├── crypto/                     # 单主密钥 AES-256-GCM 加解密、随机 Nonce、HMAC 计算
│   ├── auth/                       # JWT 签发/校验、API Token、OIDC Provider 接口、RBAC 鉴权引擎
│   ├── domain/                     # 核心领域模型（Team, Member, VK, Cluster, Pool, Fallback, Policy, Route, Secret, NodeGrant）
│   ├── validator/                  # Pre-flight 校验器（复用 aigwv1.Validate* + 引用图 + 防环 + SSRF）
│   ├── store/
│   │   └── postgres/
│   │       ├── migrations/         # 版本化 SQL 迁移文件（golang-migrate / goose）
│   │       ├── config_repo.go      # 配置资源与 config_revisions 事务仓储
│   │       ├── secret_repo.go      # 密钥与密文版本仓储
│   │       ├── auth_repo.go        # 用户、API Token、审计日志仓储
│   │       ├── ledger_repo.go      # 承接并增强 go-voy/pkg/controlplane/ledger/postgres.go
│   │       └── notify.go           # PG LISTEN/NOTIFY 变更广播 + Advisory Lock 选主
│   ├── compiler/                   # DB 领域模型 -> Envoy v3 + govoy.aigw.v1 Proto 编译、按 NodeGrant 裁剪、内容哈希
│   ├── xds/
│   │   ├── cache.go                # 面向 go-voy 的 NodeSnapshotCache（标准资源 + 6 类全量 SotW + __none__ 哨兵）
│   │   ├── server.go               # ADS gRPC Server、mTLS 节点鉴权拦截器、Callbacks（ACK/NACK 熔断与观测）
│   │   └── metrics.go              # xDS 推送、连接数、NACK、编译耗时指标
│   ├── ingest/                     # UsageIngest (:18011) & BillingIngest (:18012) gRPC 服务（复用 NodeAuthorizer）
│   ├── reconcile/                  # Reservation 过期清扫、UNKNOWN 迟到 Usage 对账、小时用量聚合、证书到期巡检
│   ├── adminapi/                   # HTTP/REST Router、OpenAPI 校验、Handler、DTO、乐观锁、审计记录
│   ├── gitops/                     # 声明式 YAML 解析、Plan (Diff)、原子 Apply、脱敏 Export
│   └── crd/                        # 可选 controller-runtime Manager 与各资源 Reconciler
├── web/                            # Web 控制台前端（React + TypeScript + Vite）
├── deploy/
│   ├── Dockerfile
│   ├── docker-compose.yml          # 与 go-voy 联调的一键全栈 Compose
│   └── helm/                       # Kubernetes Helm Chart（含 CRD、RBAC、mTLS cert-manager 配置）
├── configs/
│   └── control-plane.yaml          # 参考配置文件
├── go.mod
└── buf.yaml
```

### 2.2 与 `go-voy` 共享 `api/aigw/v1` 契约的推荐方式

为了避免双仓库 Proto 漂移，推荐采用以下策略之一（优先方案 A）：
- **方案 A（推荐，独立 Proto Go Module / Buf Schema Registry）**：将 `go-voy/api` 拆出独立 `go.mod`（或发布至私有 Git tag / BSR），`go-voy` 与 `aigw-control-plane` 同时依赖同一版本的 `api/aigw/v1`（包含 `.pb.go`、`validate.go` 及 `testdata/golden/*.hex` 兼容性黄金测试）。
- **方案 B（过渡期同步校验）**：在 CI 中通过 `buf breaking` 检查并比对 `config.proto` / `report.proto` SHA-256，防止单边修改破坏线协议。

### 2.3 包依赖方向约束

```text
api/aigw/v1 (Proto + Validate)
        ↓
internal/domain, internal/crypto
        ↓
internal/validator, internal/store/postgres
        ↓
internal/compiler, internal/auth
        ↓
internal/xds, internal/ingest, internal/reconcile, internal/adminapi, internal/gitops, internal/crd
        ↓
internal/app -> cmd/aigw-control-plane
```

- `internal/xds` 不直接操作 SQL，只消费 `internal/compiler` 产出的不可变节点快照；
- `internal/adminapi`、`internal/gitops`、`internal/crd` 共享同一套 Domain Service 与 `internal/validator`，确保无论通过 UI、YAML 还是 CRD 写入，都经过完全一致的校验、加密、审计与 `config_revisions` 发布流程。

---

## 3. PostgreSQL 权威数据模型（Schema 设计）

所有表位于同一 PostgreSQL 数据库中（通过逻辑前缀与索引隔离），使用版本化 SQL 迁移管理（如 `goose` / `golang-migrate`）。金额一律 `BIGINT`（`int64` micros），时间一律 `TIMESTAMPTZ`（UTC）。

### 3.1 管理认证与多团队 RBAC 域

```sql
-- 控制面登录用户（本地账号或 OIDC 外部映射）
CREATE TABLE cp_users (
    user_id        TEXT        PRIMARY KEY,           -- 如 usr_01j...
    username       TEXT        NOT NULL UNIQUE,
    email          TEXT        NOT NULL UNIQUE,
    password_hash  TEXT,                              -- argon2id；OIDC 用户可为空
    oidc_subject   TEXT        UNIQUE,                -- 预留 OIDC sub 映射
    is_platform_admin BOOLEAN  NOT NULL DEFAULT FALSE,
    status         TEXT        NOT NULL CHECK (status IN ('ACTIVE', 'DISABLED')),
    created_at     TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    updated_at     TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

-- CLI / 自动化 API Token（只存 SHA-256 哈希，不存明文）
CREATE TABLE cp_api_tokens (
    token_id       TEXT        PRIMARY KEY,           -- 如 cpk_01j...
    user_id        TEXT        NOT NULL REFERENCES cp_users(user_id) ON DELETE CASCADE,
    name           TEXT        NOT NULL,
    token_hash     BYTEA       NOT NULL UNIQUE,       -- SHA-256(raw_token)
    scopes         TEXT[]      NOT NULL DEFAULT '{}', -- 可选细粒度 scope 限制
    expires_at     TIMESTAMPTZ,
    last_used_at   TIMESTAMPTZ,
    revoked_at     TIMESTAMPTZ,
    created_at     TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

-- 团队（Team）
CREATE TABLE teams (
    team_id        TEXT        PRIMARY KEY,           -- 匹配 ^[a-zA-Z0-9_][a-zA-Z0-9_.-]{0,63}$
    display_name   TEXT        NOT NULL,
    status         TEXT        NOT NULL CHECK (status IN ('ACTIVE', 'DISABLED')),
    default_rate_limit_policy TEXT,
    default_quota_policy      TEXT,
    source         TEXT        NOT NULL DEFAULT 'UI_API' CHECK (source IN ('UI_API', 'GITOPS_YAML', 'K8S_CRD')),
    source_ref     TEXT        NOT NULL DEFAULT '',
    version        BIGINT      NOT NULL DEFAULT 1,    -- 乐观锁
    created_at     TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    updated_at     TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

-- 团队成员（映射到 xDS TeamMemberConfig: name = "tm/<team_id>/<member_id>"）
CREATE TABLE team_members (
    team_id        TEXT        NOT NULL REFERENCES teams(team_id) ON DELETE CASCADE,
    member_id      TEXT        NOT NULL,              -- 稳定成员 ID，匹配 resSegPattern
    user_id        TEXT        REFERENCES cp_users(user_id) ON DELETE SET NULL, -- 可选关联控制面登录用户
    role           TEXT        NOT NULL CHECK (role IN ('ROLE_OWNER', 'ROLE_ADMIN', 'ROLE_MEMBER', 'ROLE_VIEWER')),
    status         TEXT        NOT NULL CHECK (status IN ('STATUS_ACTIVE', 'STATUS_DISABLED')),
    source         TEXT        NOT NULL DEFAULT 'UI_API',
    source_ref     TEXT        NOT NULL DEFAULT '',
    version        BIGINT      NOT NULL DEFAULT 1,
    created_at     TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    updated_at     TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    PRIMARY KEY (team_id, member_id)
);

-- 管理操作不可变审计日志（严禁记录任何明文密钥）
CREATE TABLE audit_logs (
    audit_id       BIGSERIAL   PRIMARY KEY,
    occurred_at    TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    actor_user_id  TEXT        NOT NULL,
    actor_type     TEXT        NOT NULL CHECK (actor_type IN ('USER', 'API_TOKEN', 'CRD_CONTROLLER', 'SYSTEM')),
    team_id        TEXT        NOT NULL DEFAULT '',
    action         TEXT        NOT NULL,              -- 如 virtual_key.create, secret.rotate, billing.adjust
    resource_type  TEXT        NOT NULL,
    resource_id    TEXT        NOT NULL,
    source_ip      TEXT        NOT NULL DEFAULT '',
    diff_redacted  JSONB       NOT NULL DEFAULT '{}'::jsonb,
    result         TEXT        NOT NULL CHECK (result IN ('SUCCESS', 'DENIED', 'FAILED'))
);
CREATE INDEX idx_audit_logs_time ON audit_logs (occurred_at DESC);
CREATE INDEX idx_audit_logs_team ON audit_logs (team_id, occurred_at DESC);
```

### 3.2 密钥托管域（PostgreSQL AES-256-GCM 加密存储）

```sql
-- 逻辑密钥元信息（映射到 xDS SDS Secret.name）
CREATE TABLE secrets (
    name           TEXT        PRIMARY KEY,           -- 如 sds/openai-prod-key1, sds/vk-hmac-v1, sds/ingress-cert
    kind           TEXT        NOT NULL CHECK (kind IN ('GENERIC', 'TLS_CERTIFICATE', 'VALIDATION_CONTEXT')),
    purpose        TEXT        NOT NULL CHECK (purpose IN ('PROVIDER_CREDENTIAL', 'VK_HMAC', 'LISTENER_TLS', 'UPSTREAM_TLS', 'CLIENT_CA')),
    owner_team_id  TEXT        REFERENCES teams(team_id) ON DELETE RESTRICT, -- NULL 表示平台全局密钥
    description    TEXT        NOT NULL DEFAULT '',
    active_version INTEGER     NOT NULL DEFAULT 1,
    source         TEXT        NOT NULL DEFAULT 'UI_API',
    source_ref     TEXT        NOT NULL DEFAULT '',
    created_at     TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    updated_at     TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

-- 密钥密文版本表（单主密钥 AES-256-GCM 直接加密）
CREATE TABLE secret_versions (
    secret_name     TEXT        NOT NULL REFERENCES secrets(name) ON DELETE CASCADE,
    version         INTEGER     NOT NULL CHECK (version >= 1),
    key_id          TEXT        NOT NULL DEFAULT 'v1', -- 主密钥版本标识，预留平滑轮换扩展点
    nonce           BYTEA       NOT NULL,              -- 12 bytes 密码学随机 GCM nonce
    ciphertext      BYTEA       NOT NULL,              -- AES-256-GCM 加密载荷 + 16 bytes tag
    payload_sha256  TEXT        NOT NULL,              -- 仅用于检测变更与摘要展示，不泄露明文
    cert_not_before TIMESTAMPTZ,                       -- TLS_CERTIFICATE / VALIDATION_CONTEXT 证书有效期
    cert_not_after  TIMESTAMPTZ,                       -- 用于证书到期告警
    cert_subject    TEXT        NOT NULL DEFAULT '',
    status          TEXT        NOT NULL CHECK (status IN ('ACTIVE', 'DRAINING', 'REVOKED')),
    created_by      TEXT        NOT NULL,
    created_at      TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    PRIMARY KEY (secret_name, version)
);
CREATE INDEX idx_secret_versions_expiry ON secret_versions (cert_not_after) WHERE cert_not_after IS NOT NULL AND status = 'ACTIVE';
```

### 3.3 AI 网关配置域（xDS 源数据）

```sql
-- 1. 上游集群（映射到 CDS Cluster + ProviderClusterConfig）
CREATE TABLE clusters (
    name                  TEXT        PRIMARY KEY,    -- CDS Cluster.name
    discovery_type        TEXT        NOT NULL CHECK (discovery_type IN ('STATIC', 'STRICT_DNS', 'EDS')),
    eds_service_name      TEXT        NOT NULL DEFAULT '',
    lb_policy             TEXT        NOT NULL CHECK (lb_policy IN ('ROUND_ROBIN', 'LEAST_REQUEST', 'RANDOM')),
    connect_timeout_ms    INTEGER     NOT NULL DEFAULT 3000 CHECK (connect_timeout_ms > 0),
    max_connections       INTEGER     NOT NULL DEFAULT 1024 CHECK (max_connections > 0),
    max_requests_per_conn INTEGER     NOT NULL DEFAULT 0 CHECK (max_requests_per_conn >= 0),
    -- 上游 TLS（对应 TransportSocket UpstreamTlsContext）
    tls_enabled           BOOLEAN     NOT NULL DEFAULT TRUE,
    tls_sni               TEXT        NOT NULL DEFAULT '',
    tls_client_cert_secret TEXT       REFERENCES secrets(name) ON DELETE RESTRICT,
    tls_validation_secret  TEXT       REFERENCES secrets(name) ON DELETE RESTRICT,
    -- AI 扩展元数据（filter_metadata["go_voy.aigw"]）
    ai_provider           TEXT,                       -- 如 openai, anthropic, azure_openai, self-hosted-vllm
    ai_base_url           TEXT,                       -- 仅 https://host[:port]，强制过 SSRF 校验
    ai_api_style          TEXT        CHECK (ai_api_style IS NULL OR ai_api_style IN (
                              'API_STYLE_OPENAI_CHAT_COMPLETIONS',
                              'API_STYLE_OPENAI_RESPONSES',
                              'API_STYLE_ANTHROPIC_MESSAGES'
                          )),
    ai_supports_streaming BOOLEAN     NOT NULL DEFAULT TRUE,
    health_checks_json    JSONB       NOT NULL DEFAULT '[]'::jsonb,
    source                TEXT        NOT NULL DEFAULT 'UI_API',
    source_ref            TEXT        NOT NULL DEFAULT '',
    version               BIGINT      NOT NULL DEFAULT 1,
    created_at            TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    updated_at            TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

-- 2. 集群端点（STATIC/STRICT_DNS 内嵌进 CDS load_assignment；EDS 编译为 ClusterLoadAssignment）
CREATE TABLE cluster_endpoints (
    endpoint_id    BIGSERIAL   PRIMARY KEY,
    cluster_name   TEXT        NOT NULL REFERENCES clusters(name) ON DELETE CASCADE,
    locality_region   TEXT     NOT NULL DEFAULT '',
    locality_zone     TEXT     NOT NULL DEFAULT '',
    locality_sub_zone TEXT     NOT NULL DEFAULT '',
    address        TEXT        NOT NULL,              -- 域名或 IP
    port           INTEGER     NOT NULL CHECK (port BETWEEN 1 AND 65535),
    weight         INTEGER     NOT NULL DEFAULT 1 CHECK (weight >= 1),
    enabled        BOOLEAN     NOT NULL DEFAULT TRUE,
    metadata_json  JSONB       NOT NULL DEFAULT '{}'::jsonb,
    updated_at     TIMESTAMPTZ NOT NULL DEFAULT NOW()
);
CREATE INDEX idx_cluster_endpoints_cluster ON cluster_endpoints (cluster_name);

-- 3. ProviderPool（name 必须以 "pool/" 开头）
CREATE TABLE provider_pools (
    name           TEXT        PRIMARY KEY CHECK (name LIKE 'pool/%'),
    selection      TEXT        NOT NULL CHECK (selection IN ('TARGET_SELECTION_WEIGHTED_ROUND_ROBIN', 'TARGET_SELECTION_WEIGHTED_RANDOM')),
    targets_json   JSONB       NOT NULL,              -- []ProviderTarget（含 name, cluster, credential_secret, weight, models, enabled）
    cooldown_json  JSONB,                             -- 可选 Cooldown（duration_ms, status_codes, scope）
    source         TEXT        NOT NULL DEFAULT 'UI_API',
    source_ref     TEXT        NOT NULL DEFAULT '',
    version        BIGINT      NOT NULL DEFAULT 1,
    created_at     TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    updated_at     TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

-- 4. FallbackPolicy（name 必须以 "fallback/" 开头）
CREATE TABLE fallback_policies (
    name                       TEXT    PRIMARY KEY CHECK (name LIKE 'fallback/%'),
    triggers                   TEXT[]  NOT NULL,      -- 非空 FallbackTrigger 枚举名
    target_refs                TEXT[]  NOT NULL DEFAULT '{}', -- "pool/<p>" 或 "pool/<p>/target/<t>"
    max_attempts               INTEGER NOT NULL CHECK (max_attempts >= 1),
    total_timeout_ms           INTEGER,
    per_try_timeout_ms         INTEGER,
    respect_retry_after        BOOLEAN NOT NULL DEFAULT FALSE,
    max_retry_after_ms         INTEGER,
    allow_retry_non_idempotent BOOLEAN NOT NULL DEFAULT FALSE,
    retriable_status_codes     INTEGER[] NOT NULL DEFAULT '{}',
    source                     TEXT    NOT NULL DEFAULT 'UI_API',
    source_ref                 TEXT    NOT NULL DEFAULT '',
    version                    BIGINT  NOT NULL DEFAULT 1,
    created_at                 TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    updated_at                 TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

-- 5. RateLimitPolicy（name 必须以 "ratelimit/" 开头）
CREATE TABLE rate_limit_policies (
    name                 TEXT    PRIMARY KEY CHECK (name LIKE 'ratelimit/%'),
    scope                TEXT    NOT NULL CHECK (scope IN ('SCOPE_KEY','SCOPE_MEMBER','SCOPE_TEAM','SCOPE_MODEL','SCOPE_PROVIDER')),
    qpm                  BIGINT  CHECK (qpm IS NULL OR qpm > 0),
    tpm                  BIGINT  CHECK (tpm IS NULL OR tpm > 0),
    concurrency          INTEGER CHECK (concurrency IS NULL OR concurrency > 0),
    failure_mode         TEXT    NOT NULL CHECK (failure_mode IN ('FAIL_OPEN', 'FAIL_CLOSED')),
    operation_timeout_ms INTEGER CHECK (operation_timeout_ms IS NULL OR operation_timeout_ms > 0),
    estimation           TEXT    NOT NULL DEFAULT 'ESTIMATION_CHARS_DIV_4',
    backend              TEXT    NOT NULL CHECK (backend IN ('BACKEND_REDIS', 'BACKEND_LOCAL')),
    source               TEXT    NOT NULL DEFAULT 'UI_API',
    source_ref           TEXT    NOT NULL DEFAULT '',
    version              BIGINT  NOT NULL DEFAULT 1,
    created_at           TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    updated_at           TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

-- 6. QuotaPolicy（name 必须以 "quota/" 开头）
CREATE TABLE quota_policies (
    name                 TEXT    PRIMARY KEY CHECK (name LIKE 'quota/%'),
    period               TEXT    NOT NULL CHECK (period IN ('PERIOD_DAILY', 'PERIOD_MONTHLY')),
    timezone             TEXT    NOT NULL DEFAULT 'UTC',
    unit                 TEXT    NOT NULL CHECK (unit IN ('UNIT_TOKENS', 'UNIT_MICROS')),
    currency             TEXT    NOT NULL DEFAULT '', -- UNIT_MICROS 时必须 3 位大写 ISO-4217
    hard_limit           BIGINT  NOT NULL CHECK (hard_limit > 0),
    soft_limit           BIGINT  CHECK (soft_limit IS NULL OR (soft_limit > 0 AND soft_limit <= hard_limit)),
    max_reservation      BIGINT  NOT NULL CHECK (max_reservation > 0 AND max_reservation <= hard_limit),
    failure_mode         TEXT    NOT NULL CHECK (failure_mode IN ('FAIL_OPEN', 'FAIL_CLOSED')),
    source               TEXT    NOT NULL DEFAULT 'UI_API',
    source_ref           TEXT    NOT NULL DEFAULT '',
    version              BIGINT  NOT NULL DEFAULT 1,
    created_at           TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    updated_at           TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

-- 7. RDS RouteConfiguration（如 "ai_routes"）
CREATE TABLE route_configs (
    name                 TEXT    PRIMARY KEY,         -- 对应 HCM rds.route_config_name
    virtual_hosts_json   JSONB   NOT NULL,            -- []VirtualHost，含 RouteMatch、RouteAction 与 AiRouteConfig
    source               TEXT    NOT NULL DEFAULT 'UI_API',
    source_ref           TEXT    NOT NULL DEFAULT '',
    version              BIGINT  NOT NULL DEFAULT 1,
    created_at           TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    updated_at           TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

-- 8. VirtualKey（映射到 xDS VirtualKeyConfig: name = "vk/<key_id>"；绝不存明文 secret）
CREATE TABLE virtual_keys (
    key_id               TEXT    PRIMARY KEY CHECK (key_id ~ '^vk_[a-z0-9_]{5,29}$'),
    display_name         TEXT    NOT NULL DEFAULT '',
    team_id              TEXT    NOT NULL,
    member_id            TEXT    NOT NULL,
    status               TEXT    NOT NULL CHECK (status IN ('STATUS_ACTIVE', 'STATUS_DISABLED')),
    verifier_algorithm   TEXT    NOT NULL DEFAULT 'ALGORITHM_HMAC_SHA256',
    verifier_version     INTEGER NOT NULL DEFAULT 1 CHECK (verifier_version >= 1),
    verifier_secret_name TEXT    NOT NULL REFERENCES secrets(name) ON DELETE RESTRICT,
    verifier_digest      BYTEA   NOT NULL CHECK (octet_length(verifier_digest) = 32),
    allowed_models       TEXT[]  NOT NULL DEFAULT '{}', -- 空数组 = fail-closed 拒绝全部
    allowed_routes       TEXT[]  NOT NULL DEFAULT '{}', -- 空数组 = fail-closed 拒绝全部
    rate_limit_policy    TEXT    REFERENCES rate_limit_policies(name) ON DELETE RESTRICT,
    quota_policy         TEXT    REFERENCES quota_policies(name) ON DELETE RESTRICT,
    expires_at           TIMESTAMPTZ,                   -- 控制面定时巡检过期自动置 STATUS_DISABLED
    version              BIGINT  NOT NULL DEFAULT 1,
    created_at           TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    updated_at           TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    FOREIGN KEY (team_id, member_id) REFERENCES team_members(team_id, member_id) ON DELETE RESTRICT
);
CREATE INDEX idx_virtual_keys_team ON virtual_keys (team_id, member_id);

-- 9. 数据面节点授权（NodeGrant：最小权限隔离核心表）
CREATE TABLE node_grants (
    grant_id             TEXT    PRIMARY KEY,
    peer_identity        TEXT    NOT NULL UNIQUE,     -- mTLS 证书 URI SAN / DNS SAN / CN
    allowed_node_ids     TEXT[]  NOT NULL DEFAULT '{}', -- 空 = 允许该 peer 下任意 node_id
    allowed_teams        TEXT[]  NOT NULL DEFAULT '{}', -- 空 = 允许全部团队；非空 = 仅下发指定团队 VK/TM
    allowed_clusters     TEXT[]  NOT NULL DEFAULT '{}', -- 空 = 允许全部集群；非空 = 仅下发指定集群与关联密钥
    route_config_names   TEXT[]  NOT NULL DEFAULT '{ai_routes}',
    listener_secrets     TEXT[]  NOT NULL DEFAULT '{}', -- 该节点下游 TLS 引用的 SDS 证书/CA 名
    description          TEXT    NOT NULL DEFAULT '',
    source               TEXT    NOT NULL DEFAULT 'UI_API',
    source_ref           TEXT    NOT NULL DEFAULT '',
    version              BIGINT  NOT NULL DEFAULT 1,
    created_at           TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    updated_at           TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

-- 10. 全局配置发布修订历史（驱动 ADS 版本号与回滚）
CREATE TABLE config_revisions (
    revision             BIGSERIAL   PRIMARY KEY,
    actor                TEXT        NOT NULL,
    source               TEXT        NOT NULL CHECK (source IN ('UI_API', 'GITOPS_YAML', 'K8S_CRD', 'ROLLBACK', 'SYSTEM')),
    summary              TEXT        NOT NULL,
    snapshot_bundle_json JSONB,                       -- 可选脱敏配置快照（不含明文 Secret），支持一键回滚
    created_at           TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

-- 11. 数据面节点实时同步观测表（供控制台展示与告警）
CREATE TABLE node_sync_status (
    node_id              TEXT        PRIMARY KEY,
    node_cluster         TEXT        NOT NULL DEFAULT '',
    peer_identity        TEXT        NOT NULL DEFAULT '',
    cp_instance_id       TEXT        NOT NULL,        -- 当前连接的控制面副本 ID
    connected            BOOLEAN     NOT NULL DEFAULT FALSE,
    type_states_json     JSONB       NOT NULL DEFAULT '{}'::jsonb, -- {type_url: {ack_version, nack_version, last_error, updated_at}}
    last_seen_at         TIMESTAMPTZ NOT NULL DEFAULT NOW()
);
```

### 3.4 账务、用量与定价域（承接并扩展 `go-voy` 现有 Schema）

完全兼容 [`go-voy/pkg/controlplane/ledger/schema.sql`](go-voy/pkg/controlplane/ledger/schema.sql) 的 5 张核心表（`pricing_rules`、`usage_reports`、`billing_events`、`billing_reservations`、`ledger_entries`），并补充以下生产级增强：

```sql
-- 在 usage_reports 上补充面向控制台的复合查询索引（生产大规模建议按 occurred_at 按月分区）
CREATE INDEX IF NOT EXISTS idx_usage_reports_team_time
    ON usage_reports (team_id, occurred_at DESC);
CREATE INDEX IF NOT EXISTS idx_usage_reports_vk_time
    ON usage_reports (virtual_key_id, occurred_at DESC);
CREATE INDEX IF NOT EXISTS idx_usage_reports_model_time
    ON usage_reports (upstream_model, occurred_at DESC);

-- 在 billing_reservations 上补充团队与状态索引（支撑异常预留对账工单页）
CREATE INDEX IF NOT EXISTS idx_billing_res_team_state
    ON billing_reservations (team_id, state, updated_at DESC);

-- 小时级用量与成本汇总表（由 Reconciler 定时增量聚合，支撑控制台大盘图表秒级查询）
CREATE TABLE IF NOT EXISTS usage_rollups_hourly (
    bucket_hour       TIMESTAMPTZ NOT NULL,
    team_id           TEXT        NOT NULL,
    virtual_key_id    TEXT        NOT NULL,
    provider          TEXT        NOT NULL,
    upstream_model    TEXT        NOT NULL,
    currency          TEXT        NOT NULL DEFAULT '',
    request_count     BIGINT      NOT NULL DEFAULT 0,
    error_count       BIGINT      NOT NULL DEFAULT 0,
    prompt_tokens     BIGINT      NOT NULL DEFAULT 0,
    completion_tokens BIGINT      NOT NULL DEFAULT 0,
    settled_micros    BIGINT      NOT NULL DEFAULT 0,
    PRIMARY KEY (bucket_hour, team_id, virtual_key_id, provider, upstream_model, currency)
);
```

---

## 4. 密钥托管与 xDS SDS 安全下发机制

用户已明确：**密钥存在 PostgreSQL 中，通过 xDS（SDS）机制从控制面下发到数据面**。本节定义从入库加密、生命周期管理到 SDS 下发的端到端安全实现。

### 4.1 单主密钥 AES-256-GCM 加密设计

控制面进程绝不以明文形式将密钥写入 PostgreSQL，而是使用**单一主密钥（Master Key）+ AES-256-GCM** 直接加密：

```text
主密钥 Master Key (32 bytes，来自环境变量或挂载只读文件，不落 PG)
   │
   └─ AES-256-GCM(MasterKey, random_12B_nonce, Plaintext, AAD="secret:"+secret_name+":"+version+":"+kind)
         └──> secret_versions.nonce + secret_versions.ciphertext
```

- **随机 Nonce 铁律**：每次加密必须使用 `crypto/rand` 生成全新的 12 字节 `nonce`，严禁复用。
- **AAD（附加认证数据）强绑定**：加密时把 `secret_name`、`version`、`kind` 纳入 GCM AAD，即使攻击者具备数据库写权限也无法把 A 密钥的密文篡改/挪用到 B 密钥记录上。
- **多版本平滑轮换**：`secret_versions.key_id` 记录加密时使用的主密钥 ID（默认 `v1`），控制面支持在配置中同时挂多把旧密钥用于解密；如需更换主密钥，运行 `aigw-control-plane rotate-master-key --to=v2` 即可在毫秒级完成全表重加密。

### 4.2 三类 Secret 的载荷格式与 SDS 映射

严格对齐 [`go-voy/pkg/xds/decode/sds.go`](go-voy/pkg/xds/decode/sds.go)：数据面**禁止 `DataSource_Filename`**，只接受 `InlineBytes` 或 `InlineString`。

| `secrets.kind` | PG 加密前载荷格式 | 编译后的 Envoy `tlsv3.Secret` | 使用场景 |
|---|---|---|---|
| `GENERIC` | 原始裸字节（`[]byte`），**不要包 JSON** | `Secret_GenericSecret{ Secret: InlineBytes(raw) }` | 厂商 API Key（`ProviderTarget.credential_secret`）、VirtualKey HMAC Key（`VirtualKeyVerifier.secret_name`） |
| `TLS_CERTIFICATE` | 内部序列化结构 `{cert_pem, key_pem}`（写库前通过 `tls.X509KeyPair` 强校验并提取 `NotBefore/NotAfter/Subject`） | `Secret_TlsCertificate{ CertificateChain: InlineBytes(certPEM), PrivateKey: InlineBytes(keyPEM) }` | 下游 Listener TLS 证书（如 `sds/ingress-cert`）、上游 mTLS 客户端证书 |
| `VALIDATION_CONTEXT` | PEM 编码 CA 证书链（写库前通过 `x509.CertPool.AppendCertsFromPEM` 强校验） | `Secret_ValidationContext{ TrustedCa: InlineBytes(caPEM) }` | 下游 mTLS 客户端 CA（如 `sds/client-ca`）、上游自定义 CA |

### 4.3 VirtualKey 签发、验证与零中断轮换流程

严格对齐 [`go-voy/pkg/aigw/auth.go`](go-voy/pkg/aigw/auth.go)：

1. **创建 VirtualKey**：
   - 控制面生成 `key_id`（格式 `vk_` + 16 位随机 `[a-z0-9_]`）与 32 字节高熵随机数 `secret`（Base64URL 无填充编码），拼装完整令牌 `rawToken = "<key_id>.<secret>"`。
   - 从 PostgreSQL 解密当前活跃的 HMAC Key（`secrets.purpose = 'VK_HMAC'`，如 `sds/vk-hmac-v1`）。
   - 计算 `digest = HMAC_SHA256(hmac_key, []byte(rawToken))`（严格 32 字节）。
   - 仅将 `key_id`、`verifier_secret_name`、`verifier_digest` 存入 `virtual_keys` 表；**不落库 `rawToken`**。
   - HTTP 响应中一次性返回 `token: "<key_id>.<secret>"` 给调用方，此后界面只显示 `key_id`。
2. **轮换单个 VirtualKey**：
   - 调用 `POST /api/v1/teams/{team_id}/virtual-keys/{key_id}/rotate` 生成新 `secret`、重算 `digest` 并递增 `verifier_version`，触发 ADS 推送；新请求立刻使用新密钥，在途请求继续用其开始时的快照。
   - 若需要双活过渡期（不中断业务），推荐引导用户在团队下**创建第二把 Key → 切换客户端 → 禁用并删除旧 Key**。
3. **轮换上游厂商 API Key 或下游 TLS 证书（SDS 热轮换）**：
   - 调用 `POST /api/v1/secrets/{name}/rotate` 写入 `secret_versions` 新版本并更新 `secrets.active_version`。
   - 控制面生成新的 SDS `DiscoveryResponse`（新 version）推送给订阅该 secret 的数据面节点。
   - `go-voy` 收到后原子替换 `SecretStore`，已有 SSE/HTTP2 长连接不断连，新请求/新 TLS 握手立即生效。

### 4.4 最小权限 Secret 裁剪规则

编译单个数据面节点的 Snapshot 时（与 [`go-voy/pkg/controlplane/authz.go`](go-voy/pkg/controlplane/authz.go) 一致）：
- **绝不全量下发数据库中的所有 Secret**。
- 仅收集该节点经过 `NodeGrant` 裁剪后实际保留资源所引用的 Secret 集合：
  1. `node_grants.listener_secrets` 中声明的下游证书/CA；
  2. 保留的 CDS Cluster 引用的 `tls_client_cert_secret` 与 `tls_validation_secret`；
  3. 保留的 `ProviderPool` targets 引用的 `credential_secret`；
  4. 保留的 `VirtualKeyConfig` 引用的 `verifier.secret_name`。
- 只有进入该白名单集合且被数据面 `SDS DiscoveryRequest.resource_names` 订阅的 Secret，才在内存中解密并组装进该节点的 SDS `DiscoveryResponse`。

---

## 5. xDS SotW ADS Server 与 Snapshot Compiler（端口 `18010`）

### 5.1 10 类下行资源与数据面契约矩阵

控制面必须完整支持 `go-voy` 数据面（[`pkg/xds/xds.go`](go-voy/pkg/xds/xds.go)、[`pkg/xds/coordinator/coordinator.go`](go-voy/pkg/xds/coordinator/coordinator.go)）订阅的全部 10 类 TypeURL：

| 逻辑类别 | TypeURL | 订阅模式 | 资源名字段 | 控制面构建要点 |
|---|---|---|---|---|
| **CDS** | `type.googleapis.com/envoy.config.cluster.v3.Cluster` | Wildcard (`[]`) | `Cluster.name` | `STATIC`/`STRICT_DNS` 内嵌 `load_assignment`；`EDS` 配 `eds_cluster_config`；AI 集群附 `metadata.filter_metadata["go_voy.aigw"]`（`structpb`） |
| **EDS** | `type.googleapis.com/envoy.config.endpoint.v3.ClusterLoadAssignment` | 动态按名 | **`cluster_name`** | 仅推请求订阅的 service name；支持 0 endpoints；兼容 `["__none__"]` 哨兵 |
| **RDS** | `type.googleapis.com/envoy.config.route.v3.RouteConfiguration` | 按名（如 `ai_routes`） | `RouteConfiguration.name` | AI 路由附 `typed_per_filter_config["go_voy.filters.http.aigw"] = anypb.New(&aigwv1.AiRouteConfig{...})` |
| **SDS** | `type.googleapis.com/envoy.extensions.transport_sockets.tls.v3.Secret` | 动态按名 | `Secret.name` | 仅推 `InlineBytes`；仅推节点最小权限白名单内且被订阅的 Secret；兼容 `["__none__"]` 哨兵 |
| **TeamMember** | `type.googleapis.com/govoy.aigw.v1.TeamMemberConfig` | Wildcard (`[]`) | `name` | `"tm/<team_id>/<member_id>"`，全量替换语义 |
| **VirtualKey** | `type.googleapis.com/govoy.aigw.v1.VirtualKeyConfig` | Wildcard (`[]`) | `name` | `"vk/<key_id>"`，仅下发 `verifier`（32B digest），全量替换语义 |
| **ProviderPool** | `type.googleapis.com/govoy.aigw.v1.ProviderPool` | Wildcard (`[]`) | `name` | `"pool/<name>"`，全量替换语义 |
| **FallbackPolicy** | `type.googleapis.com/govoy.aigw.v1.FallbackPolicy` | Wildcard (`[]`) | `name` | `"fallback/<name>"`，全量替换语义 |
| **RateLimitPolicy** | `type.googleapis.com/govoy.aigw.v1.RateLimitPolicy` | Wildcard (`[]`) | `name` | `"ratelimit/<name>"`，`failure_mode` 必填，全量替换语义 |
| **QuotaPolicy** | `type.googleapis.com/govoy.aigw.v1.QuotaPolicy` | Wildcard (`[]`) | `name` | `"quota/<name>"`，`UNIT_MICROS` 必填 ISO-4217 `currency`，全量替换语义 |

### 5.2 面向 `go-voy` 的关键 xDS 协议细节与避坑指南

> 以下 5 点直接对应 [`go-voy/pkg/xds/ads/client.go`](go-voy/pkg/xds/ads/client.go) 与 [`go-voy/pkg/istio/module.go`](go-voy/pkg/istio/module.go) 的真实行为，实现控制面 ADS 缓存时必须严格遵守。

#### 坑点 1：6 类自定义资源的权威全量 SotW 语义（自定义 `NodeSnapshotCache`）
`go-control-plane` 自带的 `LinearCache` 默认并不保证"每次对 wildcard 订阅返回权威全量集合（含空集合）"；而 `SnapshotCache` 内部按 Envoy 标准 `resource.Type` 枚举索引。  
**推荐实现**：基于 `go-control-plane/pkg/server/v3` 提供的标准 SotW 流管理，自行实现 `cache.ConfigWatcher` 接口（`internal/xds/cache.go` —— `NodeSnapshotCache`）：
- 每个节点（按规范化 `nodeID`）维护一份不可变 `NodeSnapshot`，内部为 `map[string]TypedResourceSet`（键为全部 10 类完整 TypeURL）；
- 每个 `TypedResourceSet` 包含：
  - `Version string`：形如 `"rev-<revision>-<sha256[:8]>"`，**按每个 TypeURL 的内容单独计算哈希**；内容未变时保持 `Version` 不变，绝不向数据面重复推送；
  - `Wildcard bool`：CDS 与 6 类 AI 自定义资源为 `true`，EDS/RDS/SDS 为 `false`；
  - `Resources map[string]*anypb.Any`（已预序列化好的 `Any`，避免每次推送重复 Marshal）。
- 当 `Wildcard == true` 时，只要请求的 `VersionInfo != set.Version`（或首次订阅），立即推送该 TypeURL 的**全部资源**（即使 `len == 0` 也下发 `Resources: []`，让数据面卸载被删除资源）。

#### 坑点 2：空订阅哨兵 `["__none__"]` 必须返回空响应（不能挂起或报错）
查看 [`go-voy/pkg/istio/module.go`](go-voy/pkg/istio/module.go#L95-L125)：当数据面刚启动尚未发现 EDS Cluster 或 Listener Secret 时，会在 `EDS` / `SDS` 的初始 `DiscoveryRequest` 中发送 `resource_names: ["__none__"]`。  
同时查看 [`go-voy/pkg/xds/ads/client.go`](go-voy/pkg/xds/ads/client.go#L306-L316)：如果 `EDS` 或 `SDS` 在 `required_types` 列表中，`Client.Ready()` 要求 `st.firstACK == true`。  
**控制面处理规则**：
- 当 `req.ResourceNames` 等于 `["__none__"]` 时，**严禁返回 gRPC Error，也不要无限挂起**；
- 若 `req.VersionInfo == ""`（尚未完成首次 ACK），应立即返回一条合法的空响应：`DiscoveryResponse{ TypeUrl: req.TypeUrl, VersionInfo: "empty-0", Nonce: newNonce(), Resources: nil }`；
- 之后直到数据面通过 `SetResourceNames` 发来真实资源名，才下发真实 EDS/SDS 资源。

#### 坑点 3：mTLS 节点身份校验与 Stream 隔离
在 ADS gRPC 服务中挂载流拦截器 + `serverv3.Callbacks`：
1. `OnStreamOpen(ctx, streamID, typeURL)`：从 `ctx` 提取 mTLS 客户端证书的 URI SAN / DNS SAN / CN（复用 `PeerIdentityFromContext` 逻辑）；在 `require_client_certificate: true` 时无有效证书直接返回 `codes.PermissionDenied` 拒绝建流。
2. `OnStreamRequest(streamID, req)`：首次收到 `req.Node.Id` 时，核查该 `peer_identity` 对应的 `NodeGrant.allowed_node_ids` 是否包含 `req.Node.Id`；不匹配直接断流并记审计日志。
3. 同一 `node_id` 仅保留有效流状态跟踪，连接断开（`OnStreamClosed`）时更新 `node_sync_status.connected = false`。

#### 坑点 4：Make-Before-Break 推送顺序
虽在单条 ADS 流上每个 TypeURL 有独立版本号，但当一次配置变更同时影响多个 TypeURL 时，`NodeSnapshotCache` 按如下确定性优先级唤醒 Watchers，最大化缩短数据面 Warming 窗口：
```text
1. SDS  (Secret)
2. CDS  (Cluster)
3. EDS  (ClusterLoadAssignment)
4. TeamMember / RateLimitPolicy / QuotaPolicy
5. ProviderPool
6. FallbackPolicy
7. VirtualKey
8. RDS  (RouteConfiguration)
```

#### 坑点 5：NACK 检测、记录与死循环熔断
当 `go-voy` 校验失败发回 NACK（`req.GetErrorDetail() != nil`）：
- `req.VersionInfo` 仍为上一个成功版本，`req.ResponseNonce` 指向被拒响应。
- 控制面在 `NodeSnapshotCache` 中为 `(streamID, typeURL)` 记录 `rejectedVersion = lastSentVersion`：
  1. 递增 Prometheus 指标 `cp_xds_nack_total{node_id, type_url}`；
  2. 异步更新 PostgreSQL `node_sync_status` 记录被拒版本与脱敏 `error_detail.message`（供 Web 控制台标红告警）；
  3. **熔断**：只要 `set.Version == rejectedVersion`，不再向该流重新推送该 TypeURL，直到管理员修复配置产出新的 `set.Version` 后自动恢复推送。

### 5.3 Pre-flight 静态与跨资源校验器（`internal/validator`）

所有写入入口（REST API / YAML GitOps / K8s CRD）在事务提交前必须通过 4 层校验：

1. **单资源 Proto 契约校验**：构造目标 `aigwv1.*` / Envoy Proto 并直接调用 `aigwv1.ValidateResource(...)` 与对应解码校验（与数据面完全同源，避免控制面放行但数据面 NACK）。
2. **跨资源引用完整性校验**（可在事务内读取待提交状态构建完整依赖图）：
   - `VirtualKey` → `TeamMember` 必须存在、`verifier_secret_name` 必须是 `GENERIC` 类型、`rate_limit_policy`/`quota_policy` 如非空则必须存在；
   - `ProviderPool` → 每个 target 的 `cluster` 必须存在、`credential_secret` 必须是 `GENERIC` 类型；
   - `FallbackPolicy` → 每个 `target_refs` 引用的 `pool/<p>`（及可选 `/target/<t>`）必须存在；`max_attempts` 不得超过平台全局上限（默认 5）；
   - `RouteConfiguration` → 每个 `AiRouteConfig` 的 `provider_pool`、`model_routes[].provider_pool`、`fallback_policy`、`rate_limit_policy`、`quota_policy` 必须存在；非 AI 路由的 `cluster` 必须存在；
   - `Cluster` → 引用的 `tls_client_cert_secret` 必须为 `TLS_CERTIFICATE`，`tls_validation_secret` 必须为 `VALIDATION_CONTEXT`；`STATIC`/`STRICT_DNS` 至少有 1 个启用 endpoint；
   - **删除保护（Referential Integrity）**：尝试删除仍被引用中的 Cluster / Secret / Pool / Fallback / Policy / TeamMember 时，拒绝删除并返回清晰引用清单（如 `"cannot delete pool/openai-main: referenced by route ai_routes/chat"`）。
3. **Fallback 防环与冗余检测**：校验 `FallbackPolicy.target_refs` 不含重复目标，且与主路由 `provider_pool` 组合后不会导致无效循环尝试。
4. **SSRF 安全防线**：复用 `BaseURLPolicy` 校验 `clusters.ai_base_url`（必须是 `https://` 纯 origin、命中 `allowed_provider_domains` 白名单、非私网/回环/元数据 IP）以及 `cluster_endpoints.address`（当 `block_private_ips: true` 时拦截 RFC1918/Loopback/Link-Local/Metadata 主机名，自建内网模型集群需在平台白名单显式放行）。

### 5.4 Envoy 扩展字段组装规范

- **CDS `ProviderClusterConfig`**：
  将 `clusters.ai_*` 组装为 `structpb.Struct` 挂载在 `Cluster.Metadata.FilterMetadata["go_voy.aigw"]`：
  ```go
  // 必须使用 protojson 兼容字段名（与 go-voy/pkg/xds/decode/envoy.go 一致）
  st, _ := structpb.NewStruct(map[string]any{
      "provider":           c.AIProvider,
      "base_url":           c.AIBaseURL,
      "api_style":          c.AIAPIStyle, // 如 "API_STYLE_ANTHROPIC_MESSAGES"
      "supports_streaming": c.AISupportsStreaming,
  })
  ```
- **RDS `AiRouteConfig`**：
  以 `anypb.New(&aigwv1.AiRouteConfig{...})` 挂载在 `Route.TypedPerFilterConfig["go_voy.filters.http.aigw"]`。

---

## 6. 多副本高可用与变更传播机制

控制面设计为可多副本无状态部署（依赖 PostgreSQL 实现协调，无需额外引入 ZooKeeper/etcd/MQ）：

### 6.1 配置变更广播（`PG LISTEN/NOTIFY` + 兜底对账）

```mermaid
sequenceDiagram
    participant Admin as 管理员 / GitOps / CRD
    participant CP1 as Control Plane 副本 1
    participant PG as PostgreSQL
    participant CP2 as Control Plane 副本 2
    participant DP as go-voy 数据面节点

    Admin->>CP1: PUT /api/v1/provider-pools/pool/openai
    CP1->>PG: BEGIN TX (校验 + 更新表 + INSERT config_revisions)
    CP1->>PG: SELECT pg_notify('aigw_config_changed', '42')
    CP1->>PG: COMMIT
    PG-->>CP1: NOTIFY 42
    PG-->>CP2: NOTIFY 42
    Note over CP1,CP2: Debounce 150ms 合并突发批量写入
    CP1->>PG: 加载最新权威配置与加密密文
    CP2->>PG: 加载最新权威配置与加密密文
    CP1->>CP1: Compiler 重编译在线节点 Snapshot (对比 per-TypeURL hash)
    CP2->>CP2: Compiler 重编译在线节点 Snapshot
    CP2-->>DP: ADS DiscoveryResponse (仅推送内容有变化的 TypeURL)
    DP-->>CP2: DiscoveryRequest (ACK)
```

- **Debouncing & Coalescing**：短时间内发生多次配置更新时，每个副本在收到 `NOTIFY` 后等待 `150ms`（可配）合并为一次编译，避免连续写入造成 ADS 推送风暴。
- **断线兜底轮询**：每个副本每 `15s` 检查 `SELECT MAX(revision) FROM config_revisions`，若大于本地 `lastCompiledRevision` 则自动触发重编译，彻底消除 `LISTEN` 连接闪断丢事件风险。
- **按需节点编译**：只对当前连接到本副本的活跃节点（`activeNodes`）以及首次新连入的节点编译快照，内存开销与实际在线节点数线性相关。

### 6.2 Sweeper / Reconciler 单活选主

多副本同时运行 `reconcile` 模块时，通过 PostgreSQL 会话级咨询锁（Advisory Lock）保证同一时刻只有一个 Leader 副本执行定时清理与聚合任务：
- 定时周期（默认 10s）执行 `SELECT pg_try_advisory_lock(hashtext('aigw_cp_reconciler'))`（在专用长连接上维持会话）；
- 持锁副本执行：
  1. `SweepExpired`：扫描逾期 `RESERVED` 预留写入 `BILLING_EXPIRE`（`delta=0`，不视为免费）；
  2. `ReconcileUnknown`：匹配迟到 `UsageReport`（`UPSTREAM` / `ESTIMATED`）自动结算 `UNKNOWN`/`EXPIRED` 预留；
  3. `DisableExpiredVirtualKeys`：扫描到达 `expires_at` 的 VirtualKey，置为 `STATUS_DISABLED` 并写 `config_revisions` 通知 ADS 下发；
  4. `RollupHourlyUsage`：将新落库的 `usage_reports` 增量聚合到 `usage_rollups_hourly`；
  5. `CheckCertExpiry`：更新即将到期 TLS 证书的 Prometheus Gauge 指标（如剩余 < 15 天触发告警）。

---

## 7. 上行通道（UsageIngest / BillingIngest）与账本对账

控制面直接承接并升级 [`go-voy/pkg/controlplane/ingest`](go-voy/pkg/controlplane/ingest/server.go) 与 [`go-voy/pkg/controlplane/ledger`](go-voy/pkg/controlplane/ledger/postgres.go) 的核心实现：

### 7.1 通道与安全隔离

- **端口 `18011` (`UsageIngest/Report`)**：高吞吐异步审计明细通道，批量事务写入 `usage_reports`（`ON CONFLICT (event_id) DO NOTHING`）。
- **端口 `18012` (`BillingIngest/Publish`)**：强持久账务状态机通道，串行锁定单 `reservation_id`（`SELECT ... FOR UPDATE`）写入 `billing_events` + 更新 `billing_reservations` + 追加不可变 `ledger_entries`。
- **防伪造授权**：两条通道共用 `NodeAuthorizer`，从 mTLS 证书解析 `NodeGrant`，逐条校验 `node_id` 与 `identity.team_id`：
  - 越权或缺少必填字段（`event_id` / `request_uuid` / `reservation_id`）→ 返回 `Ack.rejected{ retryable: false }`，数据面丢弃并计数；
  - 数据库超时或瞬时不可用 → 返回 `Ack.rejected{ retryable: true }`，数据面留在本地有界持久化 Outbox 退避重传。
- **幂等语义**：已存在的 `event_id` 不重复入账、不重复解冻，且必须计入 `Ack.accepted` 让数据面清理 Outbox。

### 7.2 权威定价计算增强（修复参考实现短板）

现有参考实现 [`postgres.go`](go-voy/pkg/controlplane/ledger/postgres.go#L271-L289) 在 `resolveActualPG` 中仅按 `(pricing_version, provider) LIMIT 1` 查价，生产环境需升级为**精准模型级定价**：

1. **匹配优先级**：
   - 先查精确规则：`(pricing_version, provider, upstream_model)`（`upstream_model` 从关联的 `usage_reports` 或 `BillingEvent` / `AttemptReport` 获取）；
   - 未命中则查兜底通配规则：`(pricing_version, provider, '*')`；
   - 仍未命中则回退使用 `ev.ActualAmountMicros`（如有）并递增 `cp_billing_pricing_miss_total` 告警指标。
2. **多 Attempt 计费汇总**：
   - 遍历 `ev.Attempts`，对每个 `billable == true` 且带 token 的 attempt 分别按其 `provider` 计算费用并求和（如果只有总汇总 token，则按最后成功计费 attempt 的 provider + model 计算）。
3. **纯整数运算**：
   $$\text{cost\_micros} = \left\lfloor \frac{\text{prompt\_tokens} \times \text{input\_micros\_per\_1k} + 500}{1000} \right\rfloor + \left\lfloor \frac{\text{completion\_tokens} \times \text{output\_micros\_per\_1k} + 500}{1000} \right\rfloor$$
   全程 `int64`（大 token 数使用 `math/big` 或溢出检查防 `int64` 溢出），严禁浮点数。

### 7.3 异常账务闭环与人工调账

- 针对 `UNKNOWN`（超时/断连/流式中断）或 `EXPIRED`（节点崩溃未发终态）的预留：
  - 控制面自动尝试通过 `request_uuid` 关联迟到的 `UsageReport` 执行自动结算；
  - 超过设定宽限期（如 24 小时）仍无可用 Usage 的记录进入控制台“待对账异常工单”；
  - 平台超管在核对上游厂商账单后，通过 `POST /api/v1/billing/reservations/{reservation_id}/adjust` 发起 `BILLING_ADJUST`（支持正数补扣或负数退还，必填 `reason`），在事务内追加 `MANUAL_ADJUST` 流水并强制写入 `audit_logs`。

---

## 8. 管理面认证、多团队 RBAC 与 REST/OpenAPI 设计

### 8.1 认证体系（JWT / API Token + OIDC 扩展）

- **本地登录（首版）**：`POST /api/v1/auth/login` 校验 `argon2id` 哈希，签发短期 JWT Access Token（15m，RS256/EdDSA）与 HttpOnly Refresh Token（7d）。
- **自动化 API Token**：支持 `Authorization: Bearer cpk_<id>.<secret>`，用于 `aigwctl` CLI、GitOps CI 流水线。
- **预留 OIDC/SSO 接口**：
  ```go
  type OIDCProvider interface {
      AuthCodeURL(state, nonce string) string
      ExchangeAndVerify(ctx context.Context, code string) (*ExternalIdentity, error)
  }
  // ExternalIdentity 包含 Subject, Email, Groups -> 按配置规则映射到 cp_users & team_members
  ```

### 8.2 多团队 RBAC 权限矩阵

| 功能模块 / 操作 | `PLATFORM_ADMIN` | `TEAM_OWNER` | `TEAM_ADMIN` | `TEAM_MEMBER` | `TEAM_VIEWER` |
|---|:---:|:---:|:---:|:---:|:---:|
| 全局基础设施（Clusters / EDS / ProviderPools / Fallbacks / Routes / Pricing / NodeGrants） | 读写 | 只读（可用模型/路由目录） | 只读 | 只读 | 只读 |
| 全局密钥与证书（厂商 API Key / HMAC Key / TLS 证书） | 创建/轮换/吊销 | 无权 | 无权 | 无权 | 无权 |
| 团队创建 / 禁用 / 删除 | 读写 | 本团队读 | 本团队读 | 本团队读 | 本团队读 |
| 团队成员管理（增删改角色/禁用） | 全部团队 | 本团队全部 | 本团队（除 Owner） | 无权 | 无权 |
| VirtualKey 管理（创建/轮换/禁用/配额策略绑定） | 全部团队 | 本团队全部 | 本团队全部 | 仅本人名下 | 仅只读 |
| 限流/配额策略（RateLimit / Quota） | 读写 | 只读（可绑定到本团队 Key） | 只读 | 只读 | 只读 |
| 用量明细与账单报表（Usage / Billing） | 全部团队 | 本团队 | 本团队 | 仅本人 | 本团队 |
| 异常预留人工调账（`BILLING_ADJUST`） | 读写 | 无权 | 无权 | 无权 | 无权 |
| YAML GitOps Import/Export & 发布回滚 & 节点运维 | 读写 | 仅本团队导出 | 无权 | 无权 | 无权 |
| 审计日志查询（`audit_logs`） | 全部 | 本团队 | 本团队 | 无权 | 本团队 |

### 8.3 核心 REST API 路由规划（`/api/v1`）

所有修改接口要求携带 `If-Match` 或 body `version`（乐观锁防并发覆盖），统一返回 RFC 7807 风格错误体 `{ "code", "message", "details", "request_id" }`。

| 域 | 关键端点 | 说明 |
|---|---|---|
| **Auth** | `POST /auth/login`, `POST /auth/refresh`, `POST /auth/logout`, `GET /auth/me`, `CRUD /auth/tokens` | 登录、会话刷新、个人 API Token 管理 |
| **Teams & Members** | `CRUD /teams`, `CRUD /teams/{team_id}/members` | 团队与成员管理（自动触发 `TeamMemberConfig` 下发） |
| **VirtualKeys** | `GET/POST /teams/{team_id}/virtual-keys`, `PATCH/DELETE .../virtual-keys/{key_id}`, `POST .../rotate` | 创建/轮换一次性返回 `<key_id>.<secret>`；改状态秒级下发 |
| **Secrets** | `GET /secrets`, `POST /secrets`, `POST /secrets/{name}/rotate`, `DELETE /secrets/{name}` | **永不提供明文读取 GET 接口**；仅返回元数据、版本、指纹与证书过期时间 |
| **Clusters & EDS** | `CRUD /clusters`, `PUT /clusters/{name}/endpoints` | 管理上游集群与端点（含 SSRF 预检） |
| **Pools & Fallbacks** | `CRUD /provider-pools`, `CRUD /fallback-policies` | 管理模型目标池、权重、冷却与跨厂商降级链 |
| **Policies** | `CRUD /rate-limit-policies`, `CRUD /quota-policies` | 管理 QPM/TPM/并发与日/月额度策略 |
| **Routes** | `CRUD /routes` | 管理 RDS `RouteConfiguration` 与 `AiRouteConfig` |
| **Pricing** | `GET/PUT /pricing-rules`, `GET /pricing-versions` | 维护多版本定价规则（`input_micros_per_1k` / `output_micros_per_1k`） |
| **Nodes & Ops** | `CRUD /node-grants`, `GET /nodes`, `GET /revisions`, `POST /revisions/{rev}/rollback` | 节点授权、在线节点 ACK/NACK 观测、版本历史与一键回滚 |
| **GitOps** | `POST /gitops/plan`, `POST /gitops/apply`, `GET /gitops/export` | 声明式 YAML Dry-Run Diff、原子应用、脱敏导出 |
| **Usage & Billing** | `GET /usage/reports`, `GET /usage/summary`, `GET /billing/reservations`, `GET /billing/ledger`, `POST /billing/reservations/{id}/adjust`, `GET /audit-logs` | 调用明细检索、聚合报表、账本对账与人工调账 |
| **System** | `GET /healthz`, `GET /readyz`, `GET /metrics` | 探针与 Prometheus 监控指标 |

---

## 9. 声明式 YAML / GitOps 与 `aigwctl` CLI

### 9.1 声明式 Manifest 格式规范

支持多文档 YAML（`---` 分隔），遵循 Kubernetes 风格信封，**严格禁止在 Git YAML 中存放明文 Secret 或 VirtualKey 密钥**（仅引用已托管的 `secretName`）：

```yaml
apiVersion: aigw.govoy.io/v1alpha1
kind: AiCluster
metadata:
  name: openai-prod
  labels:
    managed-by: gitops
spec:
  discoveryType: STRICT_DNS
  lbPolicy: ROUND_ROBIN
  connectTimeout: 3s
  maxConnections: 1024
  provider:
    name: openai
    baseUrl: https://api.openai.com
    apiStyle: API_STYLE_OPENAI_CHAT_COMPLETIONS
    supportsStreaming: true
  endpoints:
    - address: api.openai.com
      port: 443
---
apiVersion: aigw.govoy.io/v1alpha1
kind: AiProviderPool
metadata:
  name: pool/primary_openai
spec:
  selection: TARGET_SELECTION_WEIGHTED_ROUND_ROBIN
  targets:
    - name: key1
      cluster: openai-prod
      credentialSecret: sds/openai-prod-key1
      weight: 100
      enabled: true
  cooldown:
    duration: 30s
    statusCodes: [429]
    scope: COOLDOWN_PROVIDER_CREDENTIAL
```

### 9.2 Plan / Apply / Prune 与所有权隔离

- **Dry-Run (`POST /api/v1/gitops/plan`)**：在回滚事务内模拟解析与 `internal/validator` 全量校验，返回结构化 Diff（`ADD / MODIFY / DELETE / UNCHANGED`）及潜在引用冲突，不产生副作用。
- **原子提交 (`POST /api/v1/gitops/apply`)**：单事务内写入全部变更并生成 1 条 `config_revisions` 记录，提交后一次性触发 `pg_notify` 广播，避免数据面出现中间态抖动。
- **安全 Prune**：当指定 `--prune` 时，**仅清理 `source = 'GITOPS_YAML'` 且匹配同一 `source_ref`（如 repo/env）的资源**，绝不误删团队管理员在 Web 控制台自助创建的 `VirtualKey` 或 `TeamMember`。

### 9.3 `aigwctl` CLI 常用命令

```bash
# 1. 声明式 GitOps 配置发布
aigwctl diff  -f ./manifests/prod/
aigwctl apply -f ./manifests/prod/ --prune --source-ref prod-repo
aigwctl export --output ./backup-redacted.yaml

# 2. 密钥托管与热轮换（通过 stdin 或文件读取，避免泄露到 shell history）
aigwctl secret set    sds/openai-prod-key1 --kind GENERIC --purpose PROVIDER_CREDENTIAL --from-file ./openai.key
aigwctl secret rotate sds/ingress-cert     --kind TLS_CERTIFICATE --cert ./tls.crt --key ./tls.key

# 3. VirtualKey 签发与节点观测
aigwctl vk create --team team_ai --member alice --models gpt-4o,claude-3-5-sonnet --routes chat
aigwctl nodes status          # 查看各 govoy 节点在线状态、ACK 版本与 NACK 告警
aigwctl revisions rollback 41 # 回滚至历史配置修订版
```

---

## 10. Kubernetes CRD Controller 配置输入源

### 10.1 设计原则：输入适配，非运行时耦合

- CRD Controller 作为控制面的**可选组件**（`--components=crd` 或独立 Deployment），基于 `sigs.k8s.io/controller-runtime` 实现。
- **统一汇流架构**：CRD Reconciler 不直接暴露 xDS 端口，而是将 K8s CRD 翻译为内部领域模型，通过同一套 `Domain Service + Validator` 写入 PostgreSQL（标记 `source = 'K8S_CRD'`, `source_ref = '<namespace>/<name>'`），从而自然复用单主密钥加密、审计日志、多副本 ADS 广播、Web 控制台观测与账务体系。

### 10.2 CRD 清单（API Group: `aigw.govoy.io/v1alpha1`）

| CRD Kind | 映射控制面对象 | 特别说明 |
|---|---|---|
| `AiCluster` | `clusters` + `cluster_endpoints` | 可选通过 `serviceRef` 自动监听 K8s `EndpointSlice` 并同步到 `cluster_endpoints`（面向自建 vLLM/SGLang 的动态 EDS 扩缩容！） |
| `AiProviderPool` | `provider_pools` | 声明目标池、权重、模型映射与冷却 |
| `AiFallbackPolicy` | `fallback_policies` | 声明跨厂商降级链与超时预算 |
| `AiRateLimitPolicy` | `rate_limit_policies` | 声明 QPM/TPM/并发与故障模式 |
| `AiQuotaPolicy` | `quota_policies` | 声明日/月 Token 或 Micros 额度 |
| `AiRoute` | `route_configs` | 声明路径/模型路由与策略引用 |
| `AiNodeGrant` | `node_grants` | 声明数据面 Pod SPIFFE/mTLS 身份授权 |
| `AiPricingRule` | `pricing_rules` | 声明版本化定价表 |
| `AiSecretBinding` | `secrets` + `secret_versions` | 引用指定 K8s `Secret`（如 cert-manager 签发的 TLS 证书或 ExternalSecrets 同步的厂商 API Key），变更时自动 AES-256-GCM 加密写入 PG 并触发 SDS 热轮换 |

### 10.3 Status 回写与冲突防护

- 每个 CRD 的 `.status` 包含：`observedGeneration`、`syncedRevision`、`conditions`（`Validated` / `Synced`），校验失败时将具体原因（如 SSRF 拒绝或引用缺失）写入 `Condition.Message` 并发送 K8s Event。
- **双向防冲突**：Web 控制台对于 `source == 'K8S_CRD'` 的资源默认显示“由 K8s CRD 托管（只读）”角标，防止 UI 修改被 Controller 下一次 Reconcile 覆盖。
- **删除清理（Finalizer）**：为 CRD 注册 Finalizer `aigw.govoy.io/finalizer`，删除 CR 时先通过控制面执行引用完整性检查并清理 PG 记录，再移除 Finalizer。

---

## 11. Web 控制台（前端）架构与页面规划

### 11.1 前端工程与对接架构

- **推荐技术栈**：React 18+ / TypeScript / Vite / Ant Design（或 Tailwind + shadcn/ui）/ ECharts。
- **类型契约驱动**：基于 `api/openapi/openapi.yaml` 使用 `openapi-typescript` 自动生成请求类型与客户端，消除前后端字段偏差。
- **部署集成**：前端构建产物可由独立 Nginx 托管，或通过 Go `embed.FS` 内嵌进控制面单二进制（便于零依赖快速体验）。
- **金额与精度交互原则**：所有价格（`micros_per_1k`）和消费金额（`micros`）在前端使用整数/定点字符串展示（例如换算为 `$/1M tokens` 与 `$0.000123`），提交给后端前转换为精确整数字符串或 `int64`，禁止在 JS 中做浮点累乘计费。

### 11.2 核心页面与功能清单

1. **总览大盘（Dashboard）**：
   - 顶部 KPI：在线数据面节点数（健康/Warming/NACK）、近 24h 请求量、Token 总消耗、已结算总金额、待处理异常预留数。
   - 趋势图表：按小时展示请求量/错误率/TTFB/消费金额（数据源：`usage_rollups_hourly`）；按团队与模型 Top10 排行。
2. **节点与发布运维（仅超管）**：
   - **数据面节点监控页**：展示每个 `govoy` 节点的 `node_id`、mTLS 身份、连接状态、10 类资源的 `ACKVersion`、最近一次 `NACK` 原因（高亮告警）。
   - **NodeGrant 授权页**：配置每个节点证书允许托管的团队、集群、路由与 Listener 证书。
   - **配置修订与 GitOps 页**：查看 `config_revisions` 时间线、变更摘要与一键回滚；在线粘贴 YAML 执行 Dry-Run Diff 预览与应用。
3. **上游与流量编排（仅超管可写，团队只读模型目录）**：
   - **上游集群（Clusters & Endpoints）**：配置 `api_style`（OpenAI / Responses / Anthropic / Azure）、`base_url`（实时 SSRF 预检提示）、TLS 与 EDS 端点。
   - **ProviderPools 编排**：拖拽/表单配置多 Key 权重、模型重命名映射（如 `gpt-4o -> claude-3-5-sonnet`）、429 冷却策略与目标排空开关（`enabled`）。
   - **FallbackPolicies 编排**：可视化展示主池 → 备选目标链、触发条件与超时预算校验。
   - **路由管理（Routes）**：管理虚拟主机、路径前缀、按模型分流（`model_routes`）、流式开关（`allow_streaming`）与默认策略绑定。
4. **密钥与证书库（仅超管）**：
   - 列表展示名称、类型、用途、当前版本、SHA-256 指纹、TLS 证书到期倒计时（< 15 天橙色、< 7 天红色）。
   - 提供“新增 / 轮换版本 / 吊销”抽屉表单，**绝不提供查看明文按钮**。
5. **策略与定价中心（仅超管可写）**：
   - **限流与配额策略**：创建/编辑 `RateLimitPolicy`（明确勾选 `FAIL_OPEN` / `FAIL_CLOSED`）与 `QuotaPolicy`（时区、币种、软硬上限、单请求预留上限）。
   - **价格表版本管理**：按 `pricing_version` 管理各 `(provider, upstream_model)` 输入/输出单价，支持克隆旧版本生成新价格版本。
6. **团队与 VirtualKey（多租户自助区）**：
   - **团队成员**：邀请/绑定用户、调整角色、一键禁用成员（秒级通过 ADS 生效拦截）。
   - **VirtualKey 列表**：搜索/筛选 Key、查看允许模型与路由白名单、开关启停状态、一键轮换。
   - **创建 Key 一次性弹窗**：展示完整 `<key_id>.<secret>` 与 OpenAI/Anthropic SDK 调用示例，关闭后永久隐藏明文。
7. **调用审计与账务中心**：
   - **调用明细（Usage Explorer）**：按时间范围、`request_uuid`、团队、VirtualKey、模型、HTTP 状态码、失败原因筛选；点击行展开抽屉查看 **Attempt 链路明细**（每次重试/降级的 provider、cluster、credential_id、耗时、状态码与是否计费）。
   - **账单与流水（Ledger）**：按团队/月度汇总账单（支持 CSV 导出），查看单笔 `reservation_id` 的完整双边流水（`RESERVE_HOLD` → `SETTLE_ADJUST` / `RELEASE_UNHOLD` / `MANUAL_ADJUST`）。
   - **异常预留对账台（仅超管）**：列出长期处于 `UNKNOWN` / `EXPIRED` 的预留，提供关联日志入口与“人工调账（`BILLING_ADJUST`）”弹窗。
   - **管理审计日志**：检索后台所有配置变更、密钥轮换、成员变动与人工调账记录。

---

## 12. 配置、部署、可观测性与安全基线

### 12.1 控制面参考配置（`configs/control-plane.yaml`）

```yaml
instance_id: cp-node-01
components:
  - api
  - ads
  - ingest
  - reconciler
  # - crd  # 在 Kubernetes 环境按需开启

server:
  ads_address: 0.0.0.0:18010
  usage_address: 0.0.0.0:18011
  billing_address: 0.0.0.0:18012
  http_address: 0.0.0.0:18080       # REST API + Web UI + /healthz /readyz /metrics
  compile_debounce: 150ms
  reconcile_poll_interval: 15s
  sweep_interval: 10s

storage:
  postgres:
    dsn_env: AIGW_POSTGRES_DSN
    require: true                    # 生产必须 true；连不上直接 Fail-Fast
    auto_migrate: true
    max_open_conns: 50
    max_idle_conns: 15
    conn_max_lifetime: 30m
    ping_timeout: 5s

crypto:
  active_key_id: v1
  master_keys:
    v1:
      env: AIGW_MASTER_KEY          # 32-byte base64/hex 编码主密钥；或使用 file: /etc/aigw/keys/master.key

auth:
  jwt_signing_key_file: /etc/aigw/keys/jwt-ed25519.pem
  access_token_ttl: 15m
  refresh_token_ttl: 168h
  bootstrap_admin_email_env: AIGW_ADMIN_EMAIL
  bootstrap_admin_password_env: AIGW_ADMIN_PASSWORD
  oidc:
    enabled: false

# 面向数据面三条 gRPC 通道的 mTLS 服务端配置
grpc_tls:
  ca_file: /etc/aigw/pki/ca.pem
  cert_file: /etc/aigw/pki/cp-server.pem
  key_file: /etc/aigw/pki/cp-server-key.pem
  require_client_certificate: true

security:
  allowed_provider_domains:
    - api.openai.com
    - "*.openai.azure.com"
    - api.anthropic.com
  block_private_ips: true
  max_fallback_attempts: 5
  max_retry_after: 5s
```

### 12.2 必备 Prometheus 指标清单

| 指标名 | 类型 | 标签（保持低基数） | 含义 |
|---|---|---|---|
| `cp_xds_connected_nodes` | Gauge | `cluster` | 当前连入本控制面副本的活跃数据面节点数 |
| `cp_xds_push_total` | Counter | `type_url`, `result` | ADS 推送次数（成功/流错） |
| `cp_xds_ack_total` / `cp_xds_nack_total` | Counter | `type_url` | 收到数据面 ACK/NACK 计数（NACK > 0 立即告警） |
| `cp_compiler_duration_seconds` | Histogram | `trigger` (`notify`/`poll`/`connect`) | 全量/单节点快照编译耗时 |
| `cp_ingest_events_total` | Counter | `channel` (`usage`/`billing`), `outcome` (`accepted`/`duplicate`/`rejected_retryable`/`rejected_fatal`) | 上行事件摄入结果 |
| `cp_billing_finalize_conflict_total` | Counter | — | 同一 `reservation_id` 状态机冲突次数 |
| `cp_billing_pricing_miss_total` | Counter | `provider` | 定价表未命中次数（告警） |
| `cp_reconciler_swept_total` | Counter | `action` (`expire`/`reconcile_settle`/`vk_expire`) | 后台巡检处理数量 |
| `cp_secret_cert_expiry_seconds` | Gauge | `secret_name` | 托管 TLS 证书距离过期剩余秒数 |
| `cp_http_requests_total` / `duration_seconds` | Counter/Histogram | `route`, `method`, `status` | 管理 API 请求量与延迟 |

### 12.3 安全与运维检查清单

- **零明文泄露**：日志中间件、HTTP Panic Recovery、Prometheus 标签、gRPC Error Detail、`audit_logs` 均严禁包含 Secret 明文、Master Key、VirtualKey 完整 Token 与 Verifier Digest。
- **TLS/mTLS 强制**：生产环境 ADS (`18010`)、Usage (`18011`)、Billing (`18012`) 强制 mTLS，最低 TLS 1.2；HTTP 管理面 (`18080`) 置于 HTTPS Ingress/反代之后。
- **数据库备份与灾备**：PostgreSQL 数据与外部 Master Key **必须分开备份保管**；只有同时持有 PG 备份与 Master Key 才能还原密钥。
- **优雅停机顺序**：收到 `SIGTERM` 后：停止接收新管理面 HTTP 请求 → 释放 Advisory Lock 停止 Reconciler → 优雅关闭 Usage/Billing gRPC Server（确保在途事务提交）→ 优雅关闭 ADS gRPC Server（数据面自动重连至其他控制面副本，保留 Last-Known-Good）→ 关闭 PG 连接池。

---

## 13. 分阶段实施路线图与验收标准（C0–C5）

建议按以下 6 个可独立验收的里程碑推进，避免一次性堆砌所有功能：

### C0：仓库初始化、Proto 共享与存储/加密地基
- **工作项**：
  1. 初始化独立仓库 `aigw-control-plane`，建立与 `go-voy` 共享的 `api/aigw/v1` 依赖与 golden 测试校验；
  2. 实现控制面配置加载（含 Fail-Fast PG 检查）、结构化日志、`/healthz` & `/readyz` & `/metrics`；
  3. 落地 PostgreSQL 迁移脚本（全量表结构）；
  4. 实现 `internal/crypto`（单主密钥 AES-256-GCM 加解密、随机 12B Nonce、AAD 绑定、HMAC-SHA256 摘要计算、`rotate-master-key` 命令）及完备单元测试。
- **验收**：`go test -race ./...` 全绿；能正常迁移空库；任意篡改密文或 AAD 解密报错；配置 DSN 连不上时进程直接非零退出。

### C1：核心配置 CRUD + Pre-flight 校验 + ADS SotW Server（打通 `go-voy` 联调）
- **工作项**：
  1. 实现全部核心资源的 PostgreSQL Repository 与 Pre-flight Validator（语法 + 跨资源引用 + 防环 + SSRF + 删除保护）；
  2. 实现 `internal/compiler`（DB -> 10 类 xDS Proto + NodeGrant 最小权限裁剪 + 内存解密组装 SDS `InlineBytes` + per-TypeURL 内容哈希）；
  3. 实现 `internal/xds`（`NodeSnapshotCache`、全量 SotW 语义、`["__none__"]` 空响应处理、mTLS 节点鉴权、NACK 熔断与 `node_sync_status` 记录）；
  4. 实现 `PG LISTEN/NOTIFY` + 15s 兜底轮询的实时广播；
  5. 提供基础 REST API（无鉴权或静态 Admin Token）支撑联调写入。
- **验收（端到端对接真实 `go-voy`）**：
  - 真实 `govoy` 进程通过 mTLS 连入 `18010`，初始 `required_types` 全部 ACK 且 `/ready` 返回 `200`；
  - 新增/修改/删除 TeamMember、VirtualKey、ProviderPool、Fallback、Route、EDS 端点，无需重启 `govoy` 秒级热生效；
  - 轮换厂商 API Key 与下游 Ingress TLS 证书（SDS），`govoy` 在途 SSE 长连接不断流，新请求使用新密钥/新证书；
  - Node A（仅授权 Team 1）收不到 Team 2 的 VirtualKey 及未引用集群的厂商 API Key；
  - 模拟下发坏配置（或数据面拒绝）产生 NACK，控制面记录告警且不进入死循环重推；
  - 控制面重启或双副本切换期间，`govoy` 流量零中断。

### C2：迁入并增强 UsageIngest / BillingIngest / Reconciler
- **工作项**：
  1. 将 `go-voy/pkg/controlplane/{ingest,ledger,reconcile}` 迁入控制面，接入共享 `NodeAuthorizer` 与 PostgreSQL 连接池；
  2. 升级定价计算为 `(pricing_version, provider, upstream_model)` 精准匹配 + `*` 兜底 + 多 Attempt 计费汇总；
  3. 落地 PG Advisory Lock 单活选主，运行 `SweepExpired`、`ReconcileUnknown`、`DisableExpiredVirtualKeys`、`RollupHourlyUsage`；
  4. 提供 Usage 明细、小时聚合报表、账本查询与 `BILLING_ADJUST` 接口。
- **验收**：
  - 真实 `govoy` 发送请求（成功、本地 401/429、Fallback 切换、SSE 中途取消），`usage_reports` 与 `billing_reservations` / `ledger_entries` 准确入账；
  - 重复重放同一 `UsageBatch` / `BillingBatch`，`Ack.accepted` 正常返回且无重复账目；
  - 乱序送达（先 `SETTLE` 后 `RESERVE` 或先 `UNKNOWN` 后补 `UsageReport`）最终账目对平；
  - 双副本控制面同时启动，仅 Leader 副本执行 Sweeper，杀掉 Leader 后 15s 内另一副本自动接管；
  - 伪造 `node_id` / `team_id` 上报被拒绝且返回 `retryable: false`。

### C3：多团队 RBAC、认证体系、审计日志与完整 OpenAPI
- **工作项**：
  1. 实现 `cp_users`、`cp_api_tokens`、JWT 登录/刷新、API Token 认证中间件与预留 OIDC Provider 接口；
  2. 落地 5 角色（`PLATFORM_ADMIN` / `TEAM_OWNER` / `TEAM_ADMIN` / `TEAM_MEMBER` / `TEAM_VIEWER`）细粒度 RBAC 鉴权与团队边界强制过滤；
  3. 完善所有写接口乐观锁（`version`）与脱敏 `audit_logs` 自动落库；
  4. 产出完整 `api/openapi/openapi.yaml` 及自动化契约测试。
- **验收**：
  - 跨团队越权读写（Team A 管理员访问 Team B VirtualKey/账单）全部返回 `403`；
  - 团队成员仅能管理个人 Key，无法修改全局 Cluster/Pool/Pricing；
  - 所有写操作及人工调账均有完整脱敏审计日志；API 响应和日志扫描零 Secret 泄露。

### C4：声明式 YAML GitOps (`aigwctl`) 与 Web 控制台
- **工作项**：
  1. 实现 `/api/v1/gitops/{plan,apply,export}` 与 `aigwctl` CLI（`diff`/`apply`/`export`/`secret`/`vk`/`nodes`/`revisions`）；
  2. 基于 OpenAPI 生成前端 SDK，开发 Web 控制台 7 大核心模块（大盘、节点与发布运维、上游与路由编排、密钥库、策略与定价、团队与 VirtualKey 自助、调用审计与账务对账台）；
  3. 提供 Docker Compose 一键拉起 `PostgreSQL + Redis + aigw-control-plane + go-voy` 全栈演示与验证环境。
- **验收**：
  - `aigwctl diff` 精准展示变更与校验错误，`aigwctl apply --prune` 原子发布且不误删控制台手动创建的 VirtualKey；
  - 全流程可通过 Web 控制台完成：建团队 → 加成员 → 签发 VirtualKey（复制一次性令牌）→ 配厂商密钥与路由 → 发起真实 AI 请求 → 在控制台大盘与明细页看到请求轨迹、Token 与精准 Micros 费用。

### C5：Kubernetes CRD Controller 与生产压测加固
- **工作项**：
  1. 实现 `aigw.govoy.io/v1alpha1` 全部 CRD 定义、Helm Chart 与 `internal/crd` Reconciler（含 `AiSecretBinding` 桥接 K8s Secret、`AiCluster` 监听 `EndpointSlice` 同步 EDS）；
  2. 落实 `source` 所有权隔离（CRD 托管资源在 UI 只读）与 Status Condition 回写；
  3. 开展高并发与故障注入测试：50+ `govoy` 节点同时连接 ADS、每秒数千条 Usage/Billing 批量写入、PG 主从切换、双副本并发写配置、Master Key 轮换演练、安全渗透检查。
- **验收**：
  - `kubectl apply` CRD 资源后自动同步至控制面并热下发到 `govoy` 集群，CRD `.status.syncedRevision` 与数据面 ACK 版本一致；
  - K8s Service 扩缩容时，`EndpointSlice` 变更在 3 秒内经 EDS 推送到 `govoy`；
  - 压测下 ADS 推送 P99 < 1s，Ingest 零丢账，全仓 `go test -race ./...` 通过。
