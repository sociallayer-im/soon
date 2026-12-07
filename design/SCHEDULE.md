# 日历（Schedule）

状态：已上线（2026-12-07）。sola.day 和 soda.fan 两边都已部署。
范围：群组日历的四个视图（列表 / 紧凑 / 周 / 场地），包括后端 `GET /api/v1/events` 的日历用法和前端 `seastar-app/src/app/(iframe)/schedule/*`。

| 部署 | 后端 | 前端 |
|---|---|---|
| sola.day | soon `main` `b0206c1` | `seastar-app@6319305` |
| soda.fan | soon `integration/soda-merge` `2685a78`（同样的提交，cherry-pick） | `seastar-app@6319305`（中国区构建配置） |

本次没有数据库迁移。

## 0. 已确认的决定（2026-12-07）

1. **手机端优先修复**：iPhone 上日期条只显示两天半，用户看不出还能横向滚动。三个视图的手机布局都要改。
2. **桌面端不能降级**：桌面布局保持原样，只修了周视图卡片上主持人与场地文字重叠的问题。
3. **紧凑视图**：箭头改为"前一天 / 后一天"；有活动的日期标小圆点。小圆点不能靠加载整周活动来实现，所以新增一个轻量接口（§3.3）。
4. **周视图手机端卡片颜色**：和桌面一致，先取第一个标签的颜色，没有标签再取分会场（track）的颜色。
5. **数据加载**：不加载用不到的天数和字段；活动详情在点开卡片后再异步加载，而且弹窗先打开，不等数据。
6. **跨天活动一起修**：以前只在开始那天出现，现在在覆盖的每一天都出现。

## 1. 入口

| 视图 | 页面 | 加载器 |
|---|---|---|
| 列表 | `/event/<group>/schedule/list` | `schedule/list/[grouphandle]/data.ts` |
| 紧凑（单日） | `/event/<group>/schedule/compact` | `schedule/compact/[grouphandle]/data.ts` |
| 周 | `/event/<group>/schedule/week` | `schedule/week/[grouphandle]/data.ts` |
| 场地 | `/event/<group>/schedule/venue` | `schedule/venue/[grouphandle]/data.ts` |

`(normal)/event/[grouphandle]/schedule/*` 只是外壳，内容来自 `(iframe)/schedule/*`，所以嵌入（iframe）和站内是同一份代码。日视图（day）不在切换器里，本次未改。

`/schedule` 不带日期时，以前会跳到 `start_date=undefined`，现在不再带这个参数。

## 2. 手机端交互

断点是 Tailwind 的 `sm`（640px）。手机布局只在 `sm` 以下出现，桌面保持原样。

### 2.1 共用的周日期条（`list/[grouphandle]/ListPagination.tsx`）

- 桌面：保留原来的横向日期条（`hidden sm:flex`）。
- 手机：
  - 一周 7 列网格，星期在上、日期在下，整周都在屏幕内，不用横向滚动。
  - 选中日实心填充（#6CD7B2），今天加描边。
  - 有活动的日期下面有小圆点；上方显示月份。
  - 在日期条上左右滑动切换一周。
- 参数：
  - `eventDays?: string[]`：有活动的日期，格式 `'MMM DD'`（英文）。传 `undefined` 表示"还不知道"，这时不画圆点，也不把日期变灰。
  - `stepByDay?`：箭头按天移动，而不是按周。
  - `phoneOnly?`：只渲染手机版（周视图手机布局用）。
  - `lang`：多语言。

列表、紧凑、周三个视图共用这一个组件。紧凑视图原来自己的一份拷贝已删除。

### 2.2 列表视图

使用上面的日期条，小圆点来自已加载的一周活动。

### 2.3 紧凑视图（单日）

- 手机上箭头是"前一天 / 后一天"；在活动列表上左右滑动也是按天移动，在日期条上滑动按周移动。
- 小圆点来自 `GET /events/days`（§3.3），每周、每次换筛选条件请求一次。
- 换日期时不再用整页 loading 遮住页面：列表变暗，顶部出现一条细进度条。请求带序号，只有最后一次请求的结果会更新列表。
- 当天的标题写明日期和活动数（`Schedule day events count`），没有活动时显示 `Schedule day no events`。

