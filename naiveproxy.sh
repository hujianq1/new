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
