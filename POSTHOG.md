# 使用统计接入

PostHog Flutter SDK 5.61.0，美国区项目 748276。实现位于 `lib/data/analytics/analytics_service.dart`，正式构建启动时默认启用统计，不提供统计设置项，独立于 Sentry。旧版 `analytics/enabled` 值不再控制采集。

Release 默认包含公开 Project Token；debug 默认不配置。Personal API Key 不进入本仓库或安装包。

```sh
flutter test test/analytics_privacy_test.dart
python3 ../test-integration/app/native/run.py device --device macos analytics_smoke_test.dart -- \
  --dart-define=POSTHOG_PROJECT_TOKEN=YOUR_PUBLIC_PROJECT_TOKEN \
  --dart-define=ANALYTICS_ENVIRONMENT=validation
```

增加或修改事件时，同时更新两处：

- `lib/data/analytics/analytics_events.dart`：允许上报的事件、每个事件的属性，以及页面名。未登记的事件或属性在 debug 和测试中直接报错，在正式版中丢弃。属性的取值规则在 `analytics_service.dart`。
- 兄弟仓库 `build/analytics/events.json`：App、官网、支付和采集器全部事件的触发时机、平台和负责的代码。`python3 ../build/analytics/test_events.py` 核对它与各仓库代码、看板是否一致。

约定：一件事只记一个事件；结果一律用 `status`，失败时带 `error_category`，能细分时再带 `failure_reason`；页面名在 `RouteSettings` 中写固定值，不用控件类名，改类名不改页面名。

配置了公开 Project Token 的构建启动时自动初始化 SDK。全部事件见 `lib/data/analytics/analytics_events.dart`。上报仅允许有限枚举和布尔业务属性；禁止路径、文件名、来源地址、对话和密钥。原生自动生命周期、问卷和功能旗标均关闭；会话回放在智能电视系统（Tizen、webOS、Vega）以外开启，并遮蔽文本、图片和自绘内容。

桌面播放器子窗口只向主窗口转交白名单事件，由主窗口统一检查初始化状态与发送，避免重复 SDK 实例。业务异常、SDK 不可达和上报失败不影响播放。

macOS debug 构建和原生真实上报已验证；其他平台的 SDK 及多窗口行为需各自验收。原生测试覆盖旧版关闭偏好与 SDK opt-out 状态下自动启动统计。首次可观测是 SDK 首次记录到的安装标识，不能当作准确安装量；网络、构建配置和初始化失败都可能造成观测缺失。

运维、后台看板和采集说明见兄弟仓库 `build/docs/posthog.md`；完整设计见 `design/engineering/posthog_growth_analytics.md`。

2026-12-05：新增支付埋点 `pricing_viewed`、`plan_selected`、`checkout_failed`、`checkout_cancelled`。仅允许有限枚举 provider/plan_id；购买意向可携带匿名 SDK UUID 与统计环境，让服务端验单后的成交连接到本安装的漏斗，不上传账号/Space/邮箱。统计未初始化或读取身份失败仍可正常购买。成交由 API 服务端记录，客户端商店回调和 Stripe 返回页不直接报告成交。完整部署及计数边界见 `../build/docs/posthog.md` 的支付转化漏斗章节。

2026-12-19：`source_added` 在新来源保存成功后记录，来源编辑和连接测试使用各自的流程。Space 配对在加入设备完成后记录 `space_pairing_completed`，管理员批准 Connector 绑定后记录 `connector_binding_approved`。`source_added` 与 `playback_started` 可按布尔属性 `connector_source` 筛选 Connector 来源及其成功起播，现有 `route` 可进一步区分直连和 Relay。

AI 和插件激活漏斗使用七天转化窗口。AI 从本安装第一次接受的请求到第一次成功返回可见回复，后续重试可以完成转化。MCP 从用户保存的 MCP 配置到该配置下首次成功工具调用，连接探测不计入调用。内置插件从新建或重新启用的来源实例、或选择本机 Whisper 开始，分别在首次成功的来源操作或交付转录结果时转化。默认始终开启且没有用户启用动作的插件没有进入漏斗。MCP 配置和内置启用使用独立随机 ID，设备本地仅保存配对状态。事件不包含请求或回复、服务地址、凭据及工具参数。

