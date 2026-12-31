# AIGW 端口与网关入口配置指南

本文档说明如何在本地开发、Docker Compose、All-in-One、Kubernetes（Helm）以及 xDS LDS 动态监听模式下修改 AIGW 数据面（默认 `10080`）与控制面（默认 `18080`）端口，并区分内网转发地址与公网访问入口。

---

## 1. 默认端口与入口配置总览

| 组件 | 默认端口 | 用途 | 环境变量 / 配置入口 |
|---|---|---|---|
| **数据面 HTTP 入口**（`govoy`） | `10080` | AI API 请求入口（`/v1/chat/completions` 等） | `AIGW_HTTP_PORT`（兼容 `GATEWAY_HTTP_PORT`） / `-http-port` / Helm `gateway.service.httpPort` |
| **数据面 HTTPS 入口**（`govoy`） | `10443` | 下游 TLS / mTLS 入口 | `AIGW_HTTPS_PORT`（兼容 `GATEWAY_HTTPS_PORT`） / `-https-port` / Helm `gateway.service.httpsPort` |
| **数据面 Admin**（`govoy`） | `9901` | `/ready`、`/stats`、`/metrics`、`/config_dump` | `AIGW_ADMIN_ADDRESS` / `admin.address` |
| **数据面探针 / 指标**（`govoy-agent`） | `15021` / `15020` | K8s 存活/就绪探针与指标聚合 | `AIGW_PROBE_ADDRESS` / `AIGW_METRICS_ADDRESS` |
| **控制面管理与 Web UI** | `18080` | REST API、Web 控制台、`/deepseek-chat/` | `AIGW_CONSOLE_PORT` / `server.http_address` |
| **控制面 xDS ADS** | `18010` | 向数据面下发 LDS/RDS/CDS/EDS/SDS 与 AI 策略 | `server.ads_address` / `AIGW_CONTROL_PLANE_PORT` |
| **控制面 Ingest / CA** | `18011` / `18012` / `18013` | Usage/Billing gRPC 采集与内置 SPIFFE CA | `server.usage_address` / `billing_address` / `ca.address` |

### 内网转发地址 vs 公网展示入口

修改数据面入口端口时，控制面区分两个配置项：

- **`server.data_plane_url`**（环境变量 `AIGW_DATA_PLANE_URL`）：控制面后端调用数据面的**内网地址**（供 `/deepseek-chat/` 代理调用 `/v1/models`、`/v1/messages`、`/v1/audio/*`）。
- **`server.public_data_plane_url`**（环境变量 `AIGW_PUBLIC_DATA_PLANE_URL`）：Web 控制台 Playground、我的 VirtualKey 与 SDK 接入向导展示的**外部访问地址**（如 `https://ai.example.com`）。
  - 留空时，控制面通过 `GET /api/v1/system/config` 下发解析出的数据面端口，前端自动拼接 `${protocol}//${hostname}:${port}/v1`（`80`/`443` 自动省略端口）。
  - 若你在控制台「概览」页手动保存过自定义地址，浏览器 `localStorage`（`aigw_dp_base`）优先级最高。

---

## 2. 本地开发模式修改端口

无需修改 YAML 文件，通过环境变量或命令行参数即可将 `10080` 改为任意端口（以下以 `8080` 为例）。

### PowerShell（Windows）

```powershell
# 终端 1：启动控制面（自动同步内网转发端口与前端默认端口）
cd aigw-control-plane
$env:AIGW_HTTP_PORT = "8080"
$env:AIGW_DATA_PLANE_URL = "http://127.0.0.1:8080"
# 如需同时修改控制台端口（默认 18080）：
# $env:AIGW_CONSOLE_PORT = "18090"
go run ./cmd/aigw-control-plane -c configs/control-plane.yaml

# 终端 2：启动数据面（命令行 -http-port 或环境变量 AIGW_HTTP_PORT 二选一）
cd go-voy
go run ./cmd/govoy -c configs/aigw-dev-bootstrap.yaml -http-port 8080
```

### Bash（Linux / macOS）

```bash
# 终端 1：控制面
cd aigw-control-plane
AIGW_DATA_PLANE_URL=http://127.0.0.1:8080 go run ./cmd/aigw-control-plane -c configs/control-plane.yaml

# 终端 2：数据面
cd go-voy
AIGW_HTTP_PORT=8080 go run ./cmd/govoy -c configs/aigw-dev-bootstrap.yaml
```

