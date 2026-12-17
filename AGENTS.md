# AGENTS.md

CupO-X（本仓库为 `favoroo/CupO-Q` fork）是 Flutter + media_kit（libmpv）的跨平台极简影院端，支持 macOS / Windows / iOS / Android / Android TV。公开版是空壳，**不内置任何片源**，所有站源与直播源由用户导入。

## 常用命令

- 依赖：`flutter pub get`
- 静态检查：`flutter analyze`（保持 0 issue）
- 测试：`flutter test`
- 构建：`flutter build apk --release --split-per-abi`、`flutter build macos --release`、`flutter build windows --release`、`flutter build ios --release --no-codesign`
- 环境：Dart `^3.14`（Flutter stable 3.50+）

## 目录结构

- `lib/core/models/`：`SiteConfig`、`VodItem`、播放/直播模型
- `lib/core/sources/`：站源引擎与解析（`SubscriptionLoader`、`SourceManager`、`CatVodJsEngine`、`TvBoxJarEngine`、`CmsSourceEngine`、`PanSiteEngine`、`LiveEngine`）
- `lib/core/cloud/`：夸克 / UC / 百度网盘与 `LocalStreamProxy`、`PanResolver`
- `lib/core/player/`、`lib/core/utils/`、`lib/core/storage/`、`lib/core/update/`、`lib/core/metadata/`
- `lib/ui/pages/`：home / browse / detail / player / search / live / library / settings
- `android/app/src/main/kotlin/com/cupo/cupo_x/`：`MainActivity`（MethodChannel 宿主）、`TvBoxJarBridge`
- `android/app/src/main/java/com/github/catvod/`：自写的 TVBox `.jar` 爬虫宿主桩类
- `test/`：单元 / Widget 测试

## 站源类型（`SiteType`）

`cmsJson`、`cmsXml`、`panHtml`、`catvodJs`（CatVodOpen `.js` 猫源）、`tvboxJar`（TVBox/FongMi `.jar` `csp_*` 爬虫，仅 Android，走 `com.cupo.x/tvbox_jar` 通道）。

- 新增 `SiteType` 时，必须补齐 `SourceManager` 的所有分发点（home / category / detail / search / play）及对应加载器分支。
- 不支持 jar 的平台或用户未确认时，`csp_*` 站点要跳过并计入 `skippedJarCount`，不能静默丢失。

## 开发规范

- 改动小而聚焦，跟随现有命名与代码风格；用户可见文案使用中文并保持与现有 toast 一致。
- 每次改动都跑 `flutter analyze` + `flutter test`；解析/映射逻辑补单测，测试用 mock MethodChannel，不依赖外网。
- 不内置片源、不硬编码 Cookie/Token；日志与 toast 中的 URL 凭证用 `HttpClient.redactCredentialsInText` / `maskUserInfoForDisplay` 脱敏。
- 中文域名（如 `肥猫.net`）先经 `IdnUrl.normalize` 转 punycode 再交给 Dio，相对 URL 解析同样处理。
- Android `.jar` 站源只允许用户确认后下载执行；校验 HTTP(S)、体积上限与可选 MD5；交给 `DexClassLoader` 前 jar 文件必须只读（Android 14+ 限制）；release 混淆需保留 `com.github.catvod.**`、`TvBoxJarBridge`、`okhttp3/okio/gson`（见 `proguard-rules.pro`）。
- 构建镜像与本地仓库配置在 `android/build.gradle.kts`、`settings.gradle.kts`（阿里云镜像 + 可选本地仓库）；不要把本机代理、keystore 或临时路径提交进仓库。
- 提交信息用 Conventional Commits（`feat(android):`、`fix(import):`、`docs:` 等）。

## 分支与上游同步

- `main` 保持与 `upstream/main`（`kbykb/CupO-X`）一致，不要直接往 `main` 提交。
- 功能开发在特性分支（当前为 `feat/tvbox-jar`）：`git switch feat/tvbox-jar`。
- 同步上游：`git switch main && git pull --ff-only && git push origin main`，再把特性分支 rebase 到 `upstream/main`：`git switch feat/tvbox-jar && git rebase upstream/main`。
