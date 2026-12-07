# 社区名片 (Social Profile) 模块设计

> **状态:已确认(2026-12-04),开发中。** §9 记录确认结果。
>
> 一句话:每个社区(group)里,成员写一张"社区名片"介绍自己、展示自己,附上"我想找什么 / 我能提供什么 / 想认识什么样的人"。数据结构对齐 Sola Agent 的 `profile_v2`,为后续由 Agent 读写名片、做推荐留好接口。
>
> **确认后的范围调整**:不做"感兴趣"按钮与互相匹配(§4 作废),因此也不做联系方式字段与 match 通知;"想认识什么样的人"只是名片上的文字字段。
>
> 首个启用社区:**muShenzhen**(`mushenzhen`)。同时**关闭**该社区的 hackathon 模块。

---

## 0. 背景与参考

**Sola Agent(`social/sola-agent`)已经有的东西**,本模块尽量对齐,避免两边各说各话:

| Sola Agent `profile_v2` 字段 | 含义 | 本模块对应 |
|---|---|---|
| `intro` | 公开的自我介绍(≤2000 字) | `intro` |
| `seeking` | 想找什么(Agent 侧仅本人可见,用于检索排序) | `seeking`(本模块公开,见 §3) |
| `tags` | 固定词表:11 个角色 + 15 个领域 | `role_tags` + `field_tags`,**同一词表** |
| `privateNotes` | 仅本人可见的备注 | 不做(Agent 内部用) |
| `audience` | 谁能在匹配里看到我(按 tag 过滤) | v1 不做,v2 可加 |
| `source: page \| chat` | 页面填写 / 聊天生成 | `source: page \| agent` |

Agent 的核心机制是"**双方都同意后才交换联系方式**"。本模块 v1 不做匹配与联系方式交换,这部分留给 Agent。

**Sola(soon)现有模块模式**,直接复用:
- 两级开关:部署级 env 开关 AND 群组级布尔(`poll_enabled`、`discussion_enabled`、`hackathon_enabled` 同款),不满足返回 404 而不是 403
- `can_*` 三档权限(`manager | member | everyone`)
- Pundit policy + Blueprint + `/api/v1` REST
- 前端:群组首页 `GroupEventHome` 的 tab(`?tab=xxx`),客户端拉取的面板,与 discussion/poll/projects 并列

---

## 1. 用户故事

1. **成员**进入 https://sola.day/event/mushenzhen ,看到 **"People / 社区名片"** tab,浏览其他人的名片,可按角色/领域标签筛选、关键字搜索。
2. 成员点 **"创建我的名片"**,填写:头像/昵称(取自 Sola 账号)、一句话介绍、详细介绍、角色和领域标签、我能提供、我想寻找、想认识的人、个人链接。
6. **管理员**在群组设置里开关该模块、设置谁能查看名片,可隐藏不当名片。
7. (后续)成员在 Sola Agent 里聊天生成的画像,经本人确认后同步成 Sola 名片;Agent 也能读取社区名片做推荐。

---

## 2. 数据结构

```
groups (改动)
  + social_profile_enabled     boolean, null:false, default:false   -- 群组开关
  + can_view_social_profile    string,  default:"member"            -- manager|member|everyone
  + social_profile_intro       text, nullable                       -- 管理员写在 tab 顶部的引导语(可选)

social_profiles
  id               string, PK (TSID)
  group_id         string, FK groups, not null
  user_id          string, FK users,  not null
  headline         string(120)        -- 一句话介绍,卡片上显示
  intro            text(≤2000)        -- 详细介绍(Markdown 纯文本)
  role_tags        string[]           -- 固定词表,见 §2.1,最多 3 个
  field_tags       string[]           -- 固定词表,见 §2.1,最多 5 个
  offering         text(≤1000)        -- 我能提供(技能/资源/经验)
  seeking          text(≤1000)        -- 我想寻找(合伙人/项目/投资/工作/玩伴...)
  want_to_meet     text(≤500)         -- 想认识什么样的人
  links            jsonb {}           -- 个人链接(网站/X/GitHub...),公开
  source           string, default "page"   -- page | agent
  published_at     datetime, null     -- null = 草稿,不出现在列表
  hidden_at        datetime, null     -- 管理员隐藏(复用 flagged 思路)
  created_at / updated_at
  index unique (group_id, user_id)          -- 一人一社区一张
  index (group_id, published_at)
  index gin (role_tags), gin (field_tags)

```