诊断事件记录 AI 失败分类、用户发起的 MCP 探测和实际调用结果，以及远程起播所处的路径、阶段和失败分类。字幕任务标记本机、平台或自建 HTTP 后端。Tizen 使用 PostHog 的 Dart 上报实现，平台填 `tizen`，会话回放关闭。

2026-12-20：新增 `playback_video_decoding`，每次视频播放累计播满 3 秒后记录一次实际解码方式，音频和音频封面图不记录。硬解、软解和未知都上报，硬解率 = `decode_mode=hardware` ÷（`hardware` + `software`），`unknown` 单独观察。libVLC 从自身日志识别解码器，但 Android 版绑定不提供日志，和 Tizen 系统播放器一样固定为 `unknown`；播放不足 3 秒及报告后才发生的软解回退不在统计内。

- 影片技术参数：`video_codec`、`video_profile`、`video_width/height`、`video_fps`、`video_bit_depth`、`video_bitrate_kbps`、`pixel_format`、`dynamic_range`、`dolby_vision_profile`、`container`，读不到的字段省略。不含片名、文件名和路径，用 `playback_id` 关联同次播放的其他事件。
- 解码器：`hardware_decoder`（如 `videotoolbox`、`mediacodec`）、`playback_engine`（`vlc`、`mpv`，三星和 LG 电视自带的播放器为 `system`）。
- `software_reason`：mpv 走软解的原因，由 mpv 日志归类为固定枚举，不上传日志原文。libVLC 软解不带此字段。
  - `codec_not_allowed`：编码不在 `hwdec-codecs` 白名单，是我们自己的策略（如 Android 上的 AV1、MPEG-4）。
  - `no_decoder` / `no_usable_decoder`：本次构建没有该编码的硬解器 / 有但都不适用于当前输出。
  - `device_unavailable`：硬解设备创建失败或被禁用，多与驱动有关。
  - `format_unsupported`：显卡硬解器不支持这个编码、Profile、位深或色度格式（如 Radeon RX 560 解 AV1）。
  - `init_failed` / `decode_failed`：硬解初始化失败 / 解码中途出错后回退。
  - `disabled`：没有请求硬解；`unknown`：日志无法归类。
  - 原因取 mpv 最后尝试的硬解器。Windows 内嵌播放时 `d3d11va` 必然拿不到窗口设备，mpv 随后改试 `d3d11va-copy`。package-media 修复前只记第一个失败，所以显卡不支持该编码的情况会被误标为 `device_unavailable`，比如 2026-12-21 前 Windows AV1 的软解。
- `video_level`：FFmpeg 的 Level 编号，如 H.264 的 41（4.1）、HEVC 的 153（5.1）。需要带 `codec-level` 补丁的 libmpv，否则省略。
- 设备：`device_model`、`device_identifier`、`device_chip`、`gpu_model`、`gpu_driver`（Windows 为驱动版本，多显卡时与 `gpu_model` 同序；Linux 为驱动名加驱动或内核版本）、`os_version`、`physical_device`（仅 iOS/Android，用于排除模拟器）。不含用户起的设备名、计算机名和序列号。Linux 的 `gpu_model` 是 PCI `vendor:device` 编号；Tizen 无设备字段。

2026-12-27：主导航「问问」（AI 对话）页的上报名由内部名 `plugins` 改为 `ask`，涉及 `$screen` 的 `$screen_name`，以及 `screen_usage`、`ui_interaction` 的 `screen_name`。旧版本和历史数据仍为 `plugins`，跨版本统计时需合并两个值；它不表示插件管理页。

2026-12-27：新增首次使用、登录和添加来源的埋点，用来判断新用户停在哪一步。均只上报枚举、布尔值、次数和时长，不含地址、账号、输入内容和错误原文。

