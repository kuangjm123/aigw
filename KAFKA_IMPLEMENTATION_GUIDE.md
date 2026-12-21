# AI Gateway Kafka 接入实现文档

> 适用工作区：`aigw`（包含数据面 `go-voy/` 与控制面 `aigw-control-plane/`）
> 关联文档：[K8S_KAFKA_INTEGRATION_GUIDE.md](K8S_KAFKA_INTEGRATION_GUIDE.md)（K8s 对接外部 Kafka 运维指南）、[go-voy/docs/AIGW_M0_DECISIONS.md](go-voy/docs/AIGW_M0_DECISIONS.md)（D-8 原始决策）

---

## 1. 产品目标与三种运行模式矩阵

本次改造实现 **UsageReport 与 BillingEvent 上报传输层双后端（gRPC / Kafka）可插拔**，同时严格遵循三条产品定位：

1. **本地开发 / 内存模式（In-Memory）**：保持零外部依赖，继续走 **gRPC + 本地 FileOutbox**，不依赖 Kafka。
2. **Docker Compose 单机部署模式**：内置单节点 **KRaft Kafka**（无需 ZooKeeper），默认全链路走 **Kafka**，开箱即用。
3. **Kubernetes（Helm）生产部署模式**：Chart **不内置托管 Kafka**，通过标准化配置与 Secret **对接集群内/云上已有 Kafka**（如 Strimzi、Confluent、MSK、阿里云/腾讯云 CKafka），同时保留 `backend: grpc` 兼容回退能力。

### 1.1 运行模式对照矩阵

| 维度 | 内存模式（本地开发） | Docker Compose 单机模式 | K8s（Helm）生产模式 |
|---|---|---|---|
| **Usage / Billing 上行通道** | `grpc`（`18011` / `18012`） | `kafka`（内置 KRaft 单节点） | `kafka`（对接外部 Kafka，默认推荐；可显式切回 `grpc`） |
| **ADS / xDS 配置下发** | `grpc`（`18010`） | `grpc`（`18010` + mTLS） | `grpc`（`18010` + mTLS） |
| **SPIFFE CA 证书签发** | 关闭 / 可选 | `grpc`（`18013`） | `grpc`（`18013`） |
| **数据面本地 `FileOutbox`** | 开启（默认 `/tmp` 或本地目录） | 开启（挂载命名卷 `govoy_outbox`） | 开启（建议挂 PVC 或 `emptyDir`） |
| **数据面 `govoy-agent` Ingest 代理** | 不启动 `govoy-agent` | **跳过** `usageProxy`/`billingProxy`，保留 `xdsProxy` | `backend=kafka` 时**跳过** `usageProxy`/`billingProxy`，保留 `xdsProxy` |
| **控制面存储** | `memory.Store` + `ledger.MemoryStore` | PostgreSQL 16 + Redis 7 | 外部托管 PostgreSQL + 外部 Redis |
| **安全认证** | 开发明文（`insecure: true`） | Docker 内部网络明文（可配 SASL） | TLS/mTLS 或 SASL/SCRAM-SHA-256/512 + Kafka ACL |

### 1.2 边界原则（严守不破）

- **单通道单后端，严禁双写**：数据面每个通道（`usage` / `billing`）在同一时刻只能是 `grpc` 或 `kafka` 之一，禁止同一网关实例同时向 gRPC 与 Kafka 双写。
- **业务与 Filter 零侵入**：`go-voy/pkg/filter/http/aigw/filter.go` 仅依赖 `report.UsageReporter` / `report.BillingReporter` 接口，本次改造不修改任何过滤、限流、配额或记账业务逻辑。
- **保留本地 `FileOutbox`**：即便切换到 Kafka，数据面仍必须先落盘本地 `FileOutbox` 再由 `batchWorker` 批量发送至 Kafka，确保 Kafka 抖动、Leader 切换或短暂不可用时**不阻塞线上 AI 转发热路径、不丢失 Billing 账务事件**。
- **复用 PG 幂等账本**：控制面 Kafka 消费者直接复用 `ledger.LedgerStore`（`SaveUsageReport` / `ApplyBillingEvent`），继续依靠 `event_id` 唯一键 + `SELECT ... FOR UPDATE` 行锁状态机 + `int64` 微元复式流水保证 At-Least-Once 下的精确入账。

---

## 2. 整体架构与数据流

