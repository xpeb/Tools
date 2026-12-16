# Tools

适用于 Debian / Ubuntu（systemd）与 Alpine（OpenRC）的 VPS 服务端管理脚本集合。

> 所有脚本需以 root 身份运行。

## 一键安装

### sing-box

```
bash <(curl -fsSL https://raw.githubusercontent.com/xpeb/Tools/main/sing-box.sh)
```

### Xray-core

```
bash <(curl -fsSL https://raw.githubusercontent.com/xpeb/Tools/main/xray-core.sh)
```

### Hysteria 2

```
bash <(curl -fsSL https://raw.githubusercontent.com/xpeb/Tools/main/hysteria.sh)
```

### Mieru (mita)

```
bash <(curl -fsSL https://raw.githubusercontent.com/xpeb/Tools/main/mieru.sh)
```

### Shadowsocks-Rust

```
bash <(curl -fsSL https://raw.githubusercontent.com/xpeb/Tools/main/shadowsocks.sh)
```

### CLIProxyAPI

```
bash <(curl -fsSL https://raw.githubusercontent.com/xpeb/Tools/main/cliproxyapi.sh)
```

### VPS 综合管理工具

```
bash <(curl -fsSL https://raw.githubusercontent.com/xpeb/Tools/main/vps.sh)
```

## 脚本说明

| 脚本 | 说明 |
| --- | --- |
| `sing-box.sh` | sing-box 多协议管理：VLESS / SS / Hysteria2 / AnyTLS / Snell，TCP / WS / gRPC，REALITY / TLS |
| `xray-core.sh` | Xray-core 管理：VLESS / SS / Hysteria2，REALITY / TLS / Encryption，RAW / XHTTP |
| `hysteria.sh` | Hysteria 2 服务端管理，支持 ACME、自签证书、混淆与伪装 |
| `mieru.sh` | Mieru (mita) 服务端管理，支持用户、端口与分享链接 |
| `shadowsocks.sh` | shadowsocks-rust 服务端管理，支持 AEAD-2022 与 SIP002 分享链接 |
| `cliproxyapi.sh` | CLIProxyAPI 运维面板，绑定本地 8317 端口，支持反代与 API Key |
| `vps.sh` | VPS 综合管理：SSH 密钥 / 端口 / 密码登录、Fail2Ban、BBR、zRAM、Docker、系统清理、时区 |