- 欢迎页的页面名为 `welcome`；此前版本把它记为 `home`，所以旧数据里首次打开的 `home` 时长包含欢迎页。
- `welcome_choice`：在欢迎页点了哪一项，`apple` / `google` / `email` / `join`（扫码加入空间）/ `skip`。
- `sign_in_completed`：`sign_in_method` 为 `apple` / `google` / `email` / `register`，`status` 为 `success` / `failed` / `cancelled`，失败带 `error_category`，能细分时带 `failure_reason`：`email_required`（服务端要求邮箱，如只绑定手机号的 Apple 账号）、`invalid_response`、`provider_failed`、`provider_not_handled`、`provider_not_interactive`、`provider_unknown`（后五项为 Apple 返回的错误，`provider_unknown` 常见于设备未登录 Apple 账号）。每次尝试记一条；未登录就离开邮箱登录页记为 `cancelled`，并用 `input_started` 标明是否输入过。改空间密码时的身份复核不记录。
- `source_form_opened`：打开新增来源表单，带 `source_type`。编辑已有来源和设置 Connector 来源不记录。
- `source_connect_attempted`：每次点连接的最终结果，带 `status`、`error_category`、`duration_ms`。它包含输入校验和媒体服务器登录；1.1.8 及更早版本的 `source_connection_completed` 只覆盖其后的连接测试，所以 Jellyfin/Emby 登录失败等情况不会出现在旧事件里。
- `source_form_closed`：离开表单时记录，`form_step` 是走到的最远一步：`opened` → `input` → `sign_in`（Plex 或网盘授权）→ `connect_failed` → `connected` → `added`；另有 `input_started`、`attempt_count`、`duration_ms`。App 直接被关闭时可能只有 `source_form_opened`。
- `$screen` 增加 `source_count`（已保存的来源数）和 `ai_configured`（AI 是否可用），用来区分“没有可做的事”和“看了没做”。AI 模块未加载时省略后者。
- `screen_usage` 增加 `usage_end`：`navigation`（切换页面）/ `background`（切出 App）/ `interval`（每分钟定时）/ `closed`。用户最后一条为 `background` 时，对应的 `screen_name` 就是离开时的页面。
- `playback_progress`、`playback_finished` 增加实际播放速度：`expected_media_ms` 是出画后按倍速应走的时长，`advanced_media_ms` 是实际走的时长，`playback_speed_percent` 是两者之比，正常约为 100。跳转、暂停、缓冲不计入，不足 5 秒时省略。解码或渲染跟不上时，缓冲仍为 0，但该值明显低于 100。
- 同两个事件增加 `shown_frames`、`dropped_frames`，每 5 秒采样一次，取最后一次；播放器不提供计数时省略或为 0。
- `platform` 新增 `android_tv`：Android 电视和盒子不再与手机同报 `android`。旧版本仍为 `android`，历史数据可用 PostHog 的 `$device_type = TV` 辅助区分。
- `source_form_detail`：新增表单按来源类型记录首次填入的字段（含自动或语音填充），以及文件夹选择、发现、授权、校验、连接测试、保存异常和退出时缺少的条件。仅记录固定字段名和归类后的结果。
- `source_picker_closed`：离开来源类型列表时记录，`selected` 为是否点过某个类型（`source_type` 是最后点的），`focused_source_type` 是遥控器或键盘最后停在的类型，`scroll_percent` 是列表最远看到的比例。
- 电视端的 `screen_usage` 增加 `key_count`，即这段停留内的遥控器按键次数，只计数，不记录按了什么键。

2026-12-27：修正四处失真的统计，并补充定位问题所需的字段。均只上报枚举、布尔值、数字和代码位置，不含路径、地址、片名和错误原文。

修正（旧版本数据仍有这些偏差，跨版本比较时注意）：

