# AIGW —— 云原生 AI Gateway（控制面 + 数据面）

本仓库是 AI Gateway 的**工作区父仓库**（meta repo），通过 git submodule 聚合两个独立演进的纯 Go 项目：

| 子模块 | 定位 | 核心能力 |
|---|---|---|
| [`go-voy/`](go-voy) | **数据面** | 纯 Go 无状态 AI 网关：Envoy v3 xDS 客户端、多协议互转（OpenAI Chat/Responses、Anthropic Messages、Gemini、Ollama）、SSE 流式与 TTFT/TPOT 观测、VirtualKey HMAC 鉴权、Redis 分布式限流/配额/共享冷却、EWMA 自适应路由、双层（精确 + 语义）响应缓存、AI Guardrails（可逆 PII 脱敏 / Prompt Injection / `ext_proc`）、原生 MCP Gateway、GPU KV-Cache 前缀亲和调度 |
| [`aigw-control-plane/`](aigw-control-plane) | **控制面** | Go + PostgreSQL + `go-control-plane`：多租户 RBAC 与 Team BYOK 隔离、REST 管理 API 与 Web 控制台（含 Playground / 用量监控 / 定价管理）、Envoy v3 SotW + Delta ADS 增量下发、内置 SPIFFE CA、KMS 信封加密与在线密钥轮换、OIDC SSO + Refresh Token、K8s 8 套 CRD + Gateway API Controller、Usage/Billing 账本采集与按模型精算 |

**架构一句话**：请求携带控制面签发的 VirtualKey 进入数据面；控制面将路由、上游集群、密钥与策略通过 xDS ADS（SotW / Delta）热下发至数据面，数据面完成鉴权、安全护栏、缓存/智能路由与真实厂商 API Key 注入后转发上游，全程零重启。

## 克隆

```bash
git clone --recurse-submodules https://github.com/kuangjm123/aigw.git

# 已有克隆补拉子模块：
git submodule update --init --recursive
```

> **目录布局即依赖**：`aigw-control-plane` 的 `go.mod` 通过 `replace go-voy => ../go-voy` 引用数据面契约（`api/aigw/v1` Proto、账本与校验逻辑），两个子模块需保持本仓库相对布局。

## 文档

- [STARTUP_GUIDE.md](STARTUP_GUIDE.md) —— 开发（内存）/ Docker Compose / Kubernetes 三种模式的启动步骤、验证清单与 FAQ
- [CONTROL_PLANE_IMPLEMENTATION_GUIDE.md](CONTROL_PLANE_IMPLEMENTATION_GUIDE.md) —— 控制面架构、数据模型、密钥安全设计与实施路线图
- [ARCHITECTURE_REVIEW_AND_IMPROVEMENTS.md](ARCHITECTURE_REVIEW_AND_IMPROVEMENTS.md) —— 架构评审、开源生态对标分析与 M7–M10 演进记录

## 快速启动（开发模式）

```powershell
# 终端 1：控制面（ADS 18010 / Usage 18011 / Billing 18012 / CA 18013 / 管理与 Web UI 18080）
cd aigw-control-plane
go run ./cmd/aigw-control-plane -c configs/control-plane.yaml

# 终端 2：数据面（入口 10080 / 管理与 Prometheus /metrics 9901；无 Redis 开发配置）
cd ..\go-voy
go run ./cmd/govoy -c configs/aigw-dev-bootstrap.yaml
```

启动后访问 Web 控制台 `http://127.0.0.1:18080` 配置团队、模型提供方与 VirtualKey，客户端请求发往 `http://127.0.0.1:10080/v1/chat/completions`。完整部署步骤见 [STARTUP_GUIDE.md](STARTUP_GUIDE.md)。

## 子模块维护

```bash
# 推荐推送顺序：先推送两个子模块，再推送父仓库以固定最新 commit SHA
cd go-voy && git push origin main && cd ..
cd aigw-control-plane && git push origin main && cd ..
git add go-voy aigw-control-plane
git commit -m "chore: update submodules"
git push origin main
```

## 环境要求

- **Go 1.26+**（纯 Go 实现，无 CGO 依赖）
- Docker / Kubernetes 仅在对应容器化部署模式需要
