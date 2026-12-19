# AIGW 架构评审、开源对标与演进建议文档

> **评审范围**：`aigw` 父仓库及双子模块 [`go-voy`](file:///c:/repository/aigw/go-voy)（数据面）与 [`aigw-control-plane`](file:///c:/repository/aigw/aigw-control-plane)（控制面）  
> **参考开源基线**：Envoy AI Gateway (Agent Router)、Higress、LiteLLM、Bifrost、Kong AI Gateway / Portkey、One-API / New-API、Kubernetes Gateway API Inference Extension、OpenTelemetry GenAI Semantic Conventions  
> **文档目标**：客观评估当前工程实现，系统性暴露代码级生产隐患与架构短板，结合业界最佳实践给出可落地的改进创意与分阶段路线图。

---

## 目录

1. [总体评价：工程亮点与核心定位](#1-总体评价工程亮点与核心定位)
2. [主流开源 AI Gateway 横向对标](#2-主流开源-ai-gateway-横向对标)
3. [当前实现的代码级缺陷与生产隐患（P0/P1 止血清单）](#3-当前实现的代码级缺陷与生产隐患p0p1-止血清单)
4. [架构级改进主意与演进建议（8 大核心方向）](#4-架构级改进主意与演进建议8-大核心方向)
5. [分阶段落地路线图（M7–M10 建议）](#5-分阶段落地路线图m7m10-建议)

---

## 1. 总体评价：工程亮点与核心定位

### 1.1 已经建立的扎实工程底座

在同类自研 AI Gateway 项目中，当前 `aigw` 的顶层架构约束与工程洁癖非常突出，很多设计已经优于多数早期开源实现：

| 维度 | 当前项目的显著亮点 |
|---|---|
| **控制面/数据面解耦** | 严格践行“数据面零 DB 直连”，通过标准 Envoy v3 SotW ADS 下发 CDS/EDS/RDS/SDS + 6 类 `govoy.aigw.v1` 资源，具备 Make-Before-Break 热更新与 NACK 熔断机制。 |
| **金融级计费底盘** | 全链路采用 `int64` micros 整数计费（杜绝 `float64` 精度误差）、显式预扣状态机（`RESERVE -> SETTLE / RELEASE / UNKNOWN / EXPIRE / ADJUST`）、基于 `event_id` 的幂等双分录账本，并严格禁止流式首字节后 Fallback（防重复计费与内容拼错）。 |
| **安全基线意识** | VirtualKey 采用 `<key_id>.<secret>` + `HMAC-SHA256` 常量时间校验，明文不落库不入日志；SDS 显式禁用 `DataSource_Filename` 防任意文件读取；下游凭据在向上游转发前彻底剥离；数据面与控制面预留 mTLS + SPIFFE + `NodeGrant` 模型。 |
| **跨协议 IR 抽象** | 内置 `third_party/aiconv` 统一中间表示（IR），完整考虑了 ToolCall 拆包修复、Thinking/Reasoning 签名透传、多协议流式转换。 |
| **极简依赖与交付** | 核心依赖极少、编译产物轻量，具备 All-in-One、Docker Compose、Helm Chart 多形态部署骨架。 |

### 1.2 核心诊断结论

> **一句话定性**：项目拥有“准基础设施级”的骨架与契约设计，但目前处于**“架构蓝图领先于细节落地”**的阶段——在**生产级代码健壮性**（存在多处可导致租户越权、计费错误、热路径锁死的 P0 缺陷）、**现代 LLM 计费与推理调度语义**、**云原生与 Agent/MCP 生态**、以及**开箱即用的可观测性与控制台体验**四个维度上，距离可对外生产交付仍有明显断层。

---

## 2. 主流开源 AI Gateway 横向对标

业界开源 AI Gateway 已分化为三类流派：**云原生基础设施代理派**（Envoy AI Gateway、Higress）、**高性能编译网关派**（Bifrost）、**应用与开发者体验派**（LiteLLM、Portkey、One-API/New-API）。下表将 `aigw` 与它们做逐维对标：

| 能力维度 | **AIGW（当前）** | **Envoy AI Gateway (Agent Router)** | **Higress (Envoy+Istio)** | **Bifrost (Go)** | **LiteLLM (Python)** | **Kong AI / Portkey** | **One-API / New-API** |
|---|---|---|---|---|---|---|---|
| **核心技术栈** | 纯 Go 仿 Envoy 数据面 + Go/PG 控制面 | C++ Envoy + Go 控制面 (`ext_proc`) | C++ Envoy + Go/Istio + WASM | 纯 Go 高性能代理 | Python / FastAPI + Prisma/PG | OpenResty/Nginx 或 TS 核心 | Go (Gin) + DB |
| **协议与厂商覆盖** | 3 种（OpenAI Chat/Responses、Anthropic；`aiconv` 内置 Gemini/Ollama 未暴露） | OpenAI / Anthropic / Bedrock / GCP Vertex / Azure | 30+ 国内外大模型统一代理 | 15+ 厂商 + OpenAI/Anthropic 兼容 | **100+ 厂商**（含全套多模态） | 40+ 厂商（含云厂商 IAM） | 40+ 厂商（深度适配国内模型） |
| **非 Chat 端点** | 仅对话 + 本地 `/models` | Chat / Embeddings / MCP | Chat / Embeddings / 音频 / MCP | Chat / Embeddings / Audio / MCP | 全覆盖（Embedding/Image/Audio/Batch/Realtime） | 全覆盖 | Chat / Embedding / Image / Audio / Rerank |
| **现代计费精度** | 仅基础 `prompt/completion`（且定价表未按模型查、未接入控制面） | Token 统计 + 自定义计费扩展 | Token 统计 + 配额 | Token 统计 + 成本追踪 | **精细化定价**（Prompt Cache 读写、Reasoning、图片、阶梯价） | 精细化成本 + 缓存节省统计 | 模型倍率 / 分组定价 / 充值额度 |
| **智能路由与推理调度** | WRR/随机、本地内存冷却、首字节前 Fallback | **Gateway API Inference Extension**（KV-Cache 亲和 / 队列深度 / EPP） | 权重/Fallback/语义路由/模型映射 | 自适应延迟路由 / Fallback | 延迟最低 / 成本最低 / 使用率最低 / 权重 | 语义路由 / 延迟路由 / 金丝雀 | 权重 / 优先级 / 自动渠道测活禁用 |
| **缓存能力** | 无 | 可通过插件/扩展集成 | 原生 AI Cache（Redis/DashVector 语义缓存） | **原生语义缓存** | Redis 精确缓存 + 语义缓存 | **原生精确 + 语义缓存** | 无 / 基础缓存 |
| **安全护栏（Guardrails）** | 无（仅 SSRF/大小/深度边界） | `ext_proc` 外接 Model Armor / ShieldGemma | **原生 AI Security Guard**（内容安全/脱敏） | 护栏钩子 + 企业级护栏 | 集成 Lakera / Presidio / Bedrock Guardrails / Llama Guard | **原生 PII 双向脱敏 / Prompt Injection 检测** | 敏感词过滤 |
| **MCP / Agent 治理** | 无 | **原生 MCP Gateway**（按上下文过滤 `tools/list`） | **原生 MCP Server 托管与 REST→MCP 转换** | **原生 MCP Gateway** | MCP Gateway + Tool 权限管控 | MCP & A2A 流量治理 | 较少 |
| **可观测性** | 内存 JSON `/stats`（无分桶/分位数）、无 OTel、TTFT 字段死代码 | **原生 OTel GenAI SemConv** + Prometheus + Tracing | Prometheus + SkyWalking/OTel + AI 指标大盘 | Prometheus + OTel | OTel + Langfuse / Helicone / Datadog 等 20+ 回调 | **原生 OTLP `gen_ai.*`** + 完整 Trace | 内置调用明细与消费日志表 |
| **K8s 标准化** | 自研 `aigw.govoy.io` CRD（清单残缺）；Gateway API 为死代码 | **100% Gateway API + Inference Extension** | Ingress + Gateway API + WASMPlugin | K8s 部署（偏应用层配置） | Helm（无 CRD 控制器） | Kong CRD + Gateway API | 传统容器部署 |
| **控制台与 DX** | 1000 行原生 HTML；无监控大盘、无 Playground、无策略编辑页 | 偏向 GitOps/K8s YAML | Higress Console（路由/插件/MCP 编排） | 现代 UI + 指标监控 | **完整 Admin UI**（预算/日志/Playground/SSO） | 企业级控制台 + Prompt 管理 | **极低门槛开箱即用 UI** |

---

## 3. 当前实现的代码级缺陷与生产隐患（P0/P1 止血清单）

以下问题全部来自对源码的逐行核查，**在进入任何新特性开发前，建议优先修复 P0 级问题**。

### 3.1 P0：安全与多租户隔离漏洞

1. **团队 BYOK 私有密钥跨租户泄露（严重隔离击穿）**
   - **位置**：[providers.go](file:///c:/repository/aigw/aigw-control-plane/internal/adminapi/providers.go#L467-L482)
   - **问题**：团队通过 `POST /api/v1/teams/{team_id}/providers` 创建的私有 BYOK Provider，会被直接合并进全局共享的 `"chat"` (`/v1`) 路由的 `model_routes` 中，甚至在满足条件时覆盖全局默认 `provider_pool`。任何其他团队只要请求同名模型，都会被路由到该团队的私有厂商 API Key 上产生扣费。
   - **修复**：路由/模型映射必须引入租户维度（如按 `team_id` 隔离的 ModelRoute / Team-scoped Route 或数据面按 `identity.team_id` 解析优先命中团队私有池再回退平台公共池）。

2. **默认 TrustPolicy 下全量密钥广播给所有数据面节点**
   - **位置**：[authz.go](file:///c:/repository/aigw/aigw-control-plane/internal/xds/authz.go#L150-L176)、[compiler.go](file:///c:/repository/aigw/aigw-control-plane/internal/compiler/compiler.go#L316-L321)
   - **问题**：当 `node_grants` 为空或命中默认 CA `AllowSameCA: true` 时，`resolveNodeGrantWithPolicy` 返回 `grant = nil`，导致 `compiler.go` 跳过 `if grant != nil` 裁剪逻辑，将 PostgreSQL 中**所有租户的厂商 API Key、全部 TLS 私钥与 VK HMAC 密钥**解密并下发给任意连接的数据面节点，直接违背架构铁律 #3/#4。
   - **修复**：默认改为显式最小权限（无显式 `NodeGrant` 时禁止下发任何租户密钥，仅允许在明确 `dev_allow_wildcard_secrets: true` 下放行）。

3. **数据面快照无 VirtualKey 时鉴权完全旁路**
   - **位置**：[filter.go](file:///c:/repository/aigw/go-voy/pkg/filter/http/aigw/filter.go#L138)、[server.go](file:///c:/repository/aigw/go-voy/pkg/server/server.go#L432)
   - **问题**：鉴权判断条件为 `if f.deps.RequireAuth || len(snap.VirtualKeys) > 0`，但 `server.go` 从未将 `RequireAuth` 设为 `true`。一旦控制面刚初始化或某个 `NodeGrant` 裁剪后该节点下发了 0 个 VK，所有 AI 路由将变成无鉴权公开代理！
   - **修复**：AI 路由默认强制 `RequireAuth = true`（Fail-Closed），仅当路由显式配置 `allow_anonymous: true` 时才放行。

4. **控制面管理接口 RBAC 缺口与开放注册风险**
   - **位置**：[server.go](file:///c:/repository/aigw/aigw-control-plane/internal/adminapi/server.go#L135)、[server.go](file:///c:/repository/aigw/aigw-control-plane/internal/adminapi/server.go#L204)、[server.go](file:///c:/repository/aigw/aigw-control-plane/internal/adminapi/server.go#L897-L1140)
   - **问题**：① `POST /api/v1/auth/register` 对外完全开放且无限流；② `GET /clusters`、`/provider-pools`、`/routes`、`/fallback-policies` 等全局读接口未校验 `requirePlatformAdmin`，任意注册用户可枚举全平台拓扑；③ `cp_api_tokens.scopes` 仅存储未在任何 Handler 中校验；④ `POST/PUT/DELETE` 底层资源接口硬编码审计操作人为 `"admin"` 且遗漏 `recordAudit()`；⑤ JWT 签名密钥直接复用了 `AIGW_ADMIN_TOKEN`，未设置时每进程随机生成导致多副本/重启全部失效（[main.go](file:///c:/repository/aigw/aigw-control-plane/cmd/aigw-control-plane/main.go#L221-L222)）。

5. **K8s Projected ServiceAccount Token 过期导致 CA 认证 1 小时后永久瘫痪**
   - **位置**：[main.go](file:///c:/repository/aigw/aigw-control-plane/cmd/aigw-control-plane/main.go#L290-L303)、[control-plane-rbac.yaml](file:///c:/repository/aigw/aigw-control-plane/deploy/helm/templates/control-plane-rbac.yaml#L19-L21)
   - **问题**：控制面仅在启动时读取一次 `/var/run/secrets/kubernetes.io/serviceaccount/token` 存为静态字符串；现代 K8s 投射令牌约 1 小时轮换过期，导致新数据面节点签发证书永久返回 `401`。同时 Helm 模板把集群级资源 `authentication.k8s.io/tokenreviews` 错放在命名空间 `Role` 而非 `ClusterRole` 中，K8s 下会直接 `403`。
   - **修复**：复用 `k8s.io/client-go` 自带的周期令牌重读 Transport（`rest.InClusterConfig()`），并将 `tokenreviews` 迁至 `ClusterRole`。

6. **拨号期缺失 DNS Rebinding SSRF 校验**
   - **位置**：[cluster.go](file:///c:/repository/aigw/go-voy/pkg/upstream/cluster.go#L136)
   - **问题**：SSRF 校验仅在配置解析期检查字面量 IP 与域名后缀，未在 `DialContext` 解析出目标 IP 后再次拦截私网/回环/云元数据网段（`169.254.169.254`），易受 DNS Rebinding 攻击。

---

### 3.2 P0：计费正确性、持久化与部署断层

1. **定价查询忽略 `upstream_model`，且定价表为空壳**
   - **位置**：[pricing.go](file:///c:/repository/aigw/go-voy/pkg/controlplane/ledger/pricing.go#L23-L27)、[postgres.go](file:///c:/repository/aigw/go-voy/pkg/controlplane/ledger/postgres.go#L275-L280)、[usage.go](file:///c:/repository/aigw/go-voy/pkg/aigw/usage.go#L16)
   - **问题**：① 账本查询 SQL 为 `WHERE pricing_version=$1 AND provider=$2 LIMIT 1`，完全忽略了 `upstream_model`（`BillingEvent` Proto 中甚至缺少 `upstream_model` 字段！），导致同一厂商下的 `gpt-4o-mini` 和 `gpt-4o` 按随机某一条模型单价计费；② `aigw-control-plane` 中从未提供写入/管理 `pricing_rules` 的入口；③ 数据面将 `UNIT_MICROS` 硬编码为 `DefaultMicrosPerToken = 10`（输入输出同价、不区分模型）。

2. **`aigw-console` 独立进程密钥环隔离 & 双内存库分裂**
   - **位置**：[main.go](file:///c:/repository/aigw/aigw-control-plane/cmd/aigw-console/main.go#L53)、[all-in-one-entrypoint.sh](file:///c:/repository/aigw/deploy/all-in-one-entrypoint.sh#L10-L24)
   - **问题**：① `aigw-console` 硬编码调用 `crypto.NewEphemeralKeyRing()`，即使与 `aigw-control-plane` 共用同一个 PostgreSQL，控制台加密写入的厂商 Key 控制面根本无法解密；② All-in-One 镜像在不设 PG DSN 时同时拉起两个内存模式进程，用户在 `:18081` 配的所有数据永远无法下发给 `:18080` 和 `govoy`。

3. **Helm 与 CRD 清单无法直接投入生产**
   - **位置**：[aigw-crds.yaml](file:///c:/repository/aigw/aigw-control-plane/deploy/helm/crds/aigw-crds.yaml)、[values.yaml](file:///c:/repository/aigw/aigw-control-plane/deploy/helm/values.yaml#L18-L42)、[gateway-configmap.yaml](file:///c:/repository/aigw/aigw-control-plane/deploy/helm/templates/gateway-configmap.yaml#L39-L46)
   - **问题**：① `aigw-crds.yaml` 仅包含 4 个 CRD，缺失控制器监听的 `AiFallbackPolicy`、`AiRateLimitPolicy`、`AiQuotaPolicy`、`AiNodeGrant`，却塞了 3 份重复的未监听 `RegistryBridge`/`WasmPlugin`；② Helm 默认 `controlPlane.ca.enabled=true`（服务端强制 mTLS），但 `gateway-configmap.yaml` 对 ADS/Usage/Billing 硬编码 `insecure: true`，默认安装即握手失败；③ CRD Controller 任意事件触发全量重协调且 `ReconcileSecretBinding` 每次无条件 `ActiveVersion + 1` 重新加密并触发全集群 xDS Reload 风暴（[reconciler.go](file:///c:/repository/aigw/aigw-control-plane/internal/crd/reconciler.go#L166-L198)）。

4. **PostgreSQL 配置回滚为未实现桩代码**
   - **位置**：[store.go](file:///c:/repository/aigw/aigw-control-plane/internal/store/postgres/store.go#L1844-L1846)
   - **问题**：控制台和 `aigwctl` 均暴露了版本回滚功能，但 Postgres 版 `bumpRevisionTx` 从未持久化 `snapshot_bundle_json`，`RollbackToRevision` 直接返回 `ErrNotFound`。

---

### 3.3 P1：数据面稳定性、语义 Bug 与热路径性能瓶颈

| 类别 | 位置 | 具体问题与影响 |
|---|---|---|
| **热路径同步 `fsync()`** | [outbox.go](file:///c:/repository/aigw/go-voy/pkg/report/outbox.go#L166-L212)、[filter.go](file:///c:/repository/aigw/go-voy/pkg/filter/http/aigw/filter.go#L361) | 每次 AI 请求在 `DecodeData` (`RESERVE`) 和 `finalize` (`SETTLE`) 各持全局锁执行一次同步磁盘 `fsync`，吞吐被单核串行磁盘 IOPS 锁死；且队列满时直接淘汰旧账务事件，违反“绝不丢账”契约。 |
| **策略拒绝审计失真** | [filter.go](file:///c:/repository/aigw/go-voy/pkg/filter/http/aigw/filter.go#L263-L341) | 限流/配额拒绝分支先调用 `f.finalize()` 再调用 `f.sendAIError()`，`sync.Once` 导致所有 429/503 的 `UsageReport` 中 `response_code=0, failure_reason=""`。 |
| **Redis 客户端多处缺陷** | [resp.go](file:///c:/repository/aigw/go-voy/pkg/policy/resp.go#L58-L122)、[scripts.go](file:///c:/repository/aigw/go-voy/pkg/policy/scripts.go#L38-L173) | ① 开启 `tls_ca_file` 时因未填 `ServerName` 必失败；② `ctx.Done()` 监听协程未 `join` 即归还连接到空闲池，会误杀后续复用该连接的请求；③ 多键 Lua 无 `{hashtag}` 不支持 Redis Cluster，且每次发全量 `EVAL` 无 `EVALSHA`；④ 并发租约 60s 硬超时无心跳续期，慢推理/长流式请求中途丢槽位。 |
| **xDS 版本抖动与放大** | [compiler.go](file:///c:/repository/aigw/aigw-control-plane/internal/compiler/compiler.go#L580-L591)、[server.go](file:///c:/repository/aigw/aigw-control-plane/internal/xds/server.go#L132-L185) | ① `RequestHeadersToAdd`/`ResponseHeadersToAdd` 遍历无序 map 导致 RDS 内容哈希每次随机变化、触发无休止重推；② 每次变更对 `N` 个节点重复全库查询/解密/编码（无同组 Snapshot 共享）；③ 每次 ACK 同步写 PG（`10×N` 写放大）。 |
| **路由/LB/探活缺陷** | [provider.go](file:///c:/repository/aigw/go-voy/pkg/aigw/provider.go#L98-L171)、[loadbalancer.go](file:///c:/repository/aigw/go-voy/pkg/upstream/loadbalancer.go#L31-L78)、[health_check.go](file:///c:/repository/aigw/go-voy/pkg/upstream/health_check.go#L132-L152) | ① 全冷却时返回 `nil` (503) 与注释相反；WRR 非平滑；② 上游 LB 忽略 `Host.Weight`；③ 明文 HTTP 探活拨错了域名而非 `host.Address`，TLS 探活每次新建 `Transport`；④ `STRICT_DNS` 不定期刷新；⑤ 无真正熔断（超连接数只阻塞等待直到超时）。 |
| **网络/内存热路径损耗** | [host.go](file:///c:/repository/aigw/go-voy/pkg/upstream/host.go#L44-L273)、[conn_manager.go](file:///c:/repository/aigw/go-voy/pkg/hcm/conn_manager.go#L79-L313)、[local.go](file:///c:/repository/aigw/go-voy/pkg/policy/local.go#L14-L16) | ① 上游仅支持 HTTP/1.1 且响应体被 `ReadAll` 拷贝两次；② 流式 SSE 每 4KB 多次切片拷贝，跨协议时 `SSEParser` 与 `aiconv` 双重解析；③ `localLimiter` 桶 map 永不淘汰造成内存泄漏；④ `stats.Registry.Counter()` 热路径持全局写锁。 |
| **大量未接线“死代码”** | 见全库 | `LDS` 未订阅、`DynamicPipeline` 插件链未接线、`gatewayir` 与 `registry` 仅在单测中调用、`FirstTokenAt/LastTokenAt` 未上报、`VirtualKey.ExpiresAt` 未编译、`aiconv` 已实现 Gemini/Ollama 却未暴露、`govoy-agent` `/stats/prometheus` 输出非法 Prometheus 格式。 |

---

## 4. 架构级改进主意与演进建议（8 大核心方向）

结合市面开源项目的成功经验与 `aigw` 自身“纯 Go + xDS + 严控计费”的基因，以下是 **8 个高杠杆的架构改进主意**：

---

### 主意 1：重新划定数据面边界——“用 Go 标准传输层替代手写 HTTP 代理，或演进为双引擎控制面”

**现状反思**：`go-voy` 花了大量精力手写了一套仿 Envoy 的 HTTP/1.1 解析器（`pkg/hcm/codec.go`）、手工连接池（`pkg/upstream/host.go`）、手工 H2 桥接（`pkg/h2/server.go`，目前还绕过了 `FilterChainManager`）。这类底层网络轮子投入产出比极低，却持续制造微妙 Bug（上游缺 HTTP/2 多路复用、双倍 Body 拷贝、无 DNS 刷新、无真正熔断器）。

**更好的主意（二选一或分步演进）**：
1. **方案 A（推荐近期落地，对标 Bifrost）——数据面网络底座“减负提质”**：
   - 保留 `go-voy` 的无状态 xDS 架构、热加载模型、`aigw` Filter、协议转换与策略引擎；
   - 将底层 `pkg/hcm` + `pkg/h2` + `pkg/upstream/host.go` 替换为 Go 标准库 `net/http.Server`（原生支持 H1/H2/未来 H3、优雅停机、慢连接防护）+ 自定义 `http.Transport`（原生支持上游 HTTP/2 复用、TLS Session 复用、连接池、拨号期 `Control` 钩子做 DNS-Rebinding SSRF 防护、流式零双拷贝 `io.CopyBuffer` 池化复用）。
   - **收益**：删掉数千行脆弱的底层字节解析代码，立刻获得更稳的 H2/TLS 性能与更低的维护成本，把工程精力 100% 聚焦在 AI 语义层。
2. **方案 B（中长期云原生路线，对标 Envoy AI Gateway）——控制面彻底解耦**：
   - 将 `api/aigw/v1` 拆成独立 Go Module，彻底移除 `replace go-voy => ../go-voy` 和 `go-voy/pkg/controlplane` 重复代码；
   - 让 `aigw-control-plane` 同时能驱动轻量纯 Go 数据面（中小规模/边缘/非 K8s）和原生 **Envoy + `ext_proc`**（超大规模/复用企业既有 Envoy 基础设施）。

---

### 主意 2：升级 Tokenomics 2.0——精细化计费、准确预估与预算闭环

当前 `report.proto` 只统计 `prompt_tokens` / `completion_tokens`，这在 2024 年勉强够用，但在 2025–2026 年的 LLM 计费体系下会产生 **30%–90% 的账单误差**。

**具体改进方案**：
1. **扩展 `UsageReport` / `BillingEvent` 与 `PricingRule`**：
   - 透传 `aiconv` 已解析好的精细字段：`cached_input_tokens`（Cache Read）、`cache_creation_tokens`（含 5m / 1h 写入分级）、`reasoning_tokens`（深度思考 token）、`audio_input/output_tokens`、`image_tokens`；
   - 在 `BillingEvent` 中补齐 `upstream_model` 字段；`PricingRule` 支持按 `(pricing_version, provider, upstream_model)` 精确匹配，支持**长上下文阶梯定价**（如 prompt > 128K/200K 切换高价档）与模型价格表内置种子库（参考 LiteLLM `model_prices_and_context_window.json` 定期同步）。
2. **修复流式 Usage 获取与估算精度**：
   - 对 OpenAI Chat 同协议透传流式请求，默认自动注入 `stream_options: {"include_usage": true}`（可按 Provider 配置开关，兼容不支持该字段的旧上游）；
   - 估算器补全 OpenAI Responses API 的 `input`/`max_output_tokens`；对请求体中的 **Base64 图片/文件剥离后再按瓦片或固定 token 估算**，避免一张 2MB Base64 图被 `bytes/4` 误算成 50 万 token 触发误限流；可选集成轻量纯 Go BPE 估算（如 `tiktoken-go` 或按 CJK/ASCII 字符集加权启发式）。
3. **热路径 Outbox Group Commit + 限流算法升级**：
   - Billing Outbox 改为 **内存无锁/有界队列 + 后台 Group Commit 刷盘**（如每 20ms 或攒满 64 条执行一次 `fsync`），同时用背压拒绝（503）替代静默丢弃旧账单；
   - Redis 限流从“60s 固定窗口”升级为 **GCRA / 滑动窗口** 消除边界 2x 突发，所有 Lua 键加 `{scope_key}` Hash Tag 兼容 Redis Cluster，预加载 `SCRIPT LOAD` + `EVALSHA`，并对并发租约增加后台 Heartbeat 续期。
4. **打通“多级预算 + 对账回写”闭环**：
   - 支持 **Org → Team → Member → VirtualKey** 多级嵌套预算；
   - 控制面 `Reconciler` 完成 `EXPIRE` / `ADJUST` 或管理员充值/调账后，通过控制面主动写 Redis（或下发版本号）同步校准数据面配额水位；触发 `soft_limit` 时推送 Webhook / Slack / 企微 / 飞书告警。

---

### 主意 3：补齐协议矩阵并引入 MCP Gateway（拥抱 Agentic 时代）

今天 AI Gateway 服务的对象已经从“单轮 Chat 对话”全面转向**多步工具调用的 AI Agent**。Envoy AI Gateway、Higress、Bifrost 都已把 **MCP Gateway** 作为一等能力。

**具体改进方案**：
1. **快速收割已有资产（低成本高回报）**：
   - 将 `third_party/aiconv` 中已实现但未暴露的 **Google Gemini** 与 **Ollama** 正式接入 `ApiStyle` 与 `pkg/aigw/codec`；
   - 补齐云厂商鉴权插件：**AWS Bedrock (SigV4)**、**Google Vertex AI (OAuth2/ADC)**、**Azure OpenAI (Deployment URL 模板 + Entra ID)**；
   - 补齐**跨协议错误体翻译**（如上游 Anthropic 429/400 错误按 OpenAI Error Schema 返回给 OpenAI SDK 客户端）。
2. **扩展多模态与非对话端点**：
   - 按优先级补齐 `/v1/embeddings`（纯 `prompt_tokens` 计费）、`/v1/rerank`、`/v1/images/generations`（按张数/分辨率计费）、`/v1/audio/transcriptions` & `/speech`（按时长/字符计费）、`/v1/realtime`（WebSocket 代理）。
3. **原生内置 MCP Gateway 模块**：
   - 复用现有 `VirtualKey` + `TeamMember` + `AuditLog` 体系，增加 `McpServer` 与 `McpToolPolicy` 配置资源；
   - 数据面统一代理下游 Agent 的 Streamable HTTP / SSE MCP 请求：在 `tools/list` 阶段按调用方身份动态裁剪可见工具列表，在 `tools/call` 阶段做细粒度 RBAC 鉴权、参数脱敏、超时熔断与调用审计；
   - 进阶能力（参考 Higress）：支持将企业内部存量 REST/OpenAPI 服务通过声明式配置自动包装为标准 MCP Server。

---

### 主意 4：从“静态权重路由”跃升至“AI-Native 智能与推理感知路由”

当前 `ProviderPool` 仅支持 WRR/Random 和本地内存冷却，在多渠道混用和自托管推理场景下利用率很低。

**具体改进方案**：
1. **商业 API 多渠道智能调度**：
   - **平滑加权轮询 (SWRR)** 修复连续打满同一目标的缺陷；
   - **EWMA TTFT / TPOT / 成功率感知路由**（参考 LiteLLM / Bifrost）：实时追踪每个 `(pool, target, model)` 的首字延迟与生成速率，自动将流量倾斜给最健康、最快的渠道，并在错误率飙升时触发真正熔断与半开探测；
   - **分布式共享冷却**：将 429/配额耗尽冷却状态写入 Redis（轻量 Key+TTL），一个副本撞到 429 后全集群立即避让，而非每个副本各自试错一次；
   - **尾延迟对冲（Speculative Hedging）**：对高优先级 SLA 路由，若主上游超过 `hedge_delay`（如 P95 TTFT）未吐首字，自动并发探针发往备选目标，取先到者并取消慢请求（需配置成本预算上限）。
2. **自托管 GPU 推理调度（对标 Gateway API Inference Extension）**：
   - 针对内部部署的 vLLM / SGLang / TensorRT-LLM 集群，新增 **KV-Cache 前缀亲和负载均衡**：提取 `messages[0..k]`（System Prompt + 历史前缀）的语义/字节哈希，用一致性哈希（Bounded-Load Consistent Hashing）把同前缀请求粘滞到已有热 KV-Cache 的 GPU Pod，显著降低 TTFT 与显存重算；
   - 采集推理引擎暴露的 `/metrics`（等待队列长度 `num_requests_waiting`、KV Cache 使用率、已加载 LoRA 列表），实现推理负载感知选点。
3. **精确缓存 + 语义缓存（Semantic Caching）**：
   - 在 `aigw` Filter 中提供可插拔缓存层：对 `temperature == 0` 的确定性请求先走 Redis **精确哈希缓存**；对高频问答场景提供可选 **语义缓存**（调用轻量 Embedding 模型 + Redis Vector / pgvector 检索余弦相似度 > 阈值直接返回，按 `team_id` 严格隔离命名空间并记录 `cache_hit` 节省成本指标）。

---

### 主意 5：构建可插拔的 AI 安全护栏（Guardrails）与企业级密钥治理

金融、政务与中大型企业采购 AI Gateway 时，**内容安全与数据防泄漏（DLP）**往往是一票否决项。

**具体改进方案**：
1. **盘活并升级 `DynamicPipeline` 为 AI Hook / `ext_proc` 插件链**：
   - 现有 `pkg/http/pipeline.go` 已经设计了三层（Global / Domain / Route）插件骨架但未接线。建议将其扩展为 AI 生命周期钩子：`PreAuth` → `PrePrompt`（审查/改写输入）→ `OnStreamChunk`（滑动窗口审查流式输出）→ `PostResponse`；
   - 同时支持 **原生标准 Envoy `ext_proc` gRPC 协议**，让用户无需修改 `go-voy` 源码，即可用 Python/Go 外接开源安全模型（Llama Guard、ShieldGemma、Microsoft Presidio PII 识别）或企业内部风控服务。
2. **内建轻量级高频安全策略**：
   - **PII 双向脱敏**：请求侧识别手机号/身份证/银行卡/邮箱/内部密钥正则，替换为占位符 `<PII_PHONE_1>` 并暂存于请求上下文，流式/非流式响应侧再按需还原；
   - **Prompt 边界治理**：按团队强制注入安全 System Prompt、禁止特定危险工具调用、限制单次 `max_tokens` 与上下文窗口上限。
3. **企业级密钥管理升级**：
   - 从单主密钥直加密升级为 **信封加密（Envelope Encryption: KEK + DEK）**，对接 AWS KMS / GCP KMS / HashiCorp Vault / K8s KMS v2；
   - 实现真正的 **主密钥平滑轮换命令（`rotate-master-key`）** 与 **密钥状态机流转（`ACTIVE -> DRAINING -> REVOKED`）**；
   - 补齐 K8s `cert-manager` / SPIRE 外部 CA 集成选项，避免自建 Root CA 在多副本启动时发生脑裂。

---

### 主意 6：全面对齐 OpenTelemetry GenAI 标准的可观测性体系

目前项目虽然实现了完整的请求链路，但上线后几乎处于“黑盒”状态：没有分位数延迟、没有 TTFT/TPOT 指标、没有分布式 Trace、没有调用日志查询接口。

**具体改进方案**：
1. **接入标准 OpenTelemetry (OTLP) + GenAI Semantic Conventions**：
   - 直接激活已在 `SSEParser` 中采集却被丢弃的 `FirstTokenAt` / `LastTokenAt`，导出标准指标：
     - `gen_ai.server.time_to_first_token`（TTFT 直方图）
     - `gen_ai.server.time_per_output_token`（TPOT / ITL 直方图）
     - `gen_ai.client.operation.duration`（端到端时长）
     - `gen_ai.client.token.usage`（按 `token_type=input|output|cache_read|cache_creation|reasoning`、`gen_ai.system`、`gen_ai.request.model` 标注）
   - 替换自研无分桶的 `stats.Histogram` 为标准 Prometheus 直方图（或 Native Histograms），在 `govoy` 与 `aigw-control-plane` 均暴露规范的 `/metrics`（并修复 `govoy-agent` `/stats/prometheus` 非法格式）。
2. **端到端分布式追踪（W3C `traceparent`）**：
   - 透传下游 `traceparent`，生成涵盖 `aigw.request` → `aigw.policy.check` → `aigw.upstream.attempt[1..N]` 的子 Span，清晰还原每一次 Fallback、重试、冷却触发与流式首字耗时；
   - 预留可选脱敏 OTLP Exporter，支持对接 **Langfuse / Arize Phoenix / Grafana Tempo / ClickHouse**。
3. **结构化 JSON Access Log**：
   - 支持 JSON 格式访问日志并注入 AI 维度字段（`request_uuid`, `team_id`, `virtual_key_id`, `requested_model`, `upstream_model`, `provider`, `ttft_ms`, `tpot_ms`, `prompt_tokens`, `completion_tokens`, `cost_micros`, `attempts`, `failure_reason`），修复 `%DOWNSTREAM_REMOTE_ADDRESS_WITHOUT_PORT%` Bug。

---

### 主意 7：控制面规模化扩展、K8s Gateway API 标准化与架构瘦身

当集群扩展到几十个数据面副本、数万个 VirtualKey 时，当前控制面的编译与存储架构会迅速触顶。

**具体改进方案**：
1. **xDS 编译与推送的 10× 扩展性改造**：
   - **按 `NodeGrant` 指纹共享 Snapshot**：将节点归类到等效的 Grant Group（例如同一部署的 50 个数据面 Pod 共享同一个 `NodeGrant`），每次配置变更只解密、编译、序列化 **1 次**并共享不可变快照指针，内存与 CPU 消耗降低 `N` 倍；
   - **修复 RDS 哈希抖动**：对 `compiler.go` 中所有 map 遍历统一 `slices.Sort` 保证完全确定性输出；
   - **ACK 状态异步聚合落库**：内存中更新节点同步状态，后台每 2–5 秒批量 `UPSERT` 到 Postgres，消除 `10×N` 同步写放大；
   - **中长期演进 Delta xDS**：支持对 `VirtualKeyConfig` 与 `Secret` 进行增量增删推送，支撑十万级 VirtualKey 与高频自助建 Key 场景。
2. **拥抱标准 Kubernetes Gateway API 与 `controller-runtime`**：
   - 废弃半成品死代码 `internal/gatewayir` 与手工 `Informer` 全量重算模式，改用 **`controller-runtime` + 官方 `sigs.k8s.io/gateway-api`**：
     - 获得开箱即用的 Leader Election（解决多副本写冲突）、Per-Object Workqueue（解决全量风暴）、Finalizer 防误删与 OpenAPI CRD Schema 校验；
     - 路由规则直接复用标准 `Gateway` / `HTTPRoute`（支持原生权重分流、Header 匹配、TLS），仅用极简的 `AiPolicy` / `AiBackend` CRD（Policy Attachment 模式，对齐 Envoy Gateway）补充 AI 特有语义；
     - 为 CRD 控制器引入 `contentHash` 对比，彻底杜绝 Secret 无变更时的无限版本递增。
3. **架构瘦身：合并 `aigw-console`、强化事务一致性**：
   - **取消独立的 `aigw-console` 进程**：静态前端直接由 `aigw-control-plane`（`--components=api,console`）托管，或作为纯无状态静态资源反代 `/api/v1`，彻底根除双内存库分裂与密钥环不一致；
   - **单事务原子 GitOps & 真实 Diff**：`gitops.Apply` 与 `upsertProvider` 包裹在单个 PG 事务中，仅在提交成功时递增一次 `config_revisions` 并触发一次 `pg_notify`；`Plan` 改为结构化内容比对以准确识别 `UNCHANGED`。

---

### 主意 8：补齐控制台、可观测大盘与开发者体验（DX）

当前后端已经写好了丰富的策略与账本，但用户“看不见、配不了、测不通”，产品完整度大打折扣。

**具体改进方案**：
1. **打通账本与控制台（让“黑洞数据”产生业务价值）**：
   - 将 `ledgerStore` 注入 `adminapi`，开放分页查询接口：`/api/v1/usage/logs`、`/api/v1/usage/summary`（按团队/模型/渠道/Key 聚合 Token、花费、P50/P95 TTFT、错误率）、`/api/v1/pricing`、`/api/v1/billing/ledger`；
   - 控制台新增 **实时可观测大盘**（趋势折线图 + 模型花费排行 + 错误归因分布）与 **调用明细追踪表**。
2. **补齐策略可视化配置与 Playground**：
   - 在 Web UI 中补齐 `RateLimitPolicy`、`QuotaPolicy`、`FallbackPolicy`、`NodeGrant`、`PricingRule` 与 `APIToken` 管理页面；修复 TLS Secret 创建表单；
   - 内置 **AI Playground**：支持选择 VirtualKey + 多个模型同屏对比流式输出，并在侧边栏实时展示本次请求命中的路由、主/备 Attempt 链路、TTFT、Token 明细与预估费用——既是用户调试利器，也是演示项目核心能力的最佳窗口；
   - 提供 **SDK / 工具一键接入向导**（自动生成 OpenAI Python/Node SDK、Anthropic SDK、Claude Code、Cursor、LangChain 的环境变量与配置片段，动态适配外部 Ingress 域名而非写死 `:10080`）。
3. **完善企业级认证与 CLI/OpenAPI 生态**：
   - 实现 `OIDCProvider`（支持 Keycloak / Okta / GitHub / Google / 飞书 / 企微登录）+ Refresh Token / HttpOnly Cookie；
   - 维护单一权威 `api/openapi/openapi.yaml`，自动生成前端 TypeScript SDK 与完善的 `aigwctl` CLI（支持多 Profile 登录、表格输出、完整资源 CRUD 与 `aigwctl test-upstream` 连通性探活）。

---

## 5. 分阶段落地路线图（M7–M10 建议）

建议按**“先止血稳生产 → 再补齐核心产品闭环 → 再做架构升级 → 最后构建差异化护城河”**的顺序分 4 个里程碑推进：

```mermaid
flowchart LR
    M7["M7: P0 安全与稳定性止血<br/>(1-2 周)"] --> M8["M8: Tokenomics 2.0 与可观测闭环<br/>(2-3 周)"]
    M8 --> M9["M9: 架构瘦身与 K8s 标准化<br/>(3-4 周)"]
    M9 --> M10["M10: Agent/MCP 与智能调度护城河<br/>(4-6 周)"]
```

| 阶段 | 核心目标 | 关键交付物与验收标准 |
|---|---|---|
| **M7：P0 安全与稳定性止血**（最高优先级） | 消除所有租户越权、计费错账、热路径锁死与部署不可用缺陷 | 1. 修复团队 BYOK 跨租户串用、默认全量密钥下发、零 VK 鉴权旁路、管理接口 RBAC 与 JWT 独立密钥。<br/>2. 修复 `pricing_rules` 忽略 `upstream_model`；为 `BillingEvent` 补充 `upstream_model`。<br/>3. 合并/修复 `aigw-console` 密钥环与 All-in-One 内存库分裂；修复 Helm mTLS 冲突、K8s SA Token 自动刷新、RBAC `ClusterRole` 与残缺的 `aigw-crds.yaml`。<br/>4. 修复 `UsageReport` 429 状态归零、Redis TLS/池竞态/Cluster HashTag、Outbox 改为异步 Group Commit、修复 RDS map 无序抖动。 |
| **M8：Tokenomics 2.0、可观测与产品闭环** | 让网关“算得准、看得见、测得通”，追平 LiteLLM/New-API 核心体验 | 1. 升级 `report.proto` 支持 Cache Read/Write、Reasoning、多模态 Token；注入 `stream_options.include_usage`；接入 `aiconv` 已有的 Gemini/Ollama。<br/>2. 接入 OpenTelemetry (OTLP) 与 Prometheus `/metrics`，导出标准 `gen_ai.*` 指标与 TTFT/TPOT 直方图；结构化 JSON Access Log。<br/>3. 开放定价表、用量汇总、账本查询 API；控制台补齐 Dashboard、Playground、策略配置页与 Postgres 历史快照回滚。 |
| **M9：数据面底座升级与控制面规模化** | 消除手写网络层债、支撑大规模集群与原生 K8s 生态 | 1. 基于 Go `net/http` + `http2.Transport` 重构数据面传输与连接池（获得上游 H2、拨号期 SSRF 防护、零双拷贝、真熔断与周期 DNS 刷新）。<br/>2. 控制面实现 `NodeGrant` 级 Snapshot 共享缓存与异步批量 ACK 落库；拆出独立 `api/aigw/v1` Go Module 并清理 `go-voy/pkg/controlplane` 重复代码。<br/>3. 基于 `controller-runtime` + `sigs.k8s.io/gateway-api` 重写 K8s 控制器（含 Leader Election、Finalizer、Workqueue），清理全部死代码。<br/>4. 实现信封加密（KMS/Vault）+ 主密钥轮换 + OIDC/SSO 登录。 |
| **M10：AI-Native 护城河（MCP / 推理调度 / 护栏）** | 从“LLM 代理”升级为面向企业 Agent 与私有算力的下一代 AI Gateway | 1. 内置 **MCP Gateway**（工具级 RBAC 裁剪、审计与限流）。<br/>2. 盘活插件链支持 **AI Guardrails + Envoy `ext_proc`**（PII 双向脱敏、内容安全审查）。<br/>3. 实现 **EWMA TTFT/TPOT 路由 + Redis 分布式冷却 + 语义缓存**，并为自托管 vLLM/SGLang 引入 **KV-Cache 前缀亲和调度**（对接 Gateway API Inference Extension）。 |

---

### 附录：最值得立刻清理的“架构债务 / 死代码”清单

为了降低后续演进的认知负担，建议在 M7/M8 顺手决定以下模块的去留（**要么彻底接线并用 E2E 测试覆盖，要么果断删除**）：

- `go-voy/cmd/aigw-control-plane` 与 `go-voy/pkg/controlplane/*`（与 `aigw-control-plane` 职责重叠，应统一收口至控制面仓库，公共账本契约抽离到独立包）
- `aigw-control-plane/internal/gatewayir`（未接入任何二进制，建议直接替换为 `sigs.k8s.io/gateway-api`）
- `aigw-control-plane/internal/registry`（未接入任何二进制，其中 ZK 实现实为 HTTP 轮询）
- `aigw-control-plane/internal/console/backend.go`（`K8sCRWriter` 未接线）
- `go-voy/pkg/http/pipeline.go`（`DynamicPipeline` 未接线，建议升级为 Guardrails / Hook 链）
- `go-voy/pkg/xds/decode/listener.go`（`LDS` 未被 `pkg/istio/module.go` 订阅）
- `go-voy/pkg/aigw/metrics.go` 中的 `FirstTokenAt` / `LastTokenAt` 字段（已采集但未导出为 TTFT/TPOT）