> 若想永久修改本地开发配置，也可直接编辑 `go-voy/configs/aigw-dev-bootstrap.yaml` 中的 `static_resources.listeners[0].address` 与 `aigw-control-plane/configs/control-plane.yaml` 中的 `server.data_plane_url`。

---

## 3. Docker Compose 模式修改端口

[aigw-control-plane/deploy/docker-compose.yml](aigw-control-plane/deploy/docker-compose.yml) 已全部参数化，直接传入环境变量即可联动修改宿主机端口映射、容器内监听端口以及控制面转发地址：

```bash
# 示例：将网关 HTTP 改为 8080、HTTPS 改为 8443、控制台改为 18090
AIGW_HTTP_PORT=8080 \
AIGW_HTTPS_PORT=8443 \
AIGW_CONSOLE_PORT=18090 \
docker compose -f aigw-control-plane/deploy/docker-compose.yml up -d --build
```

PowerShell 写法：

```powershell
$env:AIGW_HTTP_PORT = "8080"
$env:AIGW_HTTPS_PORT = "8443"
$env:AIGW_CONSOLE_PORT = "18090"
docker compose -f aigw-control-plane/deploy/docker-compose.yml up -d --build
```

如果网关前面还有反向代理或自定义域名，可额外指定外部展示地址：

```bash
AIGW_HTTP_PORT=8080 \
AIGW_PUBLIC_DATA_PLANE_URL=https://ai.example.com \
docker compose -f aigw-control-plane/deploy/docker-compose.yml up -d
```

---

## 4. All-in-One 单容器模式修改端口

All-in-One 入口脚本（[deploy/all-in-one-entrypoint.sh](deploy/all-in-one-entrypoint.sh)）同时兼容 `AIGW_HTTP_PORT` 与 Higress 习惯的 `GATEWAY_HTTP_PORT`：

```bash
docker run -d --name aigw-allinone \
  -e AIGW_HTTP_PORT=8080 \
  -e AIGW_HTTPS_PORT=8443 \
  -e AIGW_CONSOLE_PORT=18080 \
  -p 8080:8080 \
  -p 8443:8443 \
  -p 18080:18080 \
  aigw-allinone:latest
```

---

## 5. Kubernetes（Helm）模式修改端口

### 5.1 常规修改端口

通过 `--set` 或自定义 `values.yaml` 修改 `gateway.service.httpPort` / `httpsPort`：

```bash
helm upgrade --install aigw aigw-control-plane/deploy/helm \
  --namespace aigw-system --create-namespace \
  --set gateway.service.httpPort=8080 \
  --set gateway.service.httpsPort=8443
```

Chart 会自动同步渲染以下 4 处，无需手工修改模板：
- 网关 ConfigMap（`bootstrap.yaml` 监听端口）
- 网关 Deployment（`containerPort`）
- 网关 Service（`port` → `targetPort: http/https`）
- 控制面 ConfigMap（自动生成内网 `server.data_plane_url: http://<release>-aigw-gateway.<ns>.svc.<domain>:<httpPort>`）

### 5.2 生产推荐：Service 暴露 `80/443`，容器内监听非特权端口 `8080/8443`

对齐 Higress 生产实践，可将对外 Service 端口与容器内实际监听端口解耦，避免容器以 root 权限绑定 `80/443`：

```yaml
# values-prod.yaml
controlPlane:
  # 浏览器 Playground 与 SDK 接入向导展示的公网域名（可不带端口）
  publicDataPlaneUrl: "https://ai.example.com"

gateway:
  container:
    httpPort: 8080
    httpsPort: 8443
  service:
    type: LoadBalancer
    httpPort: 80
    httpsPort: 443
```

安装或升级：

```bash
helm upgrade --install aigw aigw-control-plane/deploy/helm \
  --namespace aigw-system --create-namespace \
  -f values-prod.yaml
```

---

## 6. 高级模式：xDS LDS 动态监听与 K8s Gateway API（零重启热切端口）

### 6.1 开启数据面 LDS 模式

数据面 `go-voy` 支持以**零静态 Listener** 启动，完全由控制面通过纯 Delta ADS（单聚合 `govoy.aigw.v1.Resource` 中的 `listener/<name>` 动态监听资源，对应 `enable_lds` 开关）动态下发监听端口、SNI 与 TLS 证书：

- **`govoy-agent`**：设置环境变量 `AIGW_ENABLE_LDS=true`（自动清空静态 Listener 并开启 `istio.ads.enable_lds: true`）。
- **`govoy` 静态引导文件**：将 `static_resources.listeners` 留空或在 `istio.ads` 下设置 `enable_lds: true`。