```text
                       ┌────────────────────────────────────────────────────┐
                       │                 go-voy 数据面 Pod                   │
                       │  HTTP Filter -> UsageReporter / BillingReporter    │
                       │                      │                             │
                       │              [FileOutbox WAL]                      │
                       │                      │                             │
                       │              [batchWorker]                         │
                       │         ┌────────────┴────────────┐                │
                       │   backend=grpc              backend=kafka          │
                       └─────────┼─────────────────────────┼────────────────┘
                                 │ gRPC (18011/18012)      │ Kafka Producer (franz-go)
                                 │                         ▼
                                 │             ┌───────────────────────┐
                                 │             │         Kafka         │
                                 │             │ - aigw.usage.v1       │───▶ BI / ClickHouse / 监控
                                 │             │ - aigw.billing.v1     │───▶ 财务对账 / 风控
                                 │             │ - aigw.*.dlq.v1       │
                                 │             └───────────┬───────────┘
                                 │                         │ Independent Consumer Groups
                                 ▼                         ▼
                       ┌────────────────────────────────────────────────────┐
                       │             aigw-control-plane 控制面               │
                       │   gRPC Ingest Server    │    Kafka Ingest Consumer │
                       │                         ▼                          │
                       │         ledger.PostgresStore (幂等 + 行锁状态机)     │
                       │                         │                          │
                       │                [reconcile.Sweeper]                 │
                       └─────────────────────────┼──────────────────────────┘
                                                 ▼
                                          PostgreSQL 16
```

---

## 3. Kafka 契约设计（Topic / Key / 消息体 / 可靠性）

### 3.1 Topic 规划

| 逻辑通道 | 默认 Topic 名 | 推荐分区数（生产） | 保留期建议 | Partition Key | 说明 |
|---|---|---|---|---|---|
| **Usage** | `aigw.usage.v1` | `12`（按流量扩展） | `7d` | `request_uuid` | 均匀打散，防止大租户热点分区 |
| **Billing** | `aigw.billing.v1` | `12` | `14d` | `reservation_id` | **强约束**：同一请求的 `RESERVE`/`SETTLE`/`RELEASE`/`UNKNOWN` 必须落入同一分区保序消费，减少乱序冲突与 PG 行锁竞争 |
| **Usage DLQ** | `aigw.usage.dlq.v1` | `3` | `30d` | 原消息 Key | 反序列化失败 / 缺少必填字段 / 节点越权等永久不可重试消息 |
| **Billing DLQ** | `aigw.billing.dlq.v1` | `3` | `30d` | 原消息 Key | 账务毒丸消息，必须配置告警人工介入 |

### 3.2 序列化与 Header 规范

- **Value 编码**：单条 Kafka Record 对应**单个** Protobuf 消息（`govoy.aigw.v1.UsageReport` 或 `govoy.aigw.v1.BillingEvent`），直接使用 `proto.Marshal` 字节流。
  - **禁止**把 `UsageBatch` / `BillingBatch` 整包塞进一条 Kafka Record，否则无法按 `reservation_id` 分区，也无法对单条毒丸消息独立转入 DLQ。
- **标准 Kafka Headers**（便于下游消费者/审计系统无需反序列化即可路由或过滤）：
  - `x-aigw-event-id`：`ev.GetEventId()`
  - `x-aigw-request-uuid`：`ev.GetRequestUuid()`
  - `x-aigw-node-id`：`ev.GetNodeId()`
  - `x-aigw-team-id`：`ev.GetIdentity().GetTeamId()`
  - `x-aigw-event-type`（仅 Billing）：`BILLING_RESERVE` / `BILLING_SETTLE` / `BILLING_RELEASE` / `BILLING_UNKNOWN`
  - `x-aigw-content-type`：`application/x-protobuf`
  - `x-aigw-schema-version`：`v1`

### 3.3 投递与消费语义

1. **Go Kafka 客户端选型**：选用 `github.com/twmb/franz-go/pkg/kgo`（及 `pkg/sasl/scram`、`pkg/sasl/plain`）。
   - 纯 Go 实现、零 CGO，与仓库现有的无 CGO 构建约定（见 [STARTUP_GUIDE.md](STARTUP_GUIDE.md)）完全一致，无需改动 Dockerfile 基础镜像（`alpine` / `distroless`）。
