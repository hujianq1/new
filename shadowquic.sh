#!/usr/bin/env bash
# ShadowQUIC one-click manager v1.2; independent service, official musl binary.
# Upstream: https://github.com/spongebob888/shadowquic
set -Eeuo pipefail
umask 077
export LC_ALL=C PYTHONUTF8=1
ETC=/etc/shadowquic-oneclick
LIB=/usr/local/lib/shadowquic-oneclick
STATE=/var/lib/shadowquic-oneclick
BACKUP=/var/backups/shadowquic-oneclick
MANAGER=/usr/local/sbin/shadowquic-menu
UNIT=shadowquic-oneclick
RUNUSER=shadowquic-oc
WORK=''
CHANGING=0
ROLLBACK=''
rollback(){
 local rc=$?
 if [ "$rc" -ne 0 ] && [ "$CHANGING" -eq 1 ] && [ -n "$ROLLBACK" ];then
  echo '操作失败，尝试恢复原核心和配置……' >&2
  cp -p "$ROLLBACK/shadowquic" "$LIB/shadowquic" && cp -p "$ROLLBACK/server.yaml" "$ROLLBACK/client.yaml" "$ROLLBACK/meta.json" "$ETC/" && systemctl restart "$UNIT.service" || echo "回滚未完成，请检查 $ROLLBACK" >&2
 fi
 [ -z "$WORK" ] || rm -rf -- "$WORK"
}
trap rollback EXIT
trap 'printf "第%s行操作失败（退出码%s）。\n" "$LINENO" "$?" >&2' ERR
trap 'exit 130' INT
trap 'exit 143' TERM
log(){ printf '\n[ShadowQUIC] %s\n' "$*"; }
die(){ printf '\n错误：%s\n' "$*" >&2; exit 1; }
ask(){ local key=$1 prompt=$2 val;printf '%s' "$prompt" >/dev/tty;IFS= read -r val </dev/tty || die '输入已取消。';printf -v "$key" '%s' "$val"; }
confirm(){ local answer;ask answer "$1 [y/N]: ";[ "$answer" = y ]; }
work(){ [ -n "$WORK" ] || WORK=$(mktemp -d); }
lock(){ exec 9>/run/lock/shadowquic-oneclick.lock;flock -n 9 || die '另一个 ShadowQUIC 管理任务正在运行。'; }
platform(){
 [ -d /run/systemd/system ] || die '需要 systemd 主机。'
 for cmd in python3 curl sha256sum systemctl flock ss getent pgrep useradd groupadd userdel groupdel;do command -v "$cmd" >/dev/null || die "缺少系统工具：$cmd";done
 case "$(uname -m)" in x86_64|amd64) ARCH=x86_64;ELF=62;;aarch64|arm64) ARCH=aarch64;ELF=183;;*) die '仅支持 Linux x86_64 和 ARM64。';;esac
}
fetch(){ curl --proto '=https' --tlsv1.2 -fLsS --retry 2 --connect-timeout 15 --max-time 240 "$1" -o "$2"; }
managed(){ [ -d "$ETC" ] && [ ! -L "$ETC" ] && [ -f "$ETC/.managed" ] && [ ! -L "$ETC/.managed" ] || die '没有本脚本管理标记，不接管其他部署。'; }
release(){
 work
 fetch https://api.github.com/repos/spongebob888/shadowquic/releases/latest "$WORK/release.json" || die '无法读取上游发布；未判断是否为最新版。'
 python3 - "$WORK/release.json" "$ARCH" "$WORK/asset" <<'PY'
import json,re,sys
j=json.load(open(sys.argv[1]));arch=sys.argv[2];tag=j['tag_name']
assert re.fullmatch(r'v\d+\.\d+\.\d+',tag) and not j['draft'] and not j['prerelease'],'版本信息异常'
name='shadowquic-'+arch+'-linux-musl';a=[a for a in j['assets'] if a['name']==name]
assert len(a)==1,'上游没有对应架构的 musl 发布包'
a=a[0];url=a['browser_download_url'];digest=a.get('digest','')
assert url==f'https://github.com/spongebob888/shadowquic/releases/download/{tag}/{name}','发布包地址异常'
assert re.fullmatch(r'sha256:[a-f0-9]{64}',digest),'缺少官方SHA256，拒绝下载'
open(sys.argv[3],'w').write('\n'.join([tag,url,digest[7:]])+'\n')
PY
 mapfile -t ASSET <"$WORK/asset"
}
get_core(){
 fetch "${ASSET[1]}" "$WORK/shadowquic" || die '下载失败。'
 printf '%s  %s\n' "${ASSET[2]}" "$WORK/shadowquic" | sha256sum -c - || die '核心摘要不匹配。'
 python3 - "$WORK/shadowquic" "$ELF" <<'PY'
import struct,sys
b=open(sys.argv[1],'rb').read(20)
assert len(b)==20 and b[:4]==b'\x7fELF' and b[4]==2 and b[5]==1 and struct.unpack('<H',b[18:20])[0]==int(sys.argv[2]),'核心架构不是预期 ELF64'
PY
 chmod 755 "$WORK/shadowquic"
 [ "$("$WORK/shadowquic" --version)" = "shadowquic ${ASSET[0]#v}" ] || die '核心版本与发布版本不匹配。'
}
port_free(){ python3 - "$1" <<'PY'
import errno,socket,sys
p=int(sys.argv[1]);socks=[]
try:
 for af,addr in ((socket.AF_INET,'0.0.0.0'),(socket.AF_INET6,'::')):
  try:s=socket.socket(af,socket.SOCK_DGRAM)
  except OSError:
   if af==socket.AF_INET6:continue
   raise
  socks.append(s)
  if af==socket.AF_INET6:s.setsockopt(socket.IPPROTO_IPV6,socket.IPV6_V6ONLY,1)
  try:s.bind((addr,p))
  except OSError as e:
   if af==socket.AF_INET6 and e.errno in (errno.EAFNOSUPPORT,errno.EADDRNOTAVAIL):continue
   raise
except OSError as e:sys.exit('UDP端口不可用：'+str(e))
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
 p=input('请输入UDP端口（1025–65535）: ').strip()
 if re.fullmatch(r'[0-9]{1,5}',p) and 1025<=int(p)<=65535:break
 print('端口不正确。')
while True:
 sni=input('请输入伪装域名（例如 cloudflare.com，不是你服务器的域名）: ').strip().lower()
 if valid_domain(sni):break
 print('伪装域名格式不正确。')
while True:
 user=input('请输入用户名（1–64位英文字母、数字、._-）: ')
 if re.fullmatch(r'[A-Za-z0-9._-]{1,64}',user):break
 print('用户名格式不正确。')
while True:
 pw=input('请输入密码（8–128位，输入会显示）: ')
 if re.fullmatch(r'[A-Za-z0-9!@%+=_:.,?~\-]{8,128}',pw):break
 print('密码格式不正确。')
path=Path(sys.argv[1]);path.write_text(json.dumps({'host':host,'port':int(p),'sni':sni,'user':user,'password':pw}));path.chmod(0o600)
PY
 PORT=$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1]))["port"])' "$WORK/answers.json")
}
make_config(){
 # JSON is valid YAML; using JSON escaping avoids configuration injection.
 python3 - "$WORK/answers.json" "$WORK/server.yaml" "$WORK/client.yaml" <<'PY'
import ipaddress,json,sys
x=json.load(open(sys.argv[1]));host=x['host'];port=x['port']
try:addr=f'[{host}]:{port}' if ipaddress.ip_address(host).version==6 else f'{host}:{port}'
except ValueError:addr=f'{host}:{port}'
server={'inbounds':[{'tag':'shadow-in','type':'shadowquic','bind-addr':f'0.0.0.0:{port}','users':[{'username':x['user'],'password':x['password']}],'jls-upstream':{'addr':x['sni']+':443'},'alpn':['h3'],'congestion-control':'bbr','zero-rtt':True}],'outbounds':[{'tag':'direct','type':'direct','dns-strategy':'prefer-ipv4'}],'log-level':'info'}
client={'inbounds':[{'tag':'local-socks','type':'socks','bind-addr':'127.0.0.1:1089'}],'outbounds':[{'tag':'shadow-out','type':'shadowquic','addr':addr,'username':x['user'],'password':x['password'],'server-name':x['sni'],'alpn':['h3'],'congestion-control':'bbr','zero-rtt':True}],'log-level':'info'}
for p,j in ((sys.argv[2],server),(sys.argv[3],client)):
 with open(p,'w') as f:json.dump(j,f,indent=2,ensure_ascii=False);f.write('\n')
PY
}
write_units(){
 cat >"/etc/systemd/system/$UNIT.service" <<EOF
[Unit]
Description=ShadowQUIC one-click service
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=$RUNUSER
Group=$RUNUSER
ExecStart=$LIB/shadowquic -c $ETC/server.yaml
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
}
health(){
 local port=$1 i listings
 for i in {1..15};do
  if systemctl is-active --quiet "$UNIT.service" && listings=$(ss -H -lun);then
   if printf '%s\n' "$listings" | awk '{print $4}' | grep -Eq "(^|:)$port$";then return 0;fi
  fi
  if ((i<15));then sleep 1;fi
 done
 return 1
}
show_client(){ managed;[ -f "$ETC/client.yaml" ] || die '客户端配置不存在。';log '客户端配置（含明文密码，请勿公开）：';cat "$ETC/client.yaml"; }
install_app(){
 lock;platform;work
 local p
 for p in "$ETC" "$LIB" "$STATE" "$BACKUP" "$MANAGER" "/etc/systemd/system/$UNIT.service";do [ ! -e "$p" ] && [ ! -L "$p" ] || die "已有路径$p，不覆盖。";done
 getent passwd "$RUNUSER" >/dev/null && die '已有同名系统用户，不接管。'
 getent group "$RUNUSER" >/dev/null && die '已有同名系统组，不接管。'
 log '使用官方 musl 预编译核心，x86_64/ARM64 无需编译；使用UDP，不申请证书。'
 choose_config;port_free "$PORT" || die 'UDP端口已被占用，不停止其他程序。';make_config
 release;log "官方版本 ${ASSET[0]}，UDP/$PORT；请手动放行防火墙及云安全组。"
 confirm '确认安装' || return 0
 get_core;port_free "$PORT" || die '安装期间UDP端口被占用。'
 groupadd --system "$RUNUSER";useradd --system --gid "$RUNUSER" --home-dir "$STATE" --no-create-home --shell /usr/sbin/nologin "$RUNUSER"
 install -d -m 750 -o root -g "$RUNUSER" "$ETC";touch "$ETC/.managed";chmod 600 "$ETC/.managed"
 install -d -m 755 "$LIB";install -d -m 700 -o "$RUNUSER" -g "$RUNUSER" "$STATE"
 install -m 755 "$WORK/shadowquic" "$LIB/shadowquic"
 install -m 640 -o root -g "$RUNUSER" "$WORK/server.yaml" "$ETC/server.yaml"
 install -m 600 "$WORK/client.yaml" "$ETC/client.yaml"
 python3 - "$ETC/meta.json" "${ASSET[0]}" "$PORT" <<'PY'
import json,sys
open(sys.argv[1],'w').write(json.dumps({'version':sys.argv[2],'port':int(sys.argv[3])})+'\n')
PY
 chmod 600 "$ETC/meta.json"
 write_units;systemctl daemon-reload;systemctl enable --now "$UNIT.service"
 health "$PORT" || die '服务或UDP监听检查失败，文件保留，请查看日志。'
 install -m 750 "$(readlink -f -- "${BASH_SOURCE[0]}")" "$MANAGER"
 log '本机服务和UDP监听检查通过；还需在客户端测试真实连接。';show_client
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
 install -d -m 700 "$ROLLBACK";cp -p "$LIB/shadowquic" "$ETC/server.yaml" "$ETC/client.yaml" "$ETC/meta.json" "$ROLLBACK/"
}
change_config(){
 lock;managed;work
 local old;old=$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1]))["port"])' "$ETC/meta.json")
 health "$old" || die '现有服务未运行，请先排查。'
 log '将重新输入服务器地址、UDP端口、伪装域名、用户名和密码。'
 choose_config
 if [ "$PORT" != "$old" ];then port_free "$PORT" || die 'UDP端口被占用。';fi
 make_config;confirm '确认备份并修改配置' || return 0
 snapshot config;CHANGING=1
 install -m 640 -o root -g "$RUNUSER" "$WORK/server.yaml" "$ETC/server.yaml"
 install -m 600 "$WORK/client.yaml" "$ETC/client.yaml"
 python3 - "$ETC/meta.json" "$PORT" <<'PY'
