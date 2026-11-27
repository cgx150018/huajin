# 华锦

轻量 IPv4 / IPv6 节点与订阅管理脚本，主程序为 `huajin.sh`。
支持双栈直连、Cloudflare Tunnel 动态候选池和 FlClash 单链接订阅。
源码来源与许可证见 `THIRD_PARTY_NOTICES.md` 和 `LICENSE`。

## SSH 快速运行

用 root 登录小鸡后执行：

```sh
curl -fL --connect-timeout 15 --max-time 120 --retry 2 \
  https://raw.githubusercontent.com/cgx150018/huajin/main/install.sh \
  -o huajin-install.sh && sh huajin-install.sh
```

Alpine 等系统只有 wget 时：

```sh
wget -O huajin-install.sh \
  https://raw.githubusercontent.com/cgx150018/huajin/main/install.sh \
  && sh huajin-install.sh
```

启动器在缺少 Bash、curl 或 CA 证书时安装所需基础依赖，再下载主程序；
仅打开交互菜单，不自动选择安装；选择 `1` 后自动安装并备份清理防火墙过滤规则，不再二次确认。
首次选菜单 1，已有本项目安装选菜单 10。安装后输入 `huajin` 可重新打开菜单。
远程脚本会以 root 权限运行，建议先阅读源码；公开仓库不含任何个人节点和密钥。

## 安装或更新

把这个修改版文件传到你自己的 VPS，再执行：

```bash
bash huajin.sh
```

- 新安装选择菜单 1；已有本项目的 Xray 安装选择菜单 10。
- 自动分别检测 IPv4 HTTPS、IPv6 全局地址、IPv6 路由和 IPv6 HTTPS。
- IPv6 检测失败时只配置 IPv4；两者都通过时配置 IPv4+IPv6。
- 也支持只有 IPv6 可用的主机；两者都失败则停止，不覆盖原配置。
- 为 Reality 公网入站分别生成 IPv4/IPv6 监听；不会复制仅供 Tunnel 使用的本地 WS 入站。
- 修改现有配置前保留备份，并调用已有 Xray 核心检查配置；重启失败则恢复配置。
- 新安装选择菜单 `1` 后自动备份并清空 IPv4/IPv6 iptables 的 filter 表，将 INPUT/FORWARD/OUTPUT 默认策略设为 ACCEPT，不再要求输入 `CLEAR`。菜单 11 可单独执行；菜单 10 的双栈刷新不清空。
- **不清空 NAT 表，不执行 nft flush ruleset，不修改服务商安全组或端口映射。** 过滤规则清空后，原来被拦截的服务可能对外开放；独立原生 nftables 规则不在此次范围内。
- 备份在 `/etc/xray/firewall-backups/时间-进程号/`，权限仅 root。任一后端备份失败就不开始清空；执行中失败则停止并提示备份位置。
- 仅清运行时规则，不禁用防火墙服务；重启或防火墙管理工具可能重新加载规则。默认自动清空；可显式设置 `XRAY_CLEAR_FIREWALL=0` 跳过，`1` 自动清空。备份失败仍停止，不会强行清理。
- 原版部分外部脚本入口已禁用，避免重新拉取未审查代码。
- 新安装先检查 systemd/OpenRC 是否真正可用，不再仅凭存在 `systemctl` 就判断可安装。
- 核心程序先在临时目录下载；设置超时和有限重试，验证 ZIP、程序版本及 Reality
  密钥生成功能后再替换，失败不进入防火墙清理。替换中途失败会尝试恢复旧程序。
  这些是文件结构和可运行性检查，不等同于官方 checksum 或签名验证。

检测通过仅说明本机地址、路由和出站 HTTPS 可用，**不代表 IPv6 入站已经验证**。
服务商入口地址、NAT 转发、防火墙及客户端 IPv6 仍须满足实际连接条件。
菜单 10 只适用于本项目的安装目录，不会转换已有 sing-box 部署。

## NAT 地址和端口

自动检测的出口 IPv4 不一定等于服务商给的 NAT 入口。
入口不同或内外端口不同，需要每次运行时显式传入实际映射，例如：

```bash
XRAY_PUBLIC_IPV4='服务商IPv4入口' \
XRAY_PUBLIC_IPV6='服务商IPv6入口，不带方括号' \
GRPC_PUBLIC_PORT4='IPv4外部端口' \
XHTTP_PUBLIC_PORT4='IPv4外部端口' \
GRPC_PUBLIC_PORT6='IPv6外部端口' \
XHTTP_PUBLIC_PORT6='IPv6外部端口' \
bash huajin.sh
```

