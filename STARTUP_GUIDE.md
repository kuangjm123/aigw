# AI Gateway 启动指南(控制面 + 数据面)

> 适用范围:`aigw` 工作区,包含两个独立项目:
> - **控制面** `aigw-control-plane/`(管理 API + Web 控制台 + xDS ADS 配置下发)
> - **数据面** `go-voy/`(govoy 进程,AI 请求网关)
>
> 验证状态:§3–§4 的命令已在 Windows(PowerShell)+ Go 1.26 环境实际运行验证;§5–§6 基于仓库内部署资产(chart / CRD / controller 源码)逐一核实撰写。
> 架构与实现细节另见 [CONTROL_PLANE_IMPLEMENTATION_GUIDE.md](CONTROL_PLANE_IMPLEMENTATION_GUIDE.md)。

---

## 1. 组件与端口总览

| 组件 | 进程 | 地址 | 用途 |
|---|---|---|---|
| 控制面 | `aigw-control-plane` | `0.0.0.0:18010`(gRPC) | xDS ADS:向数据面下发 CDS/EDS/RDS/SDS 及 AIGW 扩展资源 |
| 控制面 | | `0.0.0.0:18080`(HTTP) | REST 管理 API、Web 控制台、`/healthz` `/readyz` `/metrics` |
| 数据面 | `govoy` | `0.0.0.0:10080`(HTTP) | AI 请求入口 |
| 数据面 | | `127.0.0.1:9901`(HTTP) | 管理:`/stats` `/config_dump` `/clusters` `/xds` |
| 控制面 Ingest | `aigw-control-plane` | `18011` / `18012`(gRPC) | UsageIngest / BillingIngest 采集服务(由 `components: [ingest]` 启用),接收数据面用量与计费账本上报 |

**连接关系**:govoy 启动后通过 ADS(18010)从控制面拉取配置;配置变更秒级热下发,无需重启数据面。

---

## 2. 环境要求

- **Go 1.26+**(两个项目都是纯 Go,无 CGO 依赖)
- **Docker(可选)**:仅持久化 / 全栈模式需要;开发模式不依赖
- PowerShell(Windows)或任意 POSIX shell;文档命令以 PowerShell 为主
- **路径约定**:命令一律在工作区根目录执行(即包含 `aigw-control-plane` 与 `go-voy` 两个子项目的目录),全文不含任何本机绝对路径

---

## 3. 快速启动(开发模式 · 内存存储)

内存模式无需 PostgreSQL,适合本地联调。**注意:配置不持久,控制面重启即丢**(见 §8 FAQ)。

### 3.0 一次性预备(首次运行)

```powershell
# 预热依赖编译,避免 go run 首次启动卡在编译(约几十秒)
cd aigw-control-plane
go build ./...
cd ..\go-voy
go build ./...
```

### 3.1 启动控制面(终端 1)

```powershell
cd aigw-control-plane
go run ./cmd/aigw-control-plane -c configs/control-plane.yaml
```

预期日志(内存模式的两行 WARNING 属正常,见 §8):

```
WARNING: no master_keys configured; generating ephemeral in-memory AES-256 key (DEV ONLY)
WARNING: AIGW_POSTGRES_DSN is empty; running with IN-MEMORY config store (NON-PERSISTENT)
aigw-control-plane started: instance=cp-node-01 mode=in-memory (NON-PERSISTENT) k8s_mode=false components=[api ads ingest] ads=0.0.0.0:18010 usage=0.0.0.0:18011 billing=0.0.0.0:18012 http=0.0.0.0:18080
```

### 3.2 启动数据面(终端 2,控制面就绪后再启)

```powershell
cd go-voy
go run ./cmd/govoy -c configs/aigw-dev-bootstrap.yaml
```

> 说明:`aigw-dev-bootstrap.yaml` 已启用 `go_voy.filters.http.aigw` 过滤器、`ai_gateway`(订阅 `VirtualKey` / `TeamMember` 等资源并上报 Usage/Billing 到 `18011/18012`)以及 CORS,本地开发无需 Redis。原来的 `configs/ads-bootstrap.yaml` 仅用于验证纯 HTTP 动态代理(不含 AI 过滤器),不要用于 AI 网关联调。

预期日志:

```
go-voy 0.1.0 started: node=govoy-node-01 listeners=1 clusters=0 admin=127.0.0.1:9901 ads=true
```

> **启动顺序很重要**:govoy 的 ADS 首拉超时为 15s(`initial_fetch_timeout: 15s`)。若控制面未就绪,govoy会不断重试。

### 3.3 启动后验证清单

