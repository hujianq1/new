#!/usr/bin/env bash
# Brook one-click manager v1.0; independent service, official static binary.
# Upstream: https://github.com/txthinking/brook
set -Eeuo pipefail
umask 077
export LC_ALL=C PYTHONUTF8=1
ETC=/etc/brook-oneclick
LIB=/usr/local/lib/brook-oneclick
BACKUP=/var/backups/brook-oneclick
MANAGER=/usr/local/sbin/brook-menu
UNIT=brook-oneclick
RUNUSER=brook-oc
WORK=''
CHANGING=0
ROLLBACK=''
rollback(){
 local rc=$?
 if [ "$rc" -ne 0 ] && [ "$CHANGING" -eq 1 ] && [ -n "$ROLLBACK" ];then
  echo '操作失败，尝试恢复原核心和配置……' >&2
  cp -p "$ROLLBACK/brook" "$LIB/brook" && cp -p "$ROLLBACK/meta.json" "$ETC/meta.json" && cp -p "$ROLLBACK/$UNIT.service" "/etc/systemd/system/$UNIT.service" && systemctl daemon-reload && systemctl restart "$UNIT.service" || echo "回滚未完成，请检查 $ROLLBACK" >&2
 fi
 [ -z "$WORK" ] || rm -rf -- "$WORK"
}
trap rollback EXIT
trap 'printf "第%s行操作失败（退出码%s）。\n" "$LINENO" "$?" >&2' ERR
trap 'exit 130' INT
trap 'exit 143' TERM
log(){ printf '\n[Brook] %s\n' "$*"; }
die(){ printf '\n错误：%s\n' "$*" >&2; exit 1; }
ask(){ local key=$1 prompt=$2 val;printf '%s' "$prompt" >/dev/tty;IFS= read -r val </dev/tty || die '输入已取消。';printf -v "$key" '%s' "$val"; }
confirm(){ local answer;ask answer "$1 [y/N]: ";[ "$answer" = y ]; }
work(){ [ -n "$WORK" ] || WORK=$(mktemp -d); }
lock(){ exec 9>/run/lock/brook-oneclick.lock;flock -n 9 || die '另一个 Brook 管理任务正在运行。'; }
platform(){
 [ -d /run/systemd/system ] || die '需要 systemd 主机。'
 for cmd in python3 curl sha256sum systemctl flock ss getent pgrep useradd groupadd userdel groupdel;do command -v "$cmd" >/dev/null || die "缺少系统工具：$cmd";done
 case "$(uname -m)" in x86_64|amd64) ARCH=amd64;ELF=62;;aarch64|arm64) ARCH=arm64;ELF=183;;*) die '仅支持 Linux x86_64 和 ARM64。';;esac
}
fetch(){ curl --proto '=https' --tlsv1.2 -fLsS --retry 2 --connect-timeout 15 --max-time 300 "$1" -o "$2"; }
managed(){ [ -d "$ETC" ] && [ ! -L "$ETC" ] && [ -f "$ETC/.managed" ] && [ ! -L "$ETC/.managed" ] || die '没有本脚本管理标记，不接管其他部署。'; }
release(){
 work
 fetch https://api.github.com/repos/txthinking/brook/releases/latest "$WORK/release.json" || die '无法读取上游发布；未判断是否为最新版。'
 python3 - "$WORK/release.json" "$ARCH" "$WORK/asset" <<'PY'
import json,re,sys
j=json.load(open(sys.argv[1]));arch=sys.argv[2];tag=j['tag_name']
assert re.fullmatch(r'v20\d{6}',tag) and not j['draft'] and not j['prerelease'],'版本信息异常'
name='brook_linux_'+arch;a=[a for a in j['assets'] if a['name']==name]
assert len(a)==1,'上游没有对应架构的发布包'
a=a[0];url=a['browser_download_url'];digest=a.get('digest','')
assert url==f'https://github.com/txthinking/brook/releases/download/{tag}/{name}','发布包地址异常'
assert re.fullmatch(r'sha256:[a-f0-9]{64}',digest),'缺少官方SHA256，拒绝下载'
open(sys.argv[3],'w').write('\n'.join([tag,url,digest[7:]])+'\n')
PY
 mapfile -t ASSET <"$WORK/asset"
}
get_core(){
 fetch "${ASSET[1]}" "$WORK/brook" || die '下载失败。'
 printf '%s  %s\n' "${ASSET[2]}" "$WORK/brook" | sha256sum -c - || die '核心摘要不匹配。'
 python3 - "$WORK/brook" "$ELF" <<'PY'
import struct,sys
b=open(sys.argv[1],'rb').read(20)
assert len(b)==20 and b[:4]==b'\x7fELF' and b[4]==2 and b[5]==1 and struct.unpack('<H',b[18:20])[0]==int(sys.argv[2]),'核心架构不是预期 ELF64'
PY
 chmod 755 "$WORK/brook"
 local v;v=$("$WORK/brook" -v) || die '核心无法运行。'
 [ "$v" = "Brook version ${ASSET[0]#v}" ] || die '核心版本与发布版本不匹配。'
}
port_free(){
 python3 - "$1" <<'PY'
import errno,socket,sys
p=int(sys.argv[1]);socks=[]
try:
 for typ in (socket.SOCK_STREAM,socket.SOCK_DGRAM):
  for af,addr in ((socket.AF_INET,'0.0.0.0'),(socket.AF_INET6,'::')):
   try:s=socket.socket(af,typ)
   except OSError:
    if af==socket.AF_INET6:continue
    raise
   socks.append(s)
   if af==socket.AF_INET6:s.setsockopt(socket.IPPROTO_IPV6,socket.IPV6_V6ONLY,1)
   try:s.bind((addr,p))
   except OSError as e:
    if af==socket.AF_INET6 and e.errno in (errno.EAFNOSUPPORT,errno.EADDRNOTAVAIL):continue
    raise
except OSError as e:sys.exit('端口不可用（TCP/UDP 都必须空闲）：'+str(e))
finally:
 for s in socks:s.close()
PY
}
choose_config(){
 work
 python3 - "$WORK/answers.json" <<'PY'
import ipaddress,json,re,sys
from pathlib import Path
sys.stdin=open('/dev/tty',encoding='utf-8')
def valid_domain(s):return bool(len(s)<=253 and re.fullmatch(r'(?:[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?\.)+[A-Za-z]{2,63}',s))
while True:
 host=input('请输入服务器公网IPv4或域名（域名需解析到IPv4）: ').strip()
 try:
  if ipaddress.ip_address(host).version==4:break
  print('当前脚本仅支持公网IPv4。')
 except ValueError:
  if valid_domain(host):break
  print('IPv4或域名格式不正确。')
while True:
 p=input('请输入端口（1025–65535，TCP和UDP都会使用）: ').strip()
 if re.fullmatch(r'[0-9]{1,5}',p) and 1025<=int(p)<=65535:break
 print('端口不正确。')
while True:
 pw=input('请输入密码（8–128位，输入会显示）: ')
 if re.fullmatch(r'[A-Za-z0-9!@%+=_:.,?~\-]{8,128}',pw):break
 print('密码格式不正确。')
path=Path(sys.argv[1]);path.write_text(json.dumps({'host':host,'port':int(p),'password':pw}));path.chmod(0o600)
PY
 PORT=$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1]))["port"])' "$WORK/answers.json")
}
write_units(){
 local port pass
 read -r port pass < <(python3 - "$ETC/meta.json" <<'PY'
import json,sys
j=json.load(open(sys.argv[1]));print(j['port'],j['password'])
PY
)
 cat >"/etc/systemd/system/$UNIT.service" <<EOF
[Unit]
Description=Brook one-click service
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=$RUNUSER
Group=$RUNUSER
ExecStart=$LIB/brook server -l :$port -p $pass
Restart=on-failure
RestartSec=3
NoNewPrivileges=true
PrivateTmp=true
ProtectSystem=strict
ProtectHome=true
ProtectKernelTunables=true
ProtectKernelModules=true
ProtectControlGroups=true
RestrictAddressFamilies=AF_UNIX AF_INET AF_INET6
UMask=0077

[Install]
WantedBy=multi-user.target
EOF
 chmod 600 "/etc/systemd/system/$UNIT.service"
}
health(){
 local port=$1 i t u
 for i in {1..15};do
  if systemctl is-active --quiet "$UNIT.service" && t=$(ss -H -ltn) && u=$(ss -H -lun);then
   if printf '%s\n' "$t" | awk '{print $4}' | grep -Eq "(^|:)$port$" && printf '%s\n' "$u" | awk '{print $4}' | grep -Eq "(^|:)$port$";then return 0;fi
  fi
  if ((i<15));then sleep 1;fi
 done
 return 1
}
show_client(){
 managed
 local j;j=$(python3 - "$ETC/meta.json" <<'PY'
import json,sys
j=json.load(open(sys.argv[1]));print(j['host'],j['port'],j['password'])
PY
)
 local host port pass;read -r host port pass <<<"$j"
 log '客户端配置（含明文密码，请勿公开）：'
 printf 'client -s %s:%s -p %s --socks5 127.0.0.1:1080\n' "$host" "$port" "$pass"
 printf '此配置供V2rayN之自定义配置用\n'
}
install_app(){
 lock;platform;work
 local p
 for p in "$ETC" "$LIB" "$BACKUP" "$MANAGER" "/etc/systemd/system/$UNIT.service";do [ ! -e "$p" ] && [ ! -L "$p" ] || die "已有路径$p，不覆盖。";done
 getent passwd "$RUNUSER" >/dev/null && die '已有同名系统用户，不接管。'
 getent group "$RUNUSER" >/dev/null && die '已有同名系统组，不接管。'
 log '使用官方预编译静态核心，x86_64/ARM64 无需编译；TCP和UDP共用所选端口，不申请证书。'
 choose_config;port_free "$PORT" || die '端口已被占用，不停止其他程序。'
 release;log "官方版本 ${ASSET[0]}，端口 $PORT（TCP+UDP）；请手动放行防火墙及云安全组。"
 get_core;port_free "$PORT" || die '安装期间端口被占用。'
 groupadd --system "$RUNUSER";useradd --system --gid "$RUNUSER" --home-dir "$ETC" --no-create-home --shell /usr/sbin/nologin "$RUNUSER"
 install -d -m 700 -o root -g root "$ETC";touch "$ETC/.managed";chmod 600 "$ETC/.managed"
 install -d -m 755 "$LIB"
 install -m 755 "$WORK/brook" "$LIB/brook"
 python3 - "$ETC/meta.json" "$WORK/answers.json" "${ASSET[0]}" <<'PY'
import json,sys
a=json.load(open(sys.argv[2]));a['version']=sys.argv[3]
open(sys.argv[1],'w').write(json.dumps({'host':a['host'],'port':a['port'],'password':a['password'],'version':a['version']})+'\n')
PY
 chmod 600 "$ETC/meta.json"
 write_units;systemctl daemon-reload;systemctl enable --now "$UNIT.service"
 health "$PORT" || die '服务或端口监听检查失败，文件保留，请查看日志。'
 install -m 750 "$(readlink -f -- "${BASH_SOURCE[0]}")" "$MANAGER"
 log '本机服务和TCP/UDP监听检查通过；还需在客户端测试真实连接。';show_client
}
show_config(){ lock;show_client; }
service_switch(){
 lock;managed
 local choice p;printf '\n1. 启动\n2. 停止\n3. 重启\n0. 返回\n';ask choice '请选择: '
 p=$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1]))["port"])' "$ETC/meta.json")
 case "$choice" in
  1) systemctl enable --now "$UNIT.service";health "$p" || die '启动检查失败。';log '已启动。';;
  2) systemctl stop "$UNIT.service";log '已停止；仍保留开机启动。';;
  3) systemctl restart "$UNIT.service";health "$p" || die '重启检查失败。';log '已重启。';;
  0) :;;*) log '无效选择。';;
 esac
}
snapshot(){
 ROLLBACK="$BACKUP/$1-$(date -u +%Y%m%dT%H%M%SZ)-$$"
 install -d -m 700 "$ROLLBACK";cp -p "$LIB/brook" "$ETC/meta.json" "/etc/systemd/system/$UNIT.service" "$ROLLBACK/"
}
change_config(){
 lock;managed;work
 local old;old=$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1]))["port"])' "$ETC/meta.json")
 health "$old" || die '现有服务未运行，请先排查。'
 log '将重新输入服务器地址、端口和密码。'
 choose_config
 if [ "$PORT" != "$old" ];then port_free "$PORT" || die '端口被占用。';fi
 confirm '确认备份并修改配置' || return 0
 snapshot config;CHANGING=1
 python3 - "$ETC/meta.json" "$WORK/answers.json" <<'PY'