### 6.2 通过控制面热创建 / 热修改端口（Make-Before-Break）

**方式 A：Web 控制台**
1. 以平台管理员登录控制台，进入 **「高级配置」** 页面顶部的 **「动态网关监听入口 (xDS LDS)」** 面板。
2. 填写名称（如 `ai_ingress_http`）、绑定地址（`0.0.0.0`）、目标端口（如 `8080`）、协议（`HTTP`/`HTTPS`）与绑定路由（`ai_routes`），点击 **「保存并热下发」**。
3. 后续修改端口时，数据面会**先绑定新端口并开始接流量，再异步优雅排空旧端口上的在途连接（含 SSE 流）**；若新端口冲突或无权限绑定，旧端口保持正常服务并向控制面回送 NACK。

**方式 B：REST API**

```bash
curl -X PUT http://127.0.0.1:18080/api/v1/listeners/ai_ingress_http \
  -H "Authorization: Bearer <ADMIN_TOKEN>" \
  -H "Content-Type: application/json" \
  -d '{
    "address": "0.0.0.0",
    "port": 8080,
    "protocol": "HTTP",
    "route_config_name": "ai_routes"
  }'
```

**方式 C：声明式 GitOps（`AiListener`）**

```yaml
apiVersion: aigw.govoy.io/v1alpha1
kind: AiListener
metadata:
  name: ai_ingress_http
spec:
  address: 0.0.0.0
  port: 8080
  protocol: HTTP
  route_config_name: ai_routes
```

**方式 D：Kubernetes Gateway API（`Gateway` + `HTTPRoute`）**

在 K8s 模式下，控制面 CRD Controller 会自动监听 `gateway.networking.k8s.io/v1` 的 `Gateway` 与 `HTTPRoute`，将 `Gateway.spec.listeners` 翻译为控制面 Listener 并经 LDS 热下发：

```yaml
apiVersion: gateway.networking.k8s.io/v1
kind: Gateway
metadata:
  name: aigw-main
  namespace: aigw-system
spec:
  gatewayClassName: aigw
  listeners:
    - name: http
      protocol: HTTP
      port: 8080
      hostname: ai.example.com
    - name: https
      protocol: HTTPS
      port: 8443
      hostname: ai.example.com
      tls:
        certificateRefs:
          - name: ai-tls-cert
```

> **K8s 端口暴露提醒**：在 Kubernetes 中，LDS 负责控制 Pod 内 `go-voy` 进程动态监听端口与热更新 SNI/TLS 证书；若新增了此前未开放的端口号，仍需在 Helm `values.yaml` 或 K8s `Service` 中声明对应的 `port` / `targetPort`，外部集群流量才能路由进 Pod。

---

## 7. 修改后验证与常见问题

### 验证清单

```bash
# 1. 查看数据面实际监听的端口列表（含静态与 LDS 动态监听）
curl http://127.0.0.1:9901/listeners

# 2. 查看控制面下发给前端的默认入口与动态监听列表
curl -H "Authorization: Bearer <TOKEN>" http://127.0.0.1:18080/api/v1/system/config

# 3. 用新端口测试 AI 入口连通性
curl http://127.0.0.1:8080/v1/models -H "Authorization: Bearer <VIRTUAL_KEY>"
```

### 常见问题

| 现象 | 原因与处理 |
|---|---|
| 改完端口后，浏览器控制台仍显示旧端口 `10080` | 浏览器之前在「概览」页手动保存过自定义地址（存在 `localStorage` 的 `aigw_dp_base` 键中）。直接在「概览」页更新为新地址，或在浏览器开发者工具中清空 `aigw_dp_base` 后刷新即可自动同步后端配置。 |
| `/deepseek-chat/` 报错 `502 data plane unreachable` | 控制面 `server.data_plane_url`（或 `AIGW_DATA_PLANE_URL`）未同步改为数据面新端口，检查并重启控制面即可。 |
| LDS 修改端口后控制面收到 NACK | 常见原因是目标端口已被占用或非 root 容器尝试绑定 `< 1024` 特权端口。此时旧端口仍保持可用，更换为未占用的非特权端口（如 `8080`）重新保存即可。 |
| K8s 中改成 `80` 端口启动失败（`permission denied`） | 非 root 容器无法绑定 `< 1024` 端口。请按 §5.2 设置 `gateway.container.httpPort: 8080` + `gateway.service.httpPort: 80`。 |