**为什么按社区一张,而不是全站一张**:用户的需求是"在一个社区里面"介绍自己;同一个人在 muShenzhen(科技/创业)和别的社区想展示的内容、想找的东西不同。将来要做"从其他社区复制名片"很简单,反过来拆分很难。

**为什么不复用 `users.about` / profile 页**:用户主页是全站公开的身份信息;名片包含"想找什么",可见范围受社区控制,语义不同。名片上的头像、昵称、handle 仍直接取 `users`,不重复存。

### 2.1 标签词表(与 Sola Agent 完全一致)

- 角色 `role_tags`:founder, engineer, designer, researcher, investor, product, student, artist, marketing, operator, creator
- 领域 `field_tags`:ai, hardware, robotics, web3, biotech, health, education, media, games, climate, finance, social_impact, consumer, enterprise, art

中英文显示名照搬 `sola-agent/src/profile-v2.ts` 的 `TAG_LABELS`。后端在保存时过滤掉词表外的值。词表以后要改,两边一起改。

---

## 3. 可见性与权限

| 内容 | 谁能看 |
|---|---|
| 已发布名片的列表与详情 | 由 `can_view_social_profile` 决定:`member`(默认,有效 membership)/ `everyone`(含未登录)/ `manager` |
| 草稿 | 本人 |
| 被隐藏的名片 | 本人(显示"已被管理员隐藏")+ 管理员 |

| 操作 | 谁能做 |
|---|---|
| 创建/编辑/删除自己的名片 | 群组成员:有效(未过期)的 membership;**只看 membership,不看是否持票** |
| 隐藏/恢复他人名片、修改模块设置 | 群组 manager / owner |

退出群组或会员过期:名片自动不再出现在列表(查询时按当前 membership 过滤),数据保留,重新加入后恢复。

---

## 4. ~~互相感兴趣(Match)~~

确认时取消(§9 第 4 条)。

---

## 5. API(soon `/api/v1`)

开关网关 `SocialProfileGate`:`ENV["SOCIAL_PROFILE_ENABLED"] == "true"` AND `group.social_profile_enabled?`,否则 404。

| 方法 | 路径 | 说明 |
|---|---|---|
| GET | `/groups/:group_id/social_profiles` | 列表,分页;参数 `role_tag` `field_tag` `q`(搜 headline/intro/offering/seeking/want_to_meet) |
| GET | `/groups/:group_id/social_profiles/mine` | 我的名片(含草稿/被隐藏状态),没有返回 `null` |
| GET | `/social_profiles/:id` | 详情 |
| PUT | `/groups/:group_id/social_profiles/mine` | 创建或更新我的名片(upsert);`publish: true/false` |
| DELETE | `/groups/:group_id/social_profiles/mine` | 删除我的名片 |
| POST | `/social_profiles/:id/hide`、`/unhide` | 管理员 |
| PATCH | `/groups/:id`(现有) | 新增可改字段 `social_profile_enabled` `can_view_social_profile` `social_profile_intro` |

`GroupBlueprint` 增加这三个字段输出(与 `hackathon_enabled` 同处)。

---

## 6. 前端(seastar-app)

**SDK**:`packages/sola-sdk/src/social-profile/`(类型 + 上述接口封装),`group/types.ts` 增加三个群组字段。

