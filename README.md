<p align="center">
  <img src="./assets/readme/hero.svg" width="100%" alt="AIGW 云原生 AI Gateway：aigw-control-plane 控制面与 go-voy 数据面架构概览">
</p>

<p align="center">
  <strong>一套纯 Go 实现的云原生多租户 AI 网关。</strong><br>
  用一把 VirtualKey 统一接入 OpenAI、Anthropic、Gemini 与 Ollama，配置通过纯 Delta ADS 毫秒级热更新，调用明细、用户 Prompt 与账单经 Kafka 异步落库。
</p>

---

<p align="center">
  <img src="./assets/readme/architecture.svg" width="100%" alt="AIGW 请求处理链路、单 TypeURL Delta ADS 配置下发与异步 Kafka 账本观测流">
</p>

## 仓库组成

本仓库通过 Git Submodule 聚合两个独立演进的纯 Go 项目：

| 子模块 | 角色 | 核心职责 |
| :--- | :--- | :--- |
| [**`go-voy/`**](go-voy) | **无状态数据面** | 承载在线推理流量：多协议互转、SSE 流式转发、VirtualKey 鉴权、安全护栏、语义缓存、智能路由、纯 Delta ADS 热更新与 Kafka Outbox 异步上报 |
| [**`aigw-control-plane/`**](aigw-control-plane) | **控制面与 Web 控制台** | 管理团队、厂商凭证与路由策略：内置 Web UI、KMS 密钥加密、SPIFFE CA、PushQueue 增量 Delta ADS 下发、用量/Prompt 审计与复式计费账本 |

> **目录约束**：`aigw-control-plane` 通过 `replace go-voy => ../go-voy` 共享协议契约与账本包，请保持两个子模块在本仓库中的相对位置。

## 快速开始

### 1. 克隆仓库（含子模块）

```bash
git clone --recurse-submodules https://github.com/kuangjm123/aigw.git
```

如果此前已克隆主仓库，可补拉子模块：

```bash
git submodule update --init --recursive
```

### 2. 本地 2 分钟跑通开发模式

只需要 **Go 1.26+**，无需提前启动数据库或 Redis：

```bash
# 终端 1：启动控制面（Web 控制台 :18080 / Delta ADS :18010）
cd aigw-control-plane
go run ./cmd/aigw-control-plane -c configs/control-plane.yaml

# 终端 2：启动数据面（AI 流量入口 :10080 / Admin & Prometheus :9901）
cd go-voy
go run ./cmd/govoy -c configs/aigw-dev-bootstrap.yaml
```

### 3. 配置模型并发起首次调用

1. 打开控制台 `http://127.0.0.1:18080`，添加模型提供方（如 OpenAI、DeepSeek、Anthropic 或本地 Ollama）并签发一把 **VirtualKey**。
2. 无需重启网关，直接向数据面发起请求：

```bash
curl http://127.0.0.1:10080/v1/chat/completions \
  -H "Authorization: Bearer <your-virtual-key>" \
  -H "Content-Type: application/json" \
  -d '{"model":"gpt-4o","messages":[{"role":"user","content":"用一句话介绍 AIGW"}]}'
```

3. 回到控制台「用量与账单」页面，即可实时查看该请求的 Token 消耗、TTFT 延迟、动态费用与用户输入 Prompt。

## 你能获得什么

- **一次接入，任意切换上游模型**：原生支持 OpenAI Chat / Responses、Anthropic Messages、Google Gemini 与 Ollama 协议互转，客户端代码零改动。
- **改路由、轮换密钥全程零重启**：基于纯 **Delta ADS（单聚合 `Resource` TypeURL + 子资源反指父资源）**，改 1 条路由或 1 把 Key 仅推送这 1 条变更，在途 SSE 流不断连。
- **多租户安全与硬额度兜底**：VirtualKey HMAC 校验、按节点 `mTLS + NodeGrant` 最小权限裁剪、缺失限流/配额策略自动 **Fail-Closed**，并支持可逆 PII 脱敏与 Prompt Injection 拦截。
- **全链路成本与 Prompt 可审计**：数据面异步通过 Outbox → Kafka 写入 PostgreSQL，支持按模型目录动态精算、复式账本对账与逐条调用的 User Prompt 检索查看。
- **灵活部署，开发生产一套代码**：支持本地内存模式、Docker Compose 与 Kubernetes（含 Helm Chart、CRD Controller 与外部 Kafka 集成）。

## 部署与运维指南

- [**STARTUP_GUIDE.md**](STARTUP_GUIDE.md) — 本地开发、Docker Compose 与 Kubernetes 三种模式的完整启动与验证手册
- [**PORT_CONFIGURATION_GUIDE.md**](PORT_CONFIGURATION_GUIDE.md) — 端口规划、内外网入口分离与动态 Listener 监听配置
- [**K8S_KAFKA_INTEGRATION_GUIDE.md**](K8S_KAFKA_INTEGRATION_GUIDE.md) — Kubernetes 生产环境对接外部 Kafka 上报与消费指南

## 环境要求

- **Go 1.26+**（纯 Go，零 CGO 依赖）
- Docker Compose / Kubernetes 仅在容器化部署时需要
