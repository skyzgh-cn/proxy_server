# proxy_server

轻量级 HTTP/HTTPS 代理服务器，提供 **Go** 和 **Rust** 两套实现，一键部署时可自由选择。

## 目录结构

```
proxy_server/
├── go/
│   └── proxy_server.go      # Go 版本源码（仅标准库）
├── rust/
│   ├── Cargo.toml           # Rust 版本项目配置
│   └── src/main.rs          # Rust 版本源码
├── install.sh               # 一键部署脚本（可选择 Go / Rust）
├── proxy_config.json        # 公共配置文件
└── .github/workflows/
    └── release.yml          # 推送 tag 时自动编译两种实现并发布 Release
```

## 功能特性

- HTTP/HTTPS 代理：支持 `CONNECT` 隧道与普通 HTTP 请求转发
- Basic 认证：用户名/密码保护
- 两种实现：Go（标准库）与 Rust（hyper + tokio）
- 静态二进制：Release 提供 x86_64 / aarch64 / armv7
- 一键部署：交互选择版本，自动安装 systemd 服务并开机自启
- JSON 配置：端口、用户名、密码、超时时间

## 一键部署（VPS）

```bash
curl -fsSL https://raw.githubusercontent.com/skyzgh-cn/proxy_server/master/install.sh | sudo bash
```

运行后按提示选择：

```
请选择要部署的版本：
  1) Rust（推荐）
  2) Go
```

也可以直接用参数指定，跳过交互：

```bash
# Rust 版本
curl -fsSL https://raw.githubusercontent.com/skyzgh-cn/proxy_server/master/install.sh | sudo bash -s -- --rust

# Go 版本
curl -fsSL https://raw.githubusercontent.com/skyzgh-cn/proxy_server/master/install.sh | sudo bash -s -- --go
```

自定义端口与凭据：

```bash
curl -fsSL https://raw.githubusercontent.com/skyzgh-cn/proxy_server/master/install.sh \
  | sudo env IMPL=rust PORT=:8080 USERNAME=admin PASSWORD=your_password bash
```

指定版本（默认最新 Release）：

```bash
curl -fsSL https://raw.githubusercontent.com/skyzgh-cn/proxy_server/master/install.sh \
  | sudo env IMPL=go VERSION=v0.1.0 bash
```

脚本流程：

1. 识别架构（x86_64 / aarch64 / armv7）
2. 优先从 GitHub Release 下载所选版本二进制；下载不到时回退到源码编译（自动安装 Rust / Go）
3. 安装到 `/opt/proxy-server/proxy-server`
4. 生成配置（已存在则保留）
5. 创建并启动 systemd 服务 `proxy-server`

再次运行脚本选择另一个版本即可切换实现，配置会保留。

## 配置文件

`proxy_config.json`：

```json
{
  "port": ":61055",
  "username": "username",
  "password": "password",
  "timeout_seconds": 30
}
```

- `port`：监听端口，支持 `:61055`、`61055`、`0.0.0.0:61055`
- `username` / `password`：代理认证凭据
- `timeout_seconds`：连接与请求超时时间（秒）

## 发布新版本

推送 `v*` 标签后，GitHub Actions 会分别编译 Go 与 Rust 的三个架构并发布 Release：

```bash
git tag v0.1.0
git push origin v0.1.0
```

产物命名：`proxy-server-go-<arch>`、`proxy-server-rust-<arch>`。

## 本地编译

Rust：

```bash
cd rust
cargo build --release
./target/release/proxy-server
```

Go：

```bash
cd go
CGO_ENABLED=0 go build -o proxy_server proxy_server.go
./proxy_server
```

运行时需保证当前目录存在 `proxy_config.json`。

## 服务管理

```bash
systemctl status proxy-server    # 查看状态
journalctl -u proxy-server -f    # 实时日志
systemctl restart proxy-server   # 重启
systemctl stop proxy-server      # 停止
```

修改配置后需重启服务：

```bash
nano /opt/proxy-server/proxy_config.json
systemctl restart proxy-server
```

## 客户端配置

```bash
# HTTP
curl -x http://username:password@服务器IP:61055 http://httpbin.org/ip

# HTTPS
curl -x http://username:password@服务器IP:61055 https://httpbin.org/ip
```

浏览器代理设置：HTTP/HTTPS 代理均为 `服务器IP:61055`，填写配置中的用户名密码。

## 故障排查

```bash
journalctl -u proxy-server -n 50       # 查看错误日志
ss -tlnp | grep :61055                 # 检查端口占用
python3 -m json.tool /opt/proxy-server/proxy_config.json  # 校验配置
```

## 卸载

```bash
systemctl stop proxy-server
systemctl disable proxy-server
rm /etc/systemd/system/proxy-server.service
systemctl daemon-reload
rm -rf /opt/proxy-server
```

## 许可证

本项目采用 [MIT 许可证](LICENSE)。
