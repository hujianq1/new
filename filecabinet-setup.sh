#!/usr/bin/env bash
# Private File Browser + chroot SFTP. Read README before production use.
set -Eeuo pipefail
umask 077
export LC_ALL=C
BASE=/srv/personal-vault
STATE=/var/lib/personal-vault
CONF=/etc/personal-vault
LIB=/usr/local/lib/personal-vault
MANAGER=/usr/local/sbin/personal-vault
UNIT=/etc/systemd/system/personal-vault.service
SSHCONF=/etc/ssh/sshd_config.d/70-personal-vault.conf
NGINXCONF=/etc/nginx/sites-available/personal-vault
NGINXLINK=/etc/nginx/sites-enabled/personal-vault
VERSION=v2.63.23
WORK=''
INSTALLING=0
log(){ printf '\n[私人文件柜] %s\n' "$*"; }
die(){ printf '\n错误：%s\n' "$*" >&2; exit 1; }
cleanup(){
    local rc=$?
    if ((rc!=0 && INSTALLING==1)); then
        systemctl disable --now personal-vault.service personal-vault-firewall.service 2>/dev/null || true
        printf '\n安装未完成，自有服务已尝试停止；文件保留供排查。可在菜单选择卸载，上传文件不会删除。不要重复强行覆盖安装。\n' >&2
    fi
    [ -z "$WORK" ] || rm -rf -- "$WORK"
}
trap cleanup EXIT
trap 'printf "操作在第 %s 行失败（退出码 %s）。\n" "$LINENO" "$?" >&2' ERR
trap 'exit 130' INT
trap 'exit 143' TERM
ask(){
    local _ask_var=$1 _ask_label=$2 _ask_default=${3:-} _ask_value
    printf '%s' "$_ask_label" >/dev/tty
    [ -z "$_ask_default" ] || printf ' [%s]' "$_ask_default" >/dev/tty
    printf ': ' >/dev/tty
    IFS= read -r _ask_value </dev/tty || die '输入已取消。'
    printf -v "$_ask_var" '%s' "${_ask_value:-$_ask_default}"
}
require_root(){ [ "$(id -u)" = 0 ] || die '请使用 sudo bash filecabinet-setup.sh'; }
require_install(){ [ -f "$CONF/install.json" ] && [ -f "$CONF/.managed" ] || die '找不到本脚本管理的安装记录。现有手工部署的文件柜不会被接管。'; }
load_config(){
    require_install
    local -a rows
    mapfile -t rows < <(python3 - "$CONF/install.json" <<'PY'
import json,sys
j=json.load(open(sys.argv[1]))
for k in ['domain','username','sftp_host','firewall']:print(j[k])
PY
)
    [ "${#rows[@]}" = 4 ] || die '配置记录损坏。'
    DOMAIN=${rows[0]}; VAULTUSER=${rows[1]}; SFTPHOST=${rows[2]}; FIREWALL=${rows[3]}
    [[ $VAULTUSER =~ ^[a-z][a-z0-9_-]{0,23}$ ]] || die '配置中用户名不合法。'
}
lock_action(){
    exec 9>/run/lock/personal-vault-setup.lock
    flock -n 9 || die '另一个文件柜管理操作正在运行，请稍后重试。'
}
check_platform(){
    [ -r /etc/os-release ] || die '无法识别系统。'
    local ID VERSION_ID VERSION
    . /etc/os-release
    [ "$ID" = ubuntu ] || die '仅支持 Ubuntu；不会自动修改其他发行版。'
    case "$VERSION_ID" in 22.04|24.04) ;; *) die '本版仅接受 Ubuntu 22.04/24.04 LTS。其他版本未适配。';; esac
    [ -d /run/systemd/system ] || die '需要正在运行 systemd，不支持普通容器或无systemd环境。'
    case "$(uname -m)" in
      x86_64) ARCH=amd64; HASH=b14db2bb8033caa3f80205eb6578b2ed0744ebd9e716b790bc4a9703ce909e88 ;;
      aarch64|arm64) ARCH=arm64; HASH=c55b3450b6ac07ef73b5b49f0b2955a8e755100b71af1df73f9e5d25b12fd27a ;;
      *) die '仅适配 x86_64 和 ARM64，不保证所有CPU/内核兼容。' ;;
    esac
}
nginx_manifest(){
    find /etc/nginx -type f -exec sha256sum {} + | LC_ALL=C sort
    find /etc/nginx -type l -printf '%p -> %l\n' | LC_ALL=C sort
}
free_ports(){
    python3 - <<'PY'
import socket,sys
for p in [80,443,18088]:
    for af,host in [(socket.AF_INET,'0.0.0.0'),(socket.AF_INET6,'::')]:
        s=socket.socket(af)
        try:
            if af==socket.AF_INET6:s.setsockopt(socket.IPPROTO_IPV6,socket.IPV6_V6ONLY,1)
            s.bind((host,p))
        except OSError as e:
            if af==socket.AF_INET6 and e.errno in (97,99):continue
            sys.exit('端口 %s 已占用或不可用：%s。不会停止现有网站，请换空机部署。'%(p,e))
        finally:s.close()
PY
}
validate_certificate(){
    local cert=$1 key=$2 domain=$3 a b
    [ -r "$cert" ] && [ -r "$key" ] || die '证书或私钥不可读。'
    openssl x509 -in "$cert" -noout -checkend 86400 >/dev/null || die '证书无效或将在24小时内到期。'
    openssl x509 -in "$cert" -noout -checkhost "$domain" >/dev/null || die '证书不覆盖域名。'
    openssl verify -purpose sslserver -CAfile /etc/ssl/certs/ca-certificates.crt -untrusted "$cert" "$cert" >/dev/null || die '需要受系统信任的公网完整证书链；本版不接受Cloudflare源站/自签证书。'
    a=$(openssl x509 -in "$cert" -pubkey -noout | openssl pkey -pubin -outform DER | sha256sum | cut -d' ' -f1)
    b=$(openssl pkey -in "$key" -passin pass: -pubout -outform DER | sha256sum | cut -d' ' -f1)
    [ "$a" = "$b" ] || die '证书与私钥不匹配，或私钥有密码。'
}
firewall_apply(){
    load_config
    [ "$FIREWALL" = yes ] || return 0
    local command
    for command in iptables ip6tables; do
        command -v "$command" >/dev/null || continue
        "$command" -w -C INPUT -p tcp -m multiport --dports 80,443 -m comment --comment personal-vault-web -j ACCEPT 2>/dev/null || \
        "$command" -w -I INPUT 1 -p tcp -m multiport --dports 80,443 -m comment --comment personal-vault-web -j ACCEPT
    done
}
firewall_remove(){
    local command
    for command in iptables ip6tables; do
        command -v "$command" >/dev/null || continue
        while "$command" -w -C INPUT -p tcp -m multiport --dports 80,443 -m comment --comment personal-vault-web -j ACCEPT 2>/dev/null; do
            "$command" -w -D INPUT -p tcp -m multiport --dports 80,443 -m comment --comment personal-vault-web -j ACCEPT
        done
    done
}
write_password_helper(){
    cat >"$LIB/passwords.py" <<'PYPASS'
#!/usr/bin/python3
import os,json,sys,subprocess,getpass
if os.geteuid()!=0:sys.exit('需要root权限。')
info=json.load(open('/etc/personal-vault/install.json'))
u=info['username'];db='/var/lib/personal-vault/filebrowser.db';binary='/usr/local/lib/personal-vault/filebrowser'
def secret(label):
    while True:
        a=getpass.getpass(label+'（14–72字节，输入不显示）: ')
        b=getpass.getpass('再次输入: ')
        if a!=b:print('两次不一致，请重试。');continue
        if len(a)<14 or len(a.encode())>72 or any(c in a for c in '\r\n\x00'):
            print('要求至少14字符、最多72字节，不含换行或空字符。');continue
        return a
print('网页和SFTP用户名：'+u+'；建议两个密码不同，保存在密码管理器里。')
web=secret('网页密码');sftp=secret('SFTP密码')
initial='--initial' in sys.argv
was_active=subprocess.run(['systemctl','is-active','--quiet','personal-vault.service']).returncode==0
if was_active:subprocess.run(['systemctl','stop','personal-vault.service'],check=True)
try:
    if initial:args=[binary,'-d',db,'users','add',u,web]
    else:args=[binary,'-d',db,'users','update',u,'--password',web]
    args+=['--locale','zh-cn','--perm.admin=false','--perm.share=false','--perm.execute=false']
    # Upstream CLI accepts passwords only as arguments, briefly visible to local process inspectors.
    # No shell interpolation; stdout/stderr suppressed so secrets/hashes are not logged.
    r=subprocess.run(args,stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL)
    if r.returncode:sys.exit('网页密码更新失败，未修改SFTP密码。')
    subprocess.run(['chpasswd'],input=u+':'+sftp+'\n',text=True,check=True)
    print('网页与SFTP密码均已设置。')
finally:
    if was_active:subprocess.run(['systemctl','start','personal-vault.service'],check=True)
PYPASS
    chmod 700 "$LIB/passwords.py"
}
install_app(){
    lock_action
    check_platform
    [ -f "${BASH_SOURCE[0]}" ] || die '请先下载脚本到文件，不要通过管道运行。'
    local p certmode email consent cert key fwanswer sslcert sslkey reuse_nginx=no
    for p in "$CONF" "$LIB" "$STATE" "$BASE" "$MANAGER" "$UNIT" "$SSHCONF" "$NGINXCONF" "$NGINXLINK" /etc/systemd/system/personal-vault-firewall.service; do
        [ ! -e "$p" ] && [ ! -L "$p" ] || die "发现已有路径 $p，不覆盖。若是本脚本未完成的安装，请先从菜单卸载；保留数据目录也不会自动重用。"
    done
    # Deliberately support a clean host, not a hidden migration of an existing site.
    if command -v apache2 >/dev/null || command -v caddy >/dev/null; then
        die '检测到现有Web服务器。本版面向空机，不自动接管现有网站。'
    fi
    if command -v nginx >/dev/null; then
        if [ -f /var/backups/personal-vault/nginx-package-baseline ] && \
           nginx_manifest | cmp -s - /var/backups/personal-vault/nginx-package-baseline; then
            reuse_nginx=yes
        else
            die '检测到非本脚本留下的空白Nginx配置，不接管现有网站或手工文件柜。'
        fi
    fi
    [ ! -e /etc/letsencrypt/renewal-hooks/deploy/60-personal-vault-nginx ] || die '证书钩子路径已存在，不覆盖。'
    getent group personal-vault >/dev/null && die 'personal-vault组已存在，不自动复用。'
    ask DOMAIN '请输入网页域名（不带https://，例如 f.example.com）'
    DOMAIN=${DOMAIN,,}
    [[ $DOMAIN =~ ^([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]([a-z0-9-]{0,61}[a-z0-9])?$ ]] && ((${#DOMAIN}<=253)) || die '域名格式错误。'
    ask VAULTUSER '请输入网页和SFTP共同用户名（不能使用已有系统用户）' ghdz
    [[ $VAULTUSER =~ ^[a-z][a-z0-9_-]{0,23}$ ]] || die '用户名须以小写字母开头，最长24位，仅小写字母、数字、下划线和短横线。'
    case "$VAULTUSER" in root|ubuntu|admin|www-data|personal-vault) die '此用户名不允许使用，请另选专用用户名。';; esac
    if getent passwd "$VAULTUSER" >/dev/null; then die '该用户已存在，不修改已有账户。'; fi
    ask SFTPHOST '请输入SFTP连接地址（真实公网IP或另设的灰云域名，不要填橙云地址）'
    [[ -n $SFTPHOST && $SFTPHOST != *[[:space:]/]* && $SFTPHOST != -* && ${#SFTPHOST} -le 253 ]] || die 'SFTP地址格式不正确。'
    ask certmode '证书方式：1=自动申请Lets Encrypt；2=已有公网可信证书' 1
    case "$certmode" in
      1)
        [ ! -e /etc/letsencrypt/renewal/personal-vault.conf ] || die 'personal-vault证书记录已存在。请先核对原证书；可选择方式2使用已有证书。'
        ask email '请输入证书账户邮箱'
        [[ $email =~ ^[^[:space:]@]+@[^[:space:]@]+\.[^[:space:]@]+$ ]] || die '邮箱格式不正确。'
        ask consent '同意Lets Encrypt订户协议并申请证书？输入 yes' no
        [ "$consent" = yes ] || die '已取消。'
        ;;
      2)
        ask cert '请输入PEM完整证书链的绝对路径'
        ask key '请输入匹配的未加密PEM私钥绝对路径（不是内容）'
        [[ $cert = /* && $key = /* && $cert != *$'\n'* && $key != *$'\n'* ]] || die '需要绝对文件路径。'
        cert=$(readlink -f -- "$cert");key=$(readlink -f -- "$key")
        ;;
      *) die '请选择1或2。';;
    esac
    ask fwanswer '是否允许脚本增加本机TCP 80/443放行规则？不改SSH和其他规则，云安全组仍需手动放行。输入 yes' no
    case "$fwanswer" in yes|no) FIREWALL=$fwanswer ;; *) die '请输入yes或no。';; esac
    log '只部署私人文件柜和SFTP，不包含博客备份任务。请确认此机器允许安装依赖并开放网页服务。'
    ask consent '确认开始安装？输入 yes' no
    [ "$consent" = yes ] || die '已取消。'
    WORK=$(mktemp -d)
    if [ "$reuse_nginx" = yes ]; then systemctl stop nginx; fi
    export DEBIAN_FRONTEND=noninteractive
    # Check existing sockets before apt can start its own distro-default nginx.
    # Only the nginx package newly installed here may then be stopped.
    command -v python3 >/dev/null || die '需要Ubuntu镜像自带的python3。'
    free_ports
    apt-get update
    apt-get install -y --no-install-recommends nginx certbot acl ca-certificates curl python3 iproute2 util-linux iptables
    # The apt package may have started its default server; stop only the nginx installed by this operation.
    systemctl stop nginx
    if [ "$reuse_nginx" = no ]; then
        install -d -m 700 /var/backups/personal-vault
        nginx_manifest >/var/backups/personal-vault/nginx-package-baseline
    fi
    free_ports
    curl --proto '=https' --tlsv1.2 -fsSL --retry 2 --connect-timeout 15 --max-time 300 \
       "https://github.com/filebrowser/filebrowser/releases/download/$VERSION/linux-$ARCH-filebrowser.tar.gz" -o "$WORK/filebrowser.tar.gz"
    printf '%s  %s\n' "$HASH" "$WORK/filebrowser.tar.gz" | sha256sum -c -
    python3 - "$WORK" <<'PYEXTRACT'
import tarfile,sys,os
from pathlib import Path
w=Path(sys.argv[1])
with tarfile.open(w/'filebrowser.tar.gz') as t:
    candidates=[m for m in t.getmembers() if m.name.rsplit('/',1)[-1]=='filebrowser' and m.isfile()]
    if len(candidates)!=1 or not 0<candidates[0].size<200*1024**2:sys.exit('Unexpected release archive')
    f=t.extractfile(candidates[0]);(w/'filebrowser').write_bytes(f.read())
(w/'filebrowser').chmod(0o755)
PYEXTRACT
    "$WORK/filebrowser" version
    if [ "$certmode" = 2 ]; then validate_certificate "$cert" "$key" "$DOMAIN"; fi
    INSTALLING=1
    install -d -m 700 "$CONF" "$LIB"
    touch "$CONF/.managed"
    python3 - "$CONF/install.json" "$DOMAIN" "$VAULTUSER" "$SFTPHOST" "$FIREWALL" "$certmode" <<'PYCONFIG'
import json,sys
from pathlib import Path
path,domain,user,host,fw,mode=sys.argv[1:]
Path(path).write_text(json.dumps({'domain':domain,'username':user,'sftp_host':host,'firewall':fw,'certmode':mode,'complete':False},indent=2)+'\n')
PYCONFIG
    # Save the manager early so an interrupted installation can be diagnosed/uninstalled.
    install -o root -g root -m 750 "$(readlink -f -- "${BASH_SOURCE[0]}")" "$MANAGER"
    if [ "$FIREWALL" = yes ]; then
        cat >/etc/systemd/system/personal-vault-firewall.service <<EOF
[Unit]
Description=Private vault web port firewall rules only
After=network-pre.target
Before=nginx.service
[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=$MANAGER firewall-apply
ExecStop=$MANAGER firewall-remove
[Install]
WantedBy=multi-user.target
EOF
        systemctl daemon-reload
        systemctl enable --now personal-vault-firewall.service
    fi
    install -d -m 755 /var/www/personal-vault-acme/.well-known/acme-challenge
    if [ -e /etc/nginx/sites-enabled/default ]; then
        cp -a /etc/nginx/sites-enabled/default "$CONF/nginx-default-symlink"
        rm /etc/nginx/sites-enabled/default
    fi
    cat >"$NGINXCONF" <<EOF
server {
    listen 80;
    server_name $DOMAIN;
    location ^~ /.well-known/acme-challenge/ { root /var/www/personal-vault-acme; }
    location / { return 503; }
}
EOF
    ln -s "$NGINXCONF" "$NGINXLINK"
    nginx -t
    systemctl enable --now nginx
    if [ "$certmode" = 1 ]; then
        log '请确保A/AAAA正确、云安全组TCP80/443已放行。支持橙云，但ACME验证路径不能被访问策略拦截。'
        certbot certonly --webroot -w /var/www/personal-vault-acme --cert-name personal-vault \
            -d "$DOMAIN" --non-interactive --agree-tos --email "$email" --keep-until-expiring
        sslcert=/etc/letsencrypt/live/personal-vault/fullchain.pem
        sslkey=/etc/letsencrypt/live/personal-vault/privkey.pem
    else
        # Preserve the existing chain paths through root-only symlinks; original files are not modified.
        ln -s "$cert" "$CONF/fullchain.pem"
        ln -s "$key" "$CONF/privkey.pem"
        sslcert=$CONF/fullchain.pem;sslkey=$CONF/privkey.pem
    fi
    validate_certificate "$sslcert" "$sslkey" "$DOMAIN"
    if [ "$certmode" = 1 ]; then systemctl enable --now certbot.timer; fi
    groupadd --system personal-vault
    useradd --no-create-home --home-dir /files --shell /usr/sbin/nologin --gid personal-vault "$VAULTUSER"
    install -d -m 755 -o root -g root "$BASE"
    install -d -m 2770 -o "$VAULTUSER" -g personal-vault "$BASE/files"
    setfacl -m d:u::rwx,d:g::rwx,d:o::--- "$BASE/files"
    install -d -m 700 -o "$VAULTUSER" -g personal-vault "$STATE"
    install -o root -g root -m 755 "$WORK/filebrowser" "$LIB/filebrowser"
    "$LIB/filebrowser" -d "$STATE/filebrowser.db" config init \
        --address 127.0.0.1 --port 18088 --root "$BASE/files" \
        --locale zh-cn --signup=false --disableExec=true --perm.execute=false --perm.share=false \
        --disableThumbnails --disablePreviewResize --disableImageResolutionCalc \
        --fileMode 0660 --dirMode 02770 --minimumPasswordLength 14 \
        --branding.name '私人文件柜' --branding.disableExternal >/dev/null
    write_password_helper
    python3 "$LIB/passwords.py" --initial
    chown -R "$VAULTUSER":personal-vault "$STATE"
    chmod 600 "$STATE/filebrowser.db"
    cat >"$UNIT" <<EOF
[Unit]
Description=Private web file cabinet
After=network.target
[Service]
User=$VAULTUSER
Group=personal-vault
WorkingDirectory=$STATE
ExecStart=$LIB/filebrowser --database $STATE/filebrowser.db
Restart=on-failure
RestartSec=5
UMask=0007
NoNewPrivileges=true
PrivateTmp=true
ProtectSystem=strict
ProtectHome=true
ReadWritePaths=$STATE $BASE/files
MemoryMax=256M
[Install]
WantedBy=multi-user.target
EOF
    cat >"$SSHCONF" <<EOF
Match User $VAULTUSER
    ChrootDirectory $BASE
    ForceCommand internal-sftp -d /files -u 0007
    PasswordAuthentication yes
    KbdInteractiveAuthentication no
    DisableForwarding yes
    PermitTTY no
    X11Forwarding no
Match all
EOF
    sshd -t
    # Verify effective rules, not just syntax; existing ssh policies can override a Match block.
    sshd -T -C "user=$VAULTUSER,host=localhost,addr=127.0.0.1" >"$WORK/sshd-effective"
    grep -qx "chrootdirectory $BASE" "$WORK/sshd-effective" || die 'SFTP隔离规则没有生效，已停止安装。'
    grep -qx 'passwordauthentication yes' "$WORK/sshd-effective" || die '现有SSH策略阻止此用户密码认证。'
    grep -qx 'disableforwarding yes' "$WORK/sshd-effective" || die '转发限制没有生效。'
    systemctl reload ssh
    cat >/etc/nginx/conf.d/personal-vault-limits.conf <<'EOF'
limit_req_zone $binary_remote_addr zone=personal_vault_login:1m rate=10r/m;
EOF
    cat >"$NGINXCONF" <<EOF
server {
    listen 80;
    server_name $DOMAIN;
    location ^~ /.well-known/acme-challenge/ { root /var/www/personal-vault-acme; }
    location / { return 301 https://$DOMAIN\$request_uri; }
}
server {
    listen 443 ssl;
    server_name $DOMAIN;
    ssl_certificate $sslcert;
    ssl_certificate_key $sslkey;
    ssl_protocols TLSv1.2 TLSv1.3;
    client_max_body_size 90m;
    client_body_timeout 120s;
    add_header X-Content-Type-Options nosniff always;
    add_header Referrer-Policy same-origin always;
    location = /api/login {
        limit_req zone=personal_vault_login burst=5 nodelay;
        limit_req_status 429;
        proxy_pass http://127.0.0.1:18088;
        proxy_set_header Host \$host;
        proxy_set_header X-Forwarded-Proto https;
    }
    location ^~ /api/public { return 403; }
    location ^~ /api/share { return 403; }
    location /share { return 403; }
    location / {
        proxy_pass http://127.0.0.1:18088;
        proxy_http_version 1.1;
        proxy_set_header Host \$host;
        proxy_set_header X-Forwarded-Proto https;
        proxy_set_header Upgrade \$http_upgrade;
        proxy_set_header Connection "upgrade";
        proxy_read_timeout 300s;
        proxy_request_buffering off;
    }
}
EOF
    install -d -m 755 /etc/letsencrypt/renewal-hooks/deploy
    cat >/etc/letsencrypt/renewal-hooks/deploy/60-personal-vault-nginx <<'EOF'
#!/bin/sh
/usr/sbin/nginx -t && /bin/systemctl reload nginx
EOF
    chmod 750 /etc/letsencrypt/renewal-hooks/deploy/60-personal-vault-nginx
    nginx -t
    systemctl daemon-reload
    systemctl enable --now personal-vault.service
    systemctl reload nginx
    curl --noproxy '*' --proto '=https' --tlsv1.2 -fsS --max-time 15 --retry 5 --retry-connrefused --retry-delay 1 \
        --resolve "$DOMAIN:443:127.0.0.1" "https://$DOMAIN/" -o /dev/null
    local result
    result=$(curl --noproxy '*' -sS --max-time 10 --resolve "$DOMAIN:443:127.0.0.1" -o /dev/null -w '%{http_code}' "https://$DOMAIN/api/resources/")
    [ "$result" = 401 ] || die '匿名文件访问限制未通过检查。'
    python3 - "$CONF/install.json" <<'PYDONE'
import json,sys
from pathlib import Path
p=Path(sys.argv[1]);j=json.loads(p.read_text());j['complete']=True;p.write_text(json.dumps(j,indent=2)+'\n')
PYDONE
    INSTALLING=0
    log '安装及本机HTTPS/匿名访问检查通过。请另行测试公网网页和SFTP。'
    connection_info
}
change_passwords(){
    lock_action
    require_install
    [ -f "$LIB/passwords.py" ] || die '安装未到密码设置阶段，请排查或卸载未完成的安装。'
    python3 "$LIB/passwords.py"
}
connection_info(){
    load_config
    printf '\n网页：https://%s\n网页用户名：%s\nSFTP主机：%s\nSFTP用户名：%s\nSFTP目录：/files\n服务器实际文件目录：%s/files\n' "$DOMAIN" "$VAULTUSER" "$SFTPHOST" "$VAULTUSER" "$BASE"
    printf '\nSSH当前配置端口（SFTP使用相同端口）：\n'
    sshd -T | awk '$1=="port" {print $2}'
    printf '\n服务器ED25519主机指纹（首次连接时核对）：\n'
    if [ -f /etc/ssh/ssh_host_ed25519_key.pub ]; then ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub; fi
    printf '\n密码不会显示。两端共用文件，删除同样生效；文件没有独立备份功能。\n'
    printf '如启用Cloudflare橙云，SSL/TLS使用完全（严格）。SFTP必须连接真实IP或灰云域名。\n'
}
status_app(){
    require_install
    systemctl --no-pager --full status personal-vault.service nginx.service || true
    printf '\n磁盘/内存：\n';df -h "$BASE";free -h
    printf '\n监听：\n';ss -lntp | grep -E '(:22 |:80 |:443 |:18088 )' || true
    printf '\n续期定时器（仅自动证书模式负责续期）：\n';systemctl list-timers certbot.timer --no-pager || true
    printf '\n文件柜日志：\n';journalctl -u personal-vault.service -n 12 --no-pager
}
uninstall_app(){
    lock_action
    load_config
    local reply
    printf '将停止文件柜、移除本脚本服务/SSH限制/网页配置。上传文件、数据库和原证书会保留。\n'
    printf '为避免遗留账户和UID复用风险，专用账户会删除，保留数据改为root所有并限制目录访问。\n'
    ask reply '确认卸载？输入 yes' no
    if [ "$reply" != yes ]; then log '已取消。';return 0;fi
    # Back up authentication data and operational settings, not a duplicate of all uploaded data.
    local backup
    backup=/var/backups/personal-vault/uninstall-$(date -u +%Y%m%dT%H%M%SZ)-$$
    install -d -m 700 "$backup"
    systemctl disable --now personal-vault.service 2>/dev/null || true
    # If an SFTP connection remains active, stop here before deleting account or chroot policy.
    if id "$VAULTUSER" >/dev/null 2>&1 && pgrep -u "$VAULTUSER" >/dev/null; then
        die '专用用户仍有连接/进程。请关闭SFTP后重试卸载；文件柜现已停止。'
    fi
    cp -a "$CONF" "$backup/config"
    [ ! -d "$STATE" ] || cp -a "$STATE" "$backup/state"
    # Lock/delete account BEFORE removing Match restrictions. Retain restrictions if deletion fails.
    if id "$VAULTUSER" >/dev/null 2>&1; then
        usermod -L "$VAULTUSER"
        userdel "$VAULTUSER" || die '用户删除失败，已保留SFTP限制，请排查。'
    fi
    # Keep retained data private even if this numeric UID is assigned to a future user.
    local retained_dir
    for retained_dir in "$BASE" "$STATE"; do
        if [ -d "$retained_dir" ]; then
            chown -hR -P root:root "$retained_dir"
            chmod 700 "$retained_dir"
        fi
    done
    if getent group personal-vault >/dev/null; then groupdel personal-vault; fi
    rm -f "$SSHCONF"
    sshd -t
    systemctl reload ssh
    rm -f "$NGINXLINK" "$NGINXCONF" /etc/nginx/conf.d/personal-vault-limits.conf
    if [ -L "$CONF/nginx-default-symlink" ] && [ ! -e /etc/nginx/sites-enabled/default ]; then
        cp -a "$CONF/nginx-default-symlink" /etc/nginx/sites-enabled/default
    fi
    nginx -t
    systemctl reload nginx
    systemctl disable --now personal-vault-firewall.service 2>/dev/null || true
    firewall_remove
    rm -f "$UNIT" /etc/systemd/system/personal-vault-firewall.service /etc/letsencrypt/renewal-hooks/deploy/60-personal-vault-nginx
    systemctl daemon-reload
    # Keep certbot certificate/account untouched; the user can explicitly manage it later.
    rm -rf -- "$LIB" "$CONF"
    rm -f "$MANAGER"
    log "已卸载；文件保留在 $BASE/files，数据库保留在 $STATE。账户配置备份：$backup"
    printf 'Nginx、certbot及系统依赖包未卸载；证书账户/原证书、数据目录和运行日志保留。\n'
    printf '不会自动清空文件或重用保留目录。若重装，请先核对并迁移数据，不要盲目删除。\n'
}
show_menu(){
    WORK=$(mktemp -d)
    local runner="$WORK/menu-runner.sh" choice action rc
    cp -- "$(readlink -f -- "${BASH_SOURCE[0]}")" "$runner";chmod 700 "$runner"
    while true; do
        printf '\n==================================\n      私人网页文件柜 + SFTP\n==================================\n'
        if [ -f "$CONF/.managed" ]; then printf '发现安装记录（含未完成安装）\n';else printf '未发现本脚本安装记录\n';fi
        printf '\n  1. 安装网页文件柜 + SFTP\n  2. 修改网页 / SFTP 密码\n  3. 查看连接信息\n  4. 查看服务状态\n  5. 卸载（保留文件）\n  6. 退出\n\n'
        ask choice '请输入 1–6' 6
        case "$choice" in
          1) action=install;;2) action=passwords;;3) action=info;;4) action=status;;5) action=uninstall;;
          6) printf '已退出。\n';return 0;;*) printf '无效选项，请重新输入。\n';continue;;
        esac
        if bash "$runner" "$action"; then printf '\n操作结束，返回菜单。\n';else rc=$?;printf '\n操作失败或取消（%s），请查看上方提示。\n' "$rc";fi
    done
}
usage(){
    cat <<'EOF'
私人文件柜一键脚本（独立空机，Ubuntu 22.04/24.04，x86_64/ARM64）
  sudo bash filecabinet-setup.sh          中文菜单
  sudo bash filecabinet-setup.sh install  安装
  sudo personal-vault                    安装后管理菜单
  sudo personal-vault passwords          修改密码
  sudo personal-vault info               查看连接信息
  sudo personal-vault status             查看服务状态
  sudo personal-vault uninstall          卸载，保留上传文件和数据库
  bash filecabinet-setup.sh help          帮助
不会接管现有手工部署的文件柜；不包含博客备份；无无人值守自动更新。
EOF
}
main(){
    local action=${1:-menu}
    case "$action" in help|-h|--help) usage;return;;esac
    require_root
    case "$action" in
      menu) show_menu;;install) install_app;;passwords) change_passwords;;info) connection_info;;status) status_app;;uninstall) uninstall_app;;
      firewall-apply) firewall_apply;;firewall-remove) firewall_remove;;
      *) die '未知命令，请用help。';;
    esac
}
if [[ ${BASH_SOURCE[0]} = "$0" ]];then main "$@";fi
