[README.md](https://github.com/user-attachments/files/36156951/README.md)
# Brook 一键管理脚本

`sudo bash brook.sh` 运行中文菜单。绿色标题：Brook协议安装脚本（由 孤海独舟 制作）/ www.94042494.xyz/脚本精选/。

## 菜单

1. 安装 Brook
2. 彻底卸载
3. 启动/停止/重启
4. 修改配置
5. 更新 Brook
6. 查看状态
0. 退出

也支持子命令：`install|uninstall|update|status`。客户端配置在安装最后直接输出在 SSH 终端，不再单独设菜单项。

## 说明

- 使用 txthinking/brook 官方预编译静态二进制（x86_64/ARM64），无需编译，任何 glibc 版本可用。
- 标准 brook server 模式：`brook server -l :端口 -p 密码`，同一端口同时使用 **TCP 和 UDP**；不放 TLS、不需要证书和域名。
- 安装时输入：服务器公网 IPv4 或域名、端口（1025–65535）、密码（8–128位，明文显示输入，允许字母、数字及 `! @ % + = _ : . , ? ~ -`）。
- 端口占用检查同时检测 TCP 和 UDP；被占用时不停止其他程序。
- 下载走 GitHub API `releases/latest`，要求官方 SHA256 digest，逐字节校验并核对 ELF 架构与版本输出；网络失败不误报已是最新。
- 独立 systemd 服务 `brook-oneclick.service`，专用系统用户 `brook-oc`，配置在 `/etc/brook-oneclick`（600 权限），核心在 `/usr/local/lib/brook-oneclick`，备份在 `/var/backups/brook-oneclick`。
- 菜单 2 无条件卸载本脚本部署：停用服务、结束使用本脚本核心的进程、删除全部文件和账户；通过其他方式（如 nami）安装的 Brook 不受影响。
- 更新前自动备份核心/配置/服务文件，失败自动回滚；同版本不重复更新，不降级。

## 安全须知

- 密码作为命令行参数传给 brook，`/proc/<pid>/cmdline` 对本机所有用户可读（上游 CLI 不支持配置文件传入密码）；服务单元文件已设 600，但单用户 VPS 之外请自行评估。
- 客户端：官方 App（iOS/Android/macOS/Windows）填地址+密码，或命令行 `brook client -s 地址:端口 -p 密码`（本机 SOCKS5 127.0.0.1:1080）；菜单 5 显示 `brook://` 导入链接。
- 云安全组/防火墙需手动放行所选端口的 **TCP 和 UDP**。
- 仅支持 systemd 主机、公网 IPv4 或解析到 IPv4 的域名；Ubuntu 所有版本为有限支持（脚本未在全部版本实测）。

## 与其他脚本的兼容性

- 与 ShadowQUIC、Mieru、NaïveProxy、OverTLS、文件柜无共享路径；端口不冲突即可共存。
- Brook 使用独立端口，不会抢占 443/80；不改动系统防火墙和网络设置。