**群组首页 tab**(`event/[grouphandle]/GroupEventHome.tsx`):
- 新 tab `people`,标题 **"People"**(中文"社区名片"),条件 `SOCIAL_PROFILE && groupDetail.social_profile_enabled && 有查看权限`。
- 面板 `SocialProfilePanel.tsx`:
  - 顶部:管理员引导语 + 我的名片状态条("创建我的名片" / "编辑我的名片" / "草稿未发布")
  - 筛选:角色、领域标签 chips;搜索框
  - 卡片网格:头像、昵称、headline、标签、"想寻找"前两行
- 详情:`?tab=people&profile=<id>`(同 projects 的 `initialProjectId` 做法),展示全部字段、链接。
- 编辑页:`event/[grouphandle]/people/edit`,表单字段同 §2,标签用多选 chips(限数量),字数计数,"保存草稿 / 发布"。

**群组设置**(`event/[grouphandle]/setting` 与 `group/[handle]/edit/EditGroup.tsx` 中模块开关处):增加"社区名片"开关、查看权限下拉、引导语。

**i18n**:中英文 key 按现有扁平命名;标签显示名取 Agent 的 `TAG_LABELS`。

**部署级开关**:`src/app/config.ts` 增加 `SOCIAL_PROFILE`(同 `HACKATHON`)。

---

## 7. 与 Sola Agent 的整合(v1 预留接口,v2 实现)

目标:Agent 在私聊中了解成员 → 生成名片 → 成员确认后发布到 Sola;Agent 读取社区名片做推荐、在双方同意后交换联系方式。

**v1(随本次开发一起做,成本低)**
- OAuth 新增 scope:`social_profile:read`、`social_profile:write`(加入 `OauthApplication::VALID_SCOPES`,同意页显示中英文说明)。
  - `read`:以该用户身份调用 §5 的读接口——看到的范围与本人在网页上看到的一致,不额外放权。
  - `write`:upsert 本人名片,`source` 记为 `agent`;**默认存为草稿**,本人在 Sola 页面或 Agent 对话中确认后才发布(对齐 Agent 的"导入内容需本人确认"隐私规则)。
- sola-cli 增加 `sola social-profile list|get|mine|upsert`,Agent 已通过 sola-cli 调 Sola,直接可用。
- 字段映射:Agent `intro` → `intro`;`seeking` → `seeking`;`tags` 按词表拆成 `role_tags`/`field_tags`;Agent 的 `privateNotes`、`audience` 不同步。

**v2(本次不做,单独排期)**
- Agent 用社区名片作为候选池做推荐,推荐理由引用名片公开字段。
- 名片变更 webhook 推送给 Agent,替代轮询。

---

## 8. muShenzhen 上线步骤

1. soon:migration(§2)、model/policy/blueprint/controller、`SocialProfileGate`、OAuth scope、测试 → 部署;`SOCIAL_PROFILE_ENABLED=true`。
2. seastar-app:SDK、tab 面板、编辑页、设置开关 → 部署;`SOCIAL_PROFILE=true`。
3. 生产数据(按之前的 runner 脚本流程,改前后各读一次确认):
   - `mushenzhen.social_profile_enabled = true`,`can_view_social_profile = "member"`
   - `mushenzhen.hackathon_enabled = false` —— hackathon tab 与接口对该群组返回 404;**已有 hackathon 与项目数据不删除**,需要时可重新打开。
4. sola-cli 发版(`social-profile` 命令)。
5. 验证:成员账号创建/发布名片、筛选;非成员看不到 tab;hackathon tab 消失。

预估工作量:soon 约 1 天(含测试),seastar-app 约 1.5 天,sola-cli 0.5 天。

---

## 8.5 OAuth `events:write` scope(随本次一起做)

**现状(已核对代码)**:
- `OauthApplication::VALID_SCOPES` = `openid profile email phone wallet groups:read events:read badges:read tickets:read`。
- OAuth access token **只能调 `/oauth/userinfo`**;`/api/v1` 其余接口只认 Sola 自己的会话 JWT(`api/base_controller.rb#authenticate!`),这是刻意的隔离(`oauth_controller.rb:293` 注释)。所以现在的 `*:read` 只是决定 userinfo 里带哪些字段,第三方并不能用 token 调业务接口。
- 新建应用的 `allowed_scopes` 默认空,由创建者在 `/oauth/apps` 勾选。

