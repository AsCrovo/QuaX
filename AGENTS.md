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
- **版本规则**：[`pubspec.yaml`](pubspec.yaml) `versionName+buildNumber`（如 `5.0.4+40000305`），Release tag 使用 **`quax-mod-v<versionName>`** 避免与上游 `v*` tag 冲突。
- **固定签名**：
  - 本地备份：`<USER_HOME>\.android\quax-release.keystore`（**严禁提交进任何 Git 仓库**）。
  - GitHub Actions Secrets：`SIGNING_KEY_B64`、`KEY_STORE_PASSWORD`、`KEY_PASSWORD`、`KEY_ALIAS`。
  - 必须保持签名一致，才能覆盖升级并保留本地 SQLite 数据与 `flutter_secure_storage` 中的 X 登录态。

## 3. 核心模块锚点

| 模块 | 路径 | 职责 |
| --- | --- | --- |
| 过滤核心 | `lib/tweet/media_filter.dart` | `FeedFilterOptions`、`MutedRepostUser` / `MutedReposts`、`isPureRepost`、`isRepostFromMutedUser`、`PrefService` 独立持久化、`FeedFilterStore` / `MutedRepostsStore` / `OnlyMediaStore`、`fetchBoundedMediaPage` |
| 过滤 UI | `lib/tweet/media_filter_widgets.dart` | `OnlyMediaToggleButton`、`HideRepostsToggleButton`、`FeedFilterMenuButton`（带激活角标 + 双开关快速面板）、`FeedFilterSwitches`、`MutedRepostUsersTile` / `showMutedRepostUsersSheet`、`MediaFilterNotice` |
| 分组 Feed 外壳 | `lib/group/_feed_shell.dart` | 提供 `FeedFilterStore`；Groups/Following 使用紧凑 `FeedFilterMenuButton`（防 360dp 窄屏挤爆标题），For You 使用双一键 `DiscButton` |
| 分组过滤菜单 | `lib/group/_settings.dart` | `showFeedSettings()` 分区展示「即时显示筛选」（仅含图片 / 隐藏转帖 / 已隐藏转帖的用户）与「拉取选项（X API）」（含原生 `include_retweets`） |
| 用户主页 | `lib/profile/profile.dart` / `lib/profile/_tweets.dart` | 简介下方提供「隐藏 TA 的转帖 / 已隐藏 TA 的转帖」切换芯片；`Tweets` / `Replies` tab 复用 `TweetFeedController` + `PaginatedTweetList` 过滤并支持有界 5 页补拉 |
| 推文卡片菜单 | `lib/tweet/tweet.dart` | 纯转帖在更多菜单中提供一键「隐藏 @xxx 的转帖 / 恢复显示 @xxx 的转帖」（按外层转发者 `this.tweet.user` 识别） |
| 分组数据模型 | `lib/group/shown_feed_model.dart` | `ShownFeedView.visiblePosts` 纯投影（`FeedFilterOptions`）、有界 `loadMore()`，以及 `rebuild(preservePosition: true)` 保位合并（防 100 条缓存裁剪与多分片前沿挤出锚点） |
| 分组列表 UI | `lib/group/feed_tweet_list.dart` | 切换任意过滤项时重置滚动锚点，区分暂停上限与真到底并展示对应文案；断层无重叠回退时弹出 `refresh_jumped_to_latest` 提示；默认开启全分片串行刷新时顶部展示非阻塞实时进度条、ETA 倒计时与取消按钮（单分片或关闭开关时保持每次拉 1 片行为） |
| 全分片刷新进度 | `lib/group/refresh/full_refresh_progress.dart` / `lib/group/refresh/full_refresh_banner.dart` | `readRefreshAllChunks`（默认 `true`）、`RefreshCancelToken`、`FullRefreshProgress` / `FullRefreshEstimator`（EWMA 平滑 ETA + 监管器冷却叠加）、`RefreshAllChunksSwitch` 与 `AnimationController` 驱动的 `FullRefreshProgressBanner` |
| 通用分页列表 | `lib/tweet/paginated_tweet_list.dart` | `TweetFeedController` 保留 `_rawItems`，支持瞬时切换 `filters` 与 `resumeFilteredLoad()`、刷新保位前置合并去重，以及非 `.separated` 的 `PagedSliverList`（保证子节点索引与 `items` 1:1 对齐） |
| 刷新保位核心 | `lib/tweet/refresh_scroll_anchor.dart` | `readKeepScrollOnRefresh`（默认 `true`）、`readNewPostsPillTimeoutSeconds`（默认 `5`，`0` 不自动消失）、`ScrollAnchorSnapshot`、`resolveRefreshAnchor`（返回 `unseenNewIds`）、`NewPostsTracker`（滑动严格只减不增）、`prependMergeChains` 纯函数 |
| 新帖胶囊与开关 | `lib/tweet/new_posts_pill.dart` | `KeepScrollOnRefreshSwitch`、`NewPostsPillTimeoutPref`（设置页与分组菜单共用）与 `NewPostsPill`（`AnimationController` 驱动自动消失淡出 + 实时剩余数量） |
| 按天核心逻辑 | `lib/tweet/date_filter.dart` | 本地日归类/索引/跳转匹配、`DateFilterStore` / `SavedDateBasisStore`（纯内存态，不持久化）、`DateJumpController`、UTC±1 单日搜索区间、476 字符重打包 `GroupDaySearchSource` / `ListDaySearchSource` / `ProfileDaySearchSource`、早停判断 |
| 按天共享 UI | `lib/tweet/date_filter_widgets.dart` | `showDateJumpSheet`（跳转/仅看某天双模式 + 已加载日期芯片 + Saved 日期口径切换）、`ActiveDateFilterBar`、`EmptyDateNotice`、`DaySeparatorHeader`、`DateFilterIconButton`、`DateBrowseTile` |
| 独立联网按天页 | `lib/tweet/day_browse_screen.dart` | `DayBrowseModel` / `DayBrowseScreen`（路由 `routeDayBrowse`）：纯内存态调用 `Twitter.searchTweets()` 或只读代理串行有界分页，不污染 `FeedCache`，复用 `FeedFilterStore` 与 `MutedRepostsStore` |
| 采集与同步 | `lib/sync/` + `lib/settings/sync_settings_screen.dart` + `lib/settings/sync_backfill_screen.dart` + `tool/sync_relay/` | 三模式同源 APK（`standalone` / `server` / `client`）、SQLite v37 追加归档与补抓任务（`sync_post_archive.is_backfill` / `sync_chunk_state` / `sync_backfill_task`）、双地址 LAN→HTTPS 中转自动切换与 2m 回切、无 100 条截断分页增量同步、禁传 Cookie 配置同步、只读代理路由、仅服务端执行的按天区间补抓调度与静默合入，以及 Android `SyncForegroundService`（`com.ascrovo.quax/sync_service` + 开机自启） |
| 首页 Feed | `lib/home/_feed.dart` / `lib/home/_for_you.dart` | 分组与 For You 使用独立 `onlyMediaKey`；For You 传 `compactFilters: false` |
| 列表 / 社群 | `lib/lists/x_list_screen.dart` / `lib/community/community_screen.dart` | `BannerAppBar.actions` 并排挂载 `OnlyMediaToggleButton` + `HideRepostsToggleButton` |
| 书签 / 喜欢 | `lib/home/_saved.dart` | 芯片栏并排挂载「仅含图片」与「隐藏转帖」`FilterChip` 本地过滤 |
| 本地化 | `lib/l10n/intl_en.arb` / `lib/l10n/intl_zh_Hans.arb` | 维护 `images_only`、`hide_reposts`、`feed_display_filters`、`feed_fetch_options`、`clear_filters` 及对应隐藏数/空态文案 |

