# 私信（Direct Messages）设计

状态：已确认（§9 全部按建议），第一版已实现（后端 + 网页），未上线。涉及 soon（sola-api）、seastar-app（sola-web），可选 sola-cli。

## 0. 目标与范围

用户之间一对一发私信，体验接近 Twitter/X 的 DM，但**不做实时**：打开页面时拉取，停留时低频轮询。

第一版做：
- 一对一会话，纯文本（自动识别链接），单条 ≤ 2000 字
- 收件箱 + 「消息请求」两栏，陌生人的私信先进请求
- 未读数：在页头和菜单显示
- 屏蔽、举报、删除会话（只对自己删除）
- 每个人自己设置「谁可以私信我」
- 未读提醒邮件（汇总，低频）

第一版**不做**：群聊、图片和附件、已读回执、输入中提示、撤回、实时推送（WebSocket）、Sola Agent 读写私信。

## 1. 现有可复用的东西

| 已有 | 用途 |
|---|---|
| `blocks` 表 + `/api/v1/blocks` | 屏蔽。被屏蔽的人不能发私信；网页目前还没有屏蔽入口，这次顺带补上 |
| `reports` 表 | 举报，新增 target_type `Message` |
| `follows`（User） | 判断「认识」：我关注的人 |
| `memberships` | 判断「认识」：同一社区的有效成员 |
| `InboxNotice` / activities | **不复用**：私信有单独的未读数，不放进通知列表，避免和通知混在一起 |
| Mailer + `deliver_later` | 未读提醒邮件 |
| `UserMerger` | 合并账号时要迁移私信（见 §7） |

## 2. 数据模型

```
conversations
  id (string)
  user_low_id, user_high_id   -- 两人 id 排序后存，(low, high) 唯一，保证每对人只有一个会话
  last_message_at
  timestamps

conversation_members          -- 每人一行，存各自的状态（为以后群聊留余地）
  conversation_id, user_id    -- 唯一
  status: inbox | request     -- request = 对方发来、我还没接受
  last_read_at                -- 未读 = 对方在此之后发来的消息
  cleared_at                  -- 「删除会话」：只隐藏此时间之前的消息；对方再发来会话会重新出现
  muted_at                    -- 不提醒（不发邮件、不计入页头红点）
  timestamps

messages
  id, conversation_id, sender_id
  body (text, ≤ 2000)
  created_at
  index (conversation_id, created_at)
```

- 未读数 = 状态为 inbox、未静音的会话里，对方在 `last_read_at` 之后发来的消息数。请求单独计数。
- 不存已读回执，只存「我读到哪里」，对方看不到。
- 消息不支持编辑，第一版也不能撤回。

## 3. 谁可以给谁发

**用户设置** `users.dm_policy`：
- `everyone`：所有人
- `community`（默认）：和我同在至少一个社区的有效成员，以及我关注的人
- `following`：只有我关注的人
- `nobody`：关闭私信

**「认识」**：我关注了对方，或我们同在一个社区（有效 membership），或我回复过对方。

**规则**
1. 双方任何一方屏蔽了对方：不能发。按钮直接不显示，接口返回 403，不提示被屏蔽。
2. 不符合对方的 `dm_policy`：不能发起新会话。已经存在的会话可以继续发。
3. 符合 policy 但对方不「认识」我：消息进入对方的「请求」栏。
4. 对方「接受」请求，或回复，或关注我之后，会话转入收件箱。
5. 对方没接受之前，我最多发 **3 条**，之后要等对方回应。
6. 对方「删除请求」：会话从对方那边消失，我这边看不出区别。

**防骚扰**
- 每人每天最多发起 **20** 个新会话。
- 每人每分钟最多发 **30** 条消息。
- 新注册不足 24 小时、或没有绑定邮箱的账号，只能回复，不能发起新会话。

## 4. API（soon，`/api/v1`）

```
GET    /conversations?box=inbox|requests&cursor=   会话列表（对方资料、最后一条消息摘要、未读数）
GET    /conversations/unread_count                  { inbox: n, requests: n }，页头轮询用
POST   /conversations  { to: handle|user_id, body } 发起会话；已存在就直接发到那个会话
GET    /conversations/:id/messages?before=          消息，倒序分页，每页 30 条
POST   /conversations/:id/messages  { body }        发消息
POST   /conversations/:id/read                      标记已读到现在
POST   /conversations/:id/accept                    接受请求
POST   /conversations/:id/mute | unmute
DELETE /conversations/:id                           删除会话（只对自己，设置 cleared_at）
POST   /messages/:id/report  { reason }             举报（快照消息内容，写入 reports）
GET    /users/:handle/dm_permission                 { can_message: bool, reason }，决定按钮是否显示
PATCH  /me  { dm_policy }                           私信设置（沿用现有资料更新接口）
```

- 所有接口都要求登录，用 Pundit 鉴权。
- 第一版 **OAuth token 一律不能访问**私信接口：不加 `oauth_scope`，`Api::BaseController` 会直接返回 401。
- 开关：部署级 env `MESSAGES_ENABLED`。前端开关 `NEXT_PUBLIC_MESSAGES`，和社区名片一样。

## 5. 提醒（非实时）

**站内**
- `StartupChecks` 在打开页面时请求一次 `unread_count`。
- 窗口获得焦点时再请求一次，停留期间每 60 秒请求一次。
- 结果通过 `postMessage` 交给页头，和现在的通知红点是同一套机制。

