#!/usr/bin/env bash
# NaiveProxy Misaka-derived installer, revision M1.7: allow Speedtest destination ports.
# Based on Misaka-blog/naiveproxy-script/naiveproxy.sh (MisakaNo), AGPL-3.0.
# Upstream: https://github.com/Misaka-blog/naiveproxy-script
# Modified: namespaced services, verified core, ACME renewal, update/rollback, safe config.
# License: GNU AGPL v3, see accompanying LICENSE; corresponding source is this script.
set -Eeuo pipefail
umask 077
export LC_ALL=C PYTHONUTF8=1
ETC=/etc/naive-oneclick
LIB=/usr/local/lib/naive-oneclick
STATE=/var/lib/naive-oneclick
MANAGER=/usr/local/sbin/naive-menu
UNIT=naive-oneclick
RUNUSER=naive-oneclick
PIN=v2.11.7-naive2
WORK=''
INSTALLING=0
UPGRADING=0
ROLLBACK=''
CERTCHANGING=0
CERTROLLBACK=''
CONFIGCHANGING=0
CONFIGROLLBACK=''
HTTPPORT=0
log(){ printf '\n[NaiveProxy] %s\n' "$*"; }
die(){ printf '\n错误：%s\n' "$*" >&2; exit 1; }
ask(){
    local _key=$1 _prompt=$2 _default=${3:-} _input
    printf '%s' "$_prompt" >/dev/tty
    [ -z "$_default" ] || printf ' [%s]' "$_default" >/dev/tty
    printf ': ' >/dev/tty
    IFS= read -r _input </dev/tty || die '输入已取消。'
    printf -v "$_key" '%s' "${_input:-$_default}"
}
cleanup(){
    local rc=$?
    if ((rc!=0 && CONFIGCHANGING==1)); then
        if cp -p "$CONFIGROLLBACK/Caddyfile" "$CONFIGROLLBACK/client.json" "$CONFIGROLLBACK/install.json" "$ETC/" && systemctl restart "$UNIT.service";then
            printf '配置变更失败，已尝试恢复原配置；备份：%s\n' "$CONFIGROLLBACK" >&2
        else printf '配置回滚未完成，请人工检查：%s\n' "$CONFIGROLLBACK" >&2;fi
    fi
    if ((rc!=0 && CERTCHANGING==1)); then
        if cp -p "$CERTROLLBACK/fullchain.pem" "$CERTROLLBACK/privkey.pem" "$ETC/" && systemctl restart "$UNIT.service";then
            printf '证书同步失败或中断，已尝试恢复旧证书；请检查服务及快照：%s\n' "$CERTROLLBACK" >&2
        else printf '旧证书自动恢复失败，请人工检查快照：%s\n' "$CERTROLLBACK" >&2;fi
    fi
    if ((rc!=0 && UPGRADING==1)); then
        printf '\n更新失败，正在尝试回滚原核心和版本记录……\n' >&2
        if cp -p "$ROLLBACK/caddy" "$LIB/caddy.rollback" && mv -f "$LIB/caddy.rollback" "$LIB/caddy" && cp -p "$ROLLBACK/install.json" "$ETC/install.json" && systemctl restart "$UNIT.service"; then
            if health; then printf '已恢复原核心，本次更新仍以失败退出。\n' >&2;else printf '回滚后的健康检查仍失败，请检查日志。\n' >&2;fi
        else printf '自动回滚未完成！请人工检查备份：%s\n' "$ROLLBACK" >&2;fi
    fi
    if ((rc!=0 && INSTALLING==1)); then
        journalctl -u "$UNIT.service" -n 60 --no-pager >"$ETC/last-install.log" 2>&1 || true
        systemctl disable --now "$UNIT-cert.timer" "$UNIT.service" >/dev/null 2>&1 || true
        printf '\n安装未完成，已尝试停止本项目服务；配置和日志保留在%s。不要删除证书或重复强行安装，请先排查。\n' "$ETC" >&2
    fi
    [ -z "$WORK" ] || rm -rf -- "$WORK"
}
trap cleanup EXIT
trap 'printf "第%s行操作失败（退出码%s）。\n" "$LINENO" "$?" >&2' ERR
trap 'exit 130' INT
trap 'exit 143' TERM
lock(){ exec 9>/run/lock/naive-oneclick.lock;flock -n 9 || die '另一个NaiveProxy管理任务正在运行。'; }
platform(){
    local ID VERSION_ID cmd
    [ -r /etc/os-release ] || die '无法识别系统。'
    . /etc/os-release
    [ "$ID" = ubuntu ] || die '本脚本仅适配Ubuntu。'
    dpkg --compare-versions "${VERSION_ID:-0}" ge 20.04 || die '需要Ubuntu20.04或更新；旧系统请先升级。'
    [ -d /run/systemd/system ] || die '需要以systemd运行的主机，不支持普通容器/chroot。'
    case "$(uname -m)" in x86_64) ARCH=amd64;;aarch64|arm64) ARCH=arm64;;*) die '仅支持x86_64或ARM64。';;esac
    for cmd in python3 curl openssl ss tar flock systemctl useradd groupadd runuser getent sha256sum; do
        command -v "$cmd" >/dev/null || die "缺少$cmd。请先安装Ubuntu基础工具：sudo apt-get update && sudo apt-get install -y python3 curl openssl iproute2 tar util-linux passwd ca-certificates"
    done
    python3 -c 'import sys;sys.exit(sys.version_info<(3,8))' || die '需要Python3.8及以上，不替换系统Python。'
}
fetch(){ curl --proto '=https' --tlsv1.2 -fLsS --retry 2 --connect-timeout 15 --max-time 240 "$1" -o "$2"; }
new_work(){ [ -n "$WORK" ] || WORK=$(mktemp -d); }
valid_domain(){
    python3 - "$1" <<'PY'
import re,sys
s=sys.argv[1]
assert len(s)<=253 and re.fullmatch(r'(?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z](?:[a-z0-9-]{0,61}[a-z0-9])?',s), '需要小写ASCII域名，不带协议、端口或路径'
PY
}
valid_port(){ [[ $1 =~ ^[0-9]{1,5}$ ]] && ((10#$1>=1 && 10#$1<=65535 && 10#$1!=80)); }
port_free(){
    python3 - "$1" <<'PY'
import socket,sys
p=int(sys.argv[1])
socks=[]
try:
    for af,addr in ((socket.AF_INET,'0.0.0.0'),(socket.AF_INET6,'::')):
        try:s=socket.socket(af,socket.SOCK_STREAM)
        except OSError:
            if af==socket.AF_INET6:continue
            raise
        socks.append(s)
        if af==socket.AF_INET6:s.setsockopt(socket.IPPROTO_IPV6,socket.IPV6_V6ONLY,1)
        try:s.bind((addr,p))
        except OSError as e:
            if af==socket.AF_INET6 and e.errno in (97,99):continue
            raise
except OSError as e:sys.exit('端口不可用：'+str(e))
finally:
    for s in socks:s.close()
PY
}
choose_port(){
    while true; do
        ask PORT '请输入NaiveProxy对外TLS TCP端口（1–65535，80保留；不自动占用443）'
        if ! valid_port "$PORT";then log '端口无效，请重输。';continue;fi
        PORT=$((10#$PORT))
        if port_free "$PORT";then break;fi
        ss -lntp "sport = :$PORT" || true
        log '不会停止占用程序，请选另一个端口。'
    done
}
choose_http_port(){
    local i
    for i in {1..10};do
        HTTPPORT=$(python3 - <<'PYHTTP'
import socket
with socket.socket() as s:
    s.bind(('127.0.0.1',0));print(s.getsockname()[1])
PYHTTP
)
        if [ "$HTTPPORT" != "$PORT" ] && port_free "$HTTPPORT" >/dev/null 2>&1;then
            log "Caddy辅助HTTP：127.0.0.1:$HTTPPORT（随机，仅本机，不代替公网80证书验证）。";return
        fi
        if ((i==10));then die '未找到辅助HTTP空闲端口。';fi
    done
}
resolve_release(){
    local wanted=$1 endpoint
    if [ "$wanted" = latest ];then endpoint=https://api.github.com/repos/klzgrad/forwardproxy/releases/latest
    else [[ $wanted =~ ^v[0-9]+\.[0-9]+\.[0-9]+-naive[0-9]+$ ]] || die '版本标识不符合预期。';endpoint="https://api.github.com/repos/klzgrad/forwardproxy/releases/tags/$wanted";fi
    fetch "$endpoint" "$WORK/release.json" || die '无法读取上游版本，可能网络失败或API限流；未判定为最新版。'
    python3 - "$WORK/release.json" "$WORK/release-values" <<'PY'
import json,re,sys
j=json.load(open(sys.argv[1]));tag=j['tag_name']
assert not j.get('draft') and not j.get('prerelease') and re.fullmatch(r'v\d+\.\d+\.\d+-naive\d+',tag),'上游版本格式变化，请更新安装脚本'
a=[a for a in j['assets'] if a['name']=='caddy-forwardproxy-naive.tar.xz']
assert len(a)==1,'未找到预期资产'
a=a[0];url=a['browser_download_url'];digest=a.get('digest','')
assert url==f'https://github.com/klzgrad/forwardproxy/releases/download/{tag}/caddy-forwardproxy-naive.tar.xz'
assert re.fullmatch(r'sha256:[0-9a-f]{64}',digest),'缺少发布资产SHA256，拒绝无校验下载'
open(sys.argv[2],'w').write('\n'.join([tag,url,digest.split(':')[1]])+'\n')
PY
    mapfile -t RELEASE <"$WORK/release-values"
    TARGET=${RELEASE[0]}
}
check_core_modules(){
    # Do not pipe to grep -q: early reader exit can SIGPIPE Caddy under pipefail.
    "$1" list-modules >"$WORK/core-modules.txt" || die '读取核心模块列表失败，未判定为模块缺失。'
    grep -Fxq -- 'http.handlers.forward_proxy' "$WORK/core-modules.txt" || die '核心缺少Naive forward_proxy模块。'
}
get_core(){
    local elfarch
    if [ "$ARCH" = amd64 ];then
        fetch "${RELEASE[1]}" "$WORK/core.tar.xz"
        printf '%s  %s\n' "${RELEASE[2]}" "$WORK/core.tar.xz" | sha256sum -c -
        python3 - "$WORK" <<'PY'
import tarfile,sys,os
from pathlib import Path
w=Path(sys.argv[1])
with tarfile.open(w/'core.tar.xz') as t:
    items=[m for m in t.getmembers() if m.name=='caddy-forwardproxy-naive/caddy' and m.isfile()]
    assert len(items)==1,'归档中未找到唯一核心'
    f=t.extractfile(items[0]);(w/'caddy').write_bytes(f.read())
os.chmod(w/'caddy',0o755)
PY
    else build_arm;fi
    elfarch=$(python3 - "$WORK/caddy" <<'PY'
import sys,struct
b=open(sys.argv[1],'rb').read(20)
assert b[:4]==b'\x7fELF' and b[4]==2 and b[5]==1,'非预期ELF64核心'
print(struct.unpack('<H',b[18:20])[0])
PY
)
    if [ "$ARCH" = amd64 ];then [ "$elfarch" = 62 ] || die '发布资产不是amd64，未执行。'
    else [ "$elfarch" = 183 ] || die '构建产物不是ARM64。';fi
    "$WORK/caddy" version
    check_core_modules "$WORK/caddy"
}
build_arm(){
    local mem disk a plugin_dir caddy_dir caddy_version gohash
    log '上游当前发布包为x86_64；ARM64按官方流程从固定源码构建（含所需补丁），可能耗时数分钟。'
    mem=$(awk '/MemTotal/ {print int($2/1024)}' /proc/meminfo);disk=$(df -Pm "$WORK" | awk 'NR==2 {print $4}')
    ((mem>=1800 && disk>=4096)) || die 'ARM64构建建议至少2GB内存、4GB临时可用磁盘；当前资源不足。'
    command -v git >/dev/null || { apt-get update;apt-get install -y git; }
    gohash=f9d17b1a3568a74cf5ff519f43de64dd6b90460fb0fc875324b3df8aba991428
    fetch https://go.dev/dl/go1.26.12.linux-arm64.tar.gz "$WORK/go.tar.gz"
    printf '%s  %s\n' "$gohash" "$WORK/go.tar.gz" | sha256sum -c -
    tar -xzf "$WORK/go.tar.gz" -C "$WORK"
    fetch "https://api.github.com/repos/klzgrad/forwardproxy/commits/$TARGET" "$WORK/commit.json"
    python3 - "$WORK/commit.json" "$WORK/plugin-version" <<'PY'
import json,re,sys,datetime
j=json.load(open(sys.argv[1]));sha=j['sha'];assert re.fullmatch('[0-9a-f]{40}',sha)
d=datetime.datetime.strptime(j['commit']['committer']['date'],'%Y-%m-%dT%H:%M:%SZ')
open(sys.argv[2],'w').write('v0.0.0-'+d.strftime('%Y%m%d%H%M%S')+'-'+sha[:12])
PY
    a=$(cat "$WORK/plugin-version")
    # Isolated toolchain/cache; module contents and patches verified through Go checksum database.
    (
      export PATH="$WORK/go/bin:$PATH" GOTOOLCHAIN=local GOPROXY=https://proxy.golang.org GOSUMDB=sum.golang.org
      export GOMODCACHE="$WORK/modcache" GOCACHE="$WORK/gocache" CGO_ENABLED=0 GOOS=linux GOARCH=arm64 GOMAXPROCS=2
      mkdir "$WORK/build";cd "$WORK/build"
      go mod download -json "github.com/klzgrad/forwardproxy@$a" >"$WORK/plugin-module.json"
      plugin_dir=$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1]))["Dir"])' "$WORK/plugin-module.json")
      caddy_version=$(cat "$plugin_dir/CADDY_VERSION")
      [[ $caddy_version =~ ^v2\.[0-9]+\.[0-9]+$ ]] || die '上游Caddy版本格式变化，不盲目构建。'
      go mod download -json "github.com/caddyserver/caddy/v2@$caddy_version" >"$WORK/caddy-module.json"
      caddy_dir=$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1]))["Dir"])' "$WORK/caddy-module.json")
      cp -a "$caddy_dir" "$WORK/caddy-src";chmod -R u+w "$WORK/caddy-src"
      git -C "$WORK/caddy-src" apply --check "$plugin_dir/caddy-sing-quic-bbrv1.patch" "$plugin_dir/caddy-read-idle-timeout.patch"
      git -C "$WORK/caddy-src" apply "$plugin_dir/caddy-sing-quic-bbrv1.patch" "$plugin_dir/caddy-read-idle-timeout.patch"
      printf 'package main\nimport (\ncaddycmd "github.com/caddyserver/caddy/v2/cmd"\n_ "github.com/caddyserver/caddy/v2/modules/standard"\n_ "github.com/caddyserver/forwardproxy"\n)\nfunc main(){caddycmd.Main()}\n' >main.go
      go mod init naive-oneclick-build
      go mod edit "-require=github.com/caddyserver/caddy/v2@$caddy_version" '-require=github.com/caddyserver/forwardproxy@v0.0.0-00010101000000-000000000000'
      go mod edit "-replace=github.com/caddyserver/caddy/v2=$WORK/caddy-src" "-replace=github.com/caddyserver/forwardproxy=github.com/klzgrad/forwardproxy@$a"
      go mod tidy
      go build -p 2 -trimpath -ldflags='-s -w' -o "$WORK/caddy" .
    )
}
validate_cert(){
    local cert=$1 key=$2 domain=$3 a b
    [ -r "$cert" ] && [ -r "$key" ] || die '证书或私钥不可读。'
    openssl x509 -in "$cert" -noout -checkend 86400 >/dev/null || die '证书无效或24小时内到期。'
    openssl x509 -in "$cert" -noout -checkhost "$domain" >/dev/null || die '证书不覆盖域名。'
    openssl verify -purpose sslserver -CAfile /etc/ssl/certs/ca-certificates.crt -untrusted "$cert" "$cert" >/dev/null || die '需要系统可信的公网完整证书链；不接受自签或Cloudflare Origin CA。'
    a=$(openssl x509 -in "$cert" -pubkey -noout | openssl pkey -pubin -outform DER | sha256sum | cut -d' ' -f1)
    b=$(openssl pkey -in "$key" -passin pass: -pubout -outform DER | sha256sum | cut -d' ' -f1)
    [ "$a" = "$b" ] || die '证书与私钥不匹配，或私钥需要密码。'
}
load_config(){
    [ -f "$ETC/.managed" ] && [ -f "$ETC/install.json" ] || die '没有找到本脚本管理的部署。'
    local -a rows
    mapfile -t rows < <(python3 - "$ETC/install.json" <<'PY'
import json,sys
j=json.load(open(sys.argv[1]));print('\n'.join(str(j[k]) for k in ('domain','port','mode','source_cert','source_key','release')))
PY
)
    ((${#rows[@]}==6)) || die '安装记录不完整。'
    DOMAIN=${rows[0]};PORT=${rows[1]};MODE=${rows[2]};CERT=${rows[3]};KEY=${rows[4]};CURRENT=${rows[5]}
    valid_domain "$DOMAIN";valid_port "$PORT" || die '安装记录端口无效。'
    HTTPPORT=$(python3 - "$ETC/install.json" <<'PYHTTP'
import json,sys
p=json.load(open(sys.argv[1])).get('http_port',0)
assert isinstance(p,int) and (p==0 or 1024<=p<=65535)
print(p)
PYHTTP
)
    [ "$HTTPPORT" != "$PORT" ] || die '辅助端口与代理端口冲突。' 
}
write_config(){
    python3 - "$ETC" "$DOMAIN" "$PORT" "$MODE" "$CERT" "$KEY" "$TARGET" "$WORK/account.json" "${HTTPPORT:-0}" <<'PY'
from pathlib import Path
from urllib.parse import quote
import json,sys,os
etc=Path(sys.argv[1]);domain,port,mode,cert,key,release=sys.argv[2:8];account=json.load(open(sys.argv[8]));port=int(port)
httpport=int(sys.argv[9]);assert httpport==0 or 1024<=httpport<=65535
user,pw=account['user'],account['password'];q=lambda s:json.dumps(str(s),ensure_ascii=False)
# First catch-all site address is necessary for CONNECT requests to arbitrary origins.
text='''{
    admin off
    auto_https off
    persist_config off
    order forward_proxy before respond
    servers {
        protocols h1 h2
    }
}
'''+f':{port}, https://{domain}:{port} {{\n'+f'    bind 0.0.0.0\n    tls {q(etc/"fullchain.pem")} {q(etc/"privkey.pem")}\n'+'''    forward_proxy {
'''+f'        basic_auth {q(user)} {q(pw)}\n'+'''        hide_ip
        hide_via
        probe_resistance
        ports 80 443 5060 8080
        acl {
            deny 0.0.0.0/8 10.0.0.0/8 100.64.0.0/10 127.0.0.0/8 169.254.0.0/16
            deny 172.16.0.0/12 192.0.0.0/24 192.168.0.0/16 198.18.0.0/15 224.0.0.0/4 240.0.0.0/4
            deny ::/128 ::1/128 64:ff9b::/96 64:ff9b:1::/48 2001::/32 2002::/16 fc00::/7 fe80::/10 ff00::/8
            allow all
        }
    }
    respond "Server online" 200
}
'''
if httpport:
    text=text.replace('    admin off',f'    http_port {httpport}\n    admin off',1)
    text+=f'\nhttp://127.0.0.1:{httpport} {{\n    bind 127.0.0.1\n    respond "Server online" 200\n}}\n'
(etc/'Caddyfile').write_text(text)
client={'listen':'socks://127.0.0.1:1080','proxy':f'https://{quote(user,safe="")}:{quote(pw,safe="")}@{domain}:{port}'}
(etc/'client.json').write_text(json.dumps(client,indent=2)+'\n');(etc/'client.json').chmod(0o600)
(etc/'install.json').write_text(json.dumps({'domain':domain,'port':port,'http_port':httpport,'mode':mode,'source_cert':cert,'source_key':key,'release':release,'complete':False},indent=2)+'\n')
(etc/'install.json').chmod(0o600)
PY
}
account_input(){
    python3 - "$WORK/account.json" <<'PY'
import json,re,sys
from pathlib import Path
# stdin contains this heredoc, so interactive fields must read from the controlling terminal.
sys.stdin=open('/dev/tty',encoding='utf-8')
tty_out=open('/dev/tty','w',encoding='utf-8',buffering=1)
user=input('请输入代理用户名（1–64位英文字母/数字/点/下划线/短横线）: ').strip()
if not re.fullmatch(r'[A-Za-z0-9._-]{1,64}',user):sys.exit('用户名格式不正确。')
print('请设置8–128位密码。可用英文字母、数字及 ! @ % + = _ : . , ? ~ -；输入会显示，请注意保密。')
while True:
    print('请输入代理密码: ',end='',file=tty_out,flush=True)
    a=sys.stdin.readline()
    if not a:raise EOFError('已取消输入。')
    a=a.rstrip('\n')
    if not re.fullmatch(r'[A-Za-z0-9!@%+=_:.,?~\-]{8,128}',a):print('长度或字符不符合要求，请重试。');continue
    break
p=Path(sys.argv[1]);p.write_text(json.dumps({'user':user,'password':a}));p.chmod(0o600)
PY
}
write_units(){
    cat >"/etc/systemd/system/$UNIT.service" <<EOF
[Unit]
Description=NaiveProxy authenticated HTTPS proxy (Caddy)
After=network-online.target
Wants=network-online.target
[Service]
Type=simple
User=$RUNUSER
Group=$RUNUSER
Environment=HOME=$STATE/caddy
Environment=XDG_DATA_HOME=$STATE/caddy/data
Environment=XDG_CONFIG_HOME=$STATE/caddy/config
ExecStart=$LIB/caddy run --config $ETC/Caddyfile --adapter caddyfile
Restart=on-failure
RestartSec=3
NoNewPrivileges=true
PrivateTmp=true
ProtectSystem=strict
ProtectHome=true
ReadWritePaths=$STATE/caddy
AmbientCapabilities=CAP_NET_BIND_SERVICE
CapabilityBoundingSet=CAP_NET_BIND_SERVICE
RestrictAddressFamilies=AF_INET AF_INET6 AF_UNIX
UMask=0077
LimitNOFILE=65536
[Install]
WantedBy=multi-user.target
EOF
    cat >"/etc/systemd/system/$UNIT-cert.service" <<EOF
[Unit]
Description=Renew or synchronize NaiveProxy TLS certificate
[Service]
Type=oneshot
ExecStart=$MANAGER renew
EOF
    cat >"/etc/systemd/system/$UNIT-cert.timer" <<EOF
[Unit]
Description=Daily NaiveProxy certificate check
[Timer]
OnCalendar=*-*-* 04:25:00
RandomizedDelaySec=3600
Persistent=true
[Install]
WantedBy=timers.target
EOF
    chmod 644 "/etc/systemd/system/$UNIT.service" "/etc/systemd/system/$UNIT-cert.service" "/etc/systemd/system/$UNIT-cert.timer"
}
health(){
    local i body
    for i in {1..15}; do
        if systemctl is-active --quiet "$UNIT.service" && { [ "${HTTPPORT:-0}" = 0 ] || [ "$(curl --noproxy '*' -fsS --max-time 3 "http://127.0.0.1:$HTTPPORT/" 2>/dev/null)" = 'Server online' ]; } && body=$(curl --noproxy '*' --proto '=https' --tlsv1.2 -fsS --connect-timeout 2 --max-time 5 --resolve "$DOMAIN:$PORT:127.0.0.1" "https://$DOMAIN:$PORT/" 2>/dev/null) && [ "$body" = 'Server online' ];then return 0;fi
        if ((i<15));then sleep 1;fi
    done
    return 1
}
install_app(){
    [ -f "${BASH_SOURCE[0]}" ] || die '请先保存脚本到文件，不支持管道执行。'
    lock;platform
    local p answer
    for p in "$ETC" "$LIB" "$STATE" "$MANAGER" "/etc/systemd/system/$UNIT.service" "/etc/systemd/system/$UNIT-cert.service" "/etc/systemd/system/$UNIT-cert.timer"; do
        [ ! -e "$p" ] && [ ! -L "$p" ] || die "已有路径$p，不覆盖已有/未完成安装。"
    done
    getent passwd "$RUNUSER" >/dev/null && die '已有同名系统用户，不接管。'
    getent group "$RUNUSER" >/dev/null && die '已有同名系统组，不接管。'
    new_work
    log '独立Caddy实例，不覆盖系统Caddy/Nginx/OverTLS。默认只用HTTPS TCP/HTTP2，不启用QUIC。'
    log '代理域名请设Cloudflare灰云直连。'
    ask DOMAIN '请输入代理独立域名（不带协议/端口）';DOMAIN=${DOMAIN,,};valid_domain "$DOMAIN"
    choose_port
    choose_http_port
    ask MODE '证书方式：1=自动申请（需空闲80）；2=使用已有公网证书' 1
    case "$MODE" in
      1)
        port_free 80 || die '80端口已占用，不停止现有网站。请用已有证书方式，或先自行规划证书。'
        ask answer '同意Lets Encrypt订户协议？输入y' n;[ "$answer" = y ] || die '已取消。'
        CERT="$STATE/acme/live/naive-oneclick/fullchain.pem";KEY="$STATE/acme/live/naive-oneclick/privkey.pem";;
      2)
        ask CERT '请输入已有PEM完整证书链的绝对路径'
        ask KEY '请输入配套未加密私钥的绝对路径（不是私钥内容）'
        [[ $CERT = /* && $KEY = /* && $CERT != *$'\n'* && $KEY != *$'\n'* ]] || die '需要不含换行的绝对路径。'
        validate_cert "$CERT" "$KEY" "$DOMAIN";;
      *) die '只能选择1或2。';;
    esac
    account_input
    log "准备安装$PIN，监听TCP/$PORT；不会自动更改防火墙。"
    ask answer '确认安装？输入y' n;[ "$answer" = y ] || die '已取消。'
    resolve_release "$PIN";get_core
    if [ "$MODE" = 1 ] && ! command -v certbot >/dev/null;then apt-get update;apt-get install -y certbot;fi
    port_free "$PORT" || die '端口在安装期间被占用，未启动服务。'
    port_free "$HTTPPORT" || die '辅助端口在安装期间被占用，未启动服务。' 
    INSTALLING=1
    groupadd --system "$RUNUSER";useradd --system --gid "$RUNUSER" --home-dir "$STATE/caddy" --no-create-home --shell /usr/sbin/nologin "$RUNUSER"
    install -d -m 750 -o root -g "$RUNUSER" "$ETC"
    touch "$ETC/.managed"
    install -d -m 755 "$LIB" "$STATE"
    install -d -m 700 "$STATE/acme" "$STATE/acme-work" "$STATE/acme-logs"
    install -d -m 700 -o "$RUNUSER" -g "$RUNUSER" "$STATE/caddy"
    install -m 755 "$WORK/caddy" "$LIB/caddy"
    install -m 750 "$(readlink -f -- "${BASH_SOURCE[0]}")" "$MANAGER"
    if [ "$MODE" = 1 ];then
        port_free 80 || die '80端口已被占用，停止签发，不停止其他程序。'
        certbot certonly --standalone --preferred-challenges http --http-01-port 80 --non-interactive --agree-tos --register-unsafely-without-email --cert-name naive-oneclick -d "$DOMAIN" --config-dir "$STATE/acme" --work-dir "$STATE/acme-work" --logs-dir "$STATE/acme-logs"
    fi
    validate_cert "$CERT" "$KEY" "$DOMAIN"
    install -m 640 -o root -g "$RUNUSER" "$CERT" "$ETC/fullchain.pem"
    install -m 640 -o root -g "$RUNUSER" "$KEY" "$ETC/privkey.pem"
    write_config
    chown root:"$RUNUSER" "$ETC/Caddyfile";chmod 640 "$ETC/Caddyfile"
    runuser -u "$RUNUSER" -- "$LIB/caddy" validate --config "$ETC/Caddyfile" --adapter caddyfile
    write_units;systemctl daemon-reload
    systemctl enable --now "$UNIT.service" "$UNIT-cert.timer"
    health || die '本机TLS健康检查失败，请查看保留日志。'
    python3 - "$ETC/install.json" <<'PY'
import json,sys
from pathlib import Path
p=Path(sys.argv[1]);j=json.loads(p.read_text());j['complete']=True;p.write_text(json.dumps(j,indent=2)+'\n')
PY
    INSTALLING=0
    log "安装与本机TLS检查通过：$DOMAIN:$PORT。尚需测试真实客户端连接。"
    printf '请在主机防火墙和云安全组放行TCP/%s；自动证书方式还需长期保留公网TCP/80。\n' "$PORT"
    printf '管理：sudo naive-menu。客户端配置：%s/client.json（含密码，勿公开）。\n' "$ETC"
    printf '\n客户端配置 client.json（含密码，请勿公开或截图分享）：\n'
    cat "$ETC/client.json"
    printf '\n'
}
show_config(){
    load_config
    local answer
    ask answer '客户端JSON含明文密码，确认显示？输入y' n;[ "$answer" = y ] || return 0
    cat "$ETC/client.json"
}
status(){
    load_config
    printf '服务器：%s:%s\n服务端发布：%s\n' "$DOMAIN" "$PORT" "$CURRENT"
    systemctl --no-pager --full status "$UNIT.service" "$UNIT-cert.timer" || true
    ss -lntp "sport = :$PORT"
    printf '\n日志命令（可能含私人目标地址，分享前检查）：sudo journalctl -u %s -n 50 --no-pager\n' "$UNIT.service"
}
backup(){
    lock;load_config
    local answer folder
    ask answer '备份含明文密码、私钥和ACME账号，确认备份？输入y' n;[ "$answer" = y ] || return 0
    folder=/var/backups/naive-oneclick/manual-$(date -u +%Y%m%dT%H%M%SZ)-$$
    install -d -m 700 "$folder"
    tar -czf "$folder/naive.tar.gz" -C / etc/naive-oneclick var/lib/naive-oneclick usr/local/lib/naive-oneclick usr/local/sbin/naive-menu etc/systemd/system/naive-oneclick.service etc/systemd/system/naive-oneclick-cert.service etc/systemd/system/naive-oneclick-cert.timer
    (cd "$folder";sha256sum naive.tar.gz >SHA256SUMS)
    log "备份完成：$folder。不是整机备份，尚无自动恢复功能；请安全下载异地保存。"
}
renew(){
    lock;load_config
    local changed=0 snapshot
    if [ "$MODE" = 1 ];then
        port_free 80 || die '80已占用，无法独立续期；未停止其他服务。请人工规划证书。'
        certbot renew --cert-name naive-oneclick --non-interactive --config-dir "$STATE/acme" --work-dir "$STATE/acme-work" --logs-dir "$STATE/acme-logs"
    fi
    validate_cert "$CERT" "$KEY" "$DOMAIN"
    cmp -s "$CERT" "$ETC/fullchain.pem" && cmp -s "$KEY" "$ETC/privkey.pem" || changed=1
    if ((changed==0));then log '证书未变更，不重启服务。';return;fi
    snapshot=$(mktemp -d "$ETC/.cert-old.XXXXXX")
    cp -p "$ETC/fullchain.pem" "$ETC/privkey.pem" "$snapshot/"
    CERTROLLBACK=$snapshot;CERTCHANGING=1
    install -m 640 -o root -g "$RUNUSER" "$CERT" "$ETC/fullchain.pem"
    install -m 640 -o root -g "$RUNUSER" "$KEY" "$ETC/privkey.pem"
    if "$LIB/caddy" validate --config "$ETC/Caddyfile" --adapter caddyfile && systemctl restart "$UNIT.service" && health;then
        CERTCHANGING=0;rm -rf -- "$snapshot";log '证书已同步，本机检查通过。'
    else
        die "新证书启用失败，将尝试恢复旧证书；快照：$snapshot"
    fi
}
upgrade(){
    lock;platform;load_config;new_work
    local answer digest
    python3 - "$ETC/install.json" <<'PY'
import json,sys
assert json.load(open(sys.argv[1])).get('complete') is True,'未完成安装，不执行更新'
PY
    systemctl is-active --quiet "$UNIT.service" || die '当前服务不正常运行，请先排查，不自动更新。'
    log '查询上游稳定版；连接失败会明确报错，不误报最新版。'
    resolve_release latest
    if [ "$TARGET" = "$CURRENT" ];then log "已是上游最新稳定发布：$CURRENT。";return;fi
    # Refuse automatic downgrades or a changed upstream tag naming scheme.
    python3 - "$CURRENT" "$TARGET" <<'PY'
import re,sys
v=lambda s:tuple(map(int,re.fullmatch(r'v(\d+)\.(\d+)\.(\d+)-naive(\d+)',s).groups()))
assert v(sys.argv[2])>v(sys.argv[1]),'上游版本不是更高版本，不自动降级'
PY
    log "当前$CURRENT → 上游$TARGET。保留账号、密码、端口、证书及客户端配置；短暂重启会断开连接。"
    ask answer '下载验证、备份并更新？输入y' n;[ "$answer" = y ] || return 0
    get_core
    "$WORK/caddy" validate --config "$ETC/Caddyfile" --adapter caddyfile
    health || die '原服务健康检查失败，尚未替换核心。'
    ROLLBACK=/var/backups/naive-oneclick/upgrade-$(date -u +%Y%m%dT%H%M%SZ)-$$
    install -d -m 700 "$ROLLBACK"
    cp -p "$LIB/caddy" "$ROLLBACK/caddy"
    cp -a "$ETC" "$ROLLBACK/config"
    cp -p "$ETC/install.json" "$ROLLBACK/install.json"
    UPGRADING=1
    install -m 755 "$WORK/caddy" "$LIB/caddy.next";mv -f "$LIB/caddy.next" "$LIB/caddy"
    systemctl restart "$UNIT.service"
    health || die '新核心本机TLS检查失败。'
    digest=$(sha256sum "$LIB/caddy" | cut -d' ' -f1)
    python3 - "$ETC/install.json" "$TARGET" "$digest" <<'PY'
from pathlib import Path
import json,sys,os
p=Path(sys.argv[1]);j=json.loads(p.read_text());j.update(release=sys.argv[2],binary_sha256=sys.argv[3]);tmp=p.with_suffix('.json.next');tmp.write_text(json.dumps(j,indent=2)+'\n');tmp.chmod(0o600);os.replace(tmp,p)
PY
    UPGRADING=0
    log "更新到$TARGET，本机检查通过。回滚备份：$ROLLBACK。请另测真实Naive客户端。"
}
uninstall(){
    lock
    local answer unit load info uid home p
    # Accept partial installs with our marker; never trust a broken install.json for deletion paths.
    [ -d "$ETC" ] && [ ! -L "$ETC" ] && [ -f "$ETC/.managed" ] && [ ! -L "$ETC/.managed" ] || die '没有可确认的本项目管理标记，不自动删除其他部署。'
    python3 - "$ETC/.managed" <<'PYPURGE'
import os,stat,sys
st=os.lstat(sys.argv[1]);assert stat.S_ISREG(st.st_mode) and st.st_uid==0,'管理标记所有者异常，不执行删除'
PYPURGE
    for p in pgrep userdel groupdel;do command -v "$p" >/dev/null || die "缺少$p，先检查系统工具，不执行删除。";done
    if info=$(getent passwd "$RUNUSER");then
        uid=$(printf '%s' "$info" | cut -d: -f3)
        home=$(printf '%s' "$info" | cut -d: -f6)
        [[ $uid =~ ^[0-9]+$ ]] && [ "$uid" != 0 ] && [ "$home" = "$STATE/caddy" ] || die '同名系统用户不符合本项目身份，不自动删除。'
    else uid='';fi
    log '将永久删除本项目：配置、账号密码、证书/私钥副本、ACME账号、核心、全部项目备份、服务、管理入口及专用系统用户/组。'
    log '不备份，无法撤销；不删除外部源证书、其他网站、共用系统软件、系统日志或手动上传的安装脚本。'
    ask answer '确认彻底卸载？输入y' n;[ "$answer" = y ] || return 0
    # Missing units are expected after an earlier partial uninstall; stop only our own units.
    for unit in "$UNIT-cert.timer" "$UNIT-cert.service" "$UNIT.service";do
        load=$(systemctl show "$unit" -p LoadState --value) || die '无法确认服务状态，未删除数据。'
        if [ "$load" != not-found ];then
            systemctl stop "$unit" || die '停止本项目服务失败，未删除数据。'
            case "$unit" in "$UNIT-cert.service") :;;*) systemctl disable "$unit" || die '禁用本项目服务失败，未删除数据。';;esac
        fi
        systemctl reset-failed "$unit" >/dev/null 2>&1 || true
    done
    if [ -n "$uid" ];then
        if pgrep -u "$uid" >/dev/null;then die '专用用户仍有进程，不强杀、不删除数据，请先核对。';fi
        userdel "$RUNUSER" || die '删除专用用户失败，未删除数据。'
    fi
    if getent group "$RUNUSER" >/dev/null;then groupdel "$RUNUSER" || die '专用组仍被占用，未删除数据，请先核对。';fi
    rm -f -- "/etc/systemd/system/$UNIT.service" "/etc/systemd/system/$UNIT-cert.service" "/etc/systemd/system/$UNIT-cert.timer" "$MANAGER"
    rm -rf -- "/etc/systemd/system/$UNIT.service.d" "/etc/systemd/system/$UNIT-cert.service.d" "/etc/systemd/system/$UNIT-cert.timer.d"
    find /etc/systemd/system -type l \( -name "$UNIT.service" -o -name "$UNIT-cert.service" -o -name "$UNIT-cert.timer" \) -delete
    systemctl daemon-reload
    rm -rf --one-file-system -- "$ETC" "$STATE" "$LIB" /var/backups/naive-oneclick
    log '本项目已彻底卸载，配置、证书副本、核心及备份均已删除。其他网站和系统组件未改动。'
}

RED="\033[31m"
GREEN="\033[32m"
YELLOW="\033[33m"
PLAIN="\033[0m"

red(){
    echo -e "\033[31m\033[01m$1\033[0m"
}

green(){
    echo -e "\033[32m\033[01m$1\033[0m"
}

yellow(){
    echo -e "\033[33m\033[01m$1\033[0m"
}



# Misaka upstream menu entry points, with safe namespaced implementations.
installProxy(){ install_app; }
uninstallProxy(){ uninstall; }
showconf(){
    load_config
    local answer share
    ask answer '配置、分享链接及二维码含密码，确认显示？输入y' n;[ "$answer" = y ] || return 0
    cat "$ETC/client.json"
    share=$(python3 - "$ETC/client.json" <<'PYSHARE'
import json,sys
proxy=json.load(open(sys.argv[1]))['proxy']
assert proxy.startswith('https://')
print('naive+'+proxy+'?padding=true#NaiveProxy')
PYSHARE
)
    printf '\n兼容分享链接（第三方客户端支持情况各异）：\n%s\n' "$share"
    if command -v qrencode >/dev/null;then
        printf '%s' "$share" | qrencode -t ANSIUTF8
    else printf '原生客户端可直接使用JSON；二维码显示需另装qrencode。\n';fi
}
startProxy(){
    lock;load_config
    systemctl enable --now "$UNIT.service" "$UNIT-cert.timer"
    health || die '启动后的本机检查失败。'
    green 'NaiveProxy 已启动。'
}
stopProxy(){
    lock;load_config
    systemctl disable --now "$UNIT-cert.timer" "$UNIT.service"
    systemctl stop "$UNIT-cert.service" || true
    green 'NaiveProxy 已停止（同时暂停本项目证书定时器）。'
}
reloadProxy(){
    lock;load_config
    systemctl restart "$UNIT.service"
    health || die '重启后的本机检查失败。'
    green 'NaiveProxy 已重启。'
}
changeport(){ change_config port; }
changeusername(){ change_config username; }
changepassword(){ change_config password; }
modifyConfig(){
    local confAnswer
    printf '\n1. 修改代理端口\n2. 修改用户名\n3. 修改密码\n0. 返回\n'
    ask confAnswer '请选择0–3' 0
    case "$confAnswer" in 1) changeport;;2) changeusername;;3) changepassword;;0) return;;*) die '无效选择。';;esac
}
change_config(){
    lock;load_config;new_work
    local field=$1 answer
    systemctl is-active --quiet "$UNIT.service" || die '请先启动并排查服务，再修改配置。'
    health || die '原服务本机检查失败，未改配置。'
    python3 - "$ETC/client.json" "$WORK/account.json" "$field" <<'PY'
from pathlib import Path
from urllib.parse import urlsplit,unquote
import json,re,sys
j=json.load(open(sys.argv[1]));url=urlsplit(j['proxy'])
assert url.scheme=='https' and url.username and url.password,'客户端配置不符合预期'
user,pw=unquote(url.username),unquote(url.password)
field=sys.argv[3]
if field in ('username','password'):
    sys.stdin=open('/dev/tty',encoding='utf-8')
    tty_out=open('/dev/tty','w',encoding='utf-8',buffering=1)
if field=='username':
    user=input('请输入新用户名: ').strip()
    if not re.fullmatch(r'[A-Za-z0-9._-]{1,64}',user):sys.exit('用户名格式不正确。')
elif field=='password':
    while True:
        print('请输入新密码（8–128位，输入会显示）: ',end='',file=tty_out,flush=True)
        a=sys.stdin.readline()
        if not a:raise EOFError('已取消输入。')
        a=a.rstrip('\n')
        if not re.fullmatch(r'[A-Za-z0-9!@%+=_:.,?~\-]{8,128}',a):print('密码长度或字符不正确。');continue
        pw=a;break
p=Path(sys.argv[2]);p.write_text(json.dumps({'user':user,'password':pw}));p.chmod(0o600)
PY
    case "$field" in port) choose_port;;username|password) :;;*) die '不支持的修改项。';;esac
    ask answer '备份并修改配置？输入y' n;[ "$answer" = y ] || return 0
    CONFIGROLLBACK=/var/backups/naive-oneclick/config-$(date -u +%Y%m%dT%H%M%SZ)-$$
    install -d -m 700 "$CONFIGROLLBACK"
    cp -p "$ETC/Caddyfile" "$ETC/client.json" "$ETC/install.json" "$CONFIGROLLBACK/"
    CONFIGCHANGING=1
    TARGET=$CURRENT
    write_config
    chown root:"$RUNUSER" "$ETC/Caddyfile";chmod 640 "$ETC/Caddyfile"
    "$LIB/caddy" validate --config "$ETC/Caddyfile" --adapter caddyfile
    systemctl restart "$UNIT.service"
    health || die '修改后的本机检查失败。'
    python3 - "$CONFIGROLLBACK/install.json" "$ETC/install.json" <<'PY'
from pathlib import Path
import json,sys,os
old=json.load(open(sys.argv[1]));p=Path(sys.argv[2]);new=json.loads(p.read_text())
old.update(port=new['port'],http_port=new.get('http_port',0));tmp=p.with_suffix('.json.next')
tmp.write_text(json.dumps(old,indent=2)+'\n');tmp.chmod(0o600);os.replace(tmp,p)
PY
    CONFIGCHANGING=0
    log "配置已修改，备份：$CONFIGROLLBACK。请更新客户端配置并测试连接。"
}

repair(){
    lock;platform;load_config;new_work
    local p answer snapshot state
    [ ! -L "$ETC" ] && [ -d "$ETC" ] || die '配置目录类型不正确。'
    python3 - "$ETC/install.json" "$LIB" "$LIB/caddy" "$ETC" <<'PYREPAIR'
import json,os,stat,sys
assert json.load(open(sys.argv[1])).get('complete') is True,'仅恢复曾完成的部署，不自动初始化未完成安装'
for name in sys.argv[2:4]:
    st=os.lstat(name)
    assert not stat.S_ISLNK(st.st_mode) and st.st_uid==0 and not st.st_mode&0o022,'核心或其目录权限不安全，停止恢复'
assert stat.S_ISREG(os.stat(sys.argv[3]).st_mode),'核心不是普通文件'
root=sys.argv[4]
for name in ('.managed','Caddyfile','client.json','install.json','fullchain.pem','privkey.pem'):
    st=os.lstat(os.path.join(root,name))
    assert stat.S_ISREG(st.st_mode) and st.st_uid==0,'配置文件不是root拥有的普通文件，停止恢复'
PYREPAIR
    [ -x "$LIB/caddy" ] || die '已有核心丢失或不可执行；不自动重新编译，请先核对。'
    id "$RUNUSER" >/dev/null 2>&1 || die '已有系统用户丢失，停止恢复，请先核对。'
    [ "$(id -u "$RUNUSER")" != 0 ] || die '服务用户不能是root。'
    getent group "$RUNUSER" >/dev/null || die '已有系统组丢失，请先核对。'
    state=$(systemctl show "$UNIT.service" -p LoadState --value) || die '无法读取服务状态。'
    [ "$state" = not-found ] || die '服务单元已经存在，请改用状态/启动，不自动覆盖。'
    for p in "/etc/systemd/system/$UNIT.service" "/usr/lib/systemd/system/$UNIT.service" "/lib/systemd/system/$UNIT.service";do
        [ ! -e "$p" ] && [ ! -L "$p" ] || die "已有单元文件$p，先核对，不覆盖。"
    done
    for p in "/etc/systemd/system/$UNIT-cert.service" "/etc/systemd/system/$UNIT-cert.timer";do
        [ ! -L "$p" ] || die '发现证书单元符号链接，不自动覆盖。'
        if [ -e "$p" ];then grep -Fq 'NaiveProxy' "$p" || die '证书单元不属于预期部署。';fi
    done
    port_free "$PORT" || die '原代理端口已被其他程序占用，不停止它。'
    if [ "$HTTPPORT" != 0 ];then port_free "$HTTPPORT" || die '原辅助端口已被占用。';fi
    log "恢复现有服务：$DOMAIN:$PORT。保留账号、端口、证书和核心，不下载、不编译。"
    log '配置目录曾可被所有本地用户写入。如有不受信任的本地账号，恢复后应更换代理密码并评估证书私钥是否需要轮换。'
    ask answer '备份、收紧权限并恢复服务？输入y' n;[ "$answer" = y ] || return 0
    snapshot=/var/backups/naive-oneclick/repair-$(date -u +%Y%m%dT%H%M%SZ)-$$
    install -d -m 700 "$snapshot"
    tar -cpf "$snapshot/config-before.tar" -C "$ETC" .
    [ ! -f "$MANAGER" ] || cp -p "$MANAGER" "$snapshot/old-manager"
    for p in "/etc/systemd/system/$UNIT-cert.service" "/etc/systemd/system/$UNIT-cert.timer";do
        [ ! -f "$p" ] || cp -p "$p" "$snapshot/"
    done
    chown root:"$RUNUSER" "$ETC";chmod 750 "$ETC"
    for p in Caddyfile fullchain.pem privkey.pem;do chown root:"$RUNUSER" "$ETC/$p";chmod 640 "$ETC/$p";done
    for p in .managed install.json client.json;do chown root:root "$ETC/$p";chmod 600 "$ETC/$p";done
    validate_cert "$ETC/fullchain.pem" "$ETC/privkey.pem" "$DOMAIN"
    check_core_modules "$LIB/caddy"
    "$LIB/caddy" adapt --config "$ETC/Caddyfile" --adapter caddyfile >"$WORK/repair-adapted.json"
    python3 - "$WORK/repair-adapted.json" "$ETC/client.json" "$DOMAIN" "$PORT" "$HTTPPORT" <<'PYREPAIR'
import json,sys,base64
from urllib.parse import urlsplit,unquote
j=json.load(open(sys.argv[1]));client=json.load(open(sys.argv[2]));domain,port,hp=sys.argv[3:];hp=int(hp)
u=urlsplit(client['proxy']);assert u.scheme=='https' and u.hostname==domain and u.port==int(port),'客户端配置与安装记录不一致'
# The plugin stores Basic-encoded bytes; Go JSON encodes []byte once more.
credential=base64.b64encode(base64.b64encode((unquote(u.username or '')+':'+unquote(u.password or '')).encode())).decode()
assert u.username and u.password,'缺少客户端认证'
assert j.get('admin',{}).get('disabled') is True,'管理接口未关闭，不自动恢复'
servers=j['apps']['http']['servers'];listeners=[x for s in servers.values() for x in s['listen']]
allowed={':'+port,'0.0.0.0:'+port,'[::]:'+port}
if hp:allowed.add('127.0.0.1:'+str(hp))
assert listeners and all(x in allowed for x in listeners),'存在非预期监听，停止恢复'
assert any(x in {':'+port,'0.0.0.0:'+port,'[::]:'+port} for x in listeners),'缺少预期TLS监听'
modules=[]
def walk(x):
    if isinstance(x,dict):
        if x.get('handler')=='forward_proxy':modules.append(x)
        for v in x.values():walk(v)
    elif isinstance(x,list):
        for v in x:walk(v)
walk(j)
assert modules and all(credential in m.get('auth_credentials',[]) for m in modules),'认证配置不一致，不自动恢复'
PYREPAIR
    install -d -m 700 -o "$RUNUSER" -g "$RUNUSER" "$STATE/caddy"
    runuser -u "$RUNUSER" -- "$LIB/caddy" validate --config "$ETC/Caddyfile" --adapter caddyfile
    INSTALLING=1
    if [ "$(readlink -f -- "${BASH_SOURCE[0]}")" != "$MANAGER" ];then
        install -m 750 "$(readlink -f -- "${BASH_SOURCE[0]}")" "$MANAGER"
    fi
    write_units
    systemctl daemon-reload
    systemctl reset-failed "$UNIT.service" || true
    systemctl enable --now "$UNIT.service" "$UNIT-cert.timer"
    health || die '恢复后检查失败，已保留配置及日志。'
    INSTALLING=0
    log "原服务已恢复，本机检查通过。备份：$snapshot。请另外测试真实客户端连接。"
    printf '\n客户端配置 client.json（含密码，请勿公开或截图分享）：\n'
    cat "$ETC/client.json"
    printf '\n'
}

# Original Misaka menu order retained; extra maintenance entries added below it.
menu(){
    new_work;local runner="$WORK/menu.sh" answer action
    cp -- "$(readlink -f -- "${BASH_SOURCE[0]}")" "$runner";chmod 700 "$runner"
    while true;do
    printf '\n%bNaiveProxy 一键配置脚本（Misaka 改编版）%b\n' "$GREEN" "$PLAIN"
    echo -e " ${GREEN}1.${PLAIN} 安装 NaiveProxy"
    echo -e " ${GREEN}2.${PLAIN} ${RED}彻底卸载 NaiveProxy${PLAIN}"
    echo " -------------"
    echo -e " ${GREEN}3.${PLAIN} 启动 NaiveProxy"
    echo -e " ${GREEN}4.${PLAIN} 停止 NaiveProxy"
    echo -e " ${GREEN}5.${PLAIN} 重载 NaiveProxy"
    echo " -------------"
    echo -e " ${GREEN}6.${PLAIN} 修改 NaiveProxy 配置"
    echo -e " ${GREEN}7.${PLAIN} 查看 NaiveProxy 配置"
    echo " -------------"
    printf '%b8. 更新服务端%b\n' "$YELLOW" "$PLAIN"
    printf '9. 查看状态\n10. 续期/同步证书\n11. 备份\n12. 恢复已有服务（不重装）\n0. 退出\n'
    ask answer '请选择0–12' 0
    case "$answer" in
        1) action=install;;2) action=uninstall;;3) action=start;;4) action=stop;;5) action=restart;;6) action=modify;;7) action=config;;8) action=upgrade;;9) action=status;;10) action=renew;;11) action=backup;;12) action=repair;;0) return;;*) printf '%b无效选择%b\n' "$RED" "$PLAIN";continue;;
    esac
    if bash "$runner" "$action";then green '操作结束。';else red '操作失败或已取消，请检查上方提示。';fi
    done
}
main(){
    case "${1:-}" in help|--help|-h) printf '用法：sudo bash naiveproxy.sh [install|uninstall|start|stop|restart|modify|config|upgrade|status|renew|backup|repair]\n安装后：sudo naive-menu。菜单8更新服务端，12恢复已有服务。Ubuntu20.04+，x86_64/ARM64；ARM64源码构建。\n';return;;esac
    [ "$(id -u)" = 0 ] || die '请使用sudo bash naiveproxy.sh。'
    case "${1:-menu}" in menu) menu;;install) installProxy;;uninstall) uninstallProxy;;start) startProxy;;stop) stopProxy;;restart) reloadProxy;;modify) modifyConfig;;config) showconf;;upgrade|update) upgrade;;status) status;;renew) renew;;backup) backup;;repair) repair;;*) die '未知操作，请用help查看。';;esac
}
if [[ ${BASH_SOURCE[0]} = "$0" ]];then main "$@";fi

# ----- GNU AGPL v3 license text (retained for standalone redistribution) -----
#                     GNU AFFERO GENERAL PUBLIC LICENSE
#                        Version 3, 19 November 2007
# 
#  Copyright (C) 2007 Free Software Foundation, Inc. <https://fsf.org/>
#  Everyone is permitted to copy and distribute verbatim copies
#  of this license document, but changing it is not allowed.
# 
#                             Preamble
# 
#   The GNU Affero General Public License is a free, copyleft license for
# software and other kinds of works, specifically designed to ensure
# cooperation with the community in the case of network server software.
# 
#   The licenses for most software and other practical works are designed
# to take away your freedom to share and change the works.  By contrast,
# our General Public Licenses are intended to guarantee your freedom to
# share and change all versions of a program--to make sure it remains free
# software for all its users.
# 
#   When we speak of free software, we are referring to freedom, not
# price.  Our General Public Licenses are designed to make sure that you
# have the freedom to distribute copies of free software (and charge for
# them if you wish), that you receive source code or can get it if you
# want it, that you can change the software or use pieces of it in new
# free programs, and that you know you can do these things.
# 
#   Developers that use our General Public Licenses protect your rights
# with two steps: (1) assert copyright on the software, and (2) offer
# you this License which gives you legal permission to copy, distribute
# and/or modify the software.
# 
#   A secondary benefit of defending all users' freedom is that
# improvements made in alternate versions of the program, if they
# receive widespread use, become available for other developers to
# incorporate.  Many developers of free software are heartened and
# encouraged by the resulting cooperation.  However, in the case of
# software used on network servers, this result may fail to come about.
# The GNU General Public License permits making a modified version and
# letting the public access it on a server without ever releasing its
# source code to the public.
# 
#   The GNU Affero General Public License is designed specifically to
# ensure that, in such cases, the modified source code becomes available
# to the community.  It requires the operator of a network server to
# provide the source code of the modified version running there to the
# users of that server.  Therefore, public use of a modified version, on
# a publicly accessible server, gives the public access to the source
# code of the modified version.
# 
#   An older license, called the Affero General Public License and
# published by Affero, was designed to accomplish similar goals.  This is
# a different license, not a version of the Affero GPL, but Affero has
# released a new version of the Affero GPL which permits relicensing under
# this license.
# 
#   The precise terms and conditions for copying, distribution and
# modification follow.
# 
#                        TERMS AND CONDITIONS
# 
#   0. Definitions.
# 
#   "This License" refers to version 3 of the GNU Affero General Public License.
# 
#   "Copyright" also means copyright-like laws that apply to other kinds of
# works, such as semiconductor masks.
# 
#   "The Program" refers to any copyrightable work licensed under this
# License.  Each licensee is addressed as "you".  "Licensees" and
# "recipients" may be individuals or organizations.
# 
#   To "modify" a work means to copy from or adapt all or part of the work
# in a fashion requiring copyright permission, other than the making of an
# exact copy.  The resulting work is called a "modified version" of the
# earlier work or a work "based on" the earlier work.
# 
#   A "covered work" means either the unmodified Program or a work based
# on the Program.
# 
#   To "propagate" a work means to do anything with it that, without
# permission, would make you directly or secondarily liable for
# infringement under applicable copyright law, except executing it on a
# computer or modifying a private copy.  Propagation includes copying,
# distribution (with or without modification), making available to the
# public, and in some countries other activities as well.
# 
#   To "convey" a work means any kind of propagation that enables other
# parties to make or receive copies.  Mere interaction with a user through
# a computer network, with no transfer of a copy, is not conveying.
# 
#   An interactive user interface displays "Appropriate Legal Notices"
# to the extent that it includes a convenient and prominently visible
# feature that (1) displays an appropriate copyright notice, and (2)
# tells the user that there is no warranty for the work (except to the
# extent that warranties are provided), that licensees may convey the
# work under this License, and how to view a copy of this License.  If
# the interface presents a list of user commands or options, such as a
# menu, a prominent item in the list meets this criterion.
# 
#   1. Source Code.
# 
#   The "source code" for a work means the preferred form of the work
# for making modifications to it.  "Object code" means any non-source
# form of a work.
# 
#   A "Standard Interface" means an interface that either is an official
# standard defined by a recognized standards body, or, in the case of
# interfaces specified for a particular programming language, one that
# is widely used among developers working in that language.
# 
#   The "System Libraries" of an executable work include anything, other
# than the work as a whole, that (a) is included in the normal form of
# packaging a Major Component, but which is not part of that Major
# Component, and (b) serves only to enable use of the work with that
# Major Component, or to implement a Standard Interface for which an
# implementation is available to the public in source code form.  A
# "Major Component", in this context, means a major essential component
# (kernel, window system, and so on) of the specific operating system
# (if any) on which the executable work runs, or a compiler used to
# produce the work, or an object code interpreter used to run it.
# 
#   The "Corresponding Source" for a work in object code form means all
# the source code needed to generate, install, and (for an executable
# work) run the object code and to modify the work, including scripts to
# control those activities.  However, it does not include the work's
# System Libraries, or general-purpose tools or generally available free
# programs which are used unmodified in performing those activities but
# which are not part of the work.  For example, Corresponding Source
# includes interface definition files associated with source files for
# the work, and the source code for shared libraries and dynamically
# linked subprograms that the work is specifically designed to require,
# such as by intimate data communication or control flow between those
# subprograms and other parts of the work.
# 
#   The Corresponding Source need not include anything that users
# can regenerate automatically from other parts of the Corresponding
# Source.
# 
#   The Corresponding Source for a work in source code form is that
# same work.
# 
#   2. Basic Permissions.
# 
#   All rights granted under this License are granted for the term of
# copyright on the Program, and are irrevocable provided the stated
# conditions are met.  This License explicitly affirms your unlimited
# permission to run the unmodified Program.  The output from running a
# covered work is covered by this License only if the output, given its
# content, constitutes a covered work.  This License acknowledges your
# rights of fair use or other equivalent, as provided by copyright law.
# 
#   You may make, run and propagate covered works that you do not
# convey, without conditions so long as your license otherwise remains
# in force.  You may convey covered works to others for the sole purpose
# of having them make modifications exclusively for you, or provide you
# with facilities for running those works, provided that you comply with
# the terms of this License in conveying all material for which you do
# not control copyright.  Those thus making or running the covered works
# for you must do so exclusively on your behalf, under your direction
# and control, on terms that prohibit them from making any copies of
# your copyrighted material outside their relationship with you.
# 
#   Conveying under any other circumstances is permitted solely under
# the conditions stated below.  Sublicensing is not allowed; section 10
# makes it unnecessary.
# 
#   3. Protecting Users' Legal Rights From Anti-Circumvention Law.
# 
#   No covered work shall be deemed part of an effective technological
# measure under any applicable law fulfilling obligations under article
# 11 of the WIPO copyright treaty adopted on 20 December 1996, or
# similar laws prohibiting or restricting circumvention of such
# measures.
# 
#   When you convey a covered work, you waive any legal power to forbid
# circumvention of technological measures to the extent such circumvention
# is effected by exercising rights under this License with respect to
# the covered work, and you disclaim any intention to limit operation or
# modification of the work as a means of enforcing, against the work's
# users, your or third parties' legal rights to forbid circumvention of
# technological measures.
# 
#   4. Conveying Verbatim Copies.
# 
#   You may convey verbatim copies of the Program's source code as you
# receive it, in any medium, provided that you conspicuously and
# appropriately publish on each copy an appropriate copyright notice;
# keep intact all notices stating that this License and any
# non-permissive terms added in accord with section 7 apply to the code;
# keep intact all notices of the absence of any warranty; and give all
# recipients a copy of this License along with the Program.
# 
#   You may charge any price or no price for each copy that you convey,
# and you may offer support or warranty protection for a fee.
# 
#   5. Conveying Modified Source Versions.
# 
#   You may convey a work based on the Program, or the modifications to
# produce it from the Program, in the form of source code under the
# terms of section 4, provided that you also meet all of these conditions:
# 
#     a) The work must carry prominent notices stating that you modified
#     it, and giving a relevant date.
# 
#     b) The work must carry prominent notices stating that it is
#     released under this License and any conditions added under section
#     7.  This requirement modifies the requirement in section 4 to
#     "keep intact all notices".
# 
#     c) You must license the entire work, as a whole, under this
#     License to anyone who comes into possession of a copy.  This
#     License will therefore apply, along with any applicable section 7
#     additional terms, to the whole of the work, and all its parts,
#     regardless of how they are packaged.  This License gives no
#     permission to license the work in any other way, but it does not
#     invalidate such permission if you have separately received it.
# 
#     d) If the work has interactive user interfaces, each must display
#     Appropriate Legal Notices; however, if the Program has interactive
#     interfaces that do not display Appropriate Legal Notices, your
#     work need not make them do so.
# 
#   A compilation of a covered work with other separate and independent
# works, which are not by their nature extensions of the covered work,
# and which are not combined with it such as to form a larger program,
# in or on a volume of a storage or distribution medium, is called an
# "aggregate" if the compilation and its resulting copyright are not
# used to limit the access or legal rights of the compilation's users
# beyond what the individual works permit.  Inclusion of a covered work
# in an aggregate does not cause this License to apply to the other
# parts of the aggregate.
# 
#   6. Conveying Non-Source Forms.
# 
#   You may convey a covered work in object code form under the terms
# of sections 4 and 5, provided that you also convey the
# machine-readable Corresponding Source under the terms of this License,
# in one of these ways:
# 
#     a) Convey the object code in, or embodied in, a physical product
#     (including a physical distribution medium), accompanied by the
#     Corresponding Source fixed on a durable physical medium
#     customarily used for software interchange.
# 
#     b) Convey the object code in, or embodied in, a physical product
#     (including a physical distribution medium), accompanied by a
#     written offer, valid for at least three years and valid for as
#     long as you offer spare parts or customer support for that product
#     model, to give anyone who possesses the object code either (1) a
#     copy of the Corresponding Source for all the software in the
#     product that is covered by this License, on a durable physical
#     medium customarily used for software interchange, for a price no
#     more than your reasonable cost of physically performing this
#     conveying of source, or (2) access to copy the
#     Corresponding Source from a network server at no charge.
# 
#     c) Convey individual copies of the object code with a copy of the
#     written offer to provide the Corresponding Source.  This
#     alternative is allowed only occasionally and noncommercially, and
#     only if you received the object code with such an offer, in accord
#     with subsection 6b.
# 
#     d) Convey the object code by offering access from a designated
#     place (gratis or for a charge), and offer equivalent access to the
#     Corresponding Source in the same way through the same place at no
#     further charge.  You need not require recipients to copy the
#     Corresponding Source along with the object code.  If the place to
#     copy the object code is a network server, the Corresponding Source
#     may be on a different server (operated by you or a third party)
#     that supports equivalent copying facilities, provided you maintain
#     clear directions next to the object code saying where to find the
#     Corresponding Source.  Regardless of what server hosts the
#     Corresponding Source, you remain obligated to ensure that it is
#     available for as long as needed to satisfy these requirements.
# 
#     e) Convey the object code using peer-to-peer transmission, provided
#     you inform other peers where the object code and Corresponding
#     Source of the work are being offered to the general public at no
#     charge under subsection 6d.
# 
#   A separable portion of the object code, whose source code is excluded
# from the Corresponding Source as a System Library, need not be
# included in conveying the object code work.
# 
#   A "User Product" is either (1) a "consumer product", which means any
# tangible personal property which is normally used for personal, family,
# or household purposes, or (2) anything designed or sold for incorporation
# into a dwelling.  In determining whether a product is a consumer product,
# doubtful cases shall be resolved in favor of coverage.  For a particular
# product received by a particular user, "normally used" refers to a
# typical or common use of that class of product, regardless of the status
# of the particular user or of the way in which the particular user
# actually uses, or expects or is expected to use, the product.  A product
# is a consumer product regardless of whether the product has substantial
# commercial, industrial or non-consumer uses, unless such uses represent
# the only significant mode of use of the product.
# 
#   "Installation Information" for a User Product means any methods,
# procedures, authorization keys, or other information required to install
# and execute modified versions of a covered work in that User Product from
# a modified version of its Corresponding Source.  The information must
# suffice to ensure that the continued functioning of the modified object
# code is in no case prevented or interfered with solely because
# modification has been made.
# 
#   If you convey an object code work under this section in, or with, or
# specifically for use in, a User Product, and the conveying occurs as
# part of a transaction in which the right of possession and use of the
# User Product is transferred to the recipient in perpetuity or for a
# fixed term (regardless of how the transaction is characterized), the
# Corresponding Source conveyed under this section must be accompanied
# by the Installation Information.  But this requirement does not apply
# if neither you nor any third party retains the ability to install
# modified object code on the User Product (for example, the work has
# been installed in ROM).
# 
#   The requirement to provide Installation Information does not include a
# requirement to continue to provide support service, warranty, or updates
# for a work that has been modified or installed by the recipient, or for
# the User Product in which it has been modified or installed.  Access to a
# network may be denied when the modification itself materially and
# adversely affects the operation of the network or violates the rules and
# protocols for communication across the network.
# 
#   Corresponding Source conveyed, and Installation Information provided,
# in accord with this section must be in a format that is publicly
# documented (and with an implementation available to the public in
# source code form), and must require no special password or key for
# unpacking, reading or copying.
# 
#   7. Additional Terms.
# 
#   "Additional permissions" are terms that supplement the terms of this
# License by making exceptions from one or more of its conditions.
# Additional permissions that are applicable to the entire Program shall
# be treated as though they were included in this License, to the extent
# that they are valid under applicable law.  If additional permissions
# apply only to part of the Program, that part may be used separately
# under those permissions, but the entire Program remains governed by
# this License without regard to the additional permissions.
# 
#   When you convey a copy of a covered work, you may at your option
# remove any additional permissions from that copy, or from any part of
# it.  (Additional permissions may be written to require their own
# removal in certain cases when you modify the work.)  You may place
# additional permissions on material, added by you to a covered work,
# for which you have or can give appropriate copyright permission.
# 
#   Notwithstanding any other provision of this License, for material you
# add to a covered work, you may (if authorized by the copyright holders of
# that material) supplement the terms of this License with terms:
# 
#     a) Disclaiming warranty or limiting liability differently from the
#     terms of sections 15 and 16 of this License; or
# 
#     b) Requiring preservation of specified reasonable legal notices or
#     author attributions in that material or in the Appropriate Legal
#     Notices displayed by works containing it; or
# 
#     c) Prohibiting misrepresentation of the origin of that material, or
#     requiring that modified versions of such material be marked in
#     reasonable ways as different from the original version; or
# 
#     d) Limiting the use for publicity purposes of names of licensors or
#     authors of the material; or
# 
#     e) Declining to grant rights under trademark law for use of some
#     trade names, trademarks, or service marks; or
# 
#     f) Requiring indemnification of licensors and authors of that
#     material by anyone who conveys the material (or modified versions of
#     it) with contractual assumptions of liability to the recipient, for
#     any liability that these contractual assumptions directly impose on
#     those licensors and authors.
# 
#   All other non-permissive additional terms are considered "further
# restrictions" within the meaning of section 10.  If the Program as you
# received it, or any part of it, contains a notice stating that it is
# governed by this License along with a term that is a further
# restriction, you may remove that term.  If a license document contains
# a further restriction but permits relicensing or conveying under this
# License, you may add to a covered work material governed by the terms
# of that license document, provided that the further restriction does
# not survive such relicensing or conveying.
# 
#   If you add terms to a covered work in accord with this section, you
# must place, in the relevant source files, a statement of the
# additional terms that apply to those files, or a notice indicating
# where to find the applicable terms.
# 
#   Additional terms, permissive or non-permissive, may be stated in the
# form of a separately written license, or stated as exceptions;
# the above requirements apply either way.
# 
#   8. Termination.
# 
#   You may not propagate or modify a covered work except as expressly
# provided under this License.  Any attempt otherwise to propagate or
# modify it is void, and will automatically terminate your rights under
# this License (including any patent licenses granted under the third
# paragraph of section 11).
# 
#   However, if you cease all violation of this License, then your
# license from a particular copyright holder is reinstated (a)
# provisionally, unless and until the copyright holder explicitly and
# finally terminates your license, and (b) permanently, if the copyright
# holder fails to notify you of the violation by some reasonable means
# prior to 60 days after the cessation.
# 
#   Moreover, your license from a particular copyright holder is
# reinstated permanently if the copyright holder notifies you of the
# violation by some reasonable means, this is the first time you have
# received notice of violation of this License (for any work) from that
# copyright holder, and you cure the violation prior to 30 days after
# your receipt of the notice.
# 
#   Termination of your rights under this section does not terminate the
# licenses of parties who have received copies or rights from you under
# this License.  If your rights have been terminated and not permanently
# reinstated, you do not qualify to receive new licenses for the same
# material under section 10.
# 
#   9. Acceptance Not Required for Having Copies.
# 
#   You are not required to accept this License in order to receive or
# run a copy of the Program.  Ancillary propagation of a covered work
# occurring solely as a consequence of using peer-to-peer transmission
# to receive a copy likewise does not require acceptance.  However,
# nothing other than this License grants you permission to propagate or
# modify any covered work.  These actions infringe copyright if you do
# not accept this License.  Therefore, by modifying or propagating a
# covered work, you indicate your acceptance of this License to do so.
# 
#   10. Automatic Licensing of Downstream Recipients.
# 
#   Each time you convey a covered work, the recipient automatically
# receives a license from the original licensors, to run, modify and
# propagate that work, subject to this License.  You are not responsible
# for enforcing compliance by third parties with this License.
# 
#   An "entity transaction" is a transaction transferring control of an
# organization, or substantially all assets of one, or subdividing an
# organization, or merging organizations.  If propagation of a covered
# work results from an entity transaction, each party to that
# transaction who receives a copy of the work also receives whatever
# licenses to the work the party's predecessor in interest had or could
# give under the previous paragraph, plus a right to possession of the
# Corresponding Source of the work from the predecessor in interest, if
# the predecessor has it or can get it with reasonable efforts.
# 
#   You may not impose any further restrictions on the exercise of the
# rights granted or affirmed under this License.  For example, you may
# not impose a license fee, royalty, or other charge for exercise of
# rights granted under this License, and you may not initiate litigation
# (including a cross-claim or counterclaim in a lawsuit) alleging that
# any patent claim is infringed by making, using, selling, offering for
# sale, or importing the Program or any portion of it.
# 
#   11. Patents.
# 
#   A "contributor" is a copyright holder who authorizes use under this
# License of the Program or a work on which the Program is based.  The
# work thus licensed is called the contributor's "contributor version".
# 
#   A contributor's "essential patent claims" are all patent claims
# owned or controlled by the contributor, whether already acquired or
# hereafter acquired, that would be infringed by some manner, permitted
# by this License, of making, using, or selling its contributor version,
# but do not include claims that would be infringed only as a
# consequence of further modification of the contributor version.  For
# purposes of this definition, "control" includes the right to grant
# patent sublicenses in a manner consistent with the requirements of
# this License.
# 
#   Each contributor grants you a non-exclusive, worldwide, royalty-free
# patent license under the contributor's essential patent claims, to
# make, use, sell, offer for sale, import and otherwise run, modify and
# propagate the contents of its contributor version.
# 
#   In the following three paragraphs, a "patent license" is any express
# agreement or commitment, however denominated, not to enforce a patent
# (such as an express permission to practice a patent or covenant not to
# sue for patent infringement).  To "grant" such a patent license to a
# party means to make such an agreement or commitment not to enforce a
# patent against the party.
# 
#   If you convey a covered work, knowingly relying on a patent license,
# and the Corresponding Source of the work is not available for anyone
# to copy, free of charge and under the terms of this License, through a
# publicly available network server or other readily accessible means,
# then you must either (1) cause the Corresponding Source to be so
# available, or (2) arrange to deprive yourself of the benefit of the
# patent license for this particular work, or (3) arrange, in a manner
# consistent with the requirements of this License, to extend the patent
# license to downstream recipients.  "Knowingly relying" means you have
# actual knowledge that, but for the patent license, your conveying the
# covered work in a country, or your recipient's use of the covered work
# in a country, would infringe one or more identifiable patents in that
# country that you have reason to believe are valid.
# 
#   If, pursuant to or in connection with a single transaction or
# arrangement, you convey, or propagate by procuring conveyance of, a
# covered work, and grant a patent license to some of the parties
# receiving the covered work authorizing them to use, propagate, modify
# or convey a specific copy of the covered work, then the patent license
# you grant is automatically extended to all recipients of the covered
# work and works based on it.
# 
#   A patent license is "discriminatory" if it does not include within
# the scope of its coverage, prohibits the exercise of, or is
# conditioned on the non-exercise of one or more of the rights that are
# specifically granted under this License.  You may not convey a covered
# work if you are a party to an arrangement with a third party that is
# in the business of distributing software, under which you make payment
# to the third party based on the extent of your activity of conveying
# the work, and under which the third party grants, to any of the
# parties who would receive the covered work from you, a discriminatory
# patent license (a) in connection with copies of the covered work
# conveyed by you (or copies made from those copies), or (b) primarily
# for and in connection with specific products or compilations that
# contain the covered work, unless you entered into that arrangement,
# or that patent license was granted, prior to 28 March 2007.
# 
#   Nothing in this License shall be construed as excluding or limiting
# any implied license or other defenses to infringement that may
# otherwise be available to you under applicable patent law.
# 
#   12. No Surrender of Others' Freedom.
# 
#   If conditions are imposed on you (whether by court order, agreement or
# otherwise) that contradict the conditions of this License, they do not
# excuse you from the conditions of this License.  If you cannot convey a
# covered work so as to satisfy simultaneously your obligations under this
# License and any other pertinent obligations, then as a consequence you may
# not convey it at all.  For example, if you agree to terms that obligate you
# to collect a royalty for further conveying from those to whom you convey
# the Program, the only way you could satisfy both those terms and this
# License would be to refrain entirely from conveying the Program.
# 
#   13. Remote Network Interaction; Use with the GNU General Public License.
# 
#   Notwithstanding any other provision of this License, if you modify the
# Program, your modified version must prominently offer all users
# interacting with it remotely through a computer network (if your version
# supports such interaction) an opportunity to receive the Corresponding
# Source of your version by providing access to the Corresponding Source
# from a network server at no charge, through some standard or customary
# means of facilitating copying of software.  This Corresponding Source
# shall include the Corresponding Source for any work covered by version 3
# of the GNU General Public License that is incorporated pursuant to the
# following paragraph.
# 
#   Notwithstanding any other provision of this License, you have
# permission to link or combine any covered work with a work licensed
# under version 3 of the GNU General Public License into a single
# combined work, and to convey the resulting work.  The terms of this
# License will continue to apply to the part which is the covered work,
# but the work with which it is combined will remain governed by version
# 3 of the GNU General Public License.
# 
#   14. Revised Versions of this License.
# 
#   The Free Software Foundation may publish revised and/or new versions of
# the GNU Affero General Public License from time to time.  Such new versions
# will be similar in spirit to the present version, but may differ in detail to
# address new problems or concerns.
# 
#   Each version is given a distinguishing version number.  If the
# Program specifies that a certain numbered version of the GNU Affero General
# Public License "or any later version" applies to it, you have the
# option of following the terms and conditions either of that numbered
# version or of any later version published by the Free Software
# Foundation.  If the Program does not specify a version number of the
# GNU Affero General Public License, you may choose any version ever published
# by the Free Software Foundation.
# 
#   If the Program specifies that a proxy can decide which future
# versions of the GNU Affero General Public License can be used, that proxy's
# public statement of acceptance of a version permanently authorizes you
# to choose that version for the Program.
# 
#   Later license versions may give you additional or different
# permissions.  However, no additional obligations are imposed on any
# author or copyright holder as a result of your choosing to follow a
# later version.
# 
#   15. Disclaimer of Warranty.
# 
#   THERE IS NO WARRANTY FOR THE PROGRAM, TO THE EXTENT PERMITTED BY
# APPLICABLE LAW.  EXCEPT WHEN OTHERWISE STATED IN WRITING THE COPYRIGHT
# HOLDERS AND/OR OTHER PARTIES PROVIDE THE PROGRAM "AS IS" WITHOUT WARRANTY
# OF ANY KIND, EITHER EXPRESSED OR IMPLIED, INCLUDING, BUT NOT LIMITED TO,
# THE IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS FOR A PARTICULAR
# PURPOSE.  THE ENTIRE RISK AS TO THE QUALITY AND PERFORMANCE OF THE PROGRAM
# IS WITH YOU.  SHOULD THE PROGRAM PROVE DEFECTIVE, YOU ASSUME THE COST OF
# ALL NECESSARY SERVICING, REPAIR OR CORRECTION.
# 
#   16. Limitation of Liability.
# 
#   IN NO EVENT UNLESS REQUIRED BY APPLICABLE LAW OR AGREED TO IN WRITING
# WILL ANY COPYRIGHT HOLDER, OR ANY OTHER PARTY WHO MODIFIES AND/OR CONVEYS
# THE PROGRAM AS PERMITTED ABOVE, BE LIABLE TO YOU FOR DAMAGES, INCLUDING ANY
# GENERAL, SPECIAL, INCIDENTAL OR CONSEQUENTIAL DAMAGES ARISING OUT OF THE
# USE OR INABILITY TO USE THE PROGRAM (INCLUDING BUT NOT LIMITED TO LOSS OF
# DATA OR DATA BEING RENDERED INACCURATE OR LOSSES SUSTAINED BY YOU OR THIRD
# PARTIES OR A FAILURE OF THE PROGRAM TO OPERATE WITH ANY OTHER PROGRAMS),
# EVEN IF SUCH HOLDER OR OTHER PARTY HAS BEEN ADVISED OF THE POSSIBILITY OF
# SUCH DAMAGES.
# 
#   17. Interpretation of Sections 15 and 16.
# 
#   If the disclaimer of warranty and limitation of liability provided
# above cannot be given local legal effect according to their terms,
# reviewing courts shall apply local law that most closely approximates
# an absolute waiver of all civil liability in connection with the
# Program, unless a warranty or assumption of liability accompanies a
# copy of the Program in return for a fee.
# 
#                      END OF TERMS AND CONDITIONS
# 
#             How to Apply These Terms to Your New Programs
# 
#   If you develop a new program, and you want it to be of the greatest
# possible use to the public, the best way to achieve this is to make it
# free software which everyone can redistribute and change under these terms.
# 
#   To do so, attach the following notices to the program.  It is safest
# to attach them to the start of each source file to most effectively
# state the exclusion of warranty; and each file should have at least
# the "copyright" line and a pointer to where the full notice is found.
# 
#     naiveproxy-script
#     Copyright (C) 2022  MisakaNo の 小破站
# 
#     This program is free software: you can redistribute it and/or modify
#     it under the terms of the GNU Affero General Public License as published
#     by the Free Software Foundation, either version 3 of the License, or
#     (at your option) any later version.
# 
#     This program is distributed in the hope that it will be useful,
#     but WITHOUT ANY WARRANTY; without even the implied warranty of
#     MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
#     GNU Affero General Public License for more details.
# 
#     You should have received a copy of the GNU Affero General Public License
#     along with this program.  If not, see <https://www.gnu.org/licenses/>.
# 
# Also add information on how to contact you by electronic and paper mail.
# 
#   If your software can interact with users remotely through a computer
# network, you should also make sure that it provides a way for users to
# get its source.  For example, if your program is a web application, its
# interface could display a "Source" link that leads users to an archive
# of the code.  There are many ways you could offer source, and different
# solutions will be better for different programs; see section 13 for the
# specific requirements.
# 
#   You should also get your employer (if you work as a programmer) or school,
# if any, to sign a "copyright disclaimer" for the program, if necessary.
# For more information on this, and how to apply and follow the GNU AGPL, see
# <https://www.gnu.org/licenses/>.
