#!/usr/bin/env bash
# Karakeep private collection installer. Revision 1.2: UTF-8 Python prompts; retains guarded resume.
set -Eeuo pipefail
umask 077
export LC_ALL=C
# Keep command parsing stable, but use UTF-8 for Python input and /dev/tty password prompts.
export PYTHONUTF8=1
APP=/opt/personal-collection
MANAGER=/usr/local/sbin/collection-menu
NGINXCONF=/etc/nginx/sites-available/personal-collection
NGINXLINK=/etc/nginx/sites-enabled/personal-collection
ACME=/var/www/personal-collection-acme
HOOK=/etc/letsencrypt/renewal-hooks/deploy/65-personal-collection
APPVERSION=0.36.0
WORK=''
INSTALLING=0
NGINX_ADDED=0
BACKUP_SERVICES=()
log(){ printf '\n[个人收藏库] %s\n' "$*"; }
die(){ printf '\n错误：%s\n' "$*" >&2; exit 1; }
ask(){
    local _name=$1 _label=$2 _default=${3:-} _value
    printf '%s' "$_label" >/dev/tty
    [ -z "$_default" ] || printf ' [%s]' "$_default" >/dev/tty
    printf ': ' >/dev/tty
    IFS= read -r _value </dev/tty || die '已取消输入。'
    printf -v "$_name" '%s' "${_value:-$_default}"
}
local_docker(){
    local endpoint
    endpoint=${DOCKER_HOST:-}
    if [ -z "$endpoint" ]; then endpoint=$(docker context inspect --format '{{.Endpoints.docker.Host}}') || return 1;fi
    case "$endpoint" in unix:///var/run/docker.sock|unix:///run/docker.sock) return 0;;*) printf '仅支持本机标准rootful Docker socket，不操作远程/自定义Docker上下文。\n' >&2;return 1;;esac
}
compose(){ local_docker || return 1;docker compose --project-name personal-collection --project-directory "$APP" --env-file "$APP/.env" -f "$APP/compose.yaml" "$@"; }
cleanup(){
    local rc=$?
    if ((rc!=0 && INSTALLING==1)); then
        if [ -f "$APP/compose.yaml" ]; then
            compose logs --no-color --tail 120 >"$APP/last-install.log" 2>&1 || true
            chmod 600 "$APP/last-install.log" 2>/dev/null || true
            compose stop --timeout 30 >/dev/null 2>&1 || true
        fi
        if ((NGINX_ADDED==1)); then
            rm -f -- "$NGINXLINK" "$NGINXCONF"
            if nginx -t; then systemctl reload nginx || true; fi
        fi
        printf '\n安装未完成，已尝试停止本项目容器并撤下新增站点；数据及配置保留，诊断日志在应用目录last-install.log（可能含私人信息）。请用新版菜单7继续未完成安装，不要删除目录或重复选择全新安装。\n' >&2
    fi
    if ((${#BACKUP_SERVICES[@]})); then compose start "${BACKUP_SERVICES[@]}" >/dev/null 2>&1 || printf '备份中断后重启原运行服务失败，请手动检查。\n' >&2;fi
    [ -z "$WORK" ] || rm -rf -- "$WORK"
}
trap cleanup EXIT
trap 'printf "操作在第%s行失败（退出码%s）。\n" "$LINENO" "$?" >&2' ERR
trap 'exit 130' INT
trap 'exit 143' TERM
lock_action(){ exec 9>/run/lock/personal-collection.lock;flock -n 9 || die '另一个收藏库管理任务正在运行。'; }
platform(){
    local ID VERSION_ID UBUNTU_CODENAME VERSION_CODENAME
    [ -r /etc/os-release ] || die '无法识别操作系统。'
    . /etc/os-release
    [ "$ID" = ubuntu ] || die '仅面向Ubuntu，不自动修改其他系统。'
    CODENAME=${UBUNTU_CODENAME:-${VERSION_CODENAME:-}}
    [[ $CODENAME =~ ^[a-z]+$ ]] || die '无法读取Ubuntu发行代号。'
    [ -d /run/systemd/system ] || die '需要systemd主机；不支持普通无特权容器。'
    case "$(uname -m)" in x86_64) ARCH=amd64;;aarch64|arm64) ARCH=arm64;;*) die '仅支持64位x86_64及ARM64，不支持32位ARM或i386。';;esac
    log "Ubuntu ${VERSION_ID:-未知} / $ARCH。按实际依赖检测，不代表所有历史/未来版本都已验证。"
    for cmd in python3 ss curl openssl tar flock apt-get dpkg; do
        command -v "$cmd" >/dev/null || die "缺少 $cmd。请先安装Ubuntu基础工具：apt-get update && apt-get install -y python3 iproute2 curl openssl tar util-linux ca-certificates"
    done
    python3 -c 'import sys;raise SystemExit(sys.version_info<(3,8))' || die '需要Python3.8或更新版本；不自动替换系统Python，请升级系统或自行配置后再运行。'
}
require_install(){ [ -f "$APP/.managed" ] && [ -f "$APP/install.json" ] || die '没有本脚本的安装记录，不接管其他Karakeep部署。'; }
load_config(){
    require_install
    local -a rows
    mapfile -t rows < <(python3 - "$APP/install.json" <<'PY'
import json,sys
j=json.load(open(sys.argv[1]))
for k in ['domain','https_port','backend_port','url']: print(j[k])
PY
)
    [ "${#rows[@]}" = 4 ] || die '安装记录损坏。'
    DOMAIN=${rows[0]};HTTPSPORT=${rows[1]};BACKEND=${rows[2]};URL=${rows[3]}
    validate_domain "$DOMAIN";validate_port "$HTTPSPORT";validate_port "$BACKEND"
    [[ $URL = "https://$DOMAIN" || $URL = "https://$DOMAIN:$HTTPSPORT" ]] || die '安装记录中的网址异常。'
}
validate_domain(){ [[ $1 =~ ^([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]([a-z0-9-]{0,61}[a-z0-9])?$ ]] && ((${#1}<=253)) || die '需要有效域名，不带协议、端口和路径。'; }
validate_port(){ [[ $1 =~ ^[1-9][0-9]{0,4}$ ]] && (( $1==443 || ($1>=1024 && $1<=65535) )) || die '端口需为443或1024–65535。'; }
port_free(){
    python3 - "$1" <<'PY'
import socket,sys
p=int(sys.argv[1])
for af,host in [(socket.AF_INET,'0.0.0.0'),(socket.AF_INET6,'::')]:
    s=socket.socket(af)
    try:
        if af==socket.AF_INET6:s.setsockopt(socket.IPPROTO_IPV6,socket.IPV6_V6ONLY,1)
        s.bind((host,p))
    except OSError as e:
        if af==socket.AF_INET6 and e.errno in (97,99):continue
        sys.exit(1)
    finally:s.close()
PY
}
port443_status(){
    python3 - <<'PY'
import os,re,subprocess
try:
    lines=subprocess.run(['ss','-H','-lntp','sport = :443'],capture_output=True,text=True,check=True).stdout.strip().splitlines()
    if not lines:print('FREE');raise SystemExit
    master=int(subprocess.run(['systemctl','show','nginx.service','--property=MainPID','--value'],capture_output=True,text=True,check=True).stdout.strip())
    if master<=0:print('OTHER');raise SystemExit
    exe=os.readlink('/proc/%d/exe'%master)
    def belongs(pid):
        if os.readlink('/proc/%d/exe'%pid)!=exe:return False
        seen=set()
        while pid>1 and pid not in seen:
            if pid==master:return True
            seen.add(pid);pid=int(open('/proc/%d/stat'%pid).read().rsplit(')',1)[1].split()[1])
        return False
    for line in lines:
        pids=[int(x) for x in re.findall(r'pid=(\d+)',line)]
        if not pids:print('UNKNOWN');raise SystemExit
        if not all(belongs(p) for p in pids):print('OTHER');raise SystemExit
    print('NGINX')
except (OSError,ValueError,subprocess.SubprocessError):print('UNKNOWN')
PY
}
port_notice(){ log '注意：9443／10443不属于普通Cloudflare橙云通用支持的HTTPS端口，可能需要DNS-only灰云直连。自选端口也需核对支持情况；443和8443通常可用。'; }
select_ports(){
    local status candidate suggested=''
    status=$(port443_status)
    log '检查443、8443、9443、10443占用，不停止任何程序：'
    case "$status" in
      FREE) printf '443：空闲。\n';suggested=443;;
      NGINX) printf '443：当前nginx.service占用，可按域名共用。\n';suggested=443;ss -H -lntp 'sport = :443';;
      OTHER|UNKNOWN) printf '443：其他程序占用或归属不明，避开。\n';ss -H -lntp 'sport = :443' || true;;
      *) die '端口检测失败。';;
    esac
    for candidate in 8443 9443 10443; do
        if port_free "$candidate"; then
            printf '%s：空闲。\n' "$candidate";[ -n "$suggested" ] || suggested=$candidate
        else
            printf '%s：已占用或不可用。\n' "$candidate";ss -H -lntp "sport = :$candidate" || true
        fi
    done
    port_notice
    if [ -n "$suggested" ]; then log "推荐端口：$suggested";else log '候选均不可用，请手动输入空闲高端口。';fi
    while true; do
        ask HTTPSPORT '请选择HTTPS端口' "$suggested";validate_port "$HTTPSPORT"
        if [ "$HTTPSPORT" = 443 ]; then
            status=$(port443_status)
            if [ "$status" = NGINX ] || { [ "$status" = FREE ] && port_free 443; }; then break;fi
        elif port_free "$HTTPSPORT"; then break;fi
        log '该端口不可用，请另选；不会抢占。';suggested=''
    done
    BACKEND=''
    for candidate in 3210 3211 3212 3213 3214; do
        if [ "$candidate" != "$HTTPSPORT" ] && port_free "$candidate"; then BACKEND=$candidate;break;fi
    done
    [ -n "$BACKEND" ] || die '本机后端3210–3214均被占用，未作更改，请人工调整。'
    URL="https://$DOMAIN";[ "$HTTPSPORT" = 443 ] || URL="$URL:$HTTPSPORT"
}
recheck_ports(){
    if [ "$HTTPSPORT" = 443 ]; then
        local status;status=$(port443_status)
        [ "$status" = NGINX ] || { [ "$status" = FREE ] && port_free 443; } || die '443占用状态变化，请停止后重新规划。'
    else port_free "$HTTPSPORT" || die '所选HTTPS端口已被占用。';fi
    port_free "$BACKEND" || die '后端端口已被占用。'
}
verify_nginx(){
    python3 - <<'PYNGINX'
import subprocess,re,sys
s=subprocess.run(['nginx','-v'],capture_output=True,text=True,check=True)
m=re.search(r'nginx/(\d+)\.(\d+)',s.stdout+s.stderr)
if not m or tuple(map(int,m.groups()))<(1,18):sys.exit('需要原生Nginx1.18或更新版本；不自动升级既有网站的Nginx。')
PYNGINX
}
check_domain_conflict(){
    nginx -t
    nginx -T >"$WORK/nginx-effective.txt" 2>"$WORK/nginx-check.txt"
    python3 - "$WORK/nginx-effective.txt" "$DOMAIN" <<'PY'
import sys,shlex,fnmatch
text=open(sys.argv[1]).read();domain=sys.argv[2]
l=shlex.shlex(text,posix=True,punctuation_chars=';{}');l.whitespace_split=True;l.commenters='#'
tokens=[p for t in l for p in (list(t) if all(c in ';{}' for c in t) else [t])]
for i,t in enumerate(tokens):
    if t!='server_name':continue
    for name in tokens[i+1:]:
        if name==';':break
        name=name.lower()
        if name.startswith('~') or '$' in name:sys.exit('存在正则/动态server_name，需要人工核对后适配，不自动覆盖。')
        if domain==name or fnmatch.fnmatchcase(domain,name) or (name.startswith('.') and (domain==name[1:] or domain.endswith(name))):sys.exit('域名与现有站点冲突：'+name)
PY
}
verify_docker(){
    local version major
    local_docker || die '请切换到本机标准Docker上下文。'
    version=$(docker version --format '{{.Server.Version}}');major=${version%%.*}
    [[ $major =~ ^[0-9]+$ ]] && ((major>=28)) || die '本脚本要求Docker Engine 28或更新，以采用已修复的回环端口隔离行为；请先规划升级已有Docker，不会自动替换。'
    docker compose version >/dev/null 2>&1 || die '需要Docker Compose v2或更新的插件。'
}
ensure_docker(){
    if command -v docker >/dev/null; then
        docker info >/dev/null 2>&1 || die '已有Docker不可用，不自动重启/替换。'
        docker compose version >/dev/null 2>&1 || die '已有Docker缺少Compose v2插件，请先按Docker官方说明补齐；不自动替换已有Docker。'
        verify_docker
        return
    fi
    local p
    for p in docker.io docker-ce containerd containerd.io podman-docker; do
        if dpkg-query -W -f='${Status}' "$p" 2>/dev/null | grep -qx 'install ok installed'; then die '已有容器运行时包但docker不可用，不自动替换或卸载，请人工处理。';fi
    done
    if grep -RqsE 'download\.docker\.com/linux/ubuntu' /etc/apt/sources.list /etc/apt/sources.list.d 2>/dev/null; then die '已有Docker软件源但docker不可用，请先人工修复，不叠加软件源。';fi
    log '安装Docker官方Ubuntu仓库软件包，不使用curl | sh，不映射旧Ubuntu到其他发行代号。'
    for p in /etc/apt/keyrings/personal-collection-docker.asc /etc/apt/sources.list.d/personal-collection-docker.list; do
        [ ! -e "$p" ] && [ ! -L "$p" ] || die "Docker仓库路径已存在：$p；请核对后处理。"
    done
    curl --proto '=https' --tlsv1.2 -fsSL --max-time 30 "https://download.docker.com/linux/ubuntu/dists/$CODENAME/Release" -o "$WORK/docker-Release" || die 'Docker官方仓库不支持此Ubuntu发行代号或网络不可达；不会强行套用其他系统仓库。'
    install -d -m 755 /etc/apt/keyrings
    curl --proto '=https' --tlsv1.2 -fsSL --max-time 30 https://download.docker.com/linux/ubuntu/gpg -o "$WORK/docker.asc"
    local fingerprint
    fingerprint=$(gpg --show-keys --with-colons "$WORK/docker.asc" | awk -F: '$1=="fpr" {print $10;exit}')
    [ "$fingerprint" = 9DC858229FC7DD38854AE2D88D81803C0EBFCD88 ] || die 'Docker仓库签名公钥指纹与预期不符。'
    install -m 644 "$WORK/docker.asc" /etc/apt/keyrings/personal-collection-docker.asc
    printf 'deb [arch=%s signed-by=/etc/apt/keyrings/personal-collection-docker.asc] https://download.docker.com/linux/ubuntu %s stable\n' "$ARCH" "$CODENAME" >/etc/apt/sources.list.d/personal-collection-docker.list
    apt-get update
    apt-get install -y --no-install-recommends docker-ce docker-ce-cli containerd.io docker-compose-plugin
    systemctl enable --now docker
    docker info >/dev/null;docker compose version;verify_docker
}
pin_image(){
    local ref=$1 output=$2
    log "拉取官方镜像 $ref（linux/$ARCH）；镜像会占用磁盘空间。"
    docker pull --platform "linux/$ARCH" "$ref"
    [ "$(docker image inspect --format '{{.Os}}/{{.Architecture}}' "$ref")" = "linux/$ARCH" ] || die '镜像操作系统/架构与主机不匹配。'
    printf '%s\n' "$ref" >"$output"
    grep -Eq '^[a-zA-Z0-9./_:-]+@sha256:[a-f0-9]{64}$' "$output" || die '镜像引用没有固定内容摘要，拒绝继续。'
}
render_compose(){
    python3 - "$APP" "$BACKEND" "$WEBIMAGE" "$CHROMEIMAGE" "$MEILIIMAGE" <<'PY'
from pathlib import Path
import json,sys
p=Path(sys.argv[1]);port=int(sys.argv[2]);web,chrome,meili=sys.argv[3:]
# JSON is valid YAML; quote all interpolated values safely.
j={'services':{
'web':{'image':web,'restart':'unless-stopped','env_file':['.env'],'ports':[f'127.0.0.1:{port}:3000'],'volumes':['./data:/data'],'environment':{'DATA_DIR':'/data','MEILI_ADDR':'http://meilisearch:7700','BROWSER_WEB_URL':'http://chrome:9222'},'depends_on':['chrome','meilisearch'],'logging':{'driver':'json-file','options':{'max-size':'10m','max-file':'3'}}},
'chrome':{'image':chrome,'restart':'unless-stopped','init':True,'shm_size':'256mb','command':['--disable-gpu','--disable-dev-shm-usage','--hide-scrollbars','--disable-blink-features=AutomationControlled','--window-size=1440,900'],'logging':{'driver':'json-file','options':{'max-size':'10m','max-file':'3'}}},
'meilisearch':{'image':meili,'restart':'unless-stopped','environment':{'MEILI_MASTER_KEY':'${MEILI_MASTER_KEY}','MEILI_NO_ANALYTICS':'true','MEILI_ENV':'production'},'volumes':['./search:/meili_data'],'logging':{'driver':'json-file','options':{'max-size':'10m','max-file':'3'}}}
}}
(p/'compose.yaml').write_text(json.dumps(j,indent=2)+'\n')
PY
}
write_env(){
    python3 - "$APP/.env" "$URL" <<'PY'
from pathlib import Path
import secrets,sys
values={'NEXTAUTH_URL':sys.argv[2],'NEXTAUTH_SECRET':secrets.token_hex(36),'MEILI_MASTER_KEY':secrets.token_hex(32),'AUTH_TRUSTED_ORIGINS':'','DISABLE_SIGNUPS':'false','EMAIL_VERIFICATION_REQUIRED':'false','RATE_LIMITING_ENABLED':'true','LOG_LEVEL':'warn','DB_WAL_MODE':'true','INFERENCE_ENABLE_AUTO_TAGGING':'false','INFERENCE_ENABLE_AUTO_SUMMARIZATION':'false','INFERENCE_LANG':'chinese','CRAWLER_NUM_WORKERS':'1','CRAWLER_FULL_PAGE_ARCHIVE':'false','CRAWLER_FULL_PAGE_SCREENSHOT':'false','CRAWLER_VIDEO_DOWNLOAD':'false','CRAWLER_VIDEO_DOWNLOAD_ON_DEMAND':'false'}
Path(sys.argv[1]).write_text(''.join(k+'='+v+'\n' for k,v in values.items()))
PY
    chmod 600 "$APP/.env"
}
close_signups(){
    python3 - "$APP/.env" <<'PY'
from pathlib import Path
import sys
p=Path(sys.argv[1]);s=p.read_text();assert s.count('DISABLE_SIGNUPS=')==1
p.write_text(s.replace('DISABLE_SIGNUPS=false','DISABLE_SIGNUPS=true'))
PY
    compose up -d --no-deps web
    local cid
    cid=$(compose ps -q web)
    docker inspect --format '{{range .Config.Env}}{{println .}}{{end}}' "$cid" | grep -qx 'DISABLE_SIGNUPS=true' || die '注册关闭状态检查失败，不发布站点。'
}
write_account_helper(){
    cat >"$APP/create-owner.py" <<'PY'
#!/usr/bin/env python3
import getpass,json,sys,urllib.request,urllib.error
port,url=int(sys.argv[1]),sys.argv[2]
name=input('请输入收藏库显示名称: ').strip()
email=input('请输入登录邮箱（只作账号，未配置邮件找回）: ').strip()
if not name or len(name)>60 or '@' not in email or any(c in name+email for c in '\r\n\x00'):sys.exit('名称或邮箱不正确。')
while True:
    a=getpass.getpass('请输入账号密码（至少14字符、最多72字节，不显示）: ')
    b=getpass.getpass('再次输入密码: ')
    if a!=b:print('两次不一致，请重试。');continue
    if len(a)<14 or len(a.encode())>72 or any(c in a for c in '\r\n\x00'):print('密码长度/字符不符合要求。');continue
    break
body=json.dumps({'name':name,'email':email,'password':a}).encode()
request=urllib.request.Request(f'http://127.0.0.1:{port}/api/auth/sign-up/email',data=body,headers={'Content-Type':'application/json','Origin':url,'Host':url.split('://',1)[1],'X-Forwarded-Proto':'https'})
# No proxy, no shell, no password in process arguments or persistent temporary files.
try:
    opener=urllib.request.build_opener(urllib.request.ProxyHandler({}))
    with opener.open(request,timeout=30) as response:
        result=json.load(response)
        if response.status not in (200,201) or not isinstance(result.get('user'),dict) or not result['user'].get('id'):raise ValueError('unexpected response')
    print('初始账号已创建。接下来关闭注册，再发布HTTPS站点。')
except (urllib.error.URLError,ValueError,KeyError):
    sys.exit('初始账号创建失败；未发布站点。请检查上游版本/API、邮箱及容器状态，勿重复强行初始化。')
PY
    chmod 700 "$APP/create-owner.py"
}
wait_backend(){
    local i
    for i in {1..90}; do
        if curl --noproxy '*' -fsS --connect-timeout 2 --max-time 3 "http://127.0.0.1:$BACKEND/signin" -o /dev/null; then return;fi
        ((i%10!=0)) || log "等待应用初始化（第$i次）…"
        sleep 2
    done
    die '应用未就绪，请查看本项目容器日志；不发布站点。'
}
prepare_data_owners(){
    local image target uid gid
    for target in data search; do
        if [ "$target" = data ]; then image=$WEBIMAGE;else image=$MEILIIMAGE;fi
        read -r uid gid < <(docker run --rm --network none --entrypoint /bin/sh "$image" -c 'printf "%s %s\n" "$(id -u)" "$(id -g)"')
        [[ $uid =~ ^[0-9]+$ && $gid =~ ^[0-9]+$ ]] || die '无法确认官方镜像默认UID/GID。'
        chown "$uid:$gid" "$APP/$target"
        chmod 700 "$APP/$target"
    done
}
wait_dependencies(){
    local i result
    for i in {1..40}; do
        if result=$(compose exec -T web node -e '
const dns=require("node:dns").promises;
async function probe(name,url,valid){
 const r=await fetch(url,{signal:AbortSignal.timeout(5000)});
 if(!r.ok)throw new Error(name+": HTTP "+r.status);
 const body=await r.json();if(!valid(body))throw new Error(name+": invalid health response");
}
(async()=>{
 const {address,family}=await dns.lookup("chrome");
 const host=family===6?"["+address+"]":address;
 await Promise.all([
  probe("search","http://meilisearch:7700/health",j=>j.status==="available"),
  probe("browser","http://"+host+":9222/json/version",j=>typeof j.webSocketDebuggerUrl==="string"&&j.webSocketDebuggerUrl.startsWith("ws"))
 ]);
})().catch(e=>{console.error(e.message);process.exit(1)});' 2>&1); then return;fi
        if ((i==1 || i%10==0)); then printf '%s\n' "$result" >&2;fi
        ((i%10!=0)) || log "等待搜索和浏览器服务就绪（第$i次）…"
        sleep 2
    done
    die '搜索/浏览器检查未通过，停止自己的容器并保留日志，不发布公网站点。'
}
validate_cert(){
    local cert=$1 key=$2 a b
    [ -r "$cert" ] && [ -r "$key" ] || die '证书/私钥不可读。'
    openssl x509 -in "$cert" -noout -checkend 86400 >/dev/null || die '证书无效或24小时内到期。'
    openssl x509 -in "$cert" -noout -checkhost "$DOMAIN" >/dev/null || die '证书不覆盖域名。'
    openssl verify -purpose sslserver -CAfile /etc/ssl/certs/ca-certificates.crt -untrusted "$cert" "$cert" >/dev/null || die '需要系统可信的公网完整证书链；本版不接受自签/Cloudflare Origin CA。'
    a=$(openssl x509 -in "$cert" -pubkey -noout | openssl pkey -pubin -outform DER | sha256sum | cut -d' ' -f1)
    b=$(openssl pkey -in "$key" -passin pass: -pubout -outform DER | sha256sum | cut -d' ' -f1)
    [ "$a" = "$b" ] || die '私钥与证书不匹配或私钥有密码。'
}
check_site_included(){
    nginx -t
    nginx -T >"$WORK/nginx-after.txt" 2>/dev/null
    if ! grep -Fq "# configuration file $NGINXLINK:" "$WORK/nginx-after.txt" && ! grep -Fq "# configuration file $NGINXCONF:" "$WORK/nginx-after.txt"; then die '当前Nginx没有包含新增站点文件，不自动修改主配置。';fi
}
wait_http_challenge(){
    local i token name body
    token=$(openssl rand -hex 18);name="installer-$token"
    printf '%s' "$token" >"$ACME/.well-known/acme-challenge/$name"
    chmod 644 "$ACME/.well-known/acme-challenge/$name"
    for i in {1..20}; do
        body=$(curl --noproxy '*' -fsS --connect-timeout 2 --max-time 3 --resolve "$DOMAIN:80:127.0.0.1" "http://$DOMAIN/.well-known/acme-challenge/$name" 2>/dev/null) || body=''
        if [ "$body" = "$token" ]; then rm -f -- "$ACME/.well-known/acme-challenge/$name";return;fi
        ((i%5!=0)) || log "等待HTTP验证站点接管（第$i次）…"
        sleep 1
    done
    rm -f -- "$ACME/.well-known/acme-challenge/$name"
    die 'HTTP80验证路径未就绪，不申请证书；请检查已有监听地址/站点布局。'
}
render_nginx(){
    local cert=$1 key=$2
    cat >"$NGINXCONF" <<EOF
server {
    listen 80;
    server_name $DOMAIN;
    location ^~ /.well-known/acme-challenge/ { root $ACME; }
    location / { return 301 $URL\$request_uri; }
}
server {
    listen $HTTPSPORT ssl;
    server_name $DOMAIN;
    ssl_certificate "$cert";
    ssl_certificate_key "$key";
    ssl_protocols TLSv1.2 TLSv1.3;
    client_max_body_size 50m;
    add_header X-Personal-Collection managed always;
    add_header X-Content-Type-Options nosniff always;
    location / {
        proxy_pass http://127.0.0.1:$BACKEND;
        proxy_http_version 1.1;
        proxy_set_header Host \$http_host;
        proxy_set_header X-Forwarded-Proto https;
        proxy_set_header X-Forwarded-Host \$http_host;
        proxy_set_header X-Forwarded-For \$remote_addr;
        proxy_set_header Upgrade \$http_upgrade;
        proxy_set_header Connection "upgrade";
        proxy_read_timeout 300s;
        proxy_request_buffering off;
    }
}
EOF
}
https_check(){
    local i code
    for i in {1..25}; do
        if curl --noproxy '*' --proto '=https' --tlsv1.2 -fsS --connect-timeout 2 --max-time 4 --resolve "$DOMAIN:$HTTPSPORT:127.0.0.1" "$URL/signin" -D "$WORK/headers" -o /dev/null 2>"$WORK/https-error"; then
            if grep -Eiq '^X-Personal-Collection: managed[[:space:]]*$' "$WORK/headers"; then
                code=$(curl --noproxy '*' --proto '=https' --tlsv1.2 -sS --max-time 4 --resolve "$DOMAIN:$HTTPSPORT:127.0.0.1" -o /dev/null -w '%{http_code}' "$URL/api/v1/users/me") || code=000
                [ "$code" != 401 ] || return 0
            fi
        fi
        ((i%5!=0)) || log "等待HTTPS站点就绪（第$i次），不跳过证书校验。"
        sleep 1
    done
    cat "$WORK/https-error" >&2;die 'HTTPS站点标记、证书或匿名401检查失败。'
}
publish_site(){
    local certmode=$1 cert=$2 key=$3 email=$4
    install -d -m 755 "$ACME/.well-known/acme-challenge"
    NGINX_ADDED=1
    cat >"$NGINXCONF" <<EOF
server {
    listen 80;
    server_name $DOMAIN;
    location ^~ /.well-known/acme-challenge/ { root $ACME; }
    location / { return 503; }
}
EOF
    ln -s "$NGINXCONF" "$NGINXLINK";check_site_included;systemctl reload nginx
    wait_http_challenge
    if [ "$certmode" = 1 ]; then
        certbot certonly --webroot -w "$ACME" --cert-name personal-collection -d "$DOMAIN" --non-interactive --agree-tos --email "$email" --keep-until-expiring
        cert=/etc/letsencrypt/live/personal-collection/fullchain.pem;key=/etc/letsencrypt/live/personal-collection/privkey.pem
        systemctl enable --now certbot.timer
    fi
    validate_cert "$cert" "$key"
    render_nginx "$cert" "$key";check_site_included
    install -d -m 755 "$(dirname "$HOOK")"
    cat >"$HOOK" <<'EOF'
#!/bin/sh
/usr/sbin/nginx -t && /bin/systemctl reload nginx
EOF
    chmod 750 "$HOOK"
    systemctl reload nginx
    https_check
    python3 - "$APP/install.json" <<'PY'
from pathlib import Path
import json,sys
p=Path(sys.argv[1]);j=json.loads(p.read_text());j['complete']=True;p.write_text(json.dumps(j,indent=2)+'\n')
PY
}
owner_count(){
    python3 - "$APP/data/db.db" <<'PYCOUNT'
from pathlib import Path
import sqlite3,sys
p=Path(sys.argv[1])
if not p.is_file():sys.exit('找不到已有db.db，不自动建立/覆盖数据库，请先排查。')
try:
    db=sqlite3.connect(p.resolve().as_uri()+'?mode=ro',uri=True,timeout=10)
    print(db.execute('SELECT COUNT(*) FROM "user"').fetchone()[0]);db.close()
except sqlite3.Error:sys.exit('无法只读检查账号数量，请核对版本/数据库状态，不要删除数据库。')
PYCOUNT
}
set_signup_mode(){
    python3 - "$APP/.env" "$1" <<'PYMODE'
from pathlib import Path
import sys
p=Path(sys.argv[1]);value=sys.argv[2]
assert value in ('true','false')
lines=p.read_text().splitlines()
assert sum(x.startswith('DISABLE_SIGNUPS=') for x in lines)==1
p.write_text('\n'.join(('DISABLE_SIGNUPS='+value) if x.startswith('DISABLE_SIGNUPS=') else x for x in lines)+'\n')
PYMODE
    chmod 600 "$APP/.env"
}
finish_owner(){
    local count signup_code
    count=$(owner_count)
    case "$count" in
      0)
        set_signup_mode false;compose up -d --no-deps web;wait_backend
        write_account_helper
        log '现在手动创建个人账号；公网收藏库站点尚未发布，注册只在本机临时开放。'
        python3 "$APP/create-owner.py" "$BACKEND" "$URL"
        count=$(owner_count);[ "$count" = 1 ] || die '创建后账号数量异常，不发布站点。'
        ;;
      1) log '检测到已有一个账号，保留其密码和资料，不重复创建。' ;;
      *) die '账号数量超过一个或无法识别，不自动继续，请先审查现有账号。';;
    esac
    close_signups;wait_backend
    signup_code=$(curl --noproxy '*' -sS --max-time 15 -o /dev/null -w '%{http_code}' \
      -H 'Content-Type: application/json' -H "Origin: $URL" -H "Host: ${URL#https://}" -H 'X-Forwarded-Proto: https' \
      -X POST --data '{}' "http://127.0.0.1:$BACKEND/api/auth/sign-up/email")
    [ "$signup_code" = 403 ] || die '注册关闭接口检查未通过，不发布站点。'
}
certificate_inputs(){
    local certificate_default=1
    if [ -f /etc/letsencrypt/live/personal-collection/fullchain.pem ] && [ -f /etc/letsencrypt/live/personal-collection/privkey.pem ]; then
        certificate_default=2
        log '检测到本项目已有证书，默认使用方式2复用，不重新签发。'
    fi
    ask certmode '证书：1=自动申请Lets Encrypt；2=已有公网可信完整链' "$certificate_default"
    case "$certmode" in
      1)
        [ ! -e /etc/letsencrypt/renewal/personal-collection.conf ] || die '同名证书记录已存在，请核对后改用已有证书。'
        ask email '证书联系邮箱';[[ $email =~ ^[^[:space:]@]+@[^[:space:]@]+\.[^[:space:]@]+$ ]] || die '邮箱格式不正确。'
        log '自动证书需要此域名HTTP80公网可达，WAF/Access/强制跳转不能阻挡验证。只调整本收藏库域名，不改博客/代理。'
        ask answer '同意Lets Encrypt订户协议？输入 yes' no;[ "$answer" = yes ] || die '已取消。';;
      2)
        ask cert 'PEM完整证书链的绝对路径' "${cert:-/etc/letsencrypt/live/personal-collection/fullchain.pem}";ask key '匹配私钥绝对路径（非私钥内容）' "${key:-/etc/letsencrypt/live/personal-collection/privkey.pem}"
        [[ $cert = /* && $key = /* && $cert != *$'\n'* && $key != *$'\n'* && $cert != *'"'* && $key != *'"'* && $cert != *'$'* && $key != *'$'* && $cert != *'\\'* && $key != *'\\'* ]] || die '需要不含特殊控制/插值符号的绝对路径。'
        validate_cert "$cert" "$key";;
      *) die '请选择1或2。';;
    esac
}
install_app(){
    lock_action;platform
    [ -f "${BASH_SOURCE[0]}" ] || die '先保存脚本到文件，不支持管道执行。'
    local p certmode cert='' key='' email='' answer new_nginx=no webmem disk backup
    for p in "$APP" "$MANAGER" "$NGINXCONF" "$NGINXLINK" "$ACME" "$HOOK"; do
        [ ! -e "$p" ] && [ ! -L "$p" ] || die "已有路径 $p，不覆盖；已有未完成记录请用菜单7/resume；不接管或重装其他部署。"
    done
    WORK=$(mktemp -d)
    if command -v nginx >/dev/null; then
        systemctl is-active --quiet nginx || die '已有Nginx未运行，请先修复原网站。'
        [ -d /etc/nginx/sites-enabled ] && [ -d /etc/nginx/sites-available ] || die '需要Ubuntu标准Nginx站点目录，面板/自编译布局需人工适配。'
    else
        port_free 80 || die '没有原生Nginx且80被其他程序占用，不停止原服务。'
        new_nginx=yes
    fi
    ask DOMAIN '收藏库独立域名（不带https://，例如 k.example.com）';DOMAIN=${DOMAIN,,};validate_domain "$DOMAIN"
    if [ "$new_nginx" = no ]; then check_domain_conflict;fi
    select_ports
    certificate_inputs
    webmem=$(awk '/MemTotal/ {print int($2/1024)}' /proc/meminfo)
    disk=$(df -Pm /opt | awk 'NR==2 {print $4}')
    ((webmem>=1800)) || die '完整浏览器+搜索方案至少预留约2GB总内存，建议4GB及以上；本脚本不适合1GB机器。'
    ((disk>=8192)) || die '安装前建议至少8GiB空闲磁盘，本脚本不会自动删除文件或扩大磁盘。'
    log "将部署Karakeep $APPVERSION、浏览器抓取及搜索，默认不配置付费AI。内存${webmem}MiB，磁盘可用${disk}MiB。"
    log "访问 $URL；只在本机回环发布后端$BACKEND，搜索/浏览器不公开端口。"
    log "请先备份原站点；云安全组与本机防火墙需自行放行80及$HTTPSPORT。本脚本不改防火墙、SSH或代理配置。"
    log '安装/启动Docker会修改Docker自有网络规则；系统依赖安装也可能触发服务钩子，不能保证绝对零中断。'
    ask answer '确认安装依赖并开始部署？输入 yes' no;[ "$answer" = yes ] || die '已取消。'
    backup=/var/backups/personal-collection/preinstall-$(date -u +%Y%m%dT%H%M%SZ)-$$
    install -d -m 700 "$backup"
    [ ! -d /etc/nginx ] || tar -czf "$backup/nginx-config.tar.gz" -C / etc/nginx
    export DEBIAN_FRONTEND=noninteractive
    apt-get update
    local -a packages=()
    for p in ca-certificates curl gnupg python3 certbot; do
        if ! dpkg-query -W -f='${Status}' "$p" 2>/dev/null | grep -qx 'install ok installed'; then packages+=("$p");fi
    done
    [ "$new_nginx" = no ] || packages+=(nginx)
    if ((${#packages[@]})); then apt-get install -y --no-install-recommends "${packages[@]}";fi
    if [ "$new_nginx" = yes ]; then systemctl enable --now nginx;fi
    systemctl is-active --quiet nginx || die 'Nginx未运行。'
    verify_nginx;check_domain_conflict;ensure_docker;recheck_ports
    # Pull/architecture-check all three images before writing installation state.
    pin_image "ghcr.io/karakeep-app/karakeep:$APPVERSION@sha256:b6edd18580d4db13093fcddc6cd1fafc9787524a265c4060352f34c91ca8c9d2" "$WORK/web-image"
    pin_image 'ghcr.io/karakeep-app/karakeep-chrome@sha256:c3c6c4c0ec25cc0a843bbf3bc92f51f6c4ba0bbf2bbcbef97854fc83cf88196d' "$WORK/chrome-image"
    pin_image 'getmeili/meilisearch:v1.55.0@sha256:ff546679970126f8822e15d1b6a06bfbff1f2ce2e43f810cfb5258012f92de5c' "$WORK/meili-image"
    WEBIMAGE=$(cat "$WORK/web-image");CHROMEIMAGE=$(cat "$WORK/chrome-image");MEILIIMAGE=$(cat "$WORK/meili-image")
    # Avoid accidentally taking over an existing Compose project of the same name.
    [ -z "$(docker ps -aq --filter label=com.docker.compose.project=personal-collection)" ] || die '发现同名Compose项目，不接管。'
    INSTALLING=1
    install -d -m 700 "$APP" "$APP/data" "$APP/search";touch "$APP/.managed"
    python3 - "$APP/install.json" "$DOMAIN" "$HTTPSPORT" "$BACKEND" "$URL" "$APPVERSION" <<'PY'
from pathlib import Path
import json,sys
p,domain,port,backend,url,version=sys.argv[1:]
Path(p).write_text(json.dumps({'domain':domain,'https_port':int(port),'backend_port':int(backend),'url':url,'version':version,'complete':False},indent=2)+'\n')
PY
    install -m 750 "$(readlink -f -- "${BASH_SOURCE[0]}")" "$MANAGER"
    write_env;render_compose;write_account_helper
    compose config -q
    prepare_data_owners
    compose up -d
    wait_backend
    wait_dependencies
    finish_owner
    publish_site "$certmode" "$cert" "$key" "$email"
    INSTALLING=0
    log '安装及本机HTTPS/匿名401检查通过。请另测公网登录、保存网页和图片。'
    info
}
resume_install(){
    lock_action;platform;load_config;verify_docker;verify_nginx
    local p certmode cert='' key='' email='' answer count snapshot used available
    python3 - "$APP/install.json" "$APPVERSION" <<'PYSTATE'
import json,sys
j=json.load(open(sys.argv[1]))
if j.get('complete') is not False:sys.exit('仅支持继续未完成的安装，不对已完成部署改配置。')
if j.get('version')!=sys.argv[2]:sys.exit('已有应用版本与本修复入口不同，不自动迁移。')
PYSTATE
    for p in "$APP/.env" "$APP/compose.yaml" "$APP/data/db.db"; do [ -f "$p" ] || die "缺少$p，不自动覆盖/初始化。";done
    for p in "$NGINXCONF" "$NGINXLINK"; do
        [ ! -e "$p" ] && [ ! -L "$p" ] || die "发现现有站点$p，拒绝覆盖，请先人工核对。"
    done
    [ -d /etc/nginx/sites-enabled ] && [ -d /etc/nginx/sites-available ] || die 'Nginx布局不符合要求。'
    systemctl is-active --quiet nginx || die '先修复原Nginx服务，不自动重启原站点。'
    WORK=$(mktemp -d);check_domain_conflict
    compose config -q
    python3 - "$APP/compose.yaml" "$BACKEND" <<'PYCONFIG'
import json,sys
j=json.load(open(sys.argv[1]));s=j['services'];port=int(sys.argv[2])
if s['web'].get('ports')!=[f'127.0.0.1:{port}:3000']:sys.exit('后端映射不是预期的回环地址，拒绝继续。')
for name in ('chrome','meilisearch'):
    if s[name].get('ports'):sys.exit('内部依赖存在额外端口映射，拒绝自动继续。')
for name in ('web','chrome','meilisearch'):
    if '@sha256:' not in s[name]['image']:sys.exit('镜像未固定内容摘要，拒绝自动继续。')
    if s[name].get('privileged') or s[name].get('network_mode'):sys.exit('发现非预期容器权限/网络模式。')
PYCONFIG
    count=$(owner_count)
    [[ $count = 0 || $count = 1 ]] || die '账号不止一个，不自动继续，请人工审查。'
    log "将继续原安装：$URL，保留现有镜像、密钥和数据库。账号数量：$count。"
    log '只读核对后备份配置与应用数据；旧版没有保存证书选项，需要重新确认，但不会改域名/端口。'
    certificate_inputs
    ask answer '确认备份并继续本次未完成安装？输入 yes' no;[ "$answer" = yes ] || die '已取消。'
    used=$(du -sm "$APP/data" | awk '{print $1}')
    available=$(df -Pm /var/backups | awk 'NR==2 {print $4}')
    ((available>used+512)) || die '备份空间不足，未停止容器，请先处理磁盘。'
    INSTALLING=1
    compose stop --timeout 60 web
    recheck_ports
    snapshot=/var/backups/personal-collection/resume-$(date -u +%Y%m%dT%H%M%SZ)-$$
    install -d -m 700 "$snapshot"
    cp -a "$APP/install.json" "$APP/.env" "$APP/compose.yaml" "$snapshot/"
    cp -a "$APP/data" "$snapshot/data"
    [ ! -f "$MANAGER" ] || cp -a "$MANAGER" "$snapshot/old-manager"
    tar -czf "$snapshot/nginx-config.tar.gz" -C / etc/nginx
    log "继续安装前快照：$snapshot（含私密数据/密钥，勿公开）。搜索数据/镜像版本不作迁移。"
    if [ "$(readlink -f -- "${BASH_SOURCE[0]}")" != "$MANAGER" ]; then
        install -m 750 "$(readlink -f -- "${BASH_SOURCE[0]}")" "$MANAGER"
    fi
    # Start with signup disabled even when a previous run left it enabled.
    set_signup_mode true
    compose up -d --pull never
    wait_backend;wait_dependencies
    finish_owner
    publish_site "$certmode" "$cert" "$key" "$email"
    INSTALLING=0
    log '继续安装及本机检查通过。请测试公网登录、收藏链接与图片；这不等于已经验证实际抓取/搜索。'
    info
}
info(){
    load_config
    printf '\n个人收藏库：%s\n账号：安装时手动输入的邮箱\n密码：不会显示；登录后在设置中修改\n数据与配置：%s\n后端：127.0.0.1:%s（不应公网开放）\n管理：sudo collection-menu\n' "$URL" "$APP" "$BACKEND"
    printf '默认不接入付费AI、不配置SMTP邮件找回、不做自动异地备份。请保管密码与备份。\n'
    printf '不对外开放注册；请勿创建公开分享列表或把账号交给不受信任的人。抓取网页会从此VPS发起请求并可能暴露源站IP。\n'
    case "$HTTPSPORT" in 443|8443) ;;*) port_notice;;esac
}
status(){
    load_config;compose ps
    printf '\n最近应用日志（分享前检查是否含私人网址/邮箱）：\n';compose logs --tail 20 web
    printf '\n磁盘：\n';df -h "$APP"
    printf '\n相关监听：\n';ss -lntp | grep -E ":(80|443|$HTTPSPORT|$BACKEND)[[:space:]]" || true
}
backup(){
    lock_action;load_config
    local answer folder
    log '将短暂停止本项目容器以一致备份数据与搜索库，不停止Nginx或代理。归档含密钥/私人资料，未额外静态加密。'
    ask answer '确认备份？输入 yes' no;[ "$answer" = yes ] || return 0
    folder=/var/backups/personal-collection/manual-$(date -u +%Y%m%dT%H%M%SZ)-$$
    install -d -m 700 "$folder"
    # On normal completion or interruption, restart only services that were running before backup.
    mapfile -t BACKUP_SERVICES < <(compose ps --status running --services)
    compose stop --timeout 60
    local rc=0
    tar -czf "$folder/collection.tar.gz" -C /opt personal-collection || rc=$?
    if ((${#BACKUP_SERVICES[@]})); then
        compose start "${BACKUP_SERVICES[@]}" || die "备份后重启原运行服务失败，请检查$folder及容器状态。"
    fi
    BACKUP_SERVICES=()
    ((rc==0)) || die "归档失败；原数据未删除，请检查磁盘。部分归档：$folder"
    (cd "$folder" && sha256sum collection.tar.gz >SHA256SUMS)
    log "备份完成：$folder。请下载至安全位置；尚未执行真实恢复演练。"
}
uninstall(){
    lock_action;load_config
    local answer
    log '将停止并删除本项目容器/网络及新增站点、管理入口；保留全部数据、密钥、Compose、证书、Docker和系统依赖。'
    ask answer '确认卸载？输入 yes' no;[ "$answer" = yes ] || return 0
    compose down --timeout 60
    rm -f -- "$NGINXLINK" "$NGINXCONF" "$HOOK"
    nginx -t;systemctl reload nginx
    rm -f -- "$MANAGER"
    log "已移除运行服务；文件仍在$APP，root私有。证书/账号记录及Docker保留。"
    printf '保留目录不会自动重用；若重装请先备份并规划迁移，不要盲目删除。原自动证书可能因站点撤下续期失败，确认不再需要后手动管理。\n'
}
menu(){
    WORK=$(mktemp -d);local runner="$WORK/menu.sh" choice action
    cp -- "$(readlink -f -- "${BASH_SOURCE[0]}")" "$runner";chmod 700 "$runner"
    while true; do
        printf '\n====================================\n  个人收藏库 Karakeep · 中文管理菜单\n  Ubuntu依赖检测 / ARM64 & x86_64\n====================================\n  1. 安装个人收藏库\n  2. 查看访问地址与账号说明\n  3. 查看服务状态与日志\n  4. 备份（短暂停机）\n  5. 卸载（保留数据）\n  6. 退出\n  7. 继续未完成安装（修复浏览器检查）\n\n'
        ask choice '请选择1–7' 6
        case "$choice" in 1) action=install;;2) action=info;;3) action=status;;4) action=backup;;5) action=uninstall;;6) return;;7) action=resume;;*) printf '无效输入。\n';continue;;esac
        if bash "$runner" "$action"; then printf '\n操作结束，返回菜单。\n';else printf '\n操作失败或取消，请检查上方提示，不要重复强行安装。\n';fi
    done
}
TITLE='收藏库安装脚本（由 孤海独舟 制作）'
SITE='www.94042494.xyz/脚本精选/'
main(){
    printf '\n\033[1;32m=== %s ===\033[0m\n\033[0;32m%s\033[0m\n' "$TITLE" "$SITE"
    if [ "${1:-}" = help ] || [ "${1:-}" = --help ]; then
        printf '个人收藏库：sudo bash collection-setup.sh [install|resume|info|status|backup|uninstall]\n默认中文菜单。安装后 sudo collection-menu。仅64位Ubuntu，按Docker/Compose与系统实际能力检测，非所有版本实机保证。\n';return
    fi
    [ "$(id -u)" = 0 ] || die '请使用sudo bash collection-setup.sh。'
    case "${1:-menu}" in menu) menu;;install) install_app;;resume) resume_install;;info) info;;status) status;;backup) backup;;uninstall) uninstall;;*) die '未知操作，用help查看。';;esac
}
if [[ ${BASH_SOURCE[0]} = "$0" ]];then main "$@";fi