只设置需要覆盖的变量；上述占位符必须换成真实地址和数字端口。
未设置的端口默认使用相应入站的内部端口。覆盖入口不会绕过联网检测。
启用自动维护后，以上覆盖值及 `NODE_NAME`、`SUB_PUBLIC_PORT` 会保存到
`/etc/xray/cf-maintenance-settings.json`（仅 root 可读），避免定时刷新丢失 NAT 映射。
未启用维护前，重新执行仍需传入。可以用新的环境变量覆盖已保存的值。
`SUB_PUBLIC_PORT` 是订阅服务的公网外部端口，与 Caddy 内部监听端口不同时必须指定，
否则生成配置里的动态池下载地址可能不可达。
脚本不能替代服务商控制台创建 NAT 端口映射。

## 第三个节点和 CF 优选

原版前四个节点依次为 gRPC Reality、XHTTP Reality、VLESS WS TLS CF、
VMess WS TLS CF。第三、第四个经 Cloudflare Tunnel，但原版没有自动优选。
原始 `CFIP=cdns.doon.eu.org` 只是入口域名，不是本地测速所得的最佳 IP。
`cloudflared --edge-ip-version auto` 只控制 VPS 到 CF 的连接地址族。

双栈版在**同一个订阅里同时显示 IPv4 和 IPv6**：
包括直连 Reality、动态 CF 候选节点。节点数量随检测结果和动态候选数量变化，
不再固定为 8 条或 6 条。只有一栈可用时不编造另一栈的直连节点，
找不到 CF Tunnel 域名时不编造 CF 节点。
直连节点还必须匹配配置中的对应地址族监听；只有 IPv6 出站恢复、但核心没有
IPv6 监听时，不会凭空增加 IPv6 直连。需要通过菜单 10 验证并更新监听后再使用。
节点 URI 与订阅 URL 不是一回事；`sub.txt` 是这些 URI 的 Base64 汇总。

### 中文节点名称

- `VPS-IPv4直连-grpc-Reality`：用 IPv4 直接连接小鸡，不走 CF。
- `VPS-IPv6直连-grpc-Reality`：用 IPv6 直接连接小鸡，客户端也须支持 IPv6。
- `VPS-IPv4直连-xhttp-Reality` / `VPS-IPv6直连-xhttp-Reality`：直连 XHTTP，仅放在通用订阅，供支持它的客户端使用。
- `动态-VPS-IPv4-CF动态候选1-VLESS` / `动态-VPS-IPv6-CF动态候选1-VLESS`：动态维护的 CF 中转入口，数字代表客户端到 CF 的地址族。
- 名称含 `VMess兼容`：VMess 协议的 CF 中转备选。
- `VPS-CF域名兜底-VLESS`：动态池无法更新时的 DNS 域名备选，不冒充已优选 IP。

设置 `NODE_NAME='新加坡'` 可更换统一前缀，中文备注会在客户端显示。
CF IPv6 与 VPS 直连 IPv6 不是同一条路，也不代表 Tunnel 到 VPS 全程使用 IPv6。
动态池不再写死预设 CF IP。旧的 `CFIP` 仅保留用于原版兼容逻辑，不用作新动态池来源。
当前导出按服务器检测结果决定是否包含 IPv6；客户端没有 IPv6 时应选择 IPv4。

## 自动维护 CF 候选池

- **服务端每 6 小时维护**：从 Cloudflare 官方地址范围、Tunnel 及 CF 服务域名的实时 DNS
  获取小规模候选；IPv4 额外从官方范围抽取少量地址，不扫描网段。
- 每种地址族最多检测 8 个候选，以真实 Tunnel 域名校验证书，并检查
  `/vless-argo` 的 WebSocket 101 握手；每种地址族保留最多 3 个通过的候选。
- 保留时优先覆盖不同 IPv4 `/24`、IPv6 `/48` 网段，再按 TLS 耗时填足，
  避免同一网段的快入口占满候选池；不增加探测次数。这不是国内测速排名。
- 这一步是服务器侧可达性检查，不是“中国用户家里的测速”。**最终由客户端本地优选**。
- 失败保留上一轮可用池；首次没有候选时只提供明确标注的域名兜底，不伪造已优选结果。
- systemd 系统安装专用 timer；Alpine/OpenRC 使用单独的 hourly cron 文件在
  00/06/12/18 点执行，不改用户 crontab。无以上服务管理器、但 Debian cron
  已运行的环境使用本项目独立的 `/etc/cron.d/` 文件；不会私自启动无托管守护进程。
  没有可用调度器时明确提示手动维护。卸载脚本时只移除本项目的定时任务。