2. **数据面生产端可靠性**：
   - Billing 通道默认 `RequiredAcks = AllISRs`、开启幂等生产（`kgo.DisableIdempotentWrite` 不启用，默认开启）、`snappy` 压缩。
   - Usage 通道默认 `RequiredAcks = LeaderAck`（可配 `AllISRs`）、`snappy` 压缩。
   - `batchWorker` 每次 `PeekBatch` 一批 `OutboxRecord`，通过 `cl.ProduceSync(reqCtx, kafkaRecords...)` 同步批量写入 Kafka：
     - 写入成功的记录进入 `commitIDs`，触发 `outbox.Commit`；
     - 单条失败返回 `Ack.Rejected{EventId, Retryable: true}`，留在本地 `FileOutbox` 指数退避重试。
3. **控制面消费端可靠性**：
   - **必须关闭自动提交**：使用 `kgo.DisableAutoCommit()`，显式 `CommitRecords` / `CommitUncommittedOffsets`。
   - **独立 Consumer Group**：
     - Usage 消费组默认 `aigw-control-plane-usage`
     - Billing 消费组默认 `aigw-control-plane-billing`
   - **单条处理状态机**：
     - 校验失败（空 `event_id`、反序列化失败、超过最大负载、违反 `NodeGrant` 团队白名单）→ 写入对应 `DLQ` Topic（附 `x-aigw-dlq-reason` header），DLQ 写成功后提交原 offset，并递增 `report.rejected_permanent_total`；
     - 正常写入 PG 或返回 `duplicate=true` → 计入已处理；
     - 写入 PG 返回临时错误（连接池满、网络闪断、死锁超时）→ **中止本批次提交，不提交当前及后续 offset**，退避重试（`200ms -> 5s`），由 Kafka 重投保证不丢账。
   - **乱序与冲突指标**：若 `ApplyBillingEvent` 返回 `conflict=true`，仍视为已消费（提交 offset），同时递增 `billing.finalize_conflict_total` 指标供监控观测。

---

## 4. 数据面（`go-voy`）改造设计

### 4.1 配置结构体扩展：`go-voy/pkg/config/config.go`

在 `ReportChannelConfig` 中增加 `Backend` 与 `Kafka` 子配置，保持对现有 `grpc_address` YAML 完全向后兼容（`backend` 留空时默认 `"grpc"`）：

```go
type ReportChannelConfig struct {
	Backend        string              `yaml:"backend"` // "grpc" (default) | "kafka"
	GRPCAddress    string              `yaml:"grpc_address"`
	ServerName     string              `yaml:"server_name"`
	TLS            *ADSTLSConfig       `yaml:"tls"`
	Insecure       bool                `yaml:"insecure"`
	Kafka          *KafkaChannelConfig `yaml:"kafka"`
	BatchSize      int                 `yaml:"batch_size"`
	FlushInterval  Duration            `yaml:"flush_interval"`
	RequestTimeout Duration            `yaml:"request_timeout"`
	OutboxDir      string              `yaml:"outbox_dir"`
	MaxOutboxBytes int64               `yaml:"max_outbox_bytes"`
	MaxQueueItems  int                 `yaml:"max_queue_items"`
}

type KafkaChannelConfig struct {
	Brokers      []string          `yaml:"brokers"`
	Topic        string            `yaml:"topic"`
	ClientID     string            `yaml:"client_id"`
	RequiredAcks string            `yaml:"required_acks"` // "all" | "leader" | "none"
	Compression  string            `yaml:"compression"`   // "snappy" | "lz4" | "gzip" | "none"
	TLS          *KafkaTLSConfig   `yaml:"tls"`
	SASL         *KafkaSASLConfig  `yaml:"sasl"`
}

type KafkaTLSConfig struct {
	Enabled            bool   `yaml:"enabled"`
	CAFile             string `yaml:"ca_file"`
	CertFile           string `yaml:"cert_file"`
	KeyFile            string `yaml:"key_file"`
	InsecureSkipVerify bool   `yaml:"insecure_skip_verify"`
}

type KafkaSASLConfig struct {
	Mechanism   string `yaml:"mechanism"` // "PLAIN" | "SCRAM-SHA-256" | "SCRAM-SHA-512"
	UsernameEnv string `yaml:"username_env"`
	PasswordEnv string `yaml:"password_env"`
}
```

