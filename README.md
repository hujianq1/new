![脚本精选](docs/social-preview.png)

# 脚本精选

VPS 自用一键脚本合集：6 个代理协议安装/管理脚本 ＋ 2 个自托管应用。

孤海独舟 制作 / https://www.94042494.xyz/脚本精选/

所有脚本同一条底线：**只部署自己的文件，不停别人的服务、不改动系统防火墙**；各脚本无共享路径，端口不冲突即可共存。

## 代理协议

| 脚本 | 协议 | 域名/证书 | 运行方式 |
|---|---|---|---|
| [anytls-install.sh](anytls-install.sh) | AnyTLS（sing-box 独立服务） | 需域名＋Let's Encrypt（standalone 占用 80） | `sudo DOMAIN=域名 EMAIL=邮箱 bash anytls-install.sh`，装完直接输出分享链接 |
| [overtls-setup.sh](overtls-setup.sh) | OverTLS | 需域名（灰云直连）＋Let's Encrypt | `sudo bash overtls-setup.sh`（交互式） |
| [naiveproxy.sh](naiveproxy.sh) | NaïveProxy | 需域名＋证书 | `sudo bash naiveproxy.sh`（交互式） |
| [mieru.sh](mieru.sh) | Mieru | 免证书 | `sudo bash mieru.sh`（中文菜单） |
| [shadowquic.sh](shadowquic.sh) | ShadowQUIC（QUIC） | 免证书 | `sudo bash shadowquic.sh`（中文菜单） |
| [brook.sh](brook.sh) | Brook | 免证书 | `sudo bash brook.sh`（中文菜单） |

## 自托管应用

| 脚本 | 应用 | 运行方式 |
|---|---|---|
| [filecabinet-setup.sh](filecabinet-setup.sh) | 私人文件柜：网页文件浏览＋chroot SFTP，与现有 nginx 共存 | `sudo bash filecabinet-setup.sh`（交互式） |
| [collection-setup.sh](collection-setup.sh) | 收藏库：Karakeep 书签/网页存档（Docker） | `sudo bash collection-setup.sh`（交互式） |

## 通用约定

- 仅支持 systemd 主机（Ubuntu 20.04+ / Debian 系），x86_64 / ARM64 为主
- 每个脚本使用独立的目录、专用系统用户与 systemd 服务，卸载菜单可完整移除自身
- 更新前自动备份核心/配置，失败自动回滚；同版本不重复更新、不降级
- 二进制一律取上游 GitHub Releases，SHA256 校验后落位
- 云安全组/防火墙需自行放行所选端口（如 OCI Security List）

## Brook 详细说明

`sudo bash brook.sh` 运行中文菜单，也支持子命令 `install|uninstall|update|status`。
菜单：1 安装 / 2 彻底卸载 / 3 启动·停止·重启 / 4 修改配置 / 5 更新 / 6 状态 / 0 退出；客户端配置在安装最后直接输出到终端，含 `brook://` 导入链接。

- 标准 brook server 模式：同一端口同时使用 TCP＋UDP；不放 TLS、不需要证书和域名
- 端口占用检查同时检测 TCP/UDP；密码 8–128 位，明文显示输入
- 独立服务 `brook-oneclick.service`、专用用户 `brook-oc`、配置在 `/etc/brook-oneclick`（600 权限）
- 更新前自动备份，失败自动回滚；通过其他方式（如 nami）安装的 Brook 不受菜单 2 影响
- 客户端：官方 App 填地址＋密码，或命令行 `brook client -s 地址:端口 -p 密码`（本机 SOCKS5 127.0.0.1:1080）

## 安全须知

- Brook：密码经命令行参数传入，`/proc/<pid>/cmdline` 对本机所有用户可读（上游 CLI 不支持配置文件传密码）；服务单元已设 600，单用户 VPS 之外请自行评估
- 各代理脚本生成的密码/配置文件均在服务器本地（600 权限目录），请勿公开

## 相关仓库

- [vncbrowser](https://github.com/hujianq1/vncbrowser) — 自托管 Web VNC 一键装（Chrome 常驻浏览器）

## License

GPL-3.0 —— 见 [LICENSE](LICENSE)