**会话页**
- 打开时拉取消息，停留期间每 15 秒拉新消息。
- 自己发出的消息立刻显示在列表里。

**邮件**
- 每 30 分钟运行一个任务：找出有未读私信、已绑定邮箱、未静音的用户。
- 发一封汇总邮件：「你有 N 条新私信，来自 A、B」，**不含正文**。
- 同一个人 24 小时内最多一封。
- 用户可以在设置里关掉。

## 6. 网页（seastar-app）

### 6.1 页面

- **`/messages`：私信列表**
  - 顶部两个 tab：「收件箱」和「请求 (n)」。
  - 每行显示：头像、名字、最后一条消息摘要、时间、未读红点。
  - 桌面端是左右两栏，左边列表、右边当前会话；手机端列表和会话分成两页。
- **`/messages/[id]`：会话**
  - 消息气泡按日期分组，上拉加载更早的消息。
  - 底部是输入框，Enter 发送，Shift+Enter 换行。
  - 右上角菜单：查看资料、静音、屏蔽、举报、删除会话。
  - 请求状态下，顶部有一条提示栏：「对方不在你的联系人中」，以及「接受」「删除」「屏蔽」三个按钮。
- **`/messages/new?to=handle`**
  - 已有会话：直接跳过去。
  - 没有会话：打开一个空的会话，发出第一条时才真正创建。

### 6.2 功能入口

| 位置 | 形式 | 说明 |
|---|---|---|
| **页头**（头像左边） | 信封图标 + 未读红点 | 主入口。桌面和手机都显示，登录后才有 |
| **头像下拉菜单** | 「私信」，带未读数 | 在「通知」上面，和通知用同样的数字样式 |
| **个人主页** `/profile/[handle]` | 「私信」按钮，放在二维码按钮旁边 | 看别人的主页才显示；`dm_permission` 为 false 时不显示 |
| **社区名片**（People tab 的卡片和详情） | 「私信 TA」按钮 | 和「想认识什么样的人」配合，最主要的使用场景 |
| **群组成员列表** | 成员行的「…」菜单里加「私信」 | 次要入口 |
| **活动详情**：主办方 | 「联系主办方」 | 第二期。参与者问问题的需求很明确，但要先看垃圾消息的情况 |
| **设置**（个人资料编辑页） | 「私信」分组：谁可以私信我、邮件提醒开关、屏蔽名单 | 屏蔽名单顺带给 `blocks` 补上网页界面 |

## 7. 其他

- **账号合并**：`UserMerger` 要迁移 `messages.sender_id` 和 `conversation_members.user_id`。两个账号如果都和同一个人有会话，要合并成一个会话，并重新计算 `user_low_id`/`user_high_id`。
- **注销账号**：会话保留，发送者显示为「已注销用户」。
- **管理员**：后台不能浏览私信。只能看被举报的消息快照，以及举报人和被举报人之间最近 20 条消息。
- **Surf**：共用数据库，但 Surf 不读写这些表，只要迁移本身保持幂等即可。
- **sola-cli**（可选）：`sola dm list | read <handle> | send <handle> "text"`，用用户自己的 token。

## 8. 分期

1. **后端**：迁移、模型、权限、API、限流、测试，开关默认关闭。
2. **网页**：`/messages` 页面、页头和菜单入口、个人主页和社区名片的按钮、设置页（含屏蔽名单）。
3. **提醒邮件**、举报流程、账号合并支持。
4. **上线**：先在 muShenzhen 内部试用，观察一周再全站打开。
5. **第二期候选**：联系主办方、图片、撤回、Sola Agent 代拟私信（只生成草稿，由本人发送）。

## 9. 待确认的问题

1. **默认谁能私信我**：建议 `community`，即同社区成员和我关注的人。还是像 Twitter 一样默认 `everyone`，陌生人的消息全部进请求？
2. **消息请求机制**要不要？建议要。不要的话，陌生人的私信直接进收件箱。
3. **邮件提醒**：建议做，30 分钟汇总、不含正文，默认开启。
4. **活动的「联系主办方」**放第一期还是第二期？建议第二期。
5. **Sola Agent / OAuth** 第一版是否完全不能访问私信？建议完全不能访问。
6. **管理员能看到什么**：建议只能看被举报的内容。
7. **开放范围**：建议全站同时开放，但先做内部试用。还是像社区名片一样按社区开启？私信是人和人之间的功能，按社区开启会很别扭，所以建议全站。

## 10. 实现备注（2026-12-04）

- **§9 全部按建议执行**：默认 `community`、保留消息请求、邮件提醒默认开、「联系主办方」放第二期、OAuth 不能访问私信、管理员只看被举报内容、全站开关。
- **「没有绑定邮箱」改为「邮箱和手机号都没有」**：国内很多账号只用手机或微信登录。新账号（不足 24 小时）仍然只能回复。
- **群组成员列表**：用一个信封图标代替「…」菜单（成员行本身是链接）。点击跳到 `/messages/new?to=`，不能发的话由那个页面说明原因，避免每行都请求一次权限。
- **私信设置**：在 `/messages/settings`，个人资料编辑页有入口。邮件里的「关闭提醒」也指向这里。
- **其他**
  - `BlockBlueprint` 增加了 `target_user`（屏蔽名单要显示名字）。
  - `UserMerger` 顺带补上了 `social_profiles` 的合并。
- **开关**：后端 `MESSAGES_ENABLED=true`，前端 `NEXT_PUBLIC_MESSAGES=true`，两个都要设。