### 2.4 周视图（`week/[grouphandle]/MobileWeekView.tsx`）

以前手机上把页面撑到 1024px，整页（包括顶栏）都能横向拖动，一屏不到三天；卡片固定 220px 宽，跨天活动横跨多列，放不下。

现在手机上：
- 顶部是共用日期条。点某一天，下面的列滚动到那一天；滚动时选中日也跟着变。
- 每天一列，按列吸附滚动，一屏两列，第三列露出一部分提示可以继续滑动（`w-[45%]`）。
- 每列只排当天的活动。跨天活动放在每天顶部的"多天活动"区里（`Schedule multi-day events`）。
- 卡片精简：时间、两行标题、第一个标签（多出的显示 `+N`）、地点；线上活动显示"线上"。左侧色条和标签圆点的颜色规则与桌面相同：第一个标签，其次分会场，都没有时用灰色。置顶活动用浅黄底色。
- 不在本周时，显示"本周"按钮。
- `?popup=<id>`（分享链接）在手机布局里也能打开对应活动。
- 群组没有设置时区时，按 UTC 分日，时间按活动自己的时区显示，和桌面一致。
- 点最后几天时，列无法滚到最左边，滚动位置会把选中日"弹回"前一天。所以点击触发的滚动期间（700ms）不根据滚动位置改选中日。

只渲染一种布局：服务端按 User-Agent 先猜手机还是桌面（`initialMobile`），浏览器端用 `matchMedia('(max-width: 639px)')` 校正。以前两套布局都会渲染出来再用 CSS 隐藏。

桌面的一处修复（`WeeklyViewEventItem`）：内容多的卡片上，主持人和场地文字叠在一起。现在场地放在卡片底部单独一行，中间部分（分会场、标签、主持人）超出时裁掉。内容少的卡片外观不变。

### 2.5 场地视图

跨天活动按当天截断后再画，不会画出当天的时间轴。

## 3. 后端接口

### 3.1 `GET /api/v1/events?view=schedule`（`ScheduleEventBlueprint`）

只返回日历卡片要画的字段：

- `id, title, start_time, end_time, timezone, tags, pinned, recurring_id, external_url, meeting_url, group_id`
- `owner`：`{id, name, nickname, image_url}`
- `track`（`TrackRefBlueprint`）、`venue`（`VenueRefBlueprint`）
- `place`：`{name, latitude, longitude, place_id}`
- 登录时的 `is_attending / is_starred / is_owner`

不返回群组、门票、价格、封面、描述，查询也不再预加载群组和门票。只查 `EventsController::SCHEDULE_COLUMNS` 这些列。可见性规则、筛选参数与普通 `events#index` 完全相同。

### 3.2 `overlap=1` 与默认时区

- `overlap=1`：`start_date` 的条件从 `start_time >= start_date` 改为 `end_time >= start_date`，即"在这个时间窗口内进行中"。所以在窗口开始前开始、还没结束的跨天活动也会返回。
- 不带 `timezone` 时，日期按所筛选群组的时区解析（`filter_zone`），再没有就用 UTC。这样日历不用先拿到群组信息，就可以和群组请求并行发出活动请求。

### 3.3 `GET /api/v1/events/days`

```
GET /api/v1/events/days?group_id=&start_date=&end_date=&timezone=[&overlap=1][&joined=1][&skip_multi_day=1]
=> { "days": ["2026-12-01", "2026-12-03"] }
```

- 返回有活动的本地日期（按 `timezone`，格式 `YYYY-MM-DD`），用于日期条上的小圆点。
- 筛选和可见性规则与 `events#index` 相同，另外支持日历自己用的两个筛选：`joined=1`（我参加的）和 `skip_multi_day=1`（不含跨天活动）。
- 带 `overlap=1` 时，跨天活动覆盖的每一天都算（`generate_series`）。
- 窗口最多 62 天（`MAX_DAYS_RANGE`），缺日期或超范围返回 400。
- 未登录时可缓存 30 秒。

以前要标圆点，只能把一周活动全部拉下来：muShenzhen 一周 34–75 KB。这个接口只返回几十个字节。

### 3.4 soda.fan 分支的差别

