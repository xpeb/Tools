# tools

适用于 Debian / Ubuntu（systemd）与 Alpine（OpenRC）的 VPS 服务端管理脚本集合。

> 所有脚本需以 root 身份运行。

## 一键安装

### sing-box

```
bash <(curl -fsSL https://raw.githubusercontent.com/xpeb/tools/main/sing-box.sh)
```

### Xray-core

```
bash <(curl -fsSL https://raw.githubusercontent.com/xpeb/tools/main/xray-core.sh)
```

### Snell

```
bash <(curl -fsSL https://raw.githubusercontent.com/xpeb/tools/main/snell.sh)
```

### Hysteria 2

```
bash <(curl -fsSL https://raw.githubusercontent.com/xpeb/tools/main/hysteria.sh)
```

### Mieru (mita)

```
bash <(curl -fsSL https://raw.githubusercontent.com/xpeb/tools/main/mieru.sh)
```

### Shadowsocks-Rust

```
bash <(curl -fsSL https://raw.githubusercontent.com/xpeb/tools/main/shadowsocks.sh)
```

### CLIProxyAPI

```
bash <(curl -fsSL https://raw.githubusercontent.com/xpeb/tools/main/cliproxyapi.sh)
```

### VPS 综合管理工具

```
bash <(curl -fsSL https://raw.githubusercontent.com/xpeb/tools/main/vps.sh)
```

## 脚本说明

| 脚本 | 说明 |
| --- | --- |
| `sing-box.sh` | sing-box 多协议管理：VLESS / SS / Hysteria2 / AnyTLS / Snell，TCP / WS / gRPC，REALITY / TLS |
| `xray-core.sh` | Xray-core 管理：VLESS / SS / Hysteria2，REALITY / TLS / Encryption / TLS+Encryption，RAW / XHTTP |
| `snell.sh` | Snell Server 管理：v6.0.0 / v5.0.1，PSK / mode / DNS / 出口接口，送中检测 / 防护与中转，Alpine gcompat（v5 自动解 UPX） |
| `hysteria.sh` | Hysteria 2 服务端管理，支持 ACME、自签证书、混淆与伪装，送中检测 / 防护与中转 |
| `mieru.sh` | Mieru (mita) 服务端管理，支持用户、端口与分享链接，送中检测 / 防护与中转 |
| `shadowsocks.sh` | shadowsocks-rust 服务端管理，支持 AEAD-2022 与 SIP002 分享链接，送中检测 / 防护与中转 |
| `cliproxyapi.sh` | CLIProxyAPI 运维面板，绑定本地 8317 端口，支持反代与 API Key |
| `vps.sh` | VPS 综合管理：SSH 密钥 / 端口 / 密码登录、Fail2Ban、BBR、zRAM、Docker、系统清理、时区 |
