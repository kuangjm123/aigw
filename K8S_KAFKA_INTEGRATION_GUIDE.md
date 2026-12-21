# Kubernetes 生产环境 Kafka 对接指南

> 适用范围：通过 Helm Chart（`aigw-control-plane/deploy/helm/`）部署 AI Gateway 并对接集群内或云上外部 Kafka。
> 实现架构详见：[KAFKA_IMPLEMENTATION_GUIDE.md](KAFKA_IMPLEMENTATION_GUIDE.md)。

---

## 1. 对接前须知（哪些走 Kafka，哪些走 gRPC）

对接外部 Kafka 后，AI Gateway 的网络链路分工如下：

| 链路 | 协议 | 目标组件 | 说明 |
|---|---|---|---|
| **Usage 上报** | Kafka Producer / Consumer | 外部 Kafka | 数据面写入 `aigw.usage.v1`，控制面消费入 PG |
| **Billing 账务事件** | Kafka Producer / Consumer | 外部 Kafka | 数据面写入 `aigw.billing.v1`（按 `reservation_id` 分区），控制面消费入 PG |
| **xDS / ADS 配置热下发** | gRPC（mTLS） | 控制面 `:18010` | **不变**，不走 Kafka |
| **SPIFFE CA 证书签发** | gRPC（TLS） | 控制面 `:18013` | **不变**，不走 Kafka |
| **实时限流与预扣** | Redis | 外部 Redis | **不变**，不走 Kafka |

---

## 2. 前置条件与 Kafka 侧准备工作

### 2.1 Kafka 版本要求

- Apache Kafka **3.0+**（推荐 3.6+ KRaft 模式），或兼容 Kafka 协议的托管服务：
  - **自建 K8s Kafka**：Strimzi Kafka Operator / Bitnami Kafka
  - **云托管 Kafka**：AWS MSK、Confluent Cloud、阿里云云消息队列 Kafka 版、腾讯云 CKafka

### 2.2 创建 Topic（必须关闭自动建 Topic 或提前预建）

请提前在 Kafka 集群中创建以下 4 个 Topic（生产环境建议 `replication-factor >= 3`，`min.insync.replicas >= 2`）：

```bash
BOOTSTRAP="kafka-bootstrap.kafka.svc.cluster.local:9092"

# 1. 调用明细与用量 Topic（7 天保留）
kafka-topics.sh --bootstrap-server "$BOOTSTRAP" --create --if-not-exists \
  --topic aigw.usage.v1 \
  --partitions 12 \
  --replication-factor 3 \
  --config retention.ms=604800000 \
  --config cleanup.policy=delete \
  --config min.insync.replicas=2

# 2. 账务状态事件 Topic（14 天保留，强持久）
kafka-topics.sh --bootstrap-server "$BOOTSTRAP" --create --if-not-exists \
  --topic aigw.billing.v1 \
  --partitions 12 \
  --replication-factor 3 \
  --config retention.ms=1209600000 \
  --config cleanup.policy=delete \
  --config min.insync.replicas=2

# 3. 死信 Topic（30 天保留，便于人工排查毒丸消息）
kafka-topics.sh --bootstrap-server "$BOOTSTRAP" --create --if-not-exists \
  --topic aigw.usage.dlq.v1 \
  --partitions 3 \
  --replication-factor 3 \
  --config retention.ms=2592000000

kafka-topics.sh --bootstrap-server "$BOOTSTRAP" --create --if-not-exists \
  --topic aigw.billing.dlq.v1 \
  --partitions 3 \
  --replication-factor 3 \
  --config retention.ms=2592000000
```

> **分区数规划建议**：
> - 控制面 `ingest` 副本数不应超过 `aigw.billing.v1` 的分区数（超出部分会处于空闲状态）。
> - `aigw.billing.v1` 严禁随意缩容分区或开启 `log.cleanup.policy=compact`（必须为 `delete`，否则会破坏同一 `reservation_id` 下的 `RESERVE` + `SETTLE` 事件完整性）。

### 2.3 Kafka ACL 最小权限清单（强烈建议按读写分离建账号）

如果 Kafka 开启了 ACL，建议为数据面与控制面分配最小权限（也可先共用同一账号，但生产推荐拆分）：