- `$exception` 不再包含 Sentry 的开播性能记录。旧版本抽样 20% 的开播会各多记一条 `error_type=Exception`，紧跟在 `playback_startup_completed` 之后。
- 开播 30 秒仍没有计到画面、但媒体确实在前进（至少 3 秒）或停在光盘菜单时，记为 `success`，`startup_boundary=playing_state`，`startup_ms` 取开始播放的时刻。旧版本记为 `timeout`，且没有 `playback_started`。画面全黑但时间在走的情况也会记为成功，需结合 `shown_frames` 判断。
- 桌面端退出 App 时补发未结束的 `playback_finished`，以及 `usage_end=closed` 的 `screen_usage`，最多等 2 秒。崩溃或强制结束进程仍会缺失。
- 打开失败的 `error_category` 按实际错误归类。旧版本把来源不认识的错误一律记为 `network`，包括本地文件错误。

新增：

- `failure_reason`（`playback_startup_completed`、`source_connect_attempted`）：`file_missing`、`source_missing`（本地文件夹本身不在，如硬盘已拔出）、`access_denied`、`sign_in_required`、`storage_error`、`server_error`（HTTP 5xx）、`request_rejected`（其他 HTTP 错误）、`invalid_response`、`host_lookup`、`connection_refused`、`unreachable`、`tls`、`timeout`、`port_in_use`（本机端口被占用）、`other`。无法细分时省略。
- `$exception` 增加 `error_code`、`error_module`、`error_function`、`error_line` 和 `handled`。位置取调用栈中离出错点最近的本项目代码；错误码为内部错误码、平台错误码或 `os_<系统错误号>`。PostHog 按类型、错误码和位置分组。
- `playback_method`（开播事件）：Jellyfin/Emby 的 `direct_play` / `remux` / `transcode`，其他来源省略。配合 `resolve_ms`、`open_started_ms`、`first_source_byte_ms` 判断开播慢在哪一段。
- `disc_content`：光盘当前播放 `menu` / `title` / `unknown`；`disc_menu_ms`（`playback_progress`、`playback_finished`）是停在菜单的时长，已包含在 `playing_ms` 内。非光盘省略。
- `player_fullscreen_changed`：桌面播放器进入或退出全屏，带 `fullscreen`、`status`、`duration_ms`（上一状态持续的时长）、`viewport_display_percent`（1 秒后界面面积占显示器的百分比）和 `playback_id`。Windows 上画面被放大时 Flutter 得到的尺寸仍是正确的，所以该百分比发现不了这类问题，要看短时间内反复进出全屏。

2026-12-27：合并重复事件，统一结果字段，补上缺失的功能（`schema_version` 3，1.1.8 之后的版本）。

不再发送：

| 旧事件 | 现在用 |
| --- | --- |
| `app_usage` | `screen_usage` 的 `duration_ms` 之和，两者一直是同一段时间 |
| `ui_interaction` | `screen_usage` 的 `tap_count`；不再采集点击坐标 |
| `playback_started` | `playback_startup_completed` 且 `status=success`，0.1.3 起每次开播都有 |
| 来源的 `builtin_plugin_enabled`、`builtin_plugin_first_use_succeeded` | `source_added`；这两个事件只剩本机 Whisper |

口径变化：

- `playback_failed` 只表示已经开始播放后出错中断，带 `source_type`、`playback_engine` 和中断位置 `position_ms`，能细分时带 `failure_reason`。断流后自动换流失败也算；换流成功不算。超过 30 秒才开播、之后又中断的也算。没能开播只看 `playback_startup_completed` 的 `failed` / `timeout`。旧版本里部分开播失败会记，超时不记。
- `source_connection_completed`、`library_scan_completed` 的布尔值 `success` 改为 `status`。前者只在编辑已有来源时记录，由表单上报，范围与 `source_connect_attempted` 相同；新来源只看后者，系统检测不再计入。连接途中关闭表单记 `cancelled`。
- `pricing_viewed` 只在打开套餐选择页时记录，当前套餐概览和流量用量不再计入。
- `subtitle_generation_completed` 失败时带 `error_category`。
- `app_session_started` 带设备型号、芯片、显卡和系统版本，没播放过视频的安装也能看到机型。Tizen、webOS、Vega 仍没有这些字段。
- 桌面独立播放器窗口使用期间，时长和点击都记在 `screen_name=player`，由主窗口统一计时，不重复；点回主窗口或关闭播放窗口后，再记主窗口的页面。主窗口被遮住或最小化时，播放窗口可见就继续计时。旧版本记在主窗口当前页，点击记在 `home`。
- 所有页面路由都有固定页面名，宽屏设置按所选分类上报 `settings_*`。旧版本中这些页面的时长算在上一个页面。
- 页面名 `AppPage` 拆为 `PluginDetails` 和 `ExternalServiceDetails`，`settings_page` 改为 `settings_<分类>`。

