# cpa-box-template

在 Grok Bot 的电脑（或任何带 sudo 的 Debian/Ubuntu）上一键部署 CLIProxyAPI（CPA），部署方式和作者自己的机器一致。
English summary below.

## 包含什么

| 组件 | 来源 | 默认 |
|---|---|---|
| CPA | `foxelcv/CLIProxyAPI` dev 分支，源码编译 | 开 |
| 管理面板 | `foxelcv/Cli-Proxy-API-Management-Center` dev，bun 编译成单文件 `management.html` | 开 |
| 插件 cpa-key-billing / claude-keep-rolling / claude-cache-keepalive / usage-dashboard-zduu（用量统计） | foxelcv 各自仓库 dev 分支，在目标机上源码编译（用量统计是 zduu/cpa-usage-plugin 的 fork）；不配置插件商店源，别在商店里更新它们 | 开 |
| 看门狗 + 开机自启 | CPA/隧道看门狗、Tailscale 看门狗互相拉起；shell 钩子触发 `boot-services.sh`；8G swap | 开 |
| Cloudflare 命名隧道 | `CF_HOSTNAME` → 本机 8317 | 开 |
| Tailscale + SSH | auth key 通过密文卡片输入 | 开 |
| R2 每日加密备份 | gpg 公钥加密后传到 Cloudflare R2，私钥只在你自己电脑上 | **可选** |

## 给 bot 用

把仓库地址发给 bot，说"按 `skills/cpa-box-setup/SKILL.md` 部署"。bot 会问你域名、Tailscale 设备名，用密文卡片要
Tailscale auth key（要备份时再要 R2 令牌），中途发你一个 Cloudflare 授权链接，最后跑自检直到全部 PASS。

## 手动

```bash
git clone https://github.com/foxelcv/cpa-box-template.git ~/cpa-box-template && cd ~/cpa-box-template
CF_HOSTNAME=api.example.com TS_AUTHKEY=tskey-... ./install.sh   # 隧道名/设备名/备份前缀默认按域名生成：cpa-api-example-com、api-example-com/
# 首次会打印 Cloudflare 授权链接，授权后：
~/cli-proxy-api/cf-setup.sh setup
~/cpa-box-bin/selfcheck.sh --no-backup
```
bot 屏幕剪贴板修复：安装时会放一个 `x11vnc` 包装（`box/desktop/x11vnc-clipboard-fix.sh`），解决平台每 5 秒的健康检查导致非主屏复制粘贴失效的问题，开机自动复查；`box.env` 里设 `BOX_X11VNC_CLIPBOARD_FIX=0` 可关闭。

可选参数：`--no-tunnel` `--no-tailscale` `--no-plugins` `--with-backup <公钥.asc>` `--no-start` `--reset-config`。
所有设置在 `~/.config/cpa-box/box.env`（模板见 `box/box.env.example`，仓库/分支都能改）。

**每个站点的名字必须唯一**（同一个 Cloudflare 账号 / tailnet / R2 桶里有多台机器时）：`CF_TUNNEL`、`TS_HOSTNAME`、`R2_PREFIX`
留空时都按 `CF_HOSTNAME` 生成（`cc.example.com` → 隧道 `cpa-cc-example-com`、设备 `cpa-cc-example-com`、备份 `cc-example-com/`）。
曾经三次踩坑：新站沿用默认隧道名 `cpa`，复用了别的站正在跑的隧道，两台机器分流同一批流量。现在的保护：
- `cf-setup.sh setup` 发现同名隧道已有其他机器的连接器、本机又没有它的凭证时直接拒绝；确实是迁机接管才用 `CF_TUNNEL_REUSE=1`。
- 域名已有 DNS 记录且不是本机这条隧道时拒绝覆盖；迁机接管用 `CF_DNS_OVERWRITE=1`。
- `setup-backup.sh` 拒绝桶根目录，以及"本机从没备份过、但该前缀下已有备份"的情况（多半是别的站）；恢复/迁机接管用 `R2_PREFIX_REUSE=1`。`backup.sh` 在前缀为空时不上传。
- `selfcheck.sh` 检查隧道连接器是否只有本机、tailnet 名是否被加了 `-2` 后缀、备份前缀是否为空。

## 新账号开 key（cpa-acct）

`~/cpa-box-bin/cpa-acct` 一条命令完成：生成专用 key（存 `~/cli-proxy-api/secrets/keys/<名>.key`，600）、加进 CPA 并绑账号分组、写账号的 note / 订阅日期 / 面板分组、在 key-billing 里设备注名、并发、计划和账号白名单。默认只打印计划，加 `--apply` 才执行；执行前自动备份到 `~/backup/auth-edits/cpa-acct-<时间>/`；重复执行会复用已有 key，不会重复创建。

```bash
cpa-acct onboard --account a@example.com --group 客 --concurrency 10 --plan 30天-首用起算 --sub-start 2026-12-02 --team          # 先看计划
cpa-acct onboard --account a@example.com ... --apply --test   # 执行，并发一条测试请求确认走的是这个账号
cpa-acct onboard spec.yaml --apply                             # 批量：配置文件格式见 cpa-acct.example.yaml
cpa-acct list      # 所有 key 的备注名、绑定账号、并发、计划、白名单
cpa-acct verify    # 查白名单缺失、note 格式、缺订阅日期
```

多个 `--account` 默认共用一个 key（加 `--per-account` 则每个账号一个）。账号分组名默认取邮箱 @ 前面的部分，可用 `--credential-group` 指定。如果执行后提示新 key 返回 401，说明这台 CPA 没热加载，重启 CPA 后用 `--test` 再跑一次即可。

## 备份（可选）