```powershell
# 1) 控制面健康
Invoke-RestMethod http://127.0.0.1:18080/healthz   # -> "ok"
Invoke-RestMethod http://127.0.0.1:18080/readyz    # -> "ok"

# 2) 数据面已连上 ADS(关键:connected 应为 true,各资源类型应有 ack_version)
Invoke-RestMethod http://127.0.0.1:18080/api/v1/nodes

# 3) 数据面运行指标(xds.* 系列)
Invoke-WebRequest -UseBasicParsing http://127.0.0.1:9901/stats
```

也可直接浏览器打开 **http://127.0.0.1:18080** 进入 Web 控制台。

---

## 4. 让入口(10080)真正转发请求

空配置库下数据面**没有可用的路由与上游**,入口请求返回 503,govoy 日志会持续出现
`ads: initial fetch incomplete after 15s; required types still missing, retrying`。
这表示链路本身正常,只差配置数据。两种方式录入:

### 方式 A:Web 控制台(推荐手动调试)

打开 http://127.0.0.1:18080(开发模式未设 `AIGW_ADMIN_TOKEN` 时自动以平台超管 `dev-admin` 进入),依次:
1. 在「模型提供方 & 密钥」中新增上游提供方(自动联动生成加密 Secret、Cluster、ProviderPool 与 `ai_routes` 路由);
2. 在「团队 & VirtualKey」中新建团队、添加成员并签发 `vk_...` VirtualKey。

保存后 ADS 自动热下发,govoy 无需重启。

### 方式 B:aigwctl(声明式,适合脚本化)

```powershell
cd aigw-control-plane

# 环境变量:AIGW_CP_URL 默认 http://127.0.0.1:18080;开发模式(allow_insecure_dev: true)无需 token
# 非开发模式需设置 AIGW_CP_TOKEN(登录或 API Token)

# 1) 录入厂商密钥(值从文件读,避免进 shell 历史)
go run ./cmd/aigwctl secret set openai-main --kind=GENERIC --purpose=PROVIDER_CREDENTIAL --from-file=key.txt

# 2) 声明式发布(manifest 格式见实现指南 §9.1;先 diff 预览再 apply)
go run ./cmd/aigwctl diff  -f path\to\manifests
go run ./cmd/aigwctl apply -f path\to\manifests

# 其他常用:
#   export [--output=out.yaml]          导出当前全量配置
#   vk list --team=<id> | vk create ... 签发 VirtualKey
#   nodes status                        查看节点连接与 ACK 状态
#   revisions list | rollback <rev>    配置版本与回滚
```

配置生效标志:`nodes status` 中各资源类型 ACK 版本更新,govoy 日志不再报 `required types still missing`,入口 10080 可正常转发(用签发的 VirtualKey 请求测试)。

---

## 5. 持久化全栈模式(Docker Compose)

`aigw-control-plane/deploy/docker-compose.yml` 编排 PostgreSQL 16 + Redis 7 + 控制面(含内置 SPIFFE CA 与 Usage/Billing Ingest) + `govoy`(通过 `govoy-agent` 自动签发 mTLS 证书并挂载 `go-voy/configs/docker-bootstrap.yaml`),所有服务在 `aigw-net` 自定义网络内通过服务名 DNS(`control-plane` / `postgres` / `redis`)互通:

```powershell
# 前置:启动 Docker Desktop 引擎
docker compose -f aigw-control-plane\deploy\docker-compose.yml up -d --build
```

> 环境变量 `AIGW_POSTGRES_DSN`、`AIGW_MASTER_KEY`、`AIGW_JOIN_TOKEN` 在 compose 中均内置了开发默认值,生产环境必须通过环境变量覆盖。

---

## 6. Kubernetes 部署(Helm)

Helm chart 位于 `aigw-control-plane/deploy/helm/`(chart 名 `aigw`),一次安装控制面(组件 `api+ads+ingest+crd`)与多副本网关,含 ServiceAccount/Role、探针与全部 8 套 CRD。K8s 模式下**地址全部由 chart 自动接线** —— 网关 ADS 指向控制面 Service DNS。

### 6.0 前置

- 可用集群(kind / minikube / 真实集群)、`kubectl`、Helm 3、Docker
- 两个镜像未发布到公共仓库,需本地构建后导入集群

### 6.1 构建并导入镜像

```powershell
# 控制面镜像 —— 构建上下文必须是工作区根目录!
# 原因:go.mod 含 go-voy => ../go-voy 本地 replace,镜像构建需同时 COPY 两个项目
docker build -f aigw-control-plane\deploy\Dockerfile -t aigw-control-plane:dev .

# 网关镜像 —— 上下文是 go-voy 目录
docker build -f go-voy\deploy\Dockerfile.govoy -t govoy:dev go-voy

# 导入本地集群(kind 为例;minikube 用 minikube image load)
kind load docker-image aigw-control-plane:dev --name <kind集群名>
kind load docker-image govoy:dev --name <kind集群名>
```

