# AGENTS.md — QuaX Mod (`AsCrovo/QuaX`)

面向 AI 与维护者的精简速查卡。完整上游规范见 [`CLAUDE.md`](./CLAUDE.md)。

## 1. Fork 定位

- **上游仓库**：`Teskann/QuaX`（`upstream` remote）
- **本仓库**：`AsCrovo/QuaX`（`origin` remote，主分支 `master`）
- **核心魔改目标**：在保留 QuaX 无广告、本地 SQLite、多账号限流保护的前提下，为全部主要时间线提供**「仅含图片」**与**「隐藏转帖」**正交即时过滤及防空页护栏，并与官方 QuaX 并存安装。

## 2. 包名、版本与签名约束

- **Android `applicationId`**：`com.ascrovo.quax`（[`android/app/build.gradle`](android/app/build.gradle)）
  - **禁止改动** `namespace 'com.teskann.quax'` 与 `android/app/src/main/kotlin/com/teskann/quax/` 包名（减少与 upstream 合并冲突）。
  - 桌面显示名：`QuaX Mod`（[`android/app/src/main/res/values/string.xml`](android/app/src/main/res/values/string.xml)）。
- **版本规则**：[`pubspec.yaml`](pubspec.yaml) `versionName+buildNumber`（如 `5.0.2+40000303`），Release tag 使用 **`quax-mod-v<versionName>`** 避免与上游 `v*` tag 冲突。
- **固定签名**：
  - 本地备份：`C:\Users\As\.android\quax-release.keystore`（**严禁提交进任何 Git 仓库**）。
  - GitHub Actions Secrets：`SIGNING_KEY_B64`、`KEY_STORE_PASSWORD`、`KEY_PASSWORD`、`KEY_ALIAS`。
  - 必须保持签名一致，才能覆盖升级并保留本地 SQLite 数据与 `flutter_secure_storage` 中的 X 登录态。

## 3. 核心模块锚点

| 模块 | 路径 | 职责 |
| --- | --- | --- |
| 过滤核心 | `lib/tweet/media_filter.dart` | `FeedFilterOptions`、纯函数谓词、`isPureRepost`、`PrefService` 独立持久化、`FeedFilterStore` / `OnlyMediaStore`、`fetchBoundedMediaPage` |
| 过滤 UI | `lib/tweet/media_filter_widgets.dart` | `OnlyMediaToggleButton`、`HideRepostsToggleButton`、`FeedFilterMenuButton`（带激活角标 + 双开关快速面板）、`FeedFilterSwitches`、`MediaFilterNotice` |
| 分组 Feed 外壳 | `lib/group/_feed_shell.dart` | 提供 `FeedFilterStore`；Groups/Following 使用紧凑 `FeedFilterMenuButton`（防 360dp 窄屏挤爆标题），For You 使用双一键 `DiscButton` |
| 分组过滤菜单 | `lib/group/_settings.dart` | `showFeedSettings()` 分区展示「即时显示筛选」（仅含图片 / 隐藏转帖）与「拉取选项（X API）」（含原生 `include_retweets`） |
| 分组数据模型 | `lib/group/shown_feed_model.dart` | `ShownFeedView.visiblePosts` 纯投影（`FeedFilterOptions`）与有界 `loadMore()` |
| 分组列表 UI | `lib/group/feed_tweet_list.dart` | 切换任意过滤项时重置滚动锚点，区分暂停上限与真到底并展示对应文案 |
| 通用分页列表 | `lib/tweet/paginated_tweet_list.dart` | `TweetFeedController` 保留 `_rawItems`，支持瞬时切换 `filters` 与 `resumeFilteredLoad()` |
| 首页 Feed | `lib/home/_feed.dart` / `lib/home/_for_you.dart` | 分组与 For You 使用独立 `onlyMediaKey`；For You 传 `compactFilters: false` |
| 列表 / 社群 | `lib/lists/x_list_screen.dart` / `lib/community/community_screen.dart` | `BannerAppBar.actions` 并排挂载 `OnlyMediaToggleButton` + `HideRepostsToggleButton` |
| 书签 / 喜欢 | `lib/home/_saved.dart` | 芯片栏并排挂载「仅含图片」与「隐藏转帖」`FilterChip` 本地过滤 |
| 本地化 | `lib/l10n/intl_en.arb` / `lib/l10n/intl_zh_Hans.arb` | 维护 `images_only`、`hide_reposts`、`feed_display_filters`、`feed_fetch_options`、`clear_filters` 及对应隐藏数/空态文案 |

## 4. 即时显示过滤口径与防空页规则

- **「仅含图片」**：`defaultMediaFilterTypes = {'photo', 'animated_gif'}`（**排除** `'video'`），统一读 `tweet.extendedEntities?.media`；解包 `retweetedStatusWithCard` 并检查 `quotedStatusWithCard`，跳过 `isTombstone == true` 与 `birdwatchQuotedStatus`。
- **「隐藏转帖」**：精准识别纯转帖（`tweet.retweetedStatusWithCard != null`）；开启时过滤纯转帖与转帖引用，**保留原创与引用推文**（引用推文有作者本人发言）。
- **正交叠加（AND）**：
  - 仅开「仅含图片」：保持 v5.0.1 既有行为（保留带图转帖/引用）；
  - 仅开「隐藏转帖」：隐藏所有纯转帖，保留所有原创与引用（不限文字/图片/视频）；
  - 同时开启：仅保留非纯转帖且含静态图/动图的推文（原创带图或引用带图）。
- **线程粒度**：按 `TweetChain` 判定（`chain.tweets.any(matches)`）。
- **持久化**：使用 `PrefService` 两个独立 JSON 字符串键（免 DB 迁移，兼容旧配置，互不覆盖）：
  - `optionOnlyMediaFeeds = 'feeds.only_media'`
  - `optionHideRepostsFeeds = 'feeds.hide_reposts'`
  - Key 规则：分组 `groupId`（主 Feed 为 `'-1'`）、For You `'for_you'`、X 列表 `'list:<id>'`、社群 `'community:<id>'`、书签/喜欢 `'saved'`。
- **防空页护栏**：
  - 单次触发最多自动补拉 `maxAutoPagesPerLoad = 5` 页（遵守 `RequestRegulator` 防限流/封号）。
  - 遇到 429 或网络异常立即停止并交由 `ErrorCard` 展示。
  - 达上限仍无匹配项时标记 `pausedByLimit = true`，按当前激活过滤条件展示准确隐藏数提示与「继续加载更早内容」按钮，绝不误判到底。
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
  - 已移除上游不适用于 fork 的 workflows。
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
- 若上游新增 ARB key，需重新核对 `intl_zh_Hans.arb` 与魔改过滤相关 key。
