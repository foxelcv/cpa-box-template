# 保活告警 → Grok Bot routine（可选）

用途：你自己的保活/监控服务发现账户断线、凭证失效等情况时，POST 一条 JSON 到这台 box 所属 bot 的 routine webhook；
bot 被唤醒后检查 CPA / 隧道 / Tailscale，必要时自愈，再用中文短报告诉你。

仓库里只有模板，**不含任何地址或密钥**。地址、密钥、监控服务的登录信息每台都不同，由你提供或 bot 生成，不进 git。
你的监控服务的具体配置说明在你自己电脑上，bot 需要时通过连接你电脑的工具去读，或直接问你。

## 谁提供什么

| 项目 | 来源 | 存放位置 |
|---|---|---|
| routine 提示词 | 本目录 `prompt.md`（替换 `<CF_HOSTNAME>`） | Grok Bot routine（线上以这份为准） |
| webhook 地址 | bot 建 routine 后生成 | 监控服务的 Webhook 配置 |
| webhook 密钥 | bot 建 routine 后生成；bot 只能在 box Shell 里通过环境变量使用 | 监控服务的 Webhook 配置；**不发聊天、不写仓库、不落你电脑** |
| 监控服务的登录方式、哪个账户对应这台 box | 你 | 告诉 bot |

## 接入步骤

1. **建 routine（bot 做）**：Webhook 触发，提示词用 `prompt.md`，结果发到本聊天。
2. **在监控服务里加一个 Webhook 推送**：URL = routine 地址，请求头 `Authorization: Bearer <密钥>`，JSON 正文。
   只推需要 bot 动手的事件（断线、恢复、认证失效、刷新失败、凭证将过期），其余留给你的手机推送。
3. **只给这台 box 对应的账户开启**，避免别的账户唤醒它；如有旧的、指向同一 routine 的推送地址，删掉以免重复唤醒。
4. **联调**：发一条测试推送，聊天里应收到一句回执；需要时模拟一次断线 + 恢复：断线应唤醒并回 2–4 句状态报告，
   同一 `event_id` 重复到达应被丢弃，恢复只记日志不发消息。

## 期望的 JSON 字段

`event`、`event_id`（每条唯一，重试时复用）、`incident_id`、`seq`、`occurred_at`（UTC）、`account{id,label,provider}`、
`title`、`message`。只有 `title`/`message` 的普通通知也能处理，只是无法去重。

## 行为约定

- 去重日志：`/home/box/keepalive-events/received.jsonl`，按 `event_id` 去重。
- `test` 只回一句回执；`recovered` 只记录；其余事件唤醒检查并报告。时间按北京时间（UTC+8）。