### 6.2 安装

```powershell
helm install aigw aigw-control-plane\deploy\helm `
  --namespace aigw-system --create-namespace `
  --set controlPlane.image.tag=dev `
  --set gateway.image.tag=dev
```

release 名 `aigw` 时的安装产物:

| 资源 | 名称 | 说明 |
|---|---|---|
| CRD × 4 | `*.aigw.govoy.io/v1alpha1` | AiCluster / AiProviderPool / AiRoute / AiSecretBinding,`helm install` 自动创建 |
| 控制面 | `aigw-aigw-control-plane`(Deployment + ClusterIP Service) | 默认 1 副本,探针 `/healthz` `/readyz` |
| 网关 | `aigw-aigw-gateway`(Deployment + LoadBalancer Service) | 默认 2 副本,`POD_NAME` 注入为 node.id,副本间节点 ID 不冲突 |
| RBAC | ServiceAccount + 命名空间级 Role | 本命名空间 pods/services/secrets/endpointslices 读 + `aigw.govoy.io` 全部 CR 读写(含 status 回写) |

**自动接线细节**(均为 chart 已实现行为):

- 网关 bootstrap 由 chart 渲染进 ConfigMap:静态部分(Admin/Security/Listener)直接渲染,实例级字段走 Pod 环境变量覆盖(`POD_NAME` → node.id、`AIGW_ADS_ADDRESS`、`AIGW_NODE_CLUSTER` 等,仿 Higress 的注入方式);ADS 地址自动指向 `<release>-aigw-control-plane.<ns>.svc:18010`
- 控制面注入 `AIGW_MODE=k8s`、`AIGW_CRD_NAMESPACE`(fieldRef 取本命名空间)、`AIGW_GATEWAY_SELECTOR`(按 label 感知网关 Pod)
- PostgreSQL 可选:先创建含 `dsn` key 的 Secret,再 `--set controlPlane.postgres.dsnSecretName=<secret名>`;不设置则同 §3 的内存模式

### 6.3 用 CRD 做声明式配置

> **范围说明**:Controller 当前实际 reconcile **AiSecretBinding 与 AiCluster** 两种 CR;AiRoute / AiProviderPool 的 CRD 已定义但尚未接入 —— 路由与厂商池仍通过管理 API / `aigwctl` / Web 控制台配置(§4)。
> CR 必须建在 **release 同命名空间**(Role 是命名空间级的)。

`kubectl apply` 示例(字段与 `internal/crd` 单测同源,可直接照抄):

```yaml
# ① K8s Secret 存厂商/自建推理服务的凭据
apiVersion: v1
kind: Secret
metadata: { name: vllm-k8s-sec, namespace: aigw-system }
stringData: { token: "sk-xxxx" }
---
# ② AiSecretBinding:把 K8s Secret 桥接进控制面密钥库(AES-256-GCM 加密存储,SDS 下发)
apiVersion: aigw.govoy.io/v1alpha1
kind: AiSecretBinding
metadata: { name: vllm-key-bind, namespace: aigw-system }
spec:
  secretName: sds/vllm-key        # 目标 SDS 名称
  kind: GENERIC                   # GENERIC | TLS_CERTIFICATE | VALIDATION_CONTEXT
  purpose: PROVIDER_CREDENTIAL    # PROVIDER_CREDENTIAL | VK_HMAC | LISTENER_TLS
  k8sSecretRef: vllm-k8s-sec
  dataKey: token
---
# ③ AiCluster 方式一:引用 K8s Service —— 自动跟随 EndpointSlice 同步 EDS(只同步 Ready 端点)
apiVersion: aigw.govoy.io/v1alpha1
kind: AiCluster
metadata: { name: vllm-local, namespace: aigw-system }
spec:
  discoveryType: EDS              # 合法值:STATIC | STRICT_DNS | EDS
  lbPolicy: ROUND_ROBIN
  serviceRef: { name: vllm-svc, port: 8000 }
---
# ③ AiCluster 方式二:直连外部厂商(non-EDS 必须至少一个 endpoint)
apiVersion: aigw.govoy.io/v1alpha1
kind: AiCluster
metadata: { name: openai-main, namespace: aigw-system }
spec:
  discoveryType: STRICT_DNS
  lbPolicy: ROUND_ROBIN
  tlsEnabled: true
  aiProvider: openai
  aiBaseUrl: https://api.openai.com/v1
  aiApiStyle: API_STYLE_OPENAI_CHAT_COMPLETIONS
  aiSupportsStreaming: true
  endpoints:
    - { address: api.openai.com, port: 443, weight: 1, enabled: true }