**配置校验规则（`Validate()`）**：
- `backend == ""` → 规范化为 `"grpc"`。
- `backend == "grpc"`：`grpc_address` 非空；若同时填了 `kafka.brokers` 返回校验错误（防止双写误配）。
- `backend == "kafka"`：`kafka != nil`、`len(kafka.brokers) > 0`、`kafka.topic != ""`；Billing 通道 `outbox_dir` 依然强制非空。
- **敏感信息脱敏（`Bootstrap.Redacted()`）**：对 `kafka.tls.key_file` 脱敏，SASL 只读环境变量名不落明文。

### 4.2 Kafka Reporter 实现：新建 `go-voy/pkg/report/kafka.go`

1. **共享辅助函数**：
   - `buildKafkaClientOpts(cfg *config.KafkaChannelConfig, nodeID string) ([]kgo.Opt, error)`：组装 brokers、TLS（加载 CA/mTLS 证书）、SASL（从 `UsernameEnv`/`PasswordEnv` 读取凭据）、`RequiredAcks`、压缩算法与连接超时。
2. **`NewKafkaUsageReporter(cfg, nodeID, registry)`**：
   - 打开 `FileOutbox`（与 gRPC 版参数完全一致）；
   - `BatchSender` 遍历 `records []OutboxRecord`：
     - 反序列化（或从轻量化封装读取）`UsageReport`，以 `rep.GetRequestUuid()` 为 Key，原 `r.Payload` 为 Value，填充标准 Headers；
     - 调用 `cl.ProduceSync(ctx, kRecs...)`，统计成功/失败条目，将失败条目的 `EventID` 填入 `Ack.Rejected`（`Retryable: true`）。
   - 启动 `newBatchWorker`。
3. **`NewKafkaBillingReporter(cfg, nodeID, registry)`**：
   - 打开 `FileOutbox`（强制 `SyncOnWrite: true`）；
   - `BatchSender` 以 `ev.GetReservationId()` 为 Partition Key，原 `r.Payload` 为 Value，填充标准 Headers；
   - 默认 `RequiredAcks = all`（除非显式覆盖），调用 `cl.ProduceSync`。
4. **统一工厂入口（`go-voy/pkg/report/factory.go` 或 `reporter.go`）**：
   - `NewUsageReporter(cfg, nodeID, registry, dialOpts...)`
   - `NewBillingReporter(cfg, nodeID, registry, dialOpts...)`
   - 当 `cfg == nil` 返回 `Noop*Reporter`；`cfg.Backend == "kafka"` 走 Kafka；否则走 gRPC。