- 定时任务只更新订阅文件，不重启 Xray/Caddy、不清防火墙、不新增端口。
- 可手动运行 `huajin --maintain-cf` 更新一次；日志可从定时服务查看。
- 可运行 `huajin --cf-status` 查看最近一次维护结果、UTC 时间、
  失败阶段和现有 IPv4/IPv6 候选数量；不显示节点密钥或订阅令牌。
- 若进程被强制终止在创建锁、尚未写入 PID 的瞬间，会提示维护锁缺少 PID，
  而不是静默失败。为避免误抢正在启动的任务，不自动删除这种锁；
  确认没有维护进程后才可手动移除提示中的锁目录。
- 固定 Tunnel 使用已配置域名；Quick Tunnel 刷新优先读取最新隧道日志，
  避免服务重启换域名后一直沿用旧订阅域名。显式修改域名时以本次设置为准。

FlClash 的同一份配置会在内部每 1 小时拉取一次动态候选池，
`CF自动优选` 每 5 分钟从用户当前网络检查延迟并选择；
也有 `CF手动选择` 查看并选择各个候选。**无需导入第二个订阅链接**。
主配置只保留域名兜底，不把旧候选 IP 永久内嵌为固定节点。
需要立即拿到刚维护的候选时可在客户端刷新对应 provider。
服务端维护与客户端拉取各有周期，并不保证新候选立即到达每台设备。
使用通用 Base64 订阅的其他客户端，仍需自行定时更新整个订阅。
这不是持续跑下载带宽，也不能保证地理最近或任何网络都提速。

## FlClash 服务器订阅

安装结束或菜单 5 会同时输出：

```text
通用订阅：http://服务商入口:订阅外部端口/随机密钥
FlClash订阅：http://服务商入口:订阅外部端口/随机密钥/clash.yaml
```

在 FlClash 中通过 URL 导入第二个地址。它是由小鸡自身提供的独立配置，
不需要第三方订阅转换网站，也不会添加新的监听端口。
NAT 主机仍须在服务商控制台放行/映射订阅端口，显示的端口默认是内部订阅端口，
外部端口不同时请使用控制台实际外部端口。

`clash.yaml` 为 JSON 格式的合法 YAML，由现有 Caddy 服务以精确路径提供。
包含 gRPC Reality IPv4/IPv6、动态 VLESS/VMess CF 候选和域名兜底；
XHTTP 不放入 FlClash 订阅。候选数量随维护结果变化。
包含中文手动选择和每 300 秒检测的自动选择组，所有访问走选定节点，不设 DIRECT 回退。
自动选择按延迟而非下载带宽判断；更改 UUID、端口、SNI 或 Tunnel 域名时，两种订阅一并刷新。
菜单 10 更新已有华锦配置时会尝试迁移旧订阅路由，先验证并备份 Caddy 配置。
更换订阅令牌或端口时也先验证，再重启并检查服务状态；失败恢复旧配置，
不再在重启失败时仍提示成功。

HTTP 订阅链接本身含访问密钥，且 HTTP 不加密；勿公开转发。
需要加密分发时应另外配置自己的 HTTPS 域名，脚本不会假装已提供 HTTPS。

同目录的 `cf_client_optimize.py` 仍可单独用于国内电脑的短下载实测，
它是独立的手动工具，不是此处服务器动态池的维护程序，详见 `CF-使用说明.md`。
它在你的电脑测候选 CF 入口，生成独立 FlClash 配置；不会修改 VPS 或当前代理。
仅适用于经 CF 的 WS TLS 节点，不能给普通 Reality 节点直接套上 CF 加速。
导出的 url-test 自动组每 5 分钟在已验证候选池内按延迟切换，
不持续跑带宽、不自动扫描新 IP，也不保证地理最近或一定提速。

只有本仓库的安装命令会运行华锦；第三方上游安装命令不会自动获得这些修改。
生成的节点文件和订阅含访问凭据，请勿公开。

## 本轮可靠性更新

Alpine 实机排障修复：Xray 校验临时配置时，文件保留 `.json` 后缀并显式指定
JSON 格式，避免下载完成后在创建服务之前中断。新 Caddy 配置将日志交给
服务管理器，避免 root 校验时创建日志文件、导致 caddy 用户无法启动。
订阅服务重启及配置重载后增加本机 HTTP 200 检查，不再只根据瞬时进程状态
判断成功。已补充对应的离线回归测试。

本轮新增了下载失败、程序校验失败、替换中断回滚、Caddy 重启失败和
未运行状态、IPv6 监听与导出不一致、Quick Tunnel 域名更新、容器调度器
识别与维护状态记录等离线回归场景。测试使用临时目录和模拟网络/服务，
不登录 VPS、不修改电脑代理，不等同于真实 VPS 安装、重启或网络速度验证。