```

Apply 后控制面回写 status(subresource):`kubectl get aiclusters -o wide` 可见 `syncedRevision` 与 Conditions;配置经 ADS 热下发,网关无需重启。

### 6.4 验证

```powershell
kubectl -n aigw-system get pods -w                        # 两个 Deployment 就绪
kubectl -n aigw-system get aiclusters,aisecretbindings     # CR status: Synced=True、有 syncedRevision
kubectl port-forward -n aigw-system svc/aigw-aigw-control-plane 18080:18080
Invoke-RestMethod http://127.0.0.1:18080/api/v1/nodes      # 两个网关 Pod 均 connected: true
kubectl -n aigw-system get svc aigw-aigw-gateway            # LoadBalancer IP,入口 10080
```

### 6.5 K8s 模式已知限制

| 项 | 说明 |
|---|---|
| 用量/账务上报 | 网关向控制面 `18011/18012`(由 `components: [ingest]` 启用)上报,异常时暂存本地 outbox(`/var/lib/govoy/outbox`,上限 64MB)自动重试,不影响转发主链路 |
| AiRoute / AiProviderPool CR | CRD 已定义、Controller 未接入(见 §6.3 范围说明),路由仍走管理 API |
| Redis | `gateway.redis.enabled=true` 只渲染 govoy 侧地址(默认 `<release>-aigw-redis`),**chart 不部署 Redis 本身**;多副本网关共享限流/额度时需自备 |
| helm upgrade 与 CRD | Helm 不会升级 `crds/` 目录中的 CRD,chart 升级后如 CRD 有变更需手动 `kubectl apply -f aigw-control-plane\deploy\helm\crds\aigw-crds.yaml`;`helm uninstall` 也不会删除 CRD |
| 通道安全 | ADS 与上报默认明文(`insecure: true`),同 §3;生产按实现指南 §12.1 配置 `grpc_tls` |

---

## 7. 停止

- 前台运行:`Ctrl+C`(两个终端各执行一次)。
- 后台 / go run 派生的子进程,按端口定位进程树终止(PowerShell):

```powershell
$ports = 18010,18080,10080,9901
Get-NetTCPConnection -State Listen -ErrorAction SilentlyContinue |
  Where-Object { $_.LocalPort -in $ports } |
  Select-Object -ExpandProperty OwningProcess -Unique |
  ForEach-Object { taskkill /F /T /PID $_ }
```

> `go run` 会派生真正的服务子进程,**只杀 go run 外壳杀不干净**,按端口找 PID 最可靠。

---

## 8. 常见问题(FAQ)

| 现象 | 原因与处理 |
|---|---|
| 控制面启动时两条 `WARNING`(临时主密钥 / IN-MEMORY) | 正常。内存开发模式预期行为。要持久化走 §5;要固定主密钥设 `AIGW_MASTER_KEY`(32 字节 hex) |
| govoy 日志反复 `ads: initial fetch incomplete after 15s; required types still missing, retrying` | 控制面配置库为空,没有可下发的路由/集群。按 §4 录入配置后消失,**不是故障** |
| 入口 10080 返回 503 (`no cluster `) | 检查数据面是否误用了 `configs/ads-bootstrap.yaml`(缺少 `go_voy.filters.http.aigw` 与 `ai_gateway`),应改用 `configs/aigw-dev-bootstrap.yaml`;若已是该配置,则先按 §4 在控制台配置模型提供方使 `ai_routes` 生效 |
| `go run` 首次启动很久 | 正在编译依赖树。先执行 §3.0 的 `go build ./...` 预热 |
| Docker 命令报 `open //./pipe/dockerDesktopLinuxEngine: not found` | Docker Desktop 引擎未运行,先启动 Docker Desktop 再执行 compose |
| `helm upgrade` 后 CRD 变更不生效 | Helm 不升级 `crds/` 目录下的 CRD,需手动 `kubectl apply -f aigw-control-plane\deploy\helm\crds\aigw-crds.yaml` |
| kind 导入镜像后 Pod 仍 ImagePullBackOff | 确认 `--set xxx.image.tag` 与导入的镜像 tag 一致(`IfNotPresent` 按名字+tag 匹配) |
| 想改端口 | 控制面改 `configs/control-plane.yaml` 的 `server.ads_address / http_address`;数据面改 `configs/aigw-dev-bootstrap.yaml`;两边 ADS 地址保持一致 |

---

## 9. 相关文档

- [CONTROL_PLANE_IMPLEMENTATION_GUIDE.md](CONTROL_PLANE_IMPLEMENTATION_GUIDE.md) —— 控制面架构、数据模型与 C0–C5 路线图(含 §9.1 manifest 格式)
- `go-voy/README.md` —— 数据面项目说明
- `go-voy/docs/` —— 数据面设计文档(CONTROL_PLANE_INTERACTION.md 等)