**`events:write` 是第一个让第三方以用户身份"写"的 scope**,所以要在 `/api/v1` 开一个口子,但只开到这个 scope 覆盖的接口:

1. `Api::BaseController#authenticate!`:先按会话 JWT 解;失败时如果 Bearer 是有效 OAuth access token(未过期、未撤销、应用未禁用),设置 `current_user = token.user`、`@oauth_token = token`。
2. 白名单:控制器声明 `oauth_scope "events:write", only: %i[create update destroy]`;**任何没有声明 scope 的 action 遇到 OAuth token 一律 401**,保证 token 不能顺带调别的接口(改资料、买票、管理群组等)。
3. 权限照旧走 Pundit:token 代表用户本人,用户自己不能做的事(没有群组发布权限、不是 host 等),token 也做不了;`require_event_approval` 等群组规则不变。
4. `events:write` 覆盖范围(草案):
   - 创建活动 `POST /events`、修改 `PATCH /events/:id`、取消/删除 `DELETE /events/:id`
   - 设置 co-host / 角色 `event_roles` create/update/destroy
   - 活动审批 `POST /events/:id/approve`(群组要求审核时,由管理员审批)
   - 报名与参与者:`participants` create/update/destroy(报名、取消报名)、`approve`/`reject`(审批报名)、`check_in`(签到)
   - **不含**:票务、付款、报名表定义(以后需要再单独加 scope)
5. `events:read` 同时放开对应的读接口(`GET /events`、`GET /events/:id`),让应用能读到自己刚写的活动;仍受活动可见性规则约束。
6. 审计:通过 OAuth token 写入的活动,在活动 activity 记录里标注来源应用名(`via <app name>`),便于追查。
7. 同意页文案:`events:write` → 中文"代表你创建和修改活动",英文"Create and edit events on your behalf"。

**默认启用(按你的要求)**:
- 迁移脚本:所有现有 `oauth_applications.allowed_scopes` 加上 `events:write`(以及本模块的 `social_profile:read`、`social_profile:write`)。Sola 与 Surf 共用这张表,Surf 的应用也会一起加上。
- 新建应用:`allowed_scopes` 默认包含全部 `VALID_SCOPES`;前端 `/oauth/apps` 的勾选框默认全选。创建者仍可取消勾选。
- **生产环境 `OAUTH_CONSENT_DISABLED=true`(用户授权时默认不弹同意页)**:为保留第 9 条决定,`events:write`、`social_profile:write` 不受该开关影响——用户尚未授权过这些写权限时一定显示同意页;受信任的第一方应用,或用户已对该应用授权过同样权限时可跳过。只读权限仍按开关行为。
- 注意:`allowed_scopes` 只是"应用**可以申请**哪些权限"。用户授权时仍需在同意页看到并同意 `events:write`,已有用户的旧授权不会自动获得写权限,需要应用在授权请求里带上新 scope 并让用户重新同意。这是保留的最后一道保护,不建议去掉。

---

## 9. 确认结果(2026-12-04)

1. 只关 `hackathon_enabled`;`community_projects_enabled` 不动。
2. 名片仅群组成员可看(`can_view_social_profile` 默认 `member`)。
3. "成员"以有效 membership 为准,不看是否持票。
4. 只保留"想认识什么样的人"文字字段;不做"感兴趣"按钮与匹配。
5. (随 4 作废)
6. (随 4 作废)
7. Agent 写入默认草稿,本人确认后发布。
8. `events:write` 覆盖活动创建/修改/取消、co-host、活动审批,以及报名、报名审批、签到;不含票务与付款。
9. "默认启用"只指应用的 `allowed_scopes`;用户授权时仍需同意。