1. 在你自己的 Windows 电脑上，把 `windows/` 目录拷到一个本地文件夹，运行 `new-backup-key.ps1`（需要 Git for Windows）。
   生成 `cpa-backup-public.asc`（给 bot）和私钥 + 口令文件（只留在你电脑上，并离线备份一份）。
2. Cloudflare 后台建一个 R2 桶（如 `cpa-backups`）和一个对该桶有读写权限的 API 令牌。
3. 让 bot 部署时带上备份：它会用密文卡片要 `R2_ACCESS_KEY_ID` / `R2_SECRET_ACCESS_KEY`，问你 endpoint 和桶名，
   多个站点共用一个桶：每个站点一个 `R2_PREFIX`（留空时 `setup-backup.sh` 按域名生成并写回 `box.env`，如 `cc-example-com/`），互不覆盖；Windows 端在 `r2.local.env` 里设同样的 `R2_PREFIX`，或者运行时加 `-Prefix`。
   然后 `install.sh --with-backup cpa-backup-public.asc`（已部署的机器可单独跑 `~/cpa-box-bin/setup-backup.sh`）。
4. 每天 `BACKUP_HOUR`（默认 4 点，`LOG_TZ` 时区）后自动备份；关机错过会补跑；保留 7 天每日 + 4 周每周。
5. 下载与校验：在 `windows/` 里把 `r2.local.env.example` 复制为 `r2.local.env` 填好（只读令牌即可），双击
   `download-cpa-backup.cmd`，会下载最新备份、解密并逐个文件校验。恢复见下一节。
6. 备份只放数据：config.yaml（key 和凭证分组）、`auths/`、key-billing 数据库、调用统计、`secrets/`、隧道凭据、插件状态 JSON、
   `box.env` 和 `VERSIONS`（当时运行的版本）。不放日志、请求审计、程序、插件 .so、面板和脚本，这些都从 git 重新编译。

## 恢复到新机器

机器整个没了时，代码从 git 装，数据从备份回来，隧道沿用原来的，不改 DNS。用哪个站点、哪一天的备份，恢复时再指定。
1. 新开一个 bot，按上面部署，但加 `--no-tunnel`（隧道凭据从备份来）。要和原来版本完全一致，按备份里 `VERSIONS` 设好 box.env 里的各个 `*_REF`。
2. 在你自己的电脑上下载并解密：`download-cpa-backup.ps1 -Prefix <站点>/`，再 `verify-cpa-backup.ps1 -File <文件> -KeepTo <目录>`，
   把 `<目录>\cpa-data` 打成 tar.gz 交给新机器（聊天上传或经 Tailscale 传）。私钥不离开你的电脑；里面有凭证，用完删掉明文副本。
3. 新机器上：`~/cpa-box-bin/restore.sh <文件.tar.gz> --no-tunnel --yes`，确认 key、凭证、调用数据都在。
   只是演练时，验证完就 `touch ~/cli-proxy-api/.maintenance && ~/cli-proxy-api/stop-all.sh` 停掉：同一套 OAuth 凭证在两台机器上同时刷新，会把线上那台的令牌顶掉。
4. 确认旧机器已停，`rm ~/cli-proxy-api/.tunnel-disabled` 打开隧道。
5. box.env 设好该站的 `R2_PREFIX`，跑 `setup-backup.sh` 重新开备份；Tailscale 需要新的 auth key。

## 保活告警唤醒（初始化的一步，用户不要时跳过）

你的保活/监控服务在断线、凭证失效时 POST 到 bot 的 routine，bot 被唤醒后自检自愈并回报。
通用流程（含“站点 bot 自己配”和“运维 bot 替别的站点配”两种情况）见 `routines/keepalive-alert/`；
服务器、登录方式、账户对应关系和具体命令在你电脑上的本地运维手册里。地址和密钥不进仓库、不进聊天。

## 目录（都在 `$HOME` 下，box 重置后保留）

`cli-proxy-api/`（bin、config.yaml、secrets/、auths/、plugins/、static/、cloudflared/、logs/）·
`tailscale/` · `boot-services.sh` · `cpa-bootstrap.sh` · `cpa-box-bin/`（selfcheck 等）· `.local/go` · `build/`（源码）·
`.config/cpa-box/box.env` · `.profile`/`.bashrc` 里的 `cpa-box boot hook` 块。

## 安全

仓库里没有任何密钥或数据，`.gitignore` 会拦住 config.yaml、secrets、auths、隧道凭据、Tailscale 状态、R2 令牌和 gpg 私钥。
脚本从不打印密钥。

---

## English

One-shot deployment of CLIProxyAPI on a Grok Bot box: CPA and its management panel built from the foxelcv forks
(branch `dev`), the plugins `cpa-key-billing`, `claude-keep-rolling`, `claude-cache-keepalive` and
`usage-dashboard-zduu` all built from the foxelcv forks' source, watchdogs with boot autostart, a Cloudflare named tunnel, Tailscale
with SSH, and an optional daily gpg-encrypted backup to Cloudflare R2 (the private key stays on the owner's PC).

It also installs an x11vnc wrapper (`box/desktop/x11vnc-clipboard-fix.sh`, re-ensured on boot, opt-out
`BOX_X11VNC_CLIPBOARD_FIX=0`) so bot-screen copy/paste works despite the platform's 5s RFB health probe.

Bots: follow `skills/cpa-box-setup/SKILL.md` (operations: `skills/cpa-box-ops/SKILL.md`).
Manual: `CF_HOSTNAME=... TS_AUTHKEY=... ./install.sh`, then `~/cli-proxy-api/cf-setup.sh setup` after the Cloudflare
login, then `~/cpa-box-bin/selfcheck.sh`. Settings: `~/.config/cpa-box/box.env`. Uninstall: `./uninstall.sh --yes`.

License: MIT.