| 角色 / 账号 | 资源类型 | 资源名称 | 权限 | 用途 |
|---|---|---|---|---|
| 数据面 `govoy` | Topic | `aigw.usage.v1`, `aigw.billing.v1` | `WRITE`, `DESCRIBE` | 仅允许生产事件，禁止读取或删除 |
| 数据面 `govoy` | Cluster | `kafka-cluster` | `IDEMPOTENT_WRITE` | 开启幂等生产者所需 |
| 控制面 `aigw-control-plane` | Topic | `aigw.usage.v1`, `aigw.billing.v1` | `READ`, `DESCRIBE` | 消费事件入库 |
| 控制面 `aigw-control-plane` | Topic | `aigw.usage.dlq.v1`, `aigw.billing.dlq.v1` | `WRITE`, `DESCRIBE` | 投递不可恢复毒丸消息 |
| 控制面 `aigw-control-plane` | Group | `aigw-control-plane-usage`, `aigw-control-plane-billing` | `READ` | 提交消费组 Offset |

---

## 3. Kubernetes Secret 准备

假设部署命名空间为 `aigw-system`：

### 3.1 SASL 认证凭据 Secret（SCRAM-SHA-256 / SCRAM-SHA-512 / PLAIN）

```bash
kubectl create secret generic aigw-kafka-sasl \
  --namespace aigw-system \
  --from-literal=username='aigw-client' \
  --from-literal=password='<替换为真实密码>'
```

### 3.2 TLS / mTLS 证书 Secret

**场景 A：仅服务端 TLS 校验（如 SASL_SSL 连接云上 Kafka）**

```bash
kubectl create secret generic aigw-kafka-tls \
  --namespace aigw-system \
  --from-file=ca.crt=./kafka-ca.crt
```

**场景 B：双向 mTLS 认证（如 Strimzi `tls` 监听器或 AWS MSK mTLS）**

```bash
kubectl create secret generic aigw-kafka-tls \
  --namespace aigw-system \
  --from-file=ca.crt=./kafka-ca.crt \
  --from-file=tls.crt=./client.crt \
  --from-file=tls.key=./client.key
```

---

## 4. Helm 对接配置示例（`values-prod.yaml`）

### 4.1 标准生产配置（SASL_SSL + SCRAM-SHA-256）

```yaml
controlPlane:
  replicaCount: 2
  components:
    - api
    - ads
    - ingest
    - crd
  postgres:
    dsnSecretName: aigw-postgres-dsn
    dsnSecretKey: dsn
    require: true
  auth:
    allowInsecureDev: false
    allowRegistration: false
    existingSecretName: aigw-cp-secrets

gateway:
  replicaCount: 3
  redis:
    enabled: true
    address: "aigw-redis.aigw-system.svc.cluster.local:6379"
  outbox:
    # 生产高账务可靠性建议启用持久化卷或节点级本地卷，避免 Pod 突发重建丢失未 flush 事件
    persistence:
      enabled: true
      size: 2Gi
      storageClassName: ""

kafka:
  enabled: true
  brokers:
    - "kafka-0.kafka-headless.kafka.svc.cluster.local:9093"
    - "kafka-1.kafka-headless.kafka.svc.cluster.local:9093"
    - "kafka-2.kafka-headless.kafka.svc.cluster.local:9093"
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
    enabled: true
    existingSecretName: aigw-kafka-tls
    caKey: ca.crt
    # 仅启用 mTLS 时填写 certKey / keyKey，SASL_SSL 可留空
    certKey: ""
    keyKey: ""
  sasl:
    enabled: true
    mechanism: SCRAM-SHA-256
    existingSecretName: aigw-kafka-sasl
    usernameKey: username
    passwordKey: password
```

### 4.2 常见 Kafka 发行版差异速查

| Kafka 平台 | 典型认证方式 | 配置要点 |
|---|---|---|
| **Strimzi（K8s 内建）** | `TLS`（mTLS）或 `SCRAM-SHA-512` | CA 证书直接取 Strimzi 自动生成的 `<cluster>-cluster-ca-cert` Secret；客户端证书取 `KafkaUser` 生成的 Secret |
| **AWS MSK** | TLS + `SCRAM-SHA-512`（端口 `9096`） | `tls.enabled: true`（使用系统根证书时 `existingSecretName` 可留空），`sasl.mechanism: SCRAM-SHA-512` |
| **阿里云 Kafka / 腾讯云 CKafka** | VPC 内明文（`9092`）或 `SASL_SSL` + `PLAIN`/`SCRAM-SHA-256`（`9093`） | 确认安全组/NetworkPolicy 放通 `aigw-system` Pod 网段到所有 Broker 端口 |
| **测试集群无 Kafka（回退 gRPC）** | — | 将 `kafka.enabled: false`，网关自动恢复使用控制面 `18011/18012` gRPC 上报 |