import json,sys
p=sys.argv[1];j=json.load(open(p));j['port']=int(sys.argv[2]);open(p,'w').write(json.dumps(j)+'\n')
PY
 systemctl restart "$UNIT.service";health "$PORT" || die '修改后检查失败。'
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
assert all(re.fullmatch(r'v\d+\.\d+\.\d+',v) for v in sys.argv[1:]),'版本格式不支持'
assert tuple(map(int,sys.argv[2][1:].split('.')))>tuple(map(int,sys.argv[1][1:].split('.'))),'上游版本不高于已安装版本，不自动降级'
PY
 log "$old → ${ASSET[0]}，服务短暂重启。";confirm '确认更新' || return 0
 get_core;snapshot upgrade;CHANGING=1
 install -m 755 "$WORK/shadowquic" "$LIB/shadowquic.new";mv -f "$LIB/shadowquic.new" "$LIB/shadowquic"
 python3 - "$ETC/meta.json" "${ASSET[0]}" <<'PY'
import json,sys
p=sys.argv[1];j=json.load(open(p));j['version']=sys.argv[2];open(p,'w').write(json.dumps(j)+'\n')
PY
 systemctl restart "$UNIT.service";health "$port" || die '更新后检查失败。'
 CHANGING=0;log "更新成功；备份：$ROLLBACK。请额外测试客户端。"
}
uninstall_oneclick(){
 managed
 log '将删除本项目的核心、客户端和服务端配置、密码、备份、独立服务与专用账户，不可撤销。'
 confirm '确认彻底卸载' || return 0
 systemctl disable --now "$UNIT.service" || die '无法停止本项目服务，未删除配置。'
 if getent passwd "$RUNUSER" >/dev/null;then
  if pgrep -u "$RUNUSER" >/dev/null;then die '专用账户仍有进程，不强杀、不删除数据。';else [ "$?" -eq 1 ] || die '无法检查进程。';fi
  userdel "$RUNUSER" || die '无法删除专用用户，数据保留。'
 fi
 if getent group "$RUNUSER" >/dev/null;then groupdel "$RUNUSER" || die '无法删除专用组，数据保留。';fi
 rm -f -- "/etc/systemd/system/$UNIT.service" "$MANAGER"
 systemctl daemon-reload
 rm -rf --one-file-system -- "$ETC" "$LIB" "$STATE" "$BACKUP"
 log '本项目已彻底卸载；其他服务和系统级BBR设置不改动。'
}
# Official upstream template install is separate from the one-click deployment.
# Recognize only the known unmodified upstream template unit revision.
official_preflight(){
 local fragment drops units files
 [ -f /etc/systemd/system/shadowquic@.service ] && [ ! -L /etc/systemd/system/shadowquic@.service ] || die '未找到官方模板服务文件，或该文件是符号链接；无法确认官方安装，未卸载。'
 python3 - /etc/systemd/system/shadowquic@.service /etc/shadowquic /usr/local/bin/shadowquic <<'PYOFF'
import hashlib,os,stat,sys
unit,config,binary=sys.argv[1:]
def fail(msg):sys.exit('错误：'+msg+'；未卸载，请先核实。')
try:
 st=os.lstat(unit)
 if st.st_uid!=0 or st.st_mode & 0o022:fail('官方服务文件所有者或权限异常：'+unit)
 digest=hashlib.sha256(open(unit,'rb').read()).hexdigest()
 if digest not in {'1639233c14e6d20bd6bc14a9b12e288e380f521d95d53d6cef3cf1e0f9369328'}:fail('服务模板与已知官方版本不同：'+unit)
 if os.path.lexists(config):
  st=os.lstat(config)
  if not stat.S_ISDIR(st.st_mode) or stat.S_ISLNK(st.st_mode) or os.path.ismount(config) or st.st_uid!=0:fail('配置目录异常：'+config)
  names=os.listdir(config)
  for name in names:
   path=os.path.join(config,name)
   if name!='server.yaml':fail('发现其他配置或无法确认归属的文件：'+path)
   st=os.lstat(path)
   if not stat.S_ISREG(st.st_mode) or st.st_nlink!=1 or st.st_uid!=0:fail('官方配置文件类型或所有者异常：'+path)
 if os.path.lexists(binary):
  st=os.lstat(binary)
  if not stat.S_ISREG(st.st_mode) or st.st_nlink!=1 or st.st_uid!=0 or st.st_mode & 0o022:fail('核心文件类型、所有者或权限异常：'+binary)
except OSError as e:fail('无法检查文件：'+str(e))
PYOFF
 fragment=$(systemctl show shadowquic@server.service -p FragmentPath --value) || die '无法查询官方服务文件位置，未卸载。'
 [ "$fragment" = /etc/systemd/system/shadowquic@.service ] || die "官方实例使用的服务文件位置异常：$fragment；未卸载。"
 drops=$(systemctl show shadowquic@server.service -p DropInPaths --value) || die '无法检查服务覆盖配置，未卸载。'
 [ -z "$drops" ] || die "官方实例使用了额外服务覆盖配置：$drops；未卸载。"
 units=$(systemctl list-units --all --plain --no-legend 'shadowquic@*.service') || die '无法检查其他 ShadowQUIC 运行实例，未卸载。'
 if printf '%s\n' "$units" | awk '{print $1}' | grep -E '^shadowquic@.+\.service$' | grep -v -x 'shadowquic@server.service' >/dev/null;then
  die '发现其他 shadowquic@ 实例；官方核心和模板可能被共享，未卸载。'
 fi
 files=$(systemctl list-unit-files --no-legend 'shadowquic@*.service') || die '无法检查其他已安装实例，未卸载。'
 if printf '%s\n' "$files" | awk '{print $1}' | grep -E '^shadowquic@.+\.service$' | grep -v -x 'shadowquic@server.service' >/dev/null;then
  die '发现其他已安装或启用的 shadowquic@ 实例；共享模板不能删除，未卸载。'
 fi
 # Do not remove a binary referenced by any other installed systemd unit.
 python3 - /etc/systemd/system /usr/lib/systemd/system /lib/systemd/system /etc/systemd/system/shadowquic@.service /usr/local/bin/shadowquic <<'PYREF'
import os,sys
roots=sys.argv[1:4];own=os.path.realpath(sys.argv[4]);needle=sys.argv[5].encode()
def fail(msg):sys.exit('错误：'+msg+'；未卸载，请先核实。')
def err(e):fail('无法检查其他 systemd 单元：'+str(e))
try:
 for root in roots:
  if not os.path.isdir(root):continue
  for parent,dirs,files in os.walk(root,followlinks=False,onerror=err):
   for name in files:
    p=os.path.join(parent,name)
    if not (name.endswith(('.service','.conf')) or '.service.' in name):continue
    if os.path.realpath(p)==own:continue
    if os.path.islink(p) and not os.path.isfile(p):continue
    if needle in open(p,'rb').read():fail('其他服务文件也引用官方核心：'+p)
except OSError as e:fail('无法检查其他服务文件：'+str(e))
PYREF
}
uninstall_official(){
 local active
 official_preflight
 log '检测到与已知官方模板一致的 shadowquic@server。将停止此服务，删除官方模板、/usr/local/bin/shadowquic 和 /etc/shadowquic/server.yaml（含密码）。本脚本一键版不动。'
 log '官方运行状态目录及其他不明文件不会自动删除；卸载不可撤销。'
 confirm '确认卸载官方版本' || return 0
 # Recheck after confirmation and before any destructive changes.
 official_preflight
 systemctl disable --now shadowquic@server.service || die '无法停用官方服务；尚未删除官方配置。'
 active=$(systemctl show shadowquic@server.service -p ActiveState --value) || die '无法确认官方服务是否停止，未删除配置。'
 [ "$active" = inactive ] || [ "$active" = failed ] || die "官方服务未停止（状态：$active），未删除配置。"
 # Kernel threads and zombie processes have no /proc/PID/exe. Skip only after
 # verifying their state/flags, or if the PID disappeared during the scan.
 python3 - /proc /usr/local/bin/shadowquic <<'PYPROC' || die '进程检查未通过：官方服务可能已停用，但配置和核心未删除。'
import os,sys
proc,binary=sys.argv[1:]
def fail(msg):sys.exit('原因：'+msg+'。')
try:
 pids=[n for n in os.listdir(proc) if n.isdecimal()]
except OSError as e:fail('无法读取进程列表：'+str(e))
for pid in pids:
 base=os.path.join(proc,pid);link=os.path.join(base,'exe')
 try:
  exe=os.readlink(link)
 except OSError as e:
  try:
   with open(os.path.join(base,'stat')) as f:statline=f.read()
  except FileNotFoundError:
   if not os.path.exists(base):continue
   fail('无法读取进程状态（PID '+pid+'），无法排除其他程序使用官方核心')
  except OSError as se:fail('无法读取进程状态（PID '+pid+'）：'+str(se))
  try:
   right=statline[statline.rindex(')')+1:].split()
   state=right[0];flags=int(right[6])
  except (ValueError,IndexError):fail('进程状态格式异常（PID '+pid+'）')
  if state in ('Z','X','x') or flags & 0x00200000:continue
  fail('无法检查仍存在的进程可执行文件（PID '+pid+'）：'+str(e))
 if exe in (binary,binary+' (deleted)'):
  fail('仍有进程使用官方核心（PID '+pid+'）')
PYPROC
 official_preflight
 rm -f -- /etc/systemd/system/shadowquic@.service /usr/local/bin/shadowquic /etc/shadowquic/server.yaml
 if [ -d /etc/shadowquic ] && [ ! -L /etc/shadowquic ];then rmdir -- /etc/shadowquic || die '官方配置目录不为空或无法删除，已停止，请检查。';fi
 systemctl daemon-reload || die '文件已删除，但 systemd 重载失败，请检查。'
 log '官方 shadowquic@server 已卸载；一键版和其他服务未改动。官方状态或运行目录如仍存在已保留，请核实用途后处理。'
}
uninstall(){
 lock;platform
 local choice
 printf '\n1. 卸载本一键脚本安装的版本\n2. 卸载官方脚本安装的版本（shadowquic@server）\n0. 返回\n'
 ask choice '请选择卸载哪个版本: '
 case "$choice" in
  1) uninstall_oneclick;;
  2) uninstall_official;;
  0) return;;
  *) log '无效选择，未卸载。';;
 esac
}

