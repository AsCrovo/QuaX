# AGENTS.md — QuaX Mod (`AsCrovo/QuaX`)

面向 AI 与维护者的精简速查卡。完整上游规范见 [`CLAUDE.md`](./CLAUDE.md)。

## 1. Fork 定位

- **上游仓库**：`Teskann/QuaX`（`upstream` remote）
- **本仓库**：`AsCrovo/QuaX`（`origin` remote，主分支 `master`）
- **核心魔改目标**：在保留 QuaX 无广告、本地 SQLite、多账号限流保护的前提下，为全部主要时间线提供**「仅含图片」**过滤与防空页护栏，并与官方 QuaX 并存安装。

## 2. 包名、版本与签名约束

- **Android `applicationId`**：`com.ascrovo.quax`（[`android/app/build.gradle`](android/app/build.gradle)）
  - **禁止改动** `namespace 'com.teskann.quax'` 与 `android/app/src/main/kotlin/com/teskann/quax/` 包名（减少与 upstream 合并冲突）。
  - 桌面显示名：`QuaX Mod`（[`android/app/src/main/res/values/string.xml`](android/app/src/main/res/values/string.xml)）。
- **版本规则**：[`pubspec.yaml`](pubspec.yaml) `versionName+buildNumber`（如 `5.0.1+40000302`），Release tag 使用 **`quax-mod-v<versionName>`** 避免与上游 `v*` tag 冲突。
- **固定签名**：
  - 本地备份：`C:\Users\As\.android\quax-release.keystore`（**严禁提交进任何 Git 仓库**）。
  - GitHub Actions Secrets：`SIGNING_KEY_B64`、`KEY_STORE_PASSWORD`、`KEY_PASSWORD`、`KEY_ALIAS`。
  - 必须保持签名一致，才能覆盖升级并保留本地 SQLite 数据与 `flutter_secure_storage` 中的 X 登录态。

## 3. 核心模块锚点

| 模块 | 路径 | 职责 |
| --- | --- | --- |
| 媒体过滤核心 | `lib/tweet/media_filter.dart` | 纯函数谓词、`PrefService` 持久化、`OnlyMediaStore`、`fetchBoundedMediaPage` |
| 媒体过滤 UI | `lib/tweet/media_filter_widgets.dart` | `OnlyMediaToggleButton`（顶栏高亮切换）、`MediaFilterNotice`（隐藏数与继续加载） |
| 分组 Feed 外壳 | `lib/group/_feed_shell.dart` | 提供 `OnlyMediaStore`，顶栏默认渲染 `OnlyMediaToggleButton` |
| 分组过滤菜单 | `lib/group/_settings.dart` | `showFeedSettings()` 底部菜单同步「仅含图片」开关 |
| 分组数据模型 | `lib/group/shown_feed_model.dart` | `ShownFeedView.visiblePosts` 纯投影与有界 `loadMore()` |
| 分组列表 UI | `lib/group/feed_tweet_list.dart` | 切换时重置锚点，区分暂停上限与真到底 |
| 通用分页列表 | `lib/tweet/paginated_tweet_list.dart` | `TweetFeedController` 保留 `_rawItems`，支持瞬时切换与 `resumeFilteredLoad()` |
| 首页 Feed | `lib/home/_feed.dart` / `lib/home/_for_you.dart` | 分组与 For You 使用独立 `onlyMediaKey` |
| 列表 / 社群 | `lib/lists/x_list_screen.dart` / `lib/community/community_screen.dart` | `BannerAppBar.actions` 挂载 `OnlyMediaToggleButton` |
| 书签 / 喜欢 | `lib/home/_saved.dart` | 芯片栏新增 `FilterChip` 本地过滤 |
| 本地化 | `lib/l10n/intl_en.arb` / `lib/l10n/intl_zh_Hans.arb` | 新增 `images_only`、`images_only_hidden_count`、`load_more_older_posts`、`no_posts_with_images` |

## 4. 「仅含图片」判定口径与防空页规则