新增，均只有结果、耗时和数量：

- `source_removed`
- `metadata_batch_completed`：后台匹配一批影片，带匹配、未匹配、待选择、失败的数量；未配置影片资料服务算失败，`error_category=configuration`；中途被打断的（如来源设置改变）不计入任何数量，整批都被打断时不上报。Android 与 tvOS 的系统后台任务没有 SDK，结果先存本机（最多 50 批），下次打开 App 时上报，事件时间为上报时间；`metadata_search_completed`：手动搜索。
- `online_subtitle_search_completed`、`online_subtitle_download_completed`：中途关闭面板记 `cancelled`
- `voice_input_completed`：`voice_purpose` 为 `assistant` / `source_form`；中途关闭或切换对话记 `cancelled`
- `picture_in_picture_started`、`smooth_motion_changed`、`smooth_motion_download_completed`
- `web_playback_enabled`、`web_playback_started`（仅桌面端）
- `space_sync_completed`：只在结果与上次不同时记录，不能用来算同步次数或成功率。

测试运行：用正式包做自测时设置环境变量 `OPENPLAYX_TEST_RUN=1`（桌面端），事件的 `environment` 改为 `validation`，不计入正式数据。截图巡检和调试数据构建（`OPENPLAYX_SNAPSHOT_TOUR`、`OPENPLAYX_DEBUG_SEED`）自动归入 `validation`。Linux 安装包的启动检查（`build/scripts/app/linux/verify-window.sh`）已设置该变量。

2026-12-31：新增视频缓存指标。

- `playback_cache_finished`：经过磁盘缓存的播放（目前为 SMB）在释放片源时记录一条，用 `playback_id` 与其他播放事件关联，带 `source_type`、`route`（`direct` / `relay`）。
  - `cache_read_bytes`、`source_read_bytes`：播放器从缓存读到的字节，和从来源传输的字节（含预缓存）。命中率 = `cache_read_bytes` ÷（`cache_read_bytes` + `source_read_bytes` − `prefetched_bytes`）。Relay 流量按 `route=relay` 汇总 `source_read_bytes`，再除以 `playback_finished` 的 `playing_ms`。
  - `prefetched_bytes`、`unused_prefetch_bytes`：预缓存的字节，和其中播放器始终没有读取的部分；两者之比就是浪费的比例。
  - `read_ahead_seconds`（结束时的预缓存目标）、`throughput_kbps`、`video_bitrate_kbps`（文件平均码率）。
  - `cache_used_mb`、`cache_limit_mb`（实际生效的上限）、`low_space_count`（因空间不足放弃的写入次数）、`write_failure_count`、`process_memory_peak_mb`（整个进程的峰值，不只是播放器）。
  - iOS 与 tvOS 不上报 `cache_limit_mb` 和 `low_space_count`：它们由磁盘剩余空间推算，Apple 按隐私清单中声明的用途禁止将其传出设备。
  - 单项字节数超过 2,592,000,000 时按该值上报。
- `playback_progress`、`playback_finished` 增加 `seek_count` 和 `seek_recovery_ms`：观众跳转后恢复播放的次数与总等待时长，平均值为两者相除。开播时跳到上次位置、跳转后暂停的不计入。
