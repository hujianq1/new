#!/usr/bin/env bash
# Mieru installation manager M2.1: safely clear verified stopped Debian residue automatically.
# Derived in structure from the user-provided menu example.
# Downloads official enfein/mieru releases. GPL-3.0-or-later; see LICENSE.
set -Eeuo pipefail
umask 077
export LC_ALL=C PYTHONUTF8=1
BASE=/etc/mieru-oneclick
CLIENT=$BASE/client_config.json
MANAGER=/usr/local/sbin/mieru-menu
BACKUPS=/var/backups/mieru-oneclick
WORK=''
cleanup(){ [ -z "$WORK" ] || rm -rf -- "$WORK"; }
trap cleanup EXIT
trap 'printf "操作失败（第%s行，退出码%s）。请检查提示，不要重复覆盖已有服务。\n" "$LINENO" "$?" >&2' ERR
log(){ printf '\n[Mieru] %s\n' "$*"; }
die(){ printf '\n错误：%s\n' "$*" >&2; exit 1; }
ask(){ local key=$1 prompt=$2 value; printf '%s' "$prompt" >/dev/tty; IFS= read -r value </dev/tty || die '输入已取消。'; printf -v "$key" '%s' "$value"; }
confirm(){ local answer; ask answer "$1 [y/N]: "; [ "$answer" = y ]; }
need_root(){ [ "$(id -u)" = 0 ] || die '请使用 sudo 或 root 运行。'; }
lock(){ exec 9>/run/lock/mieru-oneclick.lock; flock -n 9 || die '另一个管理任务正在运行。'; }
work(){ [ -n "$WORK" ] || WORK=$(mktemp -d); }
platform(){
    [ -d /run/systemd/system ] || die '需要 systemd 主机。'
    for c in python3 curl sha256sum systemctl flock ss getent pgrep userdel groupdel;do command -v "$c" >/dev/null || die "缺少系统工具：$c";done
    [ -r /etc/os-release ] || die '无法识别系统。'
    . /etc/os-release
    case "${ID:-}" in ubuntu|debian) for c in dpkg dpkg-deb dpkg-query;do command -v "$c" >/dev/null || die "需要$c";done; PKG=deb;;
      centos|rhel|rocky|almalinux|fedora|ol) command -v rpm >/dev/null || die '需要 rpm'; PKG=rpm;;
      *) die '仅适配 Ubuntu/Debian 和常见 RHEL 系发行版。';;esac
    case "$(uname -m)" in x86_64|amd64) ARCH=amd64;RPMARCH=x86_64;;aarch64|arm64) ARCH=arm64;RPMARCH=aarch64;;*) die '仅支持 x86_64 和 ARM64。';;esac
}
installed_version(){
    if [ "$PKG" = deb ];then dpkg-query -W -f='${db:Status-Status} ${Version}' mita 2>/dev/null | awk '$1=="installed"{print $2}'
    elif rpm -q mita >/dev/null 2>&1;then rpm -q --qf '%{VERSION}\n' mita;fi
}
managed(){ [ -d "$BASE" ] && [ ! -L "$BASE" ] && [ -f "$BASE/.managed" ] && [ ! -L "$BASE/.managed" ] || die '未找到本脚本管理标记，不接管其他 mita 部署。'; }
fetch(){ curl --proto '=https' --tlsv1.2 --fail --location --silent --show-error --retry 2 --connect-timeout 15 --max-time 180 "$1" -o "$2"; }
release(){
    local wanted=$1 url
    work
    if [ "$wanted" = latest ];then url=https://api.github.com/repos/enfein/mieru/releases/latest
    else [[ $wanted =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || die '版本格式异常。';url="https://api.github.com/repos/enfein/mieru/releases/tags/v$wanted";fi
    fetch "$url" "$WORK/release.json" || die '获取上游版本失败；不能判断是否已有更新。'
    python3 - "$WORK/release.json" "$PKG" "$ARCH" "$RPMARCH" "$wanted" "$WORK/asset.txt" <<'PY'
import json,re,sys
j=json.load(open(sys.argv[1]));kind,arch,rpmarch,wanted,out=sys.argv[2:]
tag=j['tag_name'];assert re.fullmatch(r'v\d+\.\d+\.\d+',tag) and not j['prerelease'] and not j['draft'],'上游发布版本异常'
v=tag[1:];assert wanted=='latest' or wanted==v,'上游版本与请求不一致'
name=f'mita_{v}_{arch}.deb' if kind=='deb' else f'mita-{v}-1.{rpmarch}.rpm'
a=[x for x in j['assets'] if x['name']==name];assert len(a)==1,'未找到对应官方安装包'
a=a[0];url=a['browser_download_url'];digest=a.get('digest','')
assert url==f'https://github.com/enfein/mieru/releases/download/{tag}/{name}','安装包地址异常'
assert re.fullmatch(r'sha256:[0-9a-f]{64}',digest),'官方发布未提供SHA256，停止下载'
open(out,'w').write('\n'.join((v,url,digest[7:],name))+'\n')
PY
    mapfile -t ASSET <"$WORK/asset.txt"
}
package_download(){
    local dest=$1
    fetch "${ASSET[1]}" "$dest" || die '下载安装包失败。'
    printf '%s  %s\n' "${ASSET[2]}" "$dest" | sha256sum -c - || die '安装包校验失败。'
    if [ "$PKG" = deb ];then
        [ "$(dpkg-deb -f "$dest" Package)" = mita ] && [ "$(dpkg-deb -f "$dest" Version)" = "${ASSET[0]}" ] && [ "$(dpkg-deb -f "$dest" Architecture)" = "$ARCH" ] || die '安装包元数据不一致。'
    else
        [ "$(rpm -qp --qf '%{NAME} %{VERSION} %{ARCH}' "$dest")" = "mita ${ASSET[0]} $RPMARCH" ] || die '安装包元数据不一致。'
    fi
}
package_install(){ if [ "$PKG" = deb ];then dpkg -i "$1";else rpm -U "$1";fi; }
package_remove(){ if [ "$PKG" = deb ];then dpkg --purge mita;else rpm -e mita;fi; }
port_free(){ python3 - "$1" <<'PY'
import socket,sys
port=int(sys.argv[1]);ss=[]
try:
 for fam,addr in ((socket.AF_INET,'0.0.0.0'),(socket.AF_INET6,'::')):
  try:s=socket.socket(fam,socket.SOCK_STREAM)
  except OSError:
   if fam==socket.AF_INET6:continue
   raise
  ss.append(s)
  if fam==socket.AF_INET6:s.setsockopt(socket.IPPROTO_IPV6,socket.IPV6_V6ONLY,1)
  try:s.bind((addr,port))
  except OSError as e:
   if fam==socket.AF_INET6 and e.errno in (97,99):continue
   raise
except OSError as e:sys.exit('端口不可用：'+str(e))
finally:
 for s in ss:s.close()
PY
}
choose_config(){
    work
    # Read secrets from /dev/tty, not command line, environment, or shell history.
    python3 - "$WORK/answers.json" <<'PY'
import ipaddress,json,re,sys
from pathlib import Path
sys.stdin=open('/dev/tty',encoding='utf-8')
while True:
 host=input('请输入服务器公网IP或域名: ').strip()
 try:
  ipaddress.ip_address(host);kind='ipAddress';break
 except ValueError:
  if len(host)<=253 and re.fullmatch(r'(?=.{1,253}$)(?:[a-zA-Z0-9](?:[a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?\.)+[a-zA-Z]{2,63}',host):kind='domainName';break
  print('IP或域名格式不正确，请重新输入。')
while True:
 p=input('请输入TCP端口（1025–65535）: ').strip()
 if re.fullmatch(r'[0-9]{1,5}',p) and 1025<=int(p)<=65535:break
 print('端口不正确，请重新输入。')
while True:
 user=input('请输入用户名（1–64位英文字母、数字、._-）: ')
 if re.fullmatch(r'[A-Za-z0-9._-]{1,64}',user):break
 print('用户名格式不正确，请重新输入。')
while True:
 pw=input('请输入密码（8–128位，输入会显示）: ')
 if re.fullmatch(r'[A-Za-z0-9!@%+=_:.,?~\-]{8,128}',pw):break
 print('密码长度或字符不符合要求，请重新输入。')
a={'host':host,'kind':kind,'port':int(p),'user':user,'password':pw}
f=Path(sys.argv[1]);f.write_text(json.dumps(a));f.chmod(0o600)
PY
    PORT=$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1]))["port"])' "$WORK/answers.json")
}
make_config(){
    python3 - "$WORK/answers.json" "$WORK/server.json" "$WORK/client.json" <<'PY'
import json,os,sys
x=json.load(open(sys.argv[1]));binding={'port':x['port'],'protocol':'TCP'}
server={'portBindings':[binding],'users':[{'name':x['user'],'password':x['password']}],'loggingLevel':'INFO','mtu':1400}
client={'profiles':[{'profileName':'default','user':{'name':x['user'],'password':x['password']},'servers':[{x['kind']:x['host'],'portBindings':[binding]}],'mtu':1400}],'activeProfile':'default','rpcPort':8964,'socks5Port':3080,'loggingLevel':'INFO','socks5ListenLAN':False}
for path,obj in ((sys.argv[2],server),(sys.argv[3],client)):
 with open(path,'w') as f:json.dump(obj,f,indent=2);f.write('\n')
 os.chmod(path,0o600)
PY
}
server_running(){ systemctl is-active --quiet mita.service && mita status | grep -Fq 'mita server status is "RUNNING"'; }
show_client(){ managed; [ -f "$CLIENT" ] || die '客户端配置不存在。'; log '客户端配置含密码，请勿公开或截图：'; cat "$CLIENT"; }
# Automatically clean only a verified, stopped Debian-package residue.
# Do not stop services or remove a live/unknown installation.
cleanup_removed_deb_residue(){
    local status load active uid rc p
    [ "$PKG" = deb ] || die '发现旧 mita 数据，无法确认是 Debian 软件包残留；请先排查。'
    status=$(dpkg-query -W -f='${db:Status-Status}' mita 2>/dev/null) || die '无法确认 mita 软件包状态，未清理。'
    [ "$status" = config-files ] || die "发现旧 mita 数据，但软件包状态为 $status；未自动清理。"
    load=$(systemctl show mita.service -p LoadState --value) || die '无法确认 mita 服务，未清理。'
    active=$(systemctl show mita.service -p ActiveState --value) || die '无法确认 mita 服务状态，未清理。'
    [ "$active" = inactive ] || die "mita.service 状态为 $active（加载状态：$load），可能正在运行或状态异常；为避免影响服务，已停止且未清理。请先查看 systemctl status mita.service，不要强制删除。"
    [ "$load" = not-found ] || die "发现 mita.service 仍存在（加载状态：$load，运行状态：$active），不能确认归属；为保护其他部署，已停止且未清理。请先查看 systemctl status mita.service。"
    for p in /usr/bin/mita /usr/local/bin/mita /etc/systemd/system/mita.service /usr/lib/systemd/system/mita.service /lib/systemd/system/mita.service;do
        [ ! -e "$p" ] && [ ! -L "$p" ] || die "发现已有程序或服务文件：$p；不能确认归属，为避免影响其他部署，已停止且未清理。请先核实该路径所属服务。"
    done
    if command -v mita >/dev/null 2>&1;then die "发现已有 mita 命令：$(command -v mita)；不能确认归属，已停止且未清理。";fi
    if pgrep -x mita >/dev/null;then die '发现运行中的 mita 进程；为避免中断服务，已停止且未清理。请先检查 pgrep -a -x mita。';else rc=$?;[ "$rc" = 1 ] || die '无法检查 mita 进程。';fi
    getent passwd >"$WORK/passwd-list" || die '无法读取用户列表，未清理。'
    getent group >"$WORK/group-list" || die '无法读取用户组列表，未清理。'
    uid=$(python3 - "$WORK/passwd-list" "$WORK/group-list" <<'PYCHECK'
import sys

def fail(message):
    sys.exit('原因：'+message+'；为避免影响其他账户，已停止且未清理。请先核实用户和组的用途。')
try:
    users=[line.rstrip('\n').split(':') for line in open(sys.argv[1])]
    groups=[line.rstrip('\n').split(':') for line in open(sys.argv[2])]
    if not all(len(u)>=7 for u in users) or not all(len(g)>=4 for g in groups):fail('用户或组列表格式异常')
    u=[x for x in users if x[0]=='mita'];g=[x for x in groups if x[0]=='mita']
    if len(u)>1 or len(g)>1:fail('存在重复的 mita 用户或组')
    if u:
        uid=int(u[0][2])
        if uid<=0:fail(f'mita 用户 UID {uid} 不安全')
        shared=[x[0] for x in users if x[0]!='mita' and int(x[2])==uid]
        if shared:fail(f'mita 用户 UID {uid} 被其他账户共享：'+', '.join(shared))
        if not g or int(u[0][3])!=int(g[0][2]):fail('mita 用户的主组不是独立的 mita 组')
    else:uid=-1
    if g:
        gid=int(g[0][2])
        if gid<=0:fail(f'mita 组 GID {gid} 不安全')
        shared=[x[0] for x in groups if x[0]!='mita' and int(x[2])==gid]
        if shared:fail(f'mita 组 GID {gid} 被其他组共享：'+', '.join(shared))
        primary=[x[0] for x in users if x[0]!='mita' and int(x[3])==gid]
        if primary:fail('mita 组是其他账户的主组：'+', '.join(primary))
        members=[name for name in g[0][3].split(',') if name not in ('','mita')]
        if members:fail('其他账户仍属于 mita 组：'+', '.join(members))
    print(uid)
except (OSError,ValueError,IndexError) as e:
    fail('无法解析用户或组信息：'+str(e))
PYCHECK
) || die '账户或用户组检查未通过；具体原因见上方提示。'
    if [ "$uid" != -1 ];then
        if pgrep -u "$uid" >/dev/null;then die "mita 用户（UID $uid）仍有进程；为避免影响其他服务，已停止且未清理。请先检查 ps -u $uid。";else rc=$?;[ "$rc" = 1 ] || die '无法检查专用用户进程。';fi
    fi
    # Check for symlinked roots, unrelated owners, mounted subtrees, and active UDS paths.
    python3 - "$uid" /etc/mita /var/lib/mita /var/run/mita <<'PYCHECK'
import os,stat,sys

def fail(message):
    sys.exit('原因：'+message+'；无法安全确认残留，已停止且未清理。请先核实路径用途，不要强制删除。')
def walk_error(error):
    fail('无法检查目录：'+str(error))
try:
    uid=int(sys.argv[1]);paths=sys.argv[2:]
    for root in paths:
        if not os.path.lexists(root):continue
        st=os.lstat(root)
        if not stat.S_ISDIR(st.st_mode) or stat.S_ISLNK(st.st_mode):fail('残留路径不是普通目录或是符号链接：'+root)
        if st.st_uid not in ({0,uid} if uid!=-1 else {0}):fail(f'目录所有者不符合预期（UID {st.st_uid}）：{root}')
        if os.path.ismount(root):fail('残留目录是挂载点：'+root)
        for parent,dirs,files in os.walk(root,followlinks=False,onerror=walk_error):
            for name in dirs+files:
                path=os.path.join(parent,name);entry=os.lstat(path)
                if entry.st_uid not in ({0,uid} if uid!=-1 else {0}):fail(f'文件或目录所有者不符合预期（UID {entry.st_uid}）：{path}')
                if stat.S_ISDIR(entry.st_mode) and os.path.ismount(path):fail('残留目录内有挂载点：'+path)
                allowed={os.path.join(paths[0],'server.conf.pb'):'file',os.path.join(paths[1],'metrics.pb'):'file',os.path.join(paths[2],'mita.sock'):'socket'}
                kind=allowed.get(path)
                if kind is None:fail('发现无法确认归属的文件或目录：'+path)
                if (kind=='file' and not stat.S_ISREG(entry.st_mode)) or (kind=='socket' and not stat.S_ISSOCK(entry.st_mode)):fail('已知残留的文件类型异常：'+path)
                if kind=='file' and entry.st_nlink!=1:fail('文件有多个硬链接，无法确认是否被其他服务使用：'+path)
    with open('/proc/net/unix') as f:
        for row in f:
            parts=row.split(maxsplit=7)
            if len(parts)<8:continue
            name=parts[7].strip()
            if name.startswith('/run/mita/') or name.startswith('/var/run/mita/'):fail('残留目录内有正在使用的 Unix socket：'+name)
except (OSError,ValueError) as e:
    fail('无法检查残留路径或 socket：'+str(e))
PYCHECK
    log '发现已卸载且未运行的旧 mita 残留：将直接删除旧配置、状态和专用账户，不保留旧数据。'
    dpkg --purge mita || die '清理旧软件包记录失败，未继续安装。'
    if getent passwd mita >/dev/null;then userdel mita || die '删除旧 mita 用户失败，未继续安装。';fi
    if getent group mita >/dev/null;then groupdel mita || die '删除旧 mita 组失败，未继续安装。';fi
    rm -rf --one-file-system -- /etc/mita /var/lib/mita /var/run/mita
    log '旧残留已清理，继续安装。'
}

