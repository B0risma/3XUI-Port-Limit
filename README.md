# 3XUI-Port-Limit

为 3x-ui/Xray 公网监听端口提供持久化限速。适用于使用 systemd 的 Debian/Ubuntu 宿主机。

## 工作方式

- 使用 Linux `tc`/`flower` 按公网端口匹配流量。
- 同时覆盖 TCP、UDP、IPv4、IPv6。
- 每个端口的入口和出口分别限速。
- 规则保存在 `/etc/3xui-port-limit.conf`，由 systemd 在开机后自动恢复。
- 必须安装在实际承载公网网卡的宿主机，不需要放入 Docker。

## 安装

```bash
sudo ./3xui-port-limit.sh install
```

安装过程会在缺少时安装 Debian/Ubuntu 的 `iproute2`，并创建以下文件：

```text
/usr/local/sbin/3xui-port-limit
/etc/3xui-port-limit.conf
/etc/3xui-port-limit.interface
/etc/systemd/system/3xui-port-limit.service
```

## 使用

```bash
# 添加或更新端口；纯数字按 mbit 处理
sudo 3xui-port-limit add 35682 20mbit
sudo 3xui-port-limit add 35683 10mbit

# 查看配置和实时统计
sudo 3xui-port-limit list
sudo 3xui-port-limit stats

# 删除端口规则
sudo 3xui-port-limit del 35682

# 手动指定公网网卡
sudo 3xui-port-limit set-iface ens3
```

`20mbit` 表示入口最高约 20 Mbit/s、出口最高约 20 Mbit/s，并非上下行合计 20 Mbit/s。

## 验证持久化

```bash
systemctl is-enabled 3xui-port-limit
systemctl status 3xui-port-limit --no-pager
sudo cat /etc/3xui-port-limit.conf
```

系统重启后，内核中的临时 `tc` 规则会由 systemd 根据配置文件重新创建。

## 卸载

```bash
sudo 3xui-port-limit uninstall
```
