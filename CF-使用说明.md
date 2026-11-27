# CF 客户端优选与自动切换

`cf_client_optimize.py` 在你的 Windows 电脑上测试现有 VLESS+WS+TLS 节点的 CF 入口。
它不在 VPS 上替你选择“中国用户附近”的 IP，也不会修改系统代理、现用 FlClash、CF 账户或原聚合订阅。

## 使用

需要 Python 3、PyYAML、curl.exe，以及已有的 Mihomo 核心。
在华锦源码目录执行，以下路径按自己的实际文件修改：

```powershell
python ".\cf_client_optimize.py" `
  --config ".\my-nodes.yaml" `
  --mihomo "C:\Tools\mihomo.exe" `
  --download `
  --output ".\CF自动优选.yaml"
```

多节点输入用 `--node "节点名称"` 选择一个节点。
`--interface "以太网"` 或 `--interface 192.168.1.10` 可以指定物理默认出口网卡，示例 IP 请换成自己的网卡地址。
默认自动检测有 IPv4 网关且在线的物理网卡，不使用 TUN/虚拟代理网卡。

## 检测范围

- 默认只测 12 个明确的公开 CF IPv4 候选，不扫网段。
- 使用原节点真实 SNI 校验 TLS 证书，再取前 4 个做真实节点 HTTP 200 和 204 测试。
- 可选 `--download`：每个候选最多下载 5 MB，默认最多 20 MB；不是长期压力测试。
- 每个候选启动独立临时 Mihomo，保留 UUID、SNI、Host、WS 路径和 early-data 参数，禁用 DIRECT 回退。
- 结束或异常时清理独立测试进程，生成结果和 `.report.json` 报告。
- 没有候选通过实际节点验证就不生成新配置，不把低延迟但不能代理的 IP 冒充可用节点。

## 自动切换的含义

输出配置加入 `CF-AUTO` url-test 组，保留已验证 CF 候选及原地址兜底。
FlClash 开启该配置后，PROXY 默认首选自动组；自动组每 300 秒测一次
`https://www.gstatic.com/generate_204`，容差 50 ms。

**这是已知候选池内的延迟自动切换，不是后台持续带宽测速，也不会自动发现池外的新 IP。**
网络环境改变或候选失效后，需要在使用节点的那台电脑重新运行本地优选。
CF Anycast 入口不保证地理位置最近，也不保证 VPS 回程、源站出口或 CF Tunnel 的瓶颈消失。
原地址兜底本身未必经过同样的候选测速；客户端 url-test 会检测其可用性。

输出文件含 UUID 等节点凭据，请勿公开分享。没有上传到第三方订阅转换网站。