5. **Runtime 接线**：修改 [go-voy/pkg/server/runtime.go](go-voy/pkg/server/runtime.go#L76-L87)，改为调用 `report.NewUsageReporter` / `report.NewBillingReporter`。

### 4.3 `govoy-agent` 适配：`go-voy/cmd/govoy-agent/main.go` & `pkg/agent/`

当前 [agent.go](go-voy/pkg/agent/agent.go#L114-L135) 会在启动时为 Usage 和 Billing 拉起本地 mTLS 转发代理（`usageProxy` / `billingProxy`），并在 [bootstrap.go](go-voy/pkg/agent/bootstrap.go#L108-L121) 中强制覆写 `GRPCAddress`。适配 Kafka 需要做三点改造：

1. **新增环境变量解析（`cmd/govoy-agent/main.go`）**：
   - `AIGW_REPORTING_BACKEND`：`grpc`（默认）或 `kafka`
   - `AIGW_KAFKA_BROKERS`：逗号分隔，如 `kafka:9092` 或 `b1:9092,b2:9092`
   - `AIGW_KAFKA_USAGE_TOPIC`（默认 `aigw.usage.v1`）
   - `AIGW_KAFKA_BILLING_TOPIC`（默认 `aigw.billing.v1`）
   - `AIGW_KAFKA_TLS_ENABLED`、`AIGW_KAFKA_TLS_CA_FILE`、`AIGW_KAFKA_TLS_CERT_FILE`、`AIGW_KAFKA_TLS_KEY_FILE`
   - `AIGW_KAFKA_SASL_MECHANISM`（凭据值继续通过 `AIGW_KAFKA_SASL_USERNAME` / `AIGW_KAFKA_SASL_PASSWORD` 供 `govoy` 进程直接读环境变量）
2. **`Agent.Run()` 条件跳过 Ingest gRPC Proxy**：
   - 当上报后端为 `kafka` 时，**不启动 `usageProxy` 与 `billingProxy`**（仅保留 `xdsProxy` 与 `CertProvider` 用于 ADS 配置下发与 SPIFFE 证书轮换）。
3. **`RenderBootstrap()` 支持 Kafka 覆写**：
   - 当 `opts.ReportingBackend == "kafka"`（或 base bootstrap 中通道 `backend == "kafka"`）时，保留/填充 `reporting.usage.kafka` 与 `reporting.billing.kafka`，清空 `GRPCAddress`，绝不用 `127.0.0.1:<proxyPort>` 覆盖。

---

## 5. 控制面（`aigw-control-plane`）改造设计

### 5.1 配置结构体扩展：`aigw-control-plane/internal/config/config.go`

在 `Config` 中新增 `Ingest` 配置节（兼容旧的 `server.usage_address` / `server.billing_address`）：

```go
type Config struct {
	// ... 现有字段保持不变 ...
	Ingest struct {
		GRPCEnabled *bool `yaml:"grpc_enabled"` // 默认 true；纯 Kafka 生产模式可设 false 关闭 18011/18012
		Kafka       struct {
			Enabled         bool     `yaml:"enabled"`
			Brokers         []string `yaml:"brokers"`
			UsageTopic      string   `yaml:"usage_topic"`      // 默认 aigw.usage.v1
			BillingTopic    string   `yaml:"billing_topic"`    // 默认 aigw.billing.v1
			UsageDLQTopic   string   `yaml:"usage_dlq_topic"`  // 默认 aigw.usage.dlq.v1
			BillingDLQTopic string   `yaml:"billing_dlq_topic"`// 默认 aigw.billing.dlq.v1
			UsageGroupID    string   `yaml:"usage_group_id"`   // 默认 aigw-control-plane-usage
			BillingGroupID  string   `yaml:"billing_group_id"` // 默认 aigw-control-plane-billing
			MaxPollRecords  int      `yaml:"max_poll_records"` // 默认 200
			RequireNodeAuth bool     `yaml:"require_node_auth"`// 默认 false；开启后按 NodeGrant 校验 node_id/team_id
			TLS             struct {
				Enabled            bool   `yaml:"enabled"`
				CAFile             string `yaml:"ca_file"`
				CertFile           string `yaml:"cert_file"`
				KeyFile            string `yaml:"key_file"`
				InsecureSkipVerify bool   `yaml:"insecure_skip_verify"`
			} `yaml:"tls"`
			SASL struct {
				Mechanism   string `yaml:"mechanism"`
				UsernameEnv string `yaml:"username_env"`
				PasswordEnv string `yaml:"password_env"`
			} `yaml:"sasl"`
		} `yaml:"kafka"`
	} `yaml:"ingest"`
}
```

**环境变量覆盖（`ApplyDefaults()` / `Load()`）**：
- `AIGW_INGEST_GRPC_ENABLED`（`"true"` / `"false"`）
- `AIGW_KAFKA_ENABLED`（`"true"` / `"false"`）
- `AIGW_KAFKA_BROKERS`（逗号分隔）
- `AIGW_KAFKA_USAGE_TOPIC`、`AIGW_KAFKA_BILLING_TOPIC`
- `AIGW_KAFKA_USAGE_GROUP_ID`、`AIGW_KAFKA_BILLING_GROUP_ID`
- `AIGW_KAFKA_TLS_ENABLED`、`AIGW_KAFKA_TLS_CA_FILE`、`AIGW_KAFKA_TLS_CERT_FILE`、`AIGW_KAFKA_TLS_KEY_FILE`
- `AIGW_KAFKA_SASL_MECHANISM`、`AIGW_KAFKA_SASL_USERNAME_ENV`、`AIGW_KAFKA_SASL_PASSWORD_ENV`

> **Fail-Fast 约束**：当 `ingest.kafka.enabled == true` 且 `brokers` 为空，或启动时 Ping Kafka Broker 超时（默认 10s）时，控制面应立即报错退出，不静默降级（与 PostgreSQL `require: true` 一致）。

### 5.2 Kafka 消费者实现：新建 `aigw-control-plane/internal/ingest/kafka_consumer.go`

设计 `KafkaIngestRunner`，内部管理两个隔离的消费协程 + 一个共享 DLQ Producer：

1. **`runUsageLoop(ctx)`**：
   - 使用 `kgo.ConsumerGroup(cfg.UsageGroupID)`、`kgo.ConsumeTopics(cfg.UsageTopic)`、`kgo.DisableAutoCommit()`、`kgo.FetchMaxBytes(...)`。
   - 每次 `PollRecords(ctx, maxPollRecords)` 后按分区遍历：
     - 反序列化 `aigwv1.UsageReport`；
     - 校验必填字段（`event_id`、`request_uuid`）及可选 `NodeGrant` 校验；
     - 非法消息 → `sendToDLQ(ctx, cfg.UsageDLQTopic, rec, reason)`；
     - 合法消息 → `ledger.SaveUsageReport(ctx, rep)`；
     - 遇到 DB 临时错误 → 中断该分区后续记录的提交（已成功的前置记录可先 `CommitRecords`），sleep 退避后触发重新拉取。
2. **`runBillingLoop(ctx)`**：
   - 使用 `kgo.ConsumerGroup(cfg.BillingGroupID)`、`kgo.ConsumeTopics(cfg.BillingTopic)`、`kgo.DisableAutoCommit()`。
   - **严格保持单分区内顺序逐条消费**：调用 `ledger.ApplyBillingEvent(ctx, ev)`，处理 `conflict` 计数与 DLQ 逻辑。
   - **安全退出**：收到 `ctx.Done()` 时，停止拉取新批次，等正在执行的 PG 事务完成并 Commit Offset 后，再调用 `cl.Close()` 主动离组（触发优雅 Rebalance）。
3. **就绪探针联动（`/readyz`）**：
   - 暴露 `Healthy() bool` 给控制面 `/readyz`；若 Kafka Consumer 连续拉取报错超过阈值，将控制面标记为 NotReady 供 K8s 感知告警。

### 5.3 主入口接线：`aigw-control-plane/cmd/aigw-control-plane/main.go`

在 `if cfg.HasComponent("ingest")` 分支内：
- 当 `cfg.IngestGRPCEnabled()` 为 `true`（内存模式默认 `true`，Docker/K8s 纯 Kafka 模式可设为 `false`，灰度迁移期可同时 `true`）时，启动原有 `usageGRPCSrv` 和 `billingGRPCSrv`。
- 当 `cfg.Ingest.Kafka.Enabled` 为 `true` 时，初始化并启动 `kafkaRunner.Run(ctx)`；在优雅停机阶段调用 `kafkaRunner.Close(shutdownCtx)`。
- `reconcile.Sweeper` 保持不变，照常定时扫库完成 `EXPIRED` 标记和迟到 `UsageReport` 对账。

---

## 6. 三种部署模式的具体落地方案

### 6.1 模式一：本地内存模式（不走 Kafka）

- **现状保持完全兼容，零新增依赖**：
  - 控制面：`aigw-control-plane/configs/control-plane.yaml` 默认 `ingest.kafka.enabled: false`、`ingest.grpc_enabled: true`。
  - 数据面：`go-voy/configs/aigw-dev-bootstrap.yaml` 默认 `reporting.usage/billing` 走 `grpc_address: 127.0.0.1:18011/18012`。
- 启动方式与 [STARTUP_GUIDE.md](STARTUP_GUIDE.md) §3 完全一致，开发者本地只需 Go 环境即可秒启联调。

### 6.2 模式二：Docker Compose 单机部署模式（内置 KRaft Kafka）

更新 `aigw-control-plane/deploy/docker-compose.yml`（及同步 `go-voy/deploy/docker-compose.yml`）与 `go-voy/configs/docker-bootstrap.yaml`：

1. **新增单节点 KRaft Kafka 服务（官方镜像 `apache/kafka:3.9.0`）**：
   ```yaml
   kafka:
     image: apache/kafka:3.9.0
     networks:
       aigw-net:
         aliases:
           - kafka
     environment:
       KAFKA_NODE_ID: 1
       KAFKA_PROCESS_ROLES: broker,controller
       KAFKA_LISTENERS: PLAINTEXT://0.0.0.0:9092,CONTROLLER://0.0.0.0:9093
       KAFKA_ADVERTISED_LISTENERS: PLAINTEXT://kafka:9092
       KAFKA_CONTROLLER_LISTENER_NAMES: CONTROLLER
       KAFKA_LISTENER_SECURITY_PROTOCOL_MAP: CONTROLLER:PLAINTEXT,PLAINTEXT:PLAINTEXT
       KAFKA_CONTROLLER_QUORUM_VOTERS: 1@kafka:9093
       KAFKA_OFFSETS_TOPIC_REPLICATION_FACTOR: 1
       KAFKA_TRANSACTION_STATE_LOG_REPLICATION_FACTOR: 1
       KAFKA_TRANSACTION_STATE_LOG_MIN_ISR: 1
       KAFKA_AUTO_CREATE_TOPICS_ENABLE: "false"
       CLUSTER_ID: "4L6g3nShT-eMCtK--X86sw"
     volumes: ["kafka_data:/var/lib/kafka/data"]
     healthcheck:
       test: ["CMD-SHELL", "/opt/kafka/bin/kafka-topics.sh --bootstrap-server 127.0.0.1:9092 --list >/dev/null 2>&1"]
       interval: 5s
       timeout: 5s
       retries: 15
   ```
2. **新增一次性 Topic 初始化容器 `kafka-init`**：
   - `depends_on: kafka (service_healthy)`，自动幂等创建 `aigw.usage.v1`、`aigw.billing.v1`（各 3 分区，副本因子 1）以及两个 DLQ Topic（各 1 分区），执行完即退出。
3. **修改 `control-plane` 与 `govoy` 环境变量**：
   - `control-plane`：`depends_on` 增加 `kafka-init (service_completed_successfully)`；注入 `AIGW_KAFKA_ENABLED: "true"`、`AIGW_KAFKA_BROKERS: "kafka:9092"`、`AIGW_INGEST_GRPC_ENABLED: "false"`（如保留兼容可暂设 `"true"`）。
   - `govoy`：`depends_on` 增加 `kafka-init`；注入 `AIGW_REPORTING_BACKEND: "kafka"`、`AIGW_KAFKA_BROKERS: "kafka:9092"`，移除 `AIGW_USAGE_GRPC_ADDRESS` / `AIGW_BILLING_GRPC_ADDRESS`。
4. **更新 `go-voy/configs/docker-bootstrap.yaml`**：
   - 将 `ai_gateway.reporting.usage` / `billing` 切换为 `backend: kafka` + `kafka.brokers: ["kafka:9092"]`，保留 `outbox_dir: /var/lib/govoy/outbox/...`。

### 6.3 模式三：Kubernetes（Helm）生产部署模式（对接外部 Kafka）

对 `aigw-control-plane/deploy/helm/` 做如下改造（详细运维对接操作见配套文档 [K8S_KAFKA_INTEGRATION_GUIDE.md](K8S_KAFKA_INTEGRATION_GUIDE.md)）：

1. **`values.yaml` 新增顶级 `kafka` 配置段**：
   ```yaml
   kafka:
     enabled: true # K8s 生产默认对接外部 Kafka；若无 Kafka 集群可设 false 回退 gRPC
     brokers: []   # 必填，例如 ["kafka-0.kafka.svc.cluster.local:9092"]
     topics:
       usage: aigw.usage.v1
       billing: aigw.billing.v1
       usageDLQ: aigw.usage.dlq.v1
       billingDLQ: aigw.billing.dlq.v1
     consumerGroups:
       usage: aigw-control-plane-usage
       billing: aigw-control-plane-billing
     producer:
       usageRequiredAcks: leader
       billingRequiredAcks: all
       compression: snappy
     tls:
       enabled: false
       existingSecretName: "" # 含 ca.crt，以及 mTLS 时的 tls.crt / tls.key
       caKey: ca.crt
       certKey: tls.crt
       keyKey: tls.key
       insecureSkipVerify: false
     sasl:
       enabled: false
       mechanism: SCRAM-SHA-256 # PLAIN | SCRAM-SHA-256 | SCRAM-SHA-512
       existingSecretName: ""   # 含 username / password
       usernameKey: username
       passwordKey: password
   ```
   并在 `gateway` 下新增 `outbox` 卷配置（支持 `emptyDir` 或 `pvc`），避免高账务可靠性场景下容器重启丢失未发送 Outbox。
2. **模板改造清单**：
   - `templates/control-plane-configmap.yaml`：渲染 `ingest.kafka` 与 `ingest.grpc_enabled`。
   - `templates/control-plane-deployment.yaml`：按 `kafka.sasl.enabled` 注入 `AIGW_KAFKA_SASL_USERNAME`/`PASSWORD` Secret；按 `kafka.tls.enabled` 挂载 `/var/run/secrets/aigw/kafka-tls`。
   - `templates/gateway-configmap.yaml`：当 `.Values.kafka.enabled` 为 `true` 时，渲染 `backend: kafka` 及 `kafka:` 块；否则保留原有 `grpc_address` 渲染。
   - `templates/gateway-deployment.yaml`：注入 `AIGW_REPORTING_BACKEND`、`AIGW_KAFKA_BROKERS`、SASL Secret 环境变量及 TLS/Outbox 卷挂载；`kafka.enabled=true` 时不注入 `AIGW_USAGE_GRPC_ADDRESS`/`AIGW_BILLING_GRPC_ADDRESS`。

---

## 7. 监控指标与可观测性

| 所属组件 | 指标名 | 含义与告警建议 |
|---|---|---|
| 数据面 `go-voy` | `report.queue_depth.{usage\|billing}` | 本地 Outbox 积压条数（持续上涨说明 Kafka 写入异常） |
| 数据面 `go-voy` | `report.oldest_age_ms.{usage\|billing}` | 最旧未发送事件滞留时长（Billing > 60s 告警） |
| 数据面 `go-voy` | `report.dropped_total.{usage\|billing}` | Outbox 满队列丢弃计数（Billing > 0 立即 P1 告警） |
| 数据面 `go-voy` | `report.kafka_produce_error_total.{usage\|billing}` | Kafka Produce 失败次数 |
| 控制面 `aigw-control-plane` | `ingest.kafka_consumed_total.{usage\|billing}` | 消费入库条数 |
| 控制面 `aigw-control-plane` | `ingest.kafka_dlq_total.{usage\|billing}` | 写入 DLQ 的毒丸消息数（Billing DLQ > 0 立即告警） |
| 控制面 `aigw-control-plane` | `ingest.kafka_retry_total.{usage\|billing}` | PG 临时故障触发的消费重试次数 |
| 控制面 `aigw-control-plane` | `billing.finalize_conflict_total` | 账本状态机乱序/重复终态冲突次数 |
| Kafka 侧 | Consumer Group Lag | 监控 `aigw-control-plane-billing` 与 `aigw-control-plane-usage` 的分区 Lag |

---

## 8. 分阶段实施与验收清单

### 实施切片（建议按顺序 PR 合入）

1. **切片 K1（数据面 Kafka Reporter）**：
   - `go-voy` 引入 `franz-go`、`pkg/config` 扩展与校验、`pkg/report/kafka.go`、`pkg/server/runtime.go` 工厂切换、`govoy-agent` 适配。
2. **切片 K2（控制面 Kafka Consumer）**：
   - `aigw-control-plane` 引入 `franz-go`、`internal/config` 扩展、`internal/ingest/kafka_consumer.go`（含 DLQ、手动 Commit、优雅停机）、`cmd/aigw-control-plane/main.go` 接线。
3. **切片 K3（Docker Compose 与 Helm Chart）**：
   - 编排单机 KRaft Kafka + `kafka-init`；升级 Helm Chart 模板与 `values.yaml`；同步更新 [STARTUP_GUIDE.md](STARTUP_GUIDE.md)。

### 端到端验收标准（Definition of Done）

- [ ] **内存模式回归**：不启动 Kafka，按 [STARTUP_GUIDE.md](STARTUP_GUIDE.md) §3 启动，Usage 与 Billing 经 gRPC 正常落内存账本，现有 `go test ./...` 全部通过。
- [ ] **Docker Compose 单机验收**：`docker compose -f aigw-control-plane/deploy/docker-compose.yml up -d --build` 一键拉起后，发起真实对话请求，验证：
  - Kafka `aigw.usage.v1` 与 `aigw.billing.v1` 收到消息，且同一请求的 `RESERVE`/`SETTLE` 落在同一 Partition；
  - 控制面消费落入 PostgreSQL `usage_reports`、`billing_reservations`、`ledger_entries`，且 `LedgerSum == actual_micros`。
- [ ] **故障韧性验证**：
  - 停止 Kafka 容器 30 秒，线上 AI 请求转发不受阻塞，事件积压在 `govoy` 本地 `FileOutbox`；恢复 Kafka 后自动续传，零丢账。
  - 暂停 PostgreSQL 15 秒，控制面消费者不提交 offset；恢复 PG 后自动补齐入账且无重复扣费。
  - 手动向 `aigw.billing.v1` 注入一条损坏字节消息，验证该消息进入 `aigw.billing.dlq.v1` 且不阻塞后续正常账单消费。
- [ ] **Helm 渲染校验**：`helm template` 分别验证 `kafka.enabled=true`（含 TLS + SASL）和 `kafka.enabled=false`（回退 gRPC）两种渲染结果完全合法。