status(){ lock;managed;systemctl --no-pager --full status "$UNIT.service" || true; }
quic_bbr(){ log 'ShadowQUIC 配置默认使用自身的 QUIC BBR，不需要运行 Linux TCP BBR 脚本；不会自动更改全系统网络设置。'; }
menu(){
 local n
 while true;do
  printf '\n1. 安装 ShadowQUIC\n2. 彻底卸载\n3. 启动/停止/重启\n4. 修改配置\n5. 显示客户端配置\n6. QUIC BBR 状态说明\n7. 更新服务端\n8. 查看状态\n0. 退出\n'
  ask n '请选择: '
  case "$n" in 1) install_app;;2) uninstall;;3) service_switch;;4) change_config;;5) show_config;;6) quic_bbr;;7) upgrade;;8) status;;0) return;;*) log '无效选择。';;esac
 done
}
main(){ [ "$(id -u)" = 0 ] || die '请使用 sudo 或 root 运行。';case "${1:-menu}" in menu) menu;;install) install_app;;uninstall) uninstall;;config) show_config;;update|upgrade) upgrade;;status) status;;help|--help|-h) echo 'sudo bash shadowquic.sh [install|uninstall|config|update|status]';;*) die '未知操作。';;esac; }
if [[ ${BASH_SOURCE[0]} = "$0" ]];then main "$@";fi