import json,sys
j=json.load(open(sys.argv[1]));a=json.load(open(sys.argv[2]))
j['host']=a['host'];j['port']=a['port'];j['password']=a['password']
open(sys.argv[1],'w').write(json.dumps(j)+'\n')
PY
 chmod 600 "$ETC/meta.json"
 write_units;systemctl daemon-reload;systemctl restart "$UNIT.service";health "$PORT" || die '修改后检查失败。'
 CHANGING=0;log "修改成功。原配置备份：$ROLLBACK";show_client
}
upgrade(){
 lock;platform;managed;work
 local old port;read -r old port < <(python3 - "$ETC/meta.json" <<'PY'
import json,sys
j=json.load(open(sys.argv[1]));print(j['version'],j['port'])
PY
)
 health "$port" || die '已有服务未运行，请先排查。'
 release
 [ "$old" != "${ASSET[0]}" ] || { log "已是上游当前版本 $old。";return 0; }
 python3 - "$old" "${ASSET[0]}" <<'PY'
import re,sys
assert all(re.fullmatch(r'v20\d{6}',v) for v in sys.argv[1:]),'版本格式不支持'
assert int(sys.argv[2][1:])>int(sys.argv[1][1:]),'上游版本不高于已安装版本，不自动降级'
PY
 log "$old → ${ASSET[0]}，服务短暂重启。";confirm '确认更新' || return 0
 get_core;snapshot upgrade;CHANGING=1
 install -m 755 "$WORK/brook" "$LIB/brook.new";mv -f "$LIB/brook.new" "$LIB/brook"
 python3 - "$ETC/meta.json" "${ASSET[0]}" <<'PY'
import json,sys
p=sys.argv[1];j=json.load(open(p));j['version']=sys.argv[2];open(p,'w').write(json.dumps(j)+'\n')
PY
 systemctl restart "$UNIT.service";health "$port" || die '更新后检查失败。'
 CHANGING=0;log "更新成功；备份：$ROLLBACK。请额外测试客户端。"
}
# Unconditional uninstall of this deployment only; other brook installs are untouched.
TITLE='Brook协议安装脚本（由 孤海独舟 制作）'
SITE='www.94042494.xyz/脚本精选/'
uninstall_all(){
 lock;platform
 local sig p exe pid
 log '将无条件卸载本脚本安装的 Brook：停止并禁用 brook-oneclick 服务、结束使用本脚本核心的进程，删除二进制、服务文件、配置和备份（含密码）。通过其他方式（如 nami）安装的 Brook 不受影响。不可撤销。'
 [ -e "/etc/systemd/system/$UNIT.service" ] || [ -e "$LIB/brook" ] || log '未发现本脚本部署；仍将清理已知路径残留。'
 confirm '确认无条件卸载' || return 0
 systemctl disable --now "$UNIT.service" >/dev/null 2>&1 || true
 sig=TERM
 for sigstep in 1 2;do
  for p in /proc/[0-9]*/exe;do
   exe=$(readlink "$p" 2>/dev/null) || continue
   case "$exe" in
    "$LIB/brook"|"$LIB/brook (deleted)")
     pid=${p%/exe};pid=${pid#/proc/};kill -"$sig" -- "$pid" 2>/dev/null || true;;
   esac
  done
  if [ "$sigstep" = 1 ];then sleep 2;fi
  sig=KILL
 done
 rm -f -- "/etc/systemd/system/$UNIT.service" "/etc/systemd/system/multi-user.target.wants/$UNIT.service"
 rm -rf --one-file-system -- "$ETC" "$LIB" "$BACKUP" "$MANAGER"
 if getent passwd "$RUNUSER" >/dev/null;then userdel "$RUNUSER" >/dev/null 2>&1 || log "警告：专用用户 $RUNUSER 未能删除。";fi
 if getent group "$RUNUSER" >/dev/null;then groupdel "$RUNUSER" >/dev/null 2>&1 || log "警告：专用组 $RUNUSER 未能删除。";fi
 systemctl daemon-reload >/dev/null 2>&1 || log '警告：systemd 重载失败，请运行 systemctl daemon-reload。'
 log '卸载完成：本脚本部署的 Brook 已全部删除；不存在的路径已跳过。'
}
status(){ lock;managed;systemctl --no-pager --full status "$UNIT.service" || true; }
menu(){
 local n
 while true;do
  printf '\n1. 安装 Brook\n2. 彻底卸载\n3. 启动/停止/重启\n4. 修改配置\n5. 更新 Brook\n6. 查看状态\n0. 退出\n'
  ask n '请选择: '
  case "$n" in 1) install_app;;2) uninstall_all;;3) service_switch;;4) change_config;;5) upgrade;;6) status;;0) return;;*) log '无效选择。';;esac
 done
}
main(){ [ "$(id -u)" = 0 ] || die '请使用 sudo 或 root 运行。';printf '\n\033[1;32m=== %s ===\033[0m\n\033[0;32m%s\033[0m\n' "$TITLE" "$SITE";case "${1:-menu}" in menu) menu;;install) install_app;;uninstall) uninstall_all;;update|upgrade) upgrade;;status) status;;help|--help|-h) echo 'sudo bash brook.sh [install|uninstall|update|status]';;*) die '未知操作。';;esac; }
if [[ ${BASH_SOURCE[0]} = "$0" ]];then main "$@";fi
