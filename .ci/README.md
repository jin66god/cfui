# cfui 多架构镜像库

本仓库自动同步上游 [dockers-x/cfui](https://github.com/dockers-x/cfui) 的 `main` 与 `v*` 标签，并用 GitHub Actions 原生构建 `linux/amd64` + `linux/arm64` 镜像，推送到 GHCR。

## 镜像

```bash
docker pull ghcr.io/jin66god/cfui:latest
```

可用标签：

- `latest`：最新一次成功构建（上游稳定版本或上游 `main`）
- `vX.Y.Z`：上游对应稳定 tag 的源码
- `X.Y`、`X`：最新稳定版本的主/次版本别名
- `main`、`sha-<7位>`：上游 `main` 的构建

## 自动同步规则

- 每小时检查一次上游 `main` 与标签，也可在 Actions 页面手动运行 `Sync upstream and publish image`。
- 正常更新会同步到本仓库 `main`（并发冲突时用 `--force-with-lease` 防止覆盖他人提交）；本仓库自己的 CI 文件（`.ci/`、`.github/workflows/upstream-sync.yml`、`.github/workflows/docker-multiarch.yml`）始终保留。
- 上游仓库不可用、`main` 为空、核心文件（`go.mod`、`main.go`、`Dockerfile`）缺失，或文件数量骤降（低于上次的 30% 或一次减少超过 200 个文件）时，判定为删库/清空迹象，跳过本轮同步，不删除本地内容。
- 标签只增不删：上游新增的 `v*` 标签会推送到本仓库，上游已有的标签不会被删除或移动。
- 出现新的稳定版本 tag 时，构建该 tag 的 `vX.Y.Z` 镜像并更新 `latest`、`X.Y`、`X`；上游 `main` 有新提交时，构建并推送 `main`、`latest`、`sha-<7位>`。
- 构建失败不会记录为已构建，下一轮调度会自动重试。

## 手动回补构建

Actions -> `Sync upstream and publish image` -> Run workflow -> 勾选 `force_build`，会重新构建最新稳定 tag。

单独构建某个 ref：Actions -> `Multi-arch container image` -> Run workflow，填写 `ref`（默认最新稳定 tag）与 `version`。
