#!/usr/bin/env bash
# OverTLS standalone installer. Uses upstream binaries, not a new proxy implementation.
# Ubuntu 20.04+ with systemd; x86_64, aarch64, armv7l. See README.md.
set -Eeuo pipefail
umask 077
export LC_ALL=C
VERSION=${OVERTLS_VERSION:-v0.3.18}
REPO=ShadowsocksR-Live/overtls
ETC=/etc/overtls-oneclick
LIB=/usr/local/lib/overtls-oneclick
STATE=/var/lib/overtls-oneclick
MANAGER=/usr/local/sbin/overtls-oneclick
SERVICE=overtls-oneclick
RUNUSER=overtls-oneclick
WORK=''
INSTALLING=0
UPGRADING=0
UPGRADE_BACKUP=''
log() { printf '\n[OverTLS] %s\n' "$*"; }
die() { printf '\nERROR: %s\n' "$*" >&2; exit 1; }
cleanup() {
    local rc=$?
    if (( rc != 0 && UPGRADING == 1 )); then rollback_upgrade; fi
    [ -z "$WORK" ] || rm -rf -- "$WORK"
    if (( rc != 0 && INSTALLING == 1 )); then
        systemctl disable --now "$SERVICE.service" "$SERVICE-web.service" "$SERVICE-renew.timer" 2>/dev/null || true
        printf '\nInstall did not complete. Owned files are retained for diagnosis; run this script with uninstall before retrying. Existing web services were not changed.\n' >&2
    fi
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'printf "Failed at line %s (exit %s).\n" "$LINENO" "$?" >&2' ERR
need_root() { [ "$(id -u)" = 0 ] || die 'Run with sudo bash overtls-setup.sh'; }
ask() {
    local var=$1 label=$2 default=${3:-} __ask_input
    [ -r /dev/tty ] && [ -w /dev/tty ] || die 'An interactive terminal is required. Download the script, then run it with sudo bash.'
    printf '%s' "$label" >/dev/tty
    [ -z "$default" ] || printf ' [%s]' "$default" >/dev/tty
    printf ': ' >/dev/tty
    IFS= read -r __ask_input </dev/tty || die 'Input cancelled.'
    printf -v "$var" '%s' "${__ask_input:-$default}"
}
valid_port() { [[ $1 =~ ^[0-9]{1,5}$ ]] && ((10#$1 >= 1 && 10#$1 <= 65535)); }
free_port() {
    python3 - "$1" <<'PY'
import socket,sys
p=int(sys.argv[1])
for family,addr in [(socket.AF_INET,'0.0.0.0'),(socket.AF_INET6,'::')]:
    s=socket.socket(family)
    try:
        if family==socket.AF_INET6: s.setsockopt(socket.IPPROTO_IPV6,socket.IPV6_V6ONLY,1)
        s.bind((addr,p))
    except OSError as e:
        if family==socket.AF_INET6 and e.errno in (97,99): continue
        sys.exit('TCP port %d unavailable: %s' % (p,e))
    finally: s.close()
PY
}
validate_cert() {
    local cert=$1 key=$2 domain=$3 a b
    [ -r "$cert" ] && [ -r "$key" ] || die 'Certificate or private key is not readable.'
    openssl x509 -in "$cert" -noout -checkend 86400 >/dev/null || die 'Certificate expires in less than 24 hours or is invalid.'
    openssl x509 -in "$cert" -noout -checkhost "$domain" >/dev/null || die 'Certificate does not cover this hostname.'
    # Fail closed for self-signed/Cloudflare Origin CA certificates in direct-client mode.
    openssl verify -purpose sslserver -CAfile /etc/ssl/certs/ca-certificates.crt -untrusted "$cert" "$cert" >/dev/null || die 'Public certificate trust validation failed. Supply a fullchain PEM; Cloudflare Origin CA is not directly trusted by normal clients.'
    a=$(openssl x509 -in "$cert" -pubkey -noout | openssl pkey -pubin -outform DER | sha256sum | cut -d' ' -f1)
    b=$(openssl pkey -in "$key" -passin pass: -pubout -outform DER | sha256sum | cut -d' ' -f1)
    [ "$a" = "$b" ] || die 'Certificate and private key do not match (or key is password-protected).'
}
sync_cert() {
    local cert=$1 key=$2 domain=$3 changed=0
    validate_cert "$cert" "$key" "$domain"
    cmp -s "$cert" "$ETC/fullchain.pem" || changed=1
    cmp -s "$key" "$ETC/privkey.pem" || changed=1
    # Stage the two files first. Managed service restarts after both have been replaced.
    install -o root -g "$RUNUSER" -m 640 "$cert" "$ETC/fullchain.pem.next"
    install -o root -g "$RUNUSER" -m 640 "$key" "$ETC/privkey.pem.next"
    mv -f "$ETC/fullchain.pem.next" "$ETC/fullchain.pem"
    mv -f "$ETC/privkey.pem.next" "$ETC/privkey.pem"
    if ((changed)) && systemctl is-active --quiet "$SERVICE.service"; then
        systemctl restart "$SERVICE.service"
    fi
}
detect_target() {
    case "$(uname -m)" in
        x86_64|amd64) TARGET=x86_64-unknown-linux-musl ;;
        aarch64|arm64) TARGET=aarch64-unknown-linux-musl ;;
        armv7l|armv7*) TARGET=armv7-unknown-linux-musleabihf ;;
        *) die "Unsupported CPU architecture: $(uname -m). Upstream does not supply a compatible binary in this installer." ;;
    esac
}
preflight() {
    [ -r /etc/os-release ] || die 'Cannot identify operating system.'
    # This is a trusted OS-provided configuration file, not remote data.
    local requested_version=$VERSION
    . /etc/os-release
    VERSION=$requested_version
    [ "${ID:-}" = ubuntu ] || die 'This script is for Ubuntu, not derivatives or other distributions.'
    local major=${VERSION_ID%%.*}
    [[ $major =~ ^[0-9]+$ ]] && ((major >= 20)) || die 'Requires Ubuntu 20.04 or newer. EOL repositories and future releases are not guaranteed.'
    [ -d /run/systemd/system ] && command -v systemctl >/dev/null || die 'Requires a running systemd host; not a minimal Docker/WSL/chroot environment.'
    command -v apt-get >/dev/null || die 'apt-get is missing.'
    detect_target
    [[ $VERSION =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || die 'Invalid OVERTLS_VERSION.'
    [ ! -e "$ETC" ] && [ ! -e "$LIB" ] && [ ! -e "$STATE" ] && [ ! -e "$MANAGER" ] || die 'Installation paths already exist. Use status, or uninstall this installation before reinstalling.'
    for f in "$SERVICE.service" "$SERVICE-web.service" "$SERVICE-renew.service" "$SERVICE-renew.timer"; do
        if systemctl cat "$f" >/dev/null 2>&1; then die "Existing systemd unit $f detected; will not overwrite it."; fi
    done
    getent passwd "$RUNUSER" >/dev/null && die "User $RUNUSER already exists; refusing to reuse an unrelated account."
    local self
    self=$(readlink -f -- "${BASH_SOURCE[0]}")
    [ -f "$self" ] || die 'Download this script to a file before running it.'
    SELF=$self
}
download_binary() {
    curl --proto '=https' --tlsv1.2 -fsSL --retry 2 --connect-timeout 15 --max-time 90 \
        "https://api.github.com/repos/$REPO/releases/tags/$VERSION" -o "$WORK/release.json"
    python3 - "$WORK" "$VERSION" "$TARGET" <<'PY'
import json,sys,re
from pathlib import Path
w=Path(sys.argv[1]);version=sys.argv[2];target=sys.argv[3]
j=json.loads((w/'release.json').read_text())
assert j['tag_name']==version and not j.get('draft') and not j.get('prerelease'), 'Release tag is not a stable release'
name='overtls-'+target+'.zip'
a=next((a for a in j.get('assets',[]) if a['name']==name),None)
assert a is not None, 'No upstream binary for this target'
digest=a.get('digest') or ''
assert re.fullmatch(r'sha256:[0-9a-f]{64}',digest), 'Upstream asset has no usable SHA256 digest; refusing unchecked download'
expected='https://github.com/ShadowsocksR-Live/overtls/releases/download/'+version+'/'+name
assert a['browser_download_url']==expected, 'Unexpected download URL'
# Pinned hashes add a second check for the default version.
pins={
'x86_64-unknown-linux-musl':'e549cf874b12079b2d94936a67e55b4a3fe84218e7dd971d5058952bd7b5ceaf',
'aarch64-unknown-linux-musl':'4180ddd4d19a4a22f6899f7ae5a69a531e813bc6a6dc8e60f38c8753ca5254ce',
'armv7-unknown-linux-musleabihf':'d0ee0ca8445f36ca1bf4b4d68376f8f9fe0114c3876d6f23ab0d224bf800910f'}
if version=='v0.3.18': assert digest[7:]==pins[target], 'Pinned checksum mismatch'
(w/'url').write_text(expected);(w/'sha').write_text(digest[7:])
PY
    curl --proto '=https' --tlsv1.2 -fsSL --retry 2 --connect-timeout 15 --max-time 300 \
        "$(cat "$WORK/url")" -o "$WORK/binary.zip"
    python3 - "$WORK" <<'PY'
import hashlib,zipfile,os,sys
from pathlib import Path
w=Path(sys.argv[1]);data=(w/'binary.zip').read_bytes()
assert hashlib.sha256(data).hexdigest()==(w/'sha').read_text(), 'SHA256 mismatch'
with zipfile.ZipFile(w/'binary.zip') as z:
    items=[i for i in z.infolist() if i.filename.rsplit('/',1)[-1]=='overtls-bin' and not i.is_dir()]
    assert len(items)==1 and 0<items[0].file_size<128*1024*1024, 'Unexpected archive contents'
    (w/'overtls-bin').write_bytes(z.read(items[0]))
os.chmod(w/'overtls-bin',0o755)
PY
    "$WORK/overtls-bin" --version || die 'Binary cannot run on this CPU/kernel. No service has been installed.'
}
install_app() {
    preflight
    log 'Standalone installation; does not modify Nginx, SSH, existing certificates, UFW, or cloud firewalls.'
    ask DOMAIN '请输入服务器域名（灰云直连 A 记录，不带 https://）'
    DOMAIN=${DOMAIN,,}
    [[ $DOMAIN =~ ^([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]([a-z0-9-]{0,61}[a-z0-9])?$ ]] && ((${#DOMAIN}<=253)) || die 'Enter a valid ASCII hostname, not an IP address, URL, or wildcard.'
    ask PORT '请输入代理 TLS TCP 端口，回车使用默认值' 9443
    valid_port "$PORT" || die 'Invalid port.'; PORT=$((10#$PORT))
    ask MODE '请选择证书方式：1=自动申请；2=使用已有证书' 1
    [[ $MODE = 1 || $MODE = 2 ]] || die 'Choose 1 or 2.'
    if [ "$MODE" = 1 ]; then
        [ "$PORT" != 80 ] || die 'Port 80 is reserved for ACME HTTP verification.'
        ask EMAIL '请输入申请证书的邮箱'
        [[ $EMAIL =~ ^[^[:space:]@]+@[^[:space:]@]+\.[^[:space:]@]+$ ]] || die 'Invalid email.'
        ask AGREE '是否同意 Lets Encrypt 订户协议？同意请输入 yes' no
        [ "$AGREE" = yes ] || die 'Certificate terms not accepted.'
    else
        ask CERT '请输入 PEM 完整证书链的绝对路径'
        ask KEY '请输入配套未加密 PEM 私钥的绝对路径（不是私钥内容）'
        [[ $CERT = /* && $KEY = /* && $CERT != *$'\n'* && $KEY != *$'\n'* ]] || die 'Use absolute file paths.'
        CERT=$(readlink -f -- "$CERT"); KEY=$(readlink -f -- "$KEY")
    fi
    # This protocol mode uses a secret path, not username/password login.
    local secret_mode secret_first secret_again
    ask secret_mode '访问密钥设置：1=自动生成强密钥；2=手动输入' 1
    case "$secret_mode" in
        1) TUNNEL_SECRET='' ;;
        2)
            printf '请输入访问密钥（至少 24 位，仅字母、数字、下划线和短横线；输入不回显）: ' >/dev/tty
            IFS= read -rs secret_first </dev/tty || die 'Input cancelled.'
            printf '\n请再次输入访问密钥: ' >/dev/tty
            IFS= read -rs secret_again </dev/tty || die 'Input cancelled.'
            printf '\n' >/dev/tty
            [[ $secret_first =~ ^[A-Za-z0-9_-]{24,128}$ ]] || die '密钥须为 24–128 位字母、数字、下划线或短横线。建议使用随机字符串。'
            [ "$secret_first" = "$secret_again" ] || die '两次密钥不一致，已停止。'
            TUNNEL_SECRET=$secret_first
            unset secret_first secret_again
            ;;
        *) die '请选择 1 或 2。' ;;
    esac
    log 'Installing dependencies from configured Ubuntu repositories (no automatic system upgrade).'
    export DEBIAN_FRONTEND=noninteractive
    apt-get update
    apt-get install -y --no-install-recommends ca-certificates curl openssl python3 iproute2 util-linux
    free_port "$PORT"
    BACKEND=$(python3 - "$PORT" <<'PY'
import socket,sys
avoid=int(sys.argv[1])
for p in range(18080,18200):
    if p==avoid: continue
    s=socket.socket()
    try:s.bind(('127.0.0.1',p));print(p);break
    except OSError:continue
    finally:s.close()
else:sys.exit('No free local fallback port')
PY
)
    WORK=$(mktemp -d)
    # Secret never appears in process command-line arguments.
    printf '%s' "$TUNNEL_SECRET" > "$WORK/tunnel-secret"
    unset TUNNEL_SECRET
    download_binary
    if [ "$MODE" = 1 ]; then
        free_port 80 || die 'Automatic certificates require free TCP/80. Existing services will not be stopped. Choose existing-certificate mode instead.'
        apt-get install -y --no-install-recommends certbot
        log 'TCP/80 must be reachable from the Internet; The A record must point to this host; remove stale AAAA records for this IPv4-listener setup. Cloudflare proxy must be DNS-only for this direct deployment.'
        certbot certonly --standalone --preferred-challenges http --non-interactive --agree-tos \
            --email "$EMAIL" --cert-name "overtls-$DOMAIN" -d "$DOMAIN" --keep-until-expiring
        CERT="/etc/letsencrypt/live/overtls-$DOMAIN/fullchain.pem"
        KEY="/etc/letsencrypt/live/overtls-$DOMAIN/privkey.pem"
    fi
    validate_cert "$CERT" "$KEY" "$DOMAIN"
    # Recheck immediately before creating our own service files.
    free_port "$PORT"
    useradd --system --user-group --no-create-home --home-dir "$STATE" --shell /usr/sbin/nologin "$RUNUSER"
    INSTALLING=1
    install -d -o root -g "$RUNUSER" -m 750 "$ETC"
    touch "$ETC/.managed-by-overtls-oneclick"
    install -d -o root -g root -m 755 "$LIB" "$STATE" "$STATE/site"
    install -o root -g root -m 755 "$WORK/overtls-bin" "$LIB/overtls-bin"
    install -o root -g root -m 750 "$SELF" "$MANAGER"
    sync_cert "$CERT" "$KEY" "$DOMAIN"
    python3 - "$DOMAIN" "$PORT" "$BACKEND" "$MODE" "$CERT" "$KEY" "$VERSION" "$WORK/tunnel-secret" <<'PY'
from pathlib import Path
import json,secrets,sys,os
host,port,backend,mode,cert,key,version,secret_file=sys.argv[1:];port=int(port);backend=int(backend)
secret=Path(secret_file).read_text() or secrets.token_urlsafe(32)
tunnel='/'+secret+'/'
server={'remarks':'OverTLS standalone','tunnel_path':tunnel,'server_settings':{'disable_tls':False,'certfile':'/etc/overtls-oneclick/fullchain.pem','keyfile':'/etc/overtls-oneclick/privkey.pem','forward_addr':'http://127.0.0.1:'+str(backend),'listen_host':'0.0.0.0','listen_port':port}}
client={'remarks':host,'tunnel_path':tunnel,'client_settings':{'disable_tls':False,'server_host':host,'server_port':port,'server_domain':host,'dangerous_mode':False,'listen':'mixed://127.0.0.1:1080','listen_host':'127.0.0.1','listen_port':1080,'listen_user':'','listen_password':''}}
etc=Path('/etc/overtls-oneclick')
(etc/'server.json').write_text(json.dumps(server,indent=2)+'\n')
(etc/'client.json').write_text(json.dumps(client,indent=2)+'\n')
(etc/'install.json').write_text(json.dumps({'domain':host,'port':port,'backend':backend,'mode':mode,'source_cert':cert,'source_key':key,'version':version},indent=2)+'\n')
(etc/'client.json').chmod(0o600);(etc/'install.json').chmod(0o600)
Path('/var/lib/overtls-oneclick/site/index.html').write_text('<!doctype html><html lang="en"><meta charset="utf-8"><meta name="viewport" content="width=device-width"><title>Server online</title><h1>Server online</h1><p>HTTPS service is running.</p></html>\n')
PY
    chown root:"$RUNUSER" "$ETC/server.json"
    chmod 640 "$ETC/server.json"
    # The fallback is public content: umask 077 would otherwise leave it unreadable by the service user.
    chmod 644 "$STATE/site/index.html"
    cat >"/etc/systemd/system/$SERVICE-web.service" <<EOF
[Unit]
Description=OverTLS local static fallback
After=network.target
[Service]
User=$RUNUSER
Group=$RUNUSER
ExecStart=/usr/bin/python3 -m http.server $BACKEND --bind 127.0.0.1 --directory $STATE/site
Restart=on-failure
RestartSec=3
NoNewPrivileges=true
PrivateTmp=true
ProtectSystem=strict
ProtectHome=true
RestrictAddressFamilies=AF_UNIX AF_INET AF_INET6
UMask=0077
[Install]
WantedBy=multi-user.target
EOF
    cat >"/etc/systemd/system/$SERVICE.service" <<EOF
[Unit]
Description=OverTLS standalone TLS proxy
Wants=network-online.target $SERVICE-web.service
After=network-online.target $SERVICE-web.service
[Service]
Type=simple
User=$RUNUSER
Group=$RUNUSER
WorkingDirectory=$STATE
ExecStart=$LIB/overtls-bin -r server -c $ETC/server.json -v warn
Restart=on-failure
RestartSec=5
LimitNOFILE=65536
AmbientCapabilities=CAP_NET_BIND_SERVICE
CapabilityBoundingSet=CAP_NET_BIND_SERVICE
NoNewPrivileges=true
PrivateTmp=true
ProtectSystem=strict
ProtectHome=true
RestrictAddressFamilies=AF_UNIX AF_INET AF_INET6
UMask=0077
[Install]
WantedBy=multi-user.target
EOF
    cat >"/etc/systemd/system/$SERVICE-renew.service" <<EOF
[Unit]
Description=Renew and synchronize OverTLS certificate
[Service]
Type=oneshot
ExecStart=$MANAGER renew
UMask=0077
EOF
    cat >"/etc/systemd/system/$SERVICE-renew.timer" <<EOF
[Unit]
Description=Daily OverTLS certificate check
[Timer]
OnCalendar=daily
RandomizedDelaySec=3600
Persistent=true
[Install]
WantedBy=timers.target
EOF
    chmod 644 /etc/systemd/system/"$SERVICE"*.service /etc/systemd/system/"$SERVICE-renew.timer"
    systemctl daemon-reload
    systemctl enable --now "$SERVICE-web.service" "$SERVICE.service" "$SERVICE-renew.timer"
    python3 - "$PORT" <<'PY'
import socket,sys,time
for _ in range(30):
    try:
        with socket.create_connection(('127.0.0.1',int(sys.argv[1])),timeout=1):break
    except OSError:time.sleep(.5)
else:sys.exit('Proxy did not start listening; inspect journalctl -u overtls-oneclick')
PY
    systemctl is-active --quiet "$SERVICE.service" || die 'Proxy service is not active.'
    # Verify local TLS trust, SNI and fallback response without depending on public DNS hairpin routing.
    curl --noproxy '*' --proto '=https' --tlsv1.2 -fsS --max-time 15 \
        --retry 4 --retry-connrefused --retry-delay 1 --resolve "$DOMAIN:$PORT:127.0.0.1" "https://$DOMAIN:$PORT/" -o /dev/null
    INSTALLING=0
    log "Installed $VERSION for $TARGET. Local TLS + fallback checks passed."
    printf 'Server: %s:%s (IPv4 listener)\nClient config: %s/client.json (root-only; contains secret path)\n' "$DOMAIN" "$PORT" "$ETC"
    printf 'Management: sudo overtls-oneclick menu | status | share | upgrade | restart | renew | uninstall\n'
    printf 'Logs: sudo journalctl -u %s -n 80 --no-pager\n' "$SERVICE"
    printf '\nManually allow inbound TCP/%s in your host firewall AND cloud security group.\n' "$PORT"
    [ "$MODE" != 1 ] || printf 'Automatic issuance/renewal also needs inbound TCP/80 and a free local port 80.\n'
    printf 'This script does NOT change firewall rules. External reachability and client connectivity must be tested separately.\n'
    printf 'The tunnel_path is an access credential. Never publish client.json on your blog.\n'
    printf '\n以下为完整 JSON 配置，已保存到 %s/config.json；含访问密钥，请勿公开：\n' "$ETC"
    export_json
}
require_install() { [ -f "$ETC/.managed-by-overtls-oneclick" ] || die 'No managed installation found.'; }
export_json() {
    require_install
    python3 - "$ETC" <<'PYJSON'
import json, os, sys, tempfile
from pathlib import Path
base=Path(sys.argv[1])
server=json.loads((base/'server.json').read_text())
client=json.loads((base/'client.json').read_text())
# Preserve the modern listen URI and add legacy fields for older OverTLS clients.
from urllib.parse import urlsplit,unquote
settings=client['client_settings']
listen_uri=settings.get('listen')
if listen_uri:
    parsed=urlsplit(listen_uri)
    settings['listen_host']=parsed.hostname or '127.0.0.1'
    settings['listen_port']=parsed.port or 1080
    settings['listen_user']=unquote(parsed.username or '')
    settings['listen_password']=unquote(parsed.password or '')
else:
    settings.setdefault('listen_host','127.0.0.1')
    settings.setdefault('listen_port',1080)
    settings.setdefault('listen_user','')
    settings.setdefault('listen_password','')
if server.get('tunnel_path') != client.get('tunnel_path'):
    raise SystemExit('Server/client tunnel paths differ; refusing to export inconsistent configuration.')
result={
    'tunnel_path':server['tunnel_path'],
    'server_settings':server['server_settings'],
    'client_settings':client['client_settings'],
}
text=json.dumps(result,ensure_ascii=False,indent=2)+'\n'
fd,name=tempfile.mkstemp(prefix='.config-export-',dir=str(base))
try:
    with os.fdopen(fd,'w') as f:
        os.fchmod(f.fileno(),0o600)
        f.write(text)
    os.replace(name,str(base/'config.json'))
finally:
    if os.path.exists(name): os.unlink(name)
sys.stdout.write(text)
PYJSON
}
renew_app() {
    require_install
    exec 9>/run/lock/overtls-oneclick-renew.lock
    flock -n 9 || { log 'Certificate check already running.'; return 0; }
    local values domain mode cert key
    mapfile -t values < <(python3 - "$ETC/install.json" <<'PY'
import json,sys
j=json.load(open(sys.argv[1]));print(j['domain']);print(j['mode']);print(j['source_cert']);print(j['source_key'])
PY
)
    [ "${#values[@]}" = 4 ] || die 'Invalid install metadata.'
    domain=${values[0]};mode=${values[1]};cert=${values[2]};key=${values[3]}
    if [ "$mode" = 1 ]; then
        certbot renew --cert-name "overtls-$domain" --quiet
    fi
    sync_cert "$cert" "$key" "$domain"
    log 'Certificate validation/synchronization complete.'
}
uninstall_app() {
    require_install
    local answer
    ask answer '确认卸载本脚本安装的程序和配置副本？确认请输入 yes' no
    [ "$answer" = yes ] || die 'Cancelled.'
    systemctl disable --now "$SERVICE-renew.timer" "$SERVICE.service" "$SERVICE-web.service" || true
    systemctl stop "$SERVICE-renew.service" 2>/dev/null || true
    rm -f /etc/systemd/system/"$SERVICE.service" /etc/systemd/system/"$SERVICE-web.service" /etc/systemd/system/"$SERVICE-renew.service" /etc/systemd/system/"$SERVICE-renew.timer"
    systemctl daemon-reload
    rm -rf -- "$ETC" "$LIB" "$STATE"
    rm -f -- "$MANAGER"
    userdel "$RUNUSER" || true
    log 'Removed managed files. Original certificates/keys, Lets Encrypt account/certificate records, installed apt packages and firewall rules were retained.'
}
update_manager() {
    local source_file
    source_file=$(readlink -f -- "${BASH_SOURCE[0]}")
    install -o root -g root -m 750 "$source_file" "$MANAGER.next"
    mv -f "$MANAGER.next" "$MANAGER"
}
rollback_upgrade() {
    printf '\n[OverTLS] 升级未完成，正在尝试恢复升级前的核心和元数据……\n' >&2
    if [ -n "$UPGRADE_BACKUP" ] && [ -f "$UPGRADE_BACKUP/overtls-bin" ]; then
        if cp -p "$UPGRADE_BACKUP/overtls-bin" "$LIB/overtls-bin.rollback" && mv -f "$LIB/overtls-bin.rollback" "$LIB/overtls-bin"; then
            if [ -f "$UPGRADE_BACKUP/install.json" ]; then cp -p "$UPGRADE_BACKUP/install.json" "$ETC/install.json" || true; fi
            if [ -f "$UPGRADE_BACKUP/manager" ]; then cp -p "$UPGRADE_BACKUP/manager" "$MANAGER" || true; fi
            if systemctl restart "$SERVICE.service"; then
                printf '[OverTLS] 已恢复旧核心并发出启动请求，请用 status 检查。\n' >&2
            else
                printf '[OverTLS] 旧核心已恢复，但服务启动失败，请查看日志。\n' >&2
            fi
        else
            printf '[OverTLS] 自动恢复文件失败，请保留备份并手动恢复：%s\n' "$UPGRADE_BACKUP" >&2
        fi
    fi
    UPGRADING=0
}
upgrade_app() {
    require_install
    detect_target
    systemctl is-active --quiet "$SERVICE.service" || die '当前代理未运行，请先排查并恢复服务，再执行升级。'
    WORK=$(mktemp -d)
    local current_version reply http_status relation
    current_version=$("$LIB/overtls-bin" --version | head -n 1)
    if [ -z "${OVERTLS_VERSION:-}" ]; then
        log '正在检查官方最新稳定版本……'
        if http_status=$(curl --proto '=https' --tlsv1.2 -sSL --retry 2 --connect-timeout 15 --max-time 90 \
            "https://api.github.com/repos/$REPO/releases/latest" -o "$WORK/latest.json" -w '%{http_code}'); then
            case "$http_status" in
                200) ;;
                403|429) printf '[OverTLS] 暂时无法检查更新：GitHub 接口拒绝请求或限流（HTTP %s）。现有服务未改动，请稍后重试。\n' "$http_status" >&2; return 1 ;;
                404) printf '[OverTLS] 暂时无法检查更新：官方版本接口返回 404；这不表示当前已是最新版。现有服务未改动。\n' >&2; return 1 ;;
                *) printf '[OverTLS] 暂时无法检查更新：接口返回 HTTP %s。现有服务未改动。\n' "$http_status" >&2; return 1 ;;
            esac
        else
            printf '[OverTLS] 无法连接官方更新接口，请检查网络或稍后重试。现有服务未改动。\n' >&2
            return 1
        fi
        if VERSION=$(python3 - "$WORK/latest.json" <<'PYVER'
import json,re,sys
try:
    j=json.load(open(sys.argv[1]));v=j['tag_name']
    if j.get('draft') or j.get('prerelease') or not re.fullmatch(r'v\d+\.\d+\.\d+',v):
        raise ValueError('Invalid stable release')
    print(v)
except (OSError,ValueError,KeyError,TypeError):
    sys.exit(1)
PYVER
); then
            :
        else
            printf '[OverTLS] 更新接口响应无效，无法确认最新版本。现有服务未改动。\n' >&2
            return 1
        fi
    else
        VERSION=$OVERTLS_VERSION
    fi
    [[ $VERSION =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || die 'Invalid target version.'
    if relation=$(python3 - "$current_version" "$VERSION" <<'PYCMP'
import re,sys
m=re.search(r'\bovertls\s+v?(\d+)\.(\d+)\.(\d+)',sys.argv[1])
n=re.fullmatch(r'v(\d+)\.(\d+)\.(\d+)',sys.argv[2])
if not m or not n: sys.exit(1)
a=tuple(map(int,m.groups()));b=tuple(map(int,n.groups()))
print('equal' if a==b else 'newer' if b>a else 'older')
PYCMP
); then
        :
    else
        printf '[OverTLS] 无法识别当前核心版本，未执行升级。请提供不含密钥的 --version 输出。\n' >&2
        return 1
    fi
    printf '\n当前核心：%s\n检查版本：%s\n' "$current_version" "$VERSION"
    case "$relation" in
        equal)
            if [ -n "${OVERTLS_VERSION:-}" ]; then log '当前已是指定版本，无需升级。';
            else log '你使用的是最新版本，没有可用的升级。'; fi
            return 0 ;;
        older) log '当前版本高于查询到的版本，没有可用的升级；不会自动降级。'; return 0 ;;
        newer) log "发现可用的新版本：$VERSION" ;;
    esac
    printf '升级会保留配置、域名、端口、证书和访问密钥；服务重启会短暂断开连接。\n'
    printf '客户端与新核心的协议兼容性需另行验证，本机健康检查无法保证客户端可用。\n'
    ask reply '确认下载并升级到上述版本？确认请输入 yes' no
    if [ "$reply" != yes ]; then log '已取消升级。'; return 0; fi
    download_binary
    UPGRADE_BACKUP="/var/backups/overtls-oneclick/upgrade-$(date -u +%Y%m%dT%H%M%SZ)-$$"
    install -d -o root -g root -m 700 /var/backups/overtls-oneclick "$UPGRADE_BACKUP"
    cp -p "$LIB/overtls-bin" "$UPGRADE_BACKUP/overtls-bin"
    cp -p "$ETC/install.json" "$UPGRADE_BACKUP/install.json"
    cp -a "$ETC" "$UPGRADE_BACKUP/config"
    if [ -f "$MANAGER" ]; then cp -p "$MANAGER" "$UPGRADE_BACKUP/manager"; fi
    UPGRADING=1
    install -o root -g root -m 755 "$WORK/overtls-bin" "$LIB/overtls-bin.next"
    mv -f "$LIB/overtls-bin.next" "$LIB/overtls-bin"
    systemctl restart "$SERVICE.service"
    local check_values domain port
    mapfile -t check_values < <(python3 - "$ETC/install.json" <<'PYCONF'
import json,sys
j=json.load(open(sys.argv[1]));print(j['domain']);print(j['port'])
PYCONF
)
    [ "${#check_values[@]}" = 2 ] || die '安装元数据损坏。'
    domain=${check_values[0]};port=${check_values[1]}
    curl --noproxy '*' --proto '=https' --tlsv1.2 -fsS --max-time 15 \
        --retry 6 --retry-connrefused --retry-delay 1 \
        --resolve "$domain:$port:127.0.0.1" "https://$domain:$port/" -o /dev/null
    systemctl is-active --quiet "$SERVICE.service"
    python3 - "$ETC/install.json" "$VERSION" <<'PYMETA'
from pathlib import Path
import json,sys
p=Path(sys.argv[1]);j=json.loads(p.read_text());j['version']=sys.argv[2]
tmp=p.with_name('install.json.next');tmp.write_text(json.dumps(j,indent=2)+'\n');tmp.chmod(0o600);tmp.replace(p)
PYMETA
    update_manager
    UPGRADING=0
    log "服务端已升级到 $VERSION；本机 TLS 检查通过。备份：$UPGRADE_BACKUP"
    printf '请再从实际客户端测试连接。备份包含旧凭据，不要公开。\n'
}
show_menu() {
    # Snapshot allows another action to replace/delete the installed manager safely.
    WORK=$(mktemp -d)
    local runner="$WORK/menu-runner.sh" choice result action
    cp -- "$(readlink -f -- "${BASH_SOURCE[0]}")" "$runner"
    chmod 700 "$runner"
    while true; do
        printf '\n================================\n      OverTLS 管理菜单\n================================\n'
        if [ -f "$ETC/.managed-by-overtls-oneclick" ]; then
            printf '安装记录：已存在（是否运行可用 status 检查）\n'
        else
            printf '安装记录：未安装\n'
        fi
        printf '\n  1. 安装 OverTLS\n  2. 卸载 OverTLS\n  3. 查看配置（JSON，含密钥）\n  4. 升级服务端\n  5. 退出\n\n'
        ask choice '请输入选项 1–5' 5
        case "$choice" in
            1) action=install ;;
            2) action=uninstall ;;
            3) action=share ;;
            4) action=upgrade ;;
            5) printf '已退出。\n'; return 0 ;;
            *) printf '无效选项，请输入 1–5。\n'; continue ;;
        esac
        # Keep child errexit active: do not invoke shell functions in an if condition.
        # The child handles its own EXIT rollback; this menu survives action failure.
        if bash "$runner" "$action"; then
            printf '\n操作结束，返回菜单。\n'
        else
            result=$?
            printf '\n本次操作失败或已取消（退出码 %s），请查看上方提示。\n' "$result"
        fi
    done
}
usage() {
    cat <<'EOF'
OverTLS standalone installer
  sudo bash overtls-setup.sh            Open interactive menu (default)
  sudo bash overtls-setup.sh install    Interactive install
  sudo overtls-oneclick                 Open installed management menu
  sudo overtls-oneclick upgrade         Upgrade core with backup/health-check rollback
  sudo overtls-oneclick status         Service status and listening ports
  sudo overtls-oneclick share          Show combined server/client JSON (secret)
  sudo overtls-oneclick restart        Restart proxy + local fallback
  sudo overtls-oneclick renew          Renew/synchronize certificate
  sudo overtls-oneclick uninstall      Remove only this installation
  bash overtls-setup.sh help           Show help, no root needed

Scope: Ubuntu 20.04+ with running systemd and working official apt repos;
x86_64/ARM64/ARMv7, only where upstream binaries and kernel are compatible.
Not all Ubuntu releases or CPU models are guaranteed. No firewall auto-edits.
Default TLS TCP port for new installations: 9443 (can be changed at prompt).
Existing installations keep their configured port; upgrading does not migrate it.
Default pinned release: v0.3.18. Override with OVERTLS_VERSION=vX.Y.Z;
other releases are not regression-tested and require an upstream SHA256 digest.
EOF
}
TITLE='OverTLS协议安装脚本（由 孤海独舟 制作）'
SITE='www.94042494.xyz'
main() {
    local action=${1:-menu}
    printf '\n\033[1;32m=== %s ===\033[0m\n\033[0;32m%s\033[0m\n' "$TITLE" "$SITE"
    case "$action" in help|-h|--help) usage; return;; esac
    need_root
    case "$action" in
        menu) show_menu ;;
        install) install_app ;;
        upgrade|update) upgrade_app ;;
        status) require_install; systemctl --no-pager --full status "$SERVICE.service" "$SERVICE-web.service" "$SERVICE-renew.timer" || true; ss -lntp ;;
        share|config) export_json ;;
        restart) require_install; systemctl restart "$SERVICE-web.service" "$SERVICE.service" ;;
        renew) renew_app ;;
        uninstall) uninstall_app ;;
        *) die 'Unknown command. Use help.' ;;
    esac
}
# The guard allows function-level offline tests without running installation.
if [[ ${BASH_SOURCE[0]} = "$0" ]]; then main "$@"; fi
