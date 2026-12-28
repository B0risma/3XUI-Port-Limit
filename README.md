# 3XUI-Port-Limit

Provides persistent rate limiting for the 3x-ui/Xray public listening port. Suitable for Debian/Ubuntu host machines using systemd.

This project also provides a read-only Nginx Docker download service. Docker is only responsible for distributing the scripts; the rate-limiting scripts should still be installed on the target server host machine where rate limiting is required.

## Download Service Deployment

bash
docker compose up -d
```

By default, the host machine's TCP port 80 is used, and the following addresses are exposed:

```text
http://SERVER_IP/3xui-port-limit.sh
http://SERVER_IP/SHA256SUMS
http://SERVER_IP/healthz
```

Download and verify:

bash
mkdir -p /tmp/3xui-port-limit-download
cd /tmp/3xui-port-limit-download
curl -fLO http://SERVER_IP/3xui-port-limit.sh
curl -fLO http://SERVER_IP/SHA256SUMS
sha256sum -c SHA256SUMS
```

## Working Methods

- Use Linux `tc`/`flower` to match traffic by public port.
- Simultaneously covers TCP, UDP, IPv4, and IPv6.
- Each port has separate inlet and outlet speed limits.
- The rules are stored in `/etc/3xui-port-limit.conf` and are automatically restored by systemd after boot.
- It must be installed on the host machine that actually carries the public network interface card; it does not need to be placed in Docker.

## Install on the target server

bash
sudo ./3xui-port-limit.sh install
```

The installation process will install `iproute2` for Debian/Ubuntu if it is missing, and create the following files:

```text
/usr/local/sbin/3xui-port-limit
/etc/3xui-port-limit.conf
/etc/3xui-port-limit.interface
/etc/systemd/system/3xui-port-limit.service
```

## use

bash
# Add or update port; pure numbers are processed in mbit.
sudo 3xui-port-limit add 35682 20mbit
sudo 3xui-port-limit add 35683 10mbit

# View configuration and real-time statistics
sudo 3xui-port-limit list
sudo 3xui-port-limit stats

# Deleting port rules
sudo 3xui-port-limit del 35682

# Manually specify public network interface card
sudo 3xui-port-limit set-iface ens3
```

`20mbit` indicates that the maximum input speed is approximately 20 Mbit/s and the maximum output speed is approximately 20 Mbit/s, not that the total uplink and downlink speed is 20 Mbit/s.

## Verify persistence

bash
systemctl is-enabled 3xui-port-limit
systemctl status 3xui-port-limit --no-pager
sudo cat /etc/3xui-port-limit.conf
```

After the system restarts, the temporary `tc` rules in the kernel will be recreated by systemd based on the configuration file.

## uninstall

bash
sudo 3xui-port-limit uninstall
```