`integration/soda-merge` 上的 `events#index` 预加载多一个 `:event_roles`，并保留了 soda 自己的 `tag_suggestions`、`browse_all` 等参数。日历的三项改动（§3.1–3.3）和主线相同。

## 4. 前端加载结构

### 4.1 只加载一次、只加载需要的

- `schedule/utils.ts`：
  - `fetchScheduleEvents()` 统一请求 `view=schedule&overlap=1`（SDK `getScheduleEvents`）。
  - `toScheduleEvent()` 把精简字段转换成视图原来使用的结构（没有封面，`cover_url` 为空）。
  - `scheduleGroup(group)` 把传给浏览器的群组精简成视图实际用到的字段：`id, name, nickname, image_url, timezone, event_tag_list`、`tracks {id, name, title}`、`venues {id, name, image_urls}`。
- 以前每个活动会被序列化两次传到浏览器：一次在加载器的 `data.events`，一次在分组或排好位置的列表里。现在加载器返回 `events: []`，只传一次。
- 列表视图：在本周之前就开始的跨天活动，归到本周第一天。

### 4.2 并行请求（`schedulePage.ts`）

- URL 带 `start_date` 时，活动请求和群组请求同时发出（`prefetched`）。
- 不带 `start_date` 时，"跳到下一个有活动的日期"的查询也和群组请求并行，不再串行等待。

### 4.3 点开卡片（`src/hooks/useScheduleEventPopup.tsx`）

- `showPopup(eventId, groupId, starred, lang, onHighlighted?, preview?)` 立即打开弹窗，不再先显示全屏 loading。
- 弹窗先用卡片已有的信息（`preview`：时间、标题、标签、地点）画出来，其余部分显示骨架屏。
- 然后并行请求三样东西：
  - 活动详情：`getEventDetailById`，带登录 token，`includeParticipants: false`。带 token 才能拿到自己的报名状态（`current_participant`），仅成员可见的活动也才能打开。不带参与者列表，muShenzhen 的一个活动从 12.5 KB 降到 4.7 KB。
  - 群组：带缓存，按 token 区分。
  - 当前用户资料：带缓存。
- 加载失败时提示错误并关闭弹窗。
- `checkEventPermissionsForProfile`（`src/utils/index.ts`）：有参与者列表时用列表判断，没有时用 `[current_participant]`。

## 5. 实测（sola.day，muShenzhen）

| 项目 | 之前 | 之后 |
|---|---|---|
| 一周活动接口 | 75 KB | 37 KB |
| 一天活动接口 | 13 KB | 6 KB |
| 标圆点所需数据 | 34–75 KB / 周 | `/events/days`，几十字节 |
| 列表页 HTML | 236 KB | 175 KB |
| 周视图页（桌面 / 手机） | 305 KB / 305 KB | 208 KB / 149 KB |
| 紧凑页 | 96 KB | 75 KB |
| 场地页 | 90 KB | 71 KB |
| 弹窗详情请求 | 12.5 KB | 4.7 KB |

手机端压缩后的页面大小：列表 23 KB，周 23 KB，紧凑 17 KB，场地 16 KB。剩下的体积主要是卡片标记，其中 class 名就占 42 KB，另外基础页面外壳约 53 KB。

## 6. 未做 / 以后

- 卡片标记还可以继续精简（class 名较长、重复多）。
- 日视图（day）未改，不在切换器里。

## 7. 提交

| 仓库 | 提交 | 内容 |
|---|---|---|
| seastar-app | `5137f9a` | 列表视图手机日期条（7 列网格、圆点、滑动换周） |
| soon | `6f6cca1` | `GET /events/days` |
| seastar-app | `e19f0fb` | 紧凑视图：共用日期条、按天箭头、圆点、滑动 |
| seastar-app | `ca03f4b` | 周视图手机布局；桌面卡片重叠修复 |
| seastar-app | `2adc4a4` | 周视图手机卡片按第一个标签上色 |
| soon | `b0206c1` | `view=schedule`、`overlap=1`、默认群组时区 |
| seastar-app | `6319305` | 只加载卡片字段、跨天活动、按 UA 渲染一种布局、弹窗立即打开 |
| soon `integration/soda-merge` | `edb3528`、`b4e0570` | 上述两个后端提交 cherry-pick 到 soda 分支 |
