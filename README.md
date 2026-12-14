# AIGW —— AI Gateway 工作区(控制面 + 数据面)

本仓库是 AI Gateway 的**工作区父仓库**(meta repo),以 git submodule 聚合两个独立演进的项目:

| 子模块 | 定位 |
|---|---|
| [`go-voy/`](go-voy) | **数据面**:纯 Go 实现的无状态 AI 网关(xDS 客户端、协议适配、SSE 流式、VirtualKey 鉴权、限流与额度) |
| [`aigw-control-plane/`](aigw-control-plane) | **控制面**:Go + PostgreSQL + `go-control-plane`,REST 管理 API、Web 控制台、Envoy v3 SotW ADS 下发、K8s CRD Controller |

**架构一句话**:用户把请求发给数据面(带控制面签发的 VirtualKey);控制面把路由/集群/密钥等配置经 xDS ADS 热下发给数据面,数据面注入真实厂商 API Key 后转发到上游,全程零重启。

## 克隆

```bash
git clone --recurse-submodules https://github.com/kuangjm123/aigw.git

# 已有克隆补拉子模块:
git submodule update --init --recursive
```

> **目录布局即依赖**:`aigw-control-plane` 的 `go.mod` 通过 `replace go-voy => ../go-voy` 引用数据面契约(`api/aigw/v1` Proto 与校验逻辑),两个子模块必须保持本仓库的相对布局,勿单独挪动。

## 文档

- [CONTROL_PLANE_IMPLEMENTATION_GUIDE.md](CONTROL_PLANE_IMPLEMENTATION_GUIDE.md) —— 控制面架构、数据模型、密钥安全设计与 C0–C5 实施路线图
- [STARTUP_GUIDE.md](STARTUP_GUIDE.md) —— 开发(内存)/ Docker Compose / Kubernetes 三种模式的启动步骤、验证清单与 FAQ

## 快速启动(开发模式)

```powershell
# 终端 1:控制面(ADS 18010 / 管理 18080)
cd aigw-control-plane
go run ./cmd/aigw-control-plane -c configs/control-plane.yaml

# 终端 2:数据面(入口 10080 / 管理 9901)
cd ..\go-voy
go run ./cmd/govoy -c configs/ads-bootstrap.yaml
```

启动后在 Web 控制台(http://127.0.0.1:18080)配置团队、厂商密钥与路由,用户请求经入口 `10080` 转发。完整步骤见 [STARTUP_GUIDE.md](STARTUP_GUIDE.md)。

## 子模块维护

```bash
# 子模块有新提交后,在父仓库固定新版本:
cd go-voy && git pull origin main && cd ..
git add go-voy
git commit -m "bump go-voy"
```

> 父仓库通过 `.gitmodules` 记录两个子仓库的地址,并在每次提交中固定其 commit;子模块更新后需在父仓库提交一次新的 SHA。

## 环境要求

Go 1.27+;Docker 与 Kubernetes 仅在对应部署模式需要。详见 [STARTUP_GUIDE.md](STARTUP_GUIDE.md) §2。
