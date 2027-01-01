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
- 同步时以本仓库的 `.ci/`、`.github/workflows/` 与 `.github/dependabot.yml` 为准，不复制上游这些路径的变更：`GITHUB_TOKEN` 无权推送 workflow 改动，本仓库使用自己的构建流水线；依赖升级由上游仓库的 Dependabot 处理，镜像仓库已停用 Dependabot 版本更新 PR，避免产生无法保留的依赖升级。
- 正常更新会以快进提交同步上游源码到本仓库 `main`，不强制推送，因此 `main` 可以开启禁止强推和禁止删除的分支保护。
- 上游仓库不可用、`main` 为空、核心文件（`go.mod`、`main.go`、`Dockerfile`）缺失，或文件数量骤降（低于上次的 30% 或一次减少超过 200 个文件）时，判定为删库/清空迹象，跳过本轮同步，不删除本地内容。
- 标签只增不删：出现新的上游稳定版本 tag（`vX.Y.Z`）时，把它重新打在本仓库的「该 tag 源码 + 本仓库 `.ci/` 与 `.github/workflows/`」提交上再推送，不移动已有标签；随后构建该 tag 的 `vX.Y.Z` 镜像并更新 `latest`、`X.Y`、`X`。
- 上游 `main` 有新提交时，构建并推送 `main`、`latest`、`sha-<7位>`。
- 构建失败不会记录为已构建，下一轮调度会自动重试。

## 手动回补构建

Actions -> `Sync upstream and publish image` -> Run workflow -> 勾选 `force_build`，会重新构建最新稳定 tag。

单独构建某个 ref：Actions -> `Multi-arch container image` -> Run workflow，填写 `ref`（默认最新稳定 tag）与 `version`。