- **默认匹配类型**：`defaultMediaFilterTypes = {'photo', 'animated_gif'}`（**排除** `'video'`）。
- **字段读取**：统一读 `tweet.extendedEntities?.media`。
- **转推与引用**：先解包 `retweetedStatusWithCard` 得到主体，再查主体与 `quotedStatusWithCard`（同样解包转推）；跳过 `isTombstone == true` 与 `birdwatchQuotedStatus`。
- **线程粒度**：按 `TweetChain` 判定（`chain.tweets.any(matches)`），保留线程上下文。
- **持久化**：使用 `PrefService` JSON 字符串键 `optionOnlyMediaFeeds = 'feeds.only_media'`（免 DB 迁移，不影响上游备份表结构）。
  - 分组：`groupId`（主 Feed 为 `'-1'`）
  - For You：`'for_you'`
  - X 列表：`'list:<id>'`
  - 社群：`'community:<id>'`
  - 书签/喜欢：`'saved'`
- **防空页护栏**：
  - 单次触发最多自动补拉 `maxAutoPagesPerLoad = 5` 页（严禁无上限循环，遵守 `RequestRegulator` 防限流/封号）。
  - 遇到 429 或网络异常立即停止并交由 `ErrorCard` 展示。
  - 达上限仍无匹配项时标记 `pausedByLimit = true`，界面展示「已隐藏 N 条无图片推文」+「继续加载更早内容」按钮，绝不误判到底。
  - 底层 `ShownFeed.shown` 与 `TweetFeedController._rawItems` 均保持未过滤状态，切换开关零网络请求瞬时恢复。

## 5. 代码规范与常用验证

- **状态管理**：新状态优先用 `flutter_triple` `Store<T>` + `ScopedBuilder`。
- **无硬编码文本**：所有用户可见字符串必须写入 ARB 并通过 `intl_utils:generate` 重新生成 `lib/generated/`。
- **无随意定时器**：遵循上游 `CLAUDE.md`，不要为掩盖问题加 `Timer` / `Future.delayed`。
- **单测入口**：`test/tweet/media_filter_test.dart`（Should 风格 + 简短 `reason`）。

## 6. 云端 CI 构建与发布流程

本机无 Flutter SDK（仅 JDK 21），统一通过精简 GitHub Actions workflow 构建：

- **工作流**：[`.github/workflows/build-android.yml`](.github/workflows/build-android.yml)
  - 触发：`push` 到 `master` + `workflow_dispatch`
  - 步骤：`./build.sh sources` → `flutter analyze` → `flutter test` → 还原签名 keystore → `./build.sh release arm64-v8a` → 上传 Artifact
  - 已移除上游不适用于 fork 的 workflows（`claude_review_fix.yml`、`client_transaction_id_fix.yml`、`triage_apply.yml`、`new_version.yml`、`ci.yml`、`release.yml`）。
- **本地产物目录**：`D:\orca\QuaX\dist\`（已加入 `.gitignore`，仅保留最新一版 APK）。
- **发布步骤**：
  1. 确认 CI run 全绿后下载 `arm64-v8a` Release APK 至 `dist/quax-mod-v<ver>-arm64-v8a-release.apk`。
  2. 核验包名（`com.ascrovo.quax`）、版本号、签名证书 SHA-256 与 keystore 一致。
  3. 推送附注 tag `quax-mod-v<ver>`，使用 `gh release create` 发布中文更新日志 + APK + `SHA256SUMS.txt`。

## 7. 同步上游注意事项

```bash
git fetch upstream
git rebase upstream/master   # 或 merge，重点检查 constants.dart / l10n / build.gradle / feed_tweet_list.dart / paginated_tweet_list.dart
```

- 上游 `lib/client/` 的 X 接口与 `x-client-transaction-id` 修复通常可直接跟随合入。
- 若上游新增 ARB key，需重新核对 `intl_zh_Hans.arb` 与新增的 4 个魔改 key。