install_app(){
    lock;platform;work
    [ -z "$(installed_version)" ] || die '检测到 mita 软件包仍处于已安装状态；可能属于现有部署，已停止，不覆盖、不自动清理。请先确认该服务用途。'
    for p in "$BASE" "$MANAGER" "$BACKUPS" /usr/bin/mita /etc/systemd/system/mita.service /usr/lib/systemd/system/mita.service /lib/systemd/system/mita.service;do [ ! -e "$p" ] && [ ! -L "$p" ] || die "发现已有路径：$p；不能确认是否属于其他部署，为避免误删，已停止且不接管。请先核实该路径用途。";done
    local residue=0
    for p in /etc/mita /var/lib/mita /var/run/mita;do [ ! -e "$p" ] && [ ! -L "$p" ] || residue=1;done
    if getent passwd mita >/dev/null || getent group mita >/dev/null;then residue=1;fi
    if [ "$residue" = 1 ];then cleanup_removed_deb_residue;fi
    for p in /etc/mita /var/lib/mita /var/run/mita;do [ ! -e "$p" ] && [ ! -L "$p" ] || die "仍有路径$p，停止安装。";done
    getent passwd mita >/dev/null && die '仍有 mita 系统用户，不接管。'
    getent group mita >/dev/null && die '仍有 mita 系统组，不接管。'
    log '使用官方预编译服务端；不会编译，不需要域名或证书。'
    choose_config;port_free "$PORT" || die '端口被占用，未停止其他程序。';make_config
    release latest;log "官方版本 ${ASSET[0]}；TCP/$PORT。请自行放行云安全组和防火墙。"
    confirm '确认安装' || return 0
    package_download "$WORK/package"
    port_free "$PORT" || die '安装前端口已被占用。'
    install -d -m 700 "$BASE";touch "$BASE/.managed";chmod 600 "$BASE/.managed"
    cp "$WORK/client.json" "$CLIENT";chmod 600 "$CLIENT"
    cp "$WORK/package" "$BASE/installed-package";chmod 600 "$BASE/installed-package"
    printf '%s\n' "${ASSET[0]}" >"$BASE/version"
    if ! package_install "$WORK/package";then die '官方软件包安装失败；保留本项目标记，先检查状态，不要覆盖重装。';fi
    systemctl is-active --quiet mita.service || die 'mita 系统服务未运行。'
    mita apply config "$WORK/server.json"
    mita start
    server_running || die '代理未达到 RUNNING，请检查 systemctl status mita；配置保留。'
    install -m 750 "$(readlink -f -- "${BASH_SOURCE[0]}")" "$MANAGER"
    log '安装及服务状态检查成功；还需在客户端验证真实连接。'
    show_client
}
show_config(){ lock;show_client; }
status(){ lock;managed;systemctl --no-pager --full status mita.service || true;mita status || true; }
service_switch(){
    lock;managed
    local pick;printf '\n1. 启动\n2. 停止\n3. 重启\n0. 返回\n';ask pick '请选择: '
    case "$pick" in
      1) systemctl start mita.service;mita start;server_running || die '启动检查失败。';log '已启动。';;
      2) mita stop;log '已停止代理。';;
      3) mita stop;mita start;server_running || die '重启检查失败。';log '已重启。';;
      0) :;;*) log '无效选择。';;
    esac
}
change_config(){
    lock;managed;work
    [ -f /etc/mita/server.conf.pb ] && [ -f "$CLIENT" ] || die '已有配置缺失，不自动修改。'
    server_running || die '请先启动并检查已有代理。'
    log '将重新输入公网地址、TCP端口、用户名和密码；修改前会备份。'
    choose_config
    local oldport snapshot
    oldport=$(python3 - "$CLIENT" <<'PY'
import json,sys
j=json.load(open(sys.argv[1]));print(j['profiles'][0]['servers'][0]['portBindings'][0]['port'])
PY
)
    if [ "$PORT" != "$oldport" ];then port_free "$PORT" || die '新端口已被占用。';fi
    make_config
    confirm '确认备份并修改配置' || return 0
    snapshot="$BACKUPS/config-$(date -u +%Y%m%dT%H%M%SZ)-$$"
    install -d -m 700 "$snapshot";cp -p /etc/mita/server.conf.pb "$CLIENT" "$snapshot/"
    if ! { mita stop && mita replace config "$WORK/server.json" && mita start && server_running; };then
        log "修改失败，正在尝试恢复原配置：$snapshot"
        systemctl stop mita.service || die '无法停止 mita，需人工检查备份。'
        cp -p "$snapshot/server.conf.pb" /etc/mita/server.conf.pb
        systemctl start mita.service && mita start && server_running || die '自动恢复未完成，请检查备份及服务。'
        die '修改失败，已尝试恢复原配置。'
    fi
    cp "$WORK/client.json" "$CLIENT";chmod 600 "$CLIENT"
    log "修改完成；旧配置备份：$snapshot。";show_client
}
upgrade(){
    lock;platform;managed;work
    local old snapshot
    old=$(installed_version);[ -n "$old" ] || die '未找到已安装的 mita 软件包。'
    [ -f "$CLIENT" ] && [ -f /etc/mita/server.conf.pb ] || die '现有配置不完整，不执行更新。'
    server_running || die '现有代理未运行，请先排查。'
    release latest
    if [ "$old" = "${ASSET[0]}" ];then log "已是上游当前版本 $old。";return;fi
    if [ "$PKG" = deb ] && ! dpkg --compare-versions "${ASSET[0]}" gt "$old";then die '上游版本不高于已安装版本，不降级。';fi
    if [ "$PKG" = rpm ];then python3 - "$old" "${ASSET[0]}" <<'PY'
import re,sys
assert all(re.fullmatch(r'\d+\.\d+\.\d+',s) for s in sys.argv[1:]) and tuple(map(int,sys.argv[2].split('.')))>tuple(map(int,sys.argv[1].split('.'))),'上游版本不高于已安装版本，不降级'
PY
    fi
    log "更新 $old → ${ASSET[0]}；会短暂中断连接。"
    confirm '确认更新' || return 0
    local target=${ASSET[0]}
    package_download "$WORK/new-package"
    # Rollback requires a separately validated copy of the exact currently installed release.
    release "$old";package_download "$WORK/old-package"
    snapshot="$BACKUPS/upgrade-$(date -u +%Y%m%dT%H%M%SZ)-$$"
    install -d -m 700 "$snapshot";cp -p /etc/mita/server.conf.pb "$CLIENT" "$snapshot/";cp "$WORK/old-package" "$snapshot/old-package"
    if ! { package_install "$WORK/new-package" && systemctl is-active --quiet mita.service && { server_running || { mita start && server_running; }; }; };then
        log "更新失败，尝试回滚；备份：$snapshot"
        if [ "$PKG" = deb ];then dpkg -i "$WORK/old-package" || die '核心回滚失败，请检查备份。'
        else rpm -U --oldpackage "$WORK/old-package" || die '核心回滚失败，请检查备份。';fi
        systemctl stop mita.service
        cp -p "$snapshot/server.conf.pb" /etc/mita/server.conf.pb
        cp -p "$snapshot/client_config.json" "$CLIENT"
        systemctl start mita.service && mita start && server_running || die '回滚服务失败，请检查备份。'
        die '更新失败，已尝试回滚。'
    fi
    cp "$WORK/new-package" "$BASE/installed-package";chmod 600 "$BASE/installed-package";printf '%s\n' "$target" >"$BASE/version"
    log "更新完成 $target；原账号、端口、客户端配置保留。备份：$snapshot；请额外验证客户端。"
}
uninstall(){
    lock;platform;managed
    log '将永久删除本脚本安装的 mita 软件包、配置、客户端密码、数据、备份、服务及管理入口。'
    log '不会删除其他服务；全系统 BBR 设置不会自动撤销。'
    confirm '确认彻底卸载' || return 0
    if [ -n "$(installed_version)" ];then package_remove || die '卸载软件包失败，配置保留。';fi
    systemctl stop mita.service >/dev/null 2>&1 || true
    systemctl disable mita.service >/dev/null 2>&1 || true
    if getent passwd mita >/dev/null;then
        if pgrep -u mita >/dev/null;then die 'mita 用户仍有进程，不强杀、不删除数据。';else [ "$?" = 1 ] || die '无法检查 mita 用户进程，未删除数据。';fi
        userdel mita || die '删除 mita 用户失败，数据保留。'
    fi
    if getent group mita >/dev/null;then groupdel mita || die '删除 mita 用户组失败，数据保留。';fi
    rm -f -- "$MANAGER"
    rm -rf --one-file-system -- "$BASE" /etc/mita /var/lib/mita /var/run/mita "$BACKUPS"
    log '本项目已卸载，BBR 设置保留。'
}
bbr(){
    lock;work
    log '官方 TCP BBR 脚本会更改全系统拥塞控制和队列，并重新加载网络 sysctl；可能影响其他网站和服务。'
    confirm '确认执行官方 BBR 优化' || return 0
    fetch https://raw.githubusercontent.com/enfein/mieru/main/tools/enable_tcp_bbr.py "$WORK/enable_tcp_bbr.py" || die '下载 BBR 脚本失败。'
    printf '%s  %s\n' 71a44b69a8d8fb01fd4d358250e76c71170113759e9132b971474cda033d4271 "$WORK/enable_tcp_bbr.py" | sha256sum -c - || die '官方 BBR 脚本内容已变化，停止执行，请更新本安装器。'
    python3 "$WORK/enable_tcp_bbr.py"
    log 'BBR 脚本已执行；该设置是全系统的，卸载 mieru 不会撤销。'
}
TITLE='mieru协议安装脚本（由孤海独舟制作）'
SITE='www.94042494.xyz/脚本精选/'
menu(){
    local pick
    while true;do
        printf '\n1. 安装 mieru\n2. 彻底卸载 mieru\n3. 启动/停止/重启\n4. 修改配置\n5. 显示客户端配置\n6. 启用 TCP BBR（全系统）\n7. 更新服务端\n8. 查看状态\n0. 退出\n'
        ask pick '请选择: '
        case "$pick" in 1) install_app;;2) uninstall;;3) service_switch;;4) change_config;;5) show_config;;6) bbr;;7) upgrade;;8) status;;0) return;;*) log '无效选择。';;esac
    done
}
main(){ need_root;printf '\n\033[1;32m=== %s ===\033[0m\n' "$TITLE";case "${1:-menu}" in menu) menu;;install) install_app;;uninstall) uninstall;;status) status;;config) show_config;;update|upgrade) upgrade;;bbr) bbr;;help|--help|-h) printf 'sudo bash mieru.sh [install|uninstall|status|config|update|bbr]\n';;*) die '未知选项。';;esac; }
if [[ ${BASH_SOURCE[0]} = "$0" ]];then main "$@";fi
