# 保活告警 → Grok Bot routine

用途：你自己的保活/监控服务（vnckeep）发现账户断线、凭证失效等情况时，POST 一条 JSON 到这台 box 所属 bot 的 routine webhook；
bot 被唤醒后检查 CPA / 隧道 / Tailscale，必要时自愈，再用中文短报告诉你。

仓库里只有通用流程，**不含任何地址、密钥、服务器或账号信息**。监控服务在哪台服务器、怎么登录、哪个账户对应这台 box、
具体命令和脚本，都在你自己电脑上的本地运维文档里。bot 通过连接你电脑的工具去读那份手册；找不到就问你。

## 谁能做什么

| 事 | 谁做 | 说明 |
|---|---|---|
| 建 webhook routine | **只能是这台 box 所属的 bot** | routine 和它的密钥属于建它的那个 bot |
| 读 routine 密钥 | 只能是这台 box 所属的 bot | 密钥只在该 bot 的 box Shell 环境变量里可用（建 routine 后工具会给出变量名），bot 看不到明文，只能原样转发 |
| 在监控服务里建通知配置、绑账户、发测试 | 任何能连到监控服务的 bot | 需要密钥；密钥只能从上面那个 bot 或用户给的本地文件来 |

所以分两种情况：

- **情况 A：站点 bot 自己初始化。** 同一个 bot 建 routine，再把密钥直接送进监控服务。用户不用经手密钥。
- **情况 B：另一个运维 bot 替这台站点配。** 它建不了这台的 routine，也读不到密钥。流程是：
  1. 运维 bot 给用户一段提示词（内容 = 本目录 `prompt.md`，已替换 `<CF_HOSTNAME>`），用户转给站点 bot。
  2. 站点 bot 建 routine，把 Webhook URL 告诉用户。
  3. 用户在站点 bot 的 routine 面板复制「Webhook key」，和第 2 步的 URL 一起存进用户电脑上的本地密钥文件
     （第一行 URL，第二行密钥；文件位置见本地手册）。不发到聊天里。
  4. 运维 bot 从那个文件读，写进监控服务。

## 接入步骤（情况 A，情况 B 按上面分工拆开）

1. **确认对应账户**：问用户这台 box 登录的账号邮箱，或查本地的站点对照表。
2. **建 routine（站点 bot 做）**：Webhook 触发，名字 `保活告警 webhook (<CF_HOSTNAME>)`，提示词用 `prompt.md`（替换
   `<CF_HOSTNAME>`），结果发到本聊天。记下 Webhook URL 和密钥环境变量名。
3. **改监控服务之前先备份它的配置。**
4. **新建通知配置**，名称 `Grok Bot (<TS_HOSTNAME> / <CF_HOSTNAME>)`，里面一个 webhook：
   - 名称 `保活告警 webhook`，URL = routine 地址；
   - 请求头 `Authorization: Bearer <密钥>`；
   - 事件：outage、recovered、auth_invalid、refresh_failed、credential_expiring（不含 proxy_failover）；
   - 重试 1 次；时序沿用监控服务全局值。
   监控服务只支持静态密钥（`Authorization: Bearer`），不支持签名。
5. **把这台 box 对应的账户绑到 `[新配置, default]`**，保留 default（用户手机推送）。只绑这一个账户，避免别的账户唤醒它。
   如有旧的、指向同一 routine 的推送地址，删掉以免重复唤醒。
6. **联调**：对通知配置发测试推送。站点 bot 的聊天里应收到一句回执。需要时再模拟断线 + 恢复：断线应唤醒并回 2–4 句状态报告，
   同一 `event_id` 重复到达应被丢弃，恢复只记日志不发消息。
7. **记录**：在本地运维文档记下通知配置名和 id、绑定的账户、routine 名，更新站点对照表，写操作日志。不记密钥。

## 密钥规则

- 不发聊天、不写仓库、不写日志。
- 情况 A：密钥从站点 bot 的环境变量经管道直接送到监控服务所在服务器，不落盘。
- 情况 B：用户把密钥存进本地密钥文件（`*.local.txt`，不进 git），运维 bot 从文件经管道送过去，用完可由用户决定是否删除。

## 期望的 JSON 字段

`event`、`event_id`（每条唯一，重试时复用）、`incident_id`、`seq`、`occurred_at`（UTC）、`account{id,label,provider}`、
`title`、`message`。只有 `title`/`message` 的普通通知也能处理，只是无法去重。

## 行为约定

- 去重日志：`/home/box/keepalive-events/received.jsonl`，按 `event_id` 去重。
- `test` 只回一句回执；`recovered` 只记录；其余事件唤醒检查并报告。时间按北京时间（UTC+8）。
- 公网检查用 `https://<CF_HOSTNAME>/v1/models`：401 表示站点在线（只是要 key）；根路径 `/` 在部分站点会返回 401，不用它判断。