## 4. 即时显示过滤口径与防空页规则

- **「仅含图片」**：`defaultMediaFilterTypes = {'photo', 'animated_gif'}`（**排除** `'video'`），统一读 `tweet.extendedEntities?.media`；解包 `retweetedStatusWithCard` 并检查 `quotedStatusWithCard`，跳过 `isTombstone == true` 与 `birdwatchQuotedStatus`。
- **「隐藏转帖」**：精准识别纯转帖（`tweet.retweetedStatusWithCard != null`）；开启时过滤纯转帖与转帖引用，**保留原创与引用推文**（引用推文有作者本人发言）。
- **「对单个用户隐藏转帖」**：全局 `MutedRepostsStore` 维护已屏蔽转帖用户（以 `idStr` 为主键，支持无 `idStr` 时大小写不敏感 `screenName` 兜底，且获得 `idStr` 时自动升级旧条目）。纯转帖仅检查**外层转发者** `tweet.user`（绝不误伤原作者），仍保留该用户原创与引用推文；在用户主页 `Tweets`/`Replies` 上即使响应省略外层 `tweet.user` 也会拦截纯转帖。
- **正交叠加（AND）**：
  - 仅开「仅含图片」：保持 v5.0.1 既有行为（保留带图转帖/引用）；
  - 仅开「隐藏转帖」：隐藏所有纯转帖，保留所有原创与引用（不限文字/图片/视频）；
  - 单用户屏蔽转帖：全页面隐藏该用户作为外层转发者的纯转帖；
  - 任意组合叠加：按 AND 判定（任意一条不通过即过滤）。
- **线程粒度**：按 `TweetChain` 判定（`chain.tweets.any(matches)`）。
- **持久化**：使用 `PrefService` 独立键（免 DB 迁移，兼容旧配置，互不覆盖）：
  - `optionOnlyMediaFeeds = 'feeds.only_media'`
  - `optionHideRepostsFeeds = 'feeds.hide_reposts'`
  - `optionMutedRepostUsers = 'feeds.muted_repost_users'`
  - `optionKeepScrollOnRefresh = 'feeds.keep_scroll_on_refresh'`（布尔，默认 `true`；关闭后恢复原生刷新跳顶）
  - `optionRefreshAllChunks = 'feeds.refresh_all_chunks'`（布尔，默认 `true`；开启后一次刷新按防限流安全节拍串行拉取全部分片，关闭后每次刷新拉 1 片）
  - `optionNewPostsPillTimeoutSeconds = 'feeds.new_posts_pill_timeout_seconds'`（整数，默认 `5`；`0` 表示不自动消失，预设 `0 / 3 / 5 / 8 / 10 / 15`）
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
- **单测入口**：`test/tweet/media_filter_test.dart`、`test/tweet/date_filter_test.dart`（Should 风格 + 简短 `reason`）。

## 6. 云端 CI 构建与发布流程

本机无 Flutter SDK（仅 JDK 21），统一通过精简 GitHub Actions workflow 构建：

- **工作流**：[`.github/workflows/build-android.yml`](.github/workflows/build-android.yml)
  - 触发：`push` 到 `master` + `workflow_dispatch`
  - 步骤：`./build.sh sources` → `flutter analyze` → `flutter test` → 还原签名 keystore → `./build.sh release arm64-v8a` → 上传 Artifact
  - 已移除上游不适用于 fork 的 workflows。
- **本地产物目录**：`./dist/`（已加入 `.gitignore`，仅保留最新一版 APK）。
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