### 4.3 安装 / 升级命令

```bash
helm upgrade --install aigw aigw-control-plane/deploy/helm \
  --namespace aigw-system --create-namespace \
  -f values-prod.yaml
```

---

## 5. 下游多方订阅接入说明（BI / 风控 / 审计）

当需要接入其他业务系统（如 ClickHouse 数仓、实时风控、SIEM 审计）共同消费同一份事件流时：

1. **必须创建独立的 Consumer Group**（例如 `bi-clickhouse-usage`、`risk-engine-billing`），严禁复用控制面的 `aigw-control-plane-*` 消费组名。
2. **协议定义文件**：直接使用 [go-voy/api/aigw/v1/report.proto](go-voy/api/aigw/v1/report.proto) 生成对应语言（Go / Java / Python / Rust）的 Protobuf 解码代码。
3. **幂等处理**：Kafka 投递语义为 **At-Least-Once**，所有下游消费方都必须以 `event_id` 作为去重幂等键，用 `request_uuid` 关联同一请求的 Usage 与 Billing 事件。
4. **隐私保障**：消息体中不包含 prompt/completion 原文、VirtualKey 明文或厂商 API Key，可直接供数仓与审计团队消费。

---

## 6. 上线验证与排障手册

### 6.1 连通性与端到端验证

```bash
# 1. 检查控制面与网关 Pod 均为 Running & Ready
kubectl get pods -n aigw-system

# 2. 检查网关本地 Outbox 与上报状态（确认 queue_depth 及时归零、dropped_total=0）
kubectl exec -n aigw-system deploy/aigw-gateway -- \
  wget -qO- http://127.0.0.1:9901/stats | grep -E "report\."

# 3. 发起 1 次测试推理请求后，检查 Kafka 消费组进度（LAG 应迅速回落至 0）
kafka-consumer-groups.sh --bootstrap-server "$BOOTSTRAP" \
  --describe --group aigw-control-plane-billing

kafka-consumer-groups.sh --bootstrap-server "$BOOTSTRAP" \
  --describe --group aigw-control-plane-usage

# 4. 在控制面 API 验证用量与账本已入库
kubectl exec -n aigw-system deploy/aigw-control-plane -- \
  wget -qO- http://127.0.0.1:18080/readyz
```

### 6.2 常见故障排查

| 现象 | 可能原因 | 排查与处置 |
|---|---|---|
| 控制面 Pod `CrashLoopBackOff` | `kafka.enabled=true` 但 Broker 地址不可达、TLS CA 不匹配或 SASL 认证失败 | 查看 `kubectl logs deploy/aigw-control-plane`，检查 NetworkPolicy、Secret key 名称与 `brokers` 端口 |
| 网关 `report.queue_depth.billing` 持续增长 | 数据面无法连接 Kafka、ACL 缺少 `WRITE`/`IDEMPOTENT_WRITE` 权限或 Topic 不存在 | 检查网关日志 `kafka produce` 报错；确认 `aigw.billing.v1` 已预建且 ACL 放行 |
| 控制面消费 Lag 持续堆积 | PostgreSQL 连接池打满或磁盘 IO 瓶颈，消费端按设计拒绝提交 offset | 检查 PG 连接数与慢查询，适当调大 `storage.postgres.max_open_conns` 或扩容控制面副本（不超过 Topic 分区数） |
| `aigw.billing.dlq.v1` 出现消息 | 消息格式损坏或开启 `require_node_auth` 后节点上报了未授权的 `team_id` | 读取 DLQ 消息的 `x-aigw-dlq-reason` Header 定位原因；修复后可手动重放 |

### 6.3 线上从 gRPC 平滑切到 Kafka 的灰度步骤

1. **阶段 1（控制面双收）**：先升级控制面，同时开启 `ingest.grpc_enabled: true` 与 `kafka.enabled: true`（PG 靠 `event_id` 天然幂等）。
2. **阶段 2（数据面分批切流）**：滚动更新网关启用 `kafka.enabled: true`（单节点禁止双写）；观察 Outbox 清空及 Kafka Consumer Lag 正常。
3. **阶段 3（收口下线 gRPC Ingest）**：确认控制面 `18011/18012` gRPC 流量归零并稳定观察 24 小时后，将控制面 `ingest.grpc_enabled` 设为 `false`。
