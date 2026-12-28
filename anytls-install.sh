#!/usr/bin/env bash
# Debian/Ubuntu + systemd; standalone AnyTLS server. Requires a DNS name and TCP 80.
set -Eeuo pipefail
umask 077
fail() { echo "错误：$*" >&2; exit 1; }
trap 'echo "安装未完成（第 $LINENO 行）。已创建的文件或证书不会自动删除，请检查后再重试。" >&2' ERR
[[ ${EUID} -eq 0 ]] || fail '请用 sudo 运行'
[[ -t 0 || ( -n ${DOMAIN:-} && -n ${EMAIL:-} ) ]] || fail '非交互模式需设置 DOMAIN 和 EMAIL'
command -v apt-get >/dev/null || fail '仅支持 Debian/Ubuntu'
[[ -d /run/systemd/system ]] || fail '需要正在运行的 systemd'
case "$(uname -m)" in
  x86_64|amd64) ARCH=amd64 ;;
  aarch64|arm64) ARCH=arm64 ;;
  *) fail '仅支持 x86_64/AMD64 和 aarch64/ARM64（不支持 32 位 ARM）' ;;
esac
if [[ -z ${DOMAIN:-} ]]; then read -r -p '域名（已解析到本机）：' DOMAIN; fi
if [[ -z ${EMAIL:-} ]]; then read -r -p "证书通知邮箱：" EMAIL; fi
PORT=${PORT:-8443}
[[ ${#DOMAIN} -le 253 && $DOMAIN == *.* && $DOMAIN =~ ^[a-zA-Z0-9]([a-zA-Z0-9.-]*[a-zA-Z0-9])?$ && $DOMAIN != *..* ]] || fail '域名格式无效'
[[ $EMAIL != -* && $EMAIL != *[[:space:]]* && $EMAIL == *@* ]] || fail '邮箱格式无效'
[[ $PORT =~ ^[1-9][0-9]{0,4}$ ]] && (( PORT <= 65535 )) || fail '端口无效'
(( PORT != 80 )) || fail '服务端口不能是 80'
bootstrap=()
command -v flock >/dev/null || bootstrap+=(util-linux)
command -v ss >/dev/null || bootstrap+=(iproute2)
if ((${#bootstrap[@]})); then
  echo "检测到缺少基础组件：${bootstrap[*]}，正在安装..."
  export DEBIAN_FRONTEND=noninteractive
  apt-get -o DPkg::Lock::Timeout=120 update
  apt-get -o DPkg::Lock::Timeout=120 install -y "${bootstrap[@]}"
fi
command -v flock >/dev/null || fail '安装后仍找不到 flock'
command -v ss >/dev/null || fail '安装后仍找不到 ss'
exec 9>/run/lock/sing-box-anytls-install.lock
flock -n 9 || fail '已有安装进程在运行'
BASE=/etc/sing-box-anytls
BIN=/usr/local/lib/sing-box-anytls/sing-box
UNIT=/etc/systemd/system/sing-box-anytls.service
HOOK=/etc/letsencrypt/renewal-hooks/deploy/sing-box-anytls-restart
[[ ! -e $BASE && ! -e $BIN && ! -e $UNIT && ! -e $HOOK ]] || fail '检测到本脚本已有文件；为避免覆盖，退出。请先备份并人工处理。'
for p in 80 "$PORT"; do
  if ss -H -ltn "sport = :$p" | grep -q .; then fail "TCP $p 已被占用；不会停止现有服务"; fi
done
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
export DEBIAN_FRONTEND=noninteractive
# Only install missing runtime dependencies; do not change unrelated packages.
missing=()
for pair in curl:curl python3:python3 certbot:certbot openssl:openssl tar:tar; do
  cmd=${pair%%:*}; pkg=${pair#*:}
  command -v "$cmd" >/dev/null 2>&1 || missing+=("$pkg")
done
[[ -s /etc/ssl/certs/ca-certificates.crt ]] || missing+=(ca-certificates)
if ((${#missing[@]})); then
  echo "检测到缺少组件：${missing[*]}，正在安装..."
  apt-get -o DPkg::Lock::Timeout=120 update
  apt-get -o DPkg::Lock::Timeout=120 install -y "${missing[@]}"
else
  echo '必要组件已安装。'
fi
# Reuse a compatible existing executable by copying it to an isolated location.
# This does not alter the existing sing-box service or configuration.
EXISTING=$(command -v sing-box || true)
USE_EXISTING=0
if [[ -n $EXISTING ]]; then
  EXISTING_VERSION=$("$EXISTING" version 2>/dev/null | head -n 1 || true)
  if python3 - "$EXISTING_VERSION" <<'PYVER'
import re, sys
m = re.search(r'\bversion\s+v?(\d+)\.(\d+)\.(\d+)(?:\s|$)', sys.argv[1], re.I)
sys.exit(0 if m and tuple(map(int, m.groups())) >= (1,12,0) else 1)
PYVER
  then
    echo "发现兼容的 sing-box：$EXISTING_VERSION；复制到独立目录使用。"
    cp -L -- "$EXISTING" "$TMP/sing-box"
    ASSET=('' '' "$EXISTING_VERSION（本机已有）")
    USE_EXISTING=1
  else
    echo "检测到 sing-box，但版本无法确认兼容；将独立下载安装稳定版，不覆盖已有版本。"
  fi
fi
if (( ! USE_EXISTING )); then
# GitHub release metadata supplies the expected digest; this is not an independent signature.
curl --fail --silent --show-error --location --proto '=https' --proto-redir '=https' --connect-timeout 15 --max-time 90 \
  https://api.github.com/repos/SagerNet/sing-box/releases/latest -o "$TMP/release.json"
python3 - "$TMP/release.json" "$ARCH" "$TMP/asset" <<'PY'
import json, re, sys
r=json.load(open(sys.argv[1], encoding='utf-8'))
tag=r.get('tag_name','')
if not re.fullmatch(r'v\d+\.\d+\.\d+',tag): raise SystemExit('不是稳定版本')
version=tuple(map(int,tag[1:].split('.')))
if version < (1,12,0): raise SystemExit('sing-box 版本过旧，不支持 AnyTLS')
name='sing-box-'+tag[1:]+'-linux-'+sys.argv[2]+'.tar.gz'
a=next((x for x in r['assets'] if x['name']==name),None)
if not a or not re.fullmatch(r'sha256:[0-9a-f]{64}',a.get('digest') or ''): raise SystemExit('未找到所需架构或 SHA-256 摘要')
url=a.get('browser_download_url','')
expected='https://github.com/SagerNet/sing-box/releases/download/'+tag+'/'+name
if url != expected: raise SystemExit('发布文件 URL 不匹配')
open(sys.argv[3],'w').write(url+'\n'+a['digest'][7:]+'\n'+tag+'\n')
PY
mapfile -t ASSET < "$TMP/asset"
curl --fail --silent --show-error --location --proto '=https' --proto-redir '=https' --connect-timeout 15 --max-time 180 "${ASSET[0]}" -o "$TMP/sing-box.tar.gz"
printf '%s  %s\n' "${ASSET[1]}" "$TMP/sing-box.tar.gz" | sha256sum -c -
# Extract only the expected regular binary, not arbitrary archive paths.
python3 - "$TMP/sing-box.tar.gz" "$TMP/sing-box" "${ASSET[2]}" <<'PY'
import sys, tarfile
with tarfile.open(sys.argv[1], 'r:gz') as t:
    items=[m for m in t.getmembers() if m.name.endswith('/sing-box') and m.isfile()]
    if len(items)!=1 or items[0].size > 150*1024*1024: raise SystemExit('发布包二进制异常')
    f=t.extractfile(items[0])
    with open(sys.argv[2],'wb') as out:
        while chunk:=f.read(1024*1024): out.write(chunk)
PY
fi
chmod 755 "$TMP/sing-box"
"$TMP/sing-box" version >/dev/null
# Standalone issuance; never modify the web server or automatically open firewall ports.
certbot certonly --standalone --non-interactive --agree-tos --email "$EMAIL" --domain "$DOMAIN" --keep-until-expiring
# v1.2 修复：certbot 可能复用既有 lineage（名称不等于域名），按域名解析真实证书路径。
# 注意：heredoc 占用 stdin，certbot 输出必须经临时文件传递，不能用管道。
certbot certificates 2>/dev/null > "$TMP/certbot-certs.txt" || true
CERT_KEY=$(python3 - "$DOMAIN" "$TMP/certbot-certs.txt" <<'PYCERT'
import sys
domain = sys.argv[1]
cert = key = None
hit = False
with open(sys.argv[2], encoding='utf-8', errors='replace') as f:
    for ln in f:
        s = ln.strip()
        if s.startswith('Domains:') and domain in s.split():
            hit = True
        elif hit and s.startswith('Certificate Path:'):
            cert = s.split(None, 2)[2]
        elif hit and s.startswith('Private Key Path:'):
            key = s.split(None, 3)[3]
            break
if not (cert and key):
    raise SystemExit(1)
print(cert, key)
PYCERT
) || CERT_KEY=''
CERT=${CERT_KEY%% *}
KEY=${CERT_KEY#* }
[[ -n $CERT && -n $KEY && -r $CERT && -r $KEY ]] || fail '未找到覆盖本域名的可读证书；请检查 certbot 输出与 lineage 名称'
mkdir -p -m 700 "$BASE"
PASSWORD=$(openssl rand -hex 24)
export DOMAIN PORT PASSWORD CERT KEY
python3 - "$BASE" <<'PY'
import json, os, sys
p=sys.argv[1]; e=os.environ
server={'log':{'level':'warn'},'inbounds':[{'type':'anytls','tag':'anytls-in','listen':'0.0.0.0','listen_port':int(e['PORT']), 'users':[{'name':'user','password':e['PASSWORD']}], 'tls':{'enabled':True,'certificate_path':e['CERT'],'key_path':e['KEY']}}], 'outbounds':[{'type':'direct','tag':'direct'}]}
client={'outbounds':[{'type':'anytls','tag':'anytls-out','server':e['DOMAIN'],'server_port':int(e['PORT']),'password':e['PASSWORD'],'tls':{'enabled':True,'server_name':e['DOMAIN']}}]}
for name,obj in [('config.json',server),('client-outbound.json',client)]:
    with open(p+'/'+name,'w',encoding='utf-8') as f: json.dump(obj,f,indent=2); f.write('\n')
PY
SHARE_LINK="anytls://${PASSWORD}@${DOMAIN}:${PORT}?sni=${DOMAIN}&insecure=0#${DOMAIN}"
unset PASSWORD
"$TMP/sing-box" check -c "$BASE/config.json"
install -d -m 755 "$(dirname "$BIN")"
install -m 755 "$TMP/sing-box" "$BIN"
cat > "$UNIT" <<EOFUNIT
[Unit]
Description=sing-box AnyTLS server
After=network-online.target
Wants=network-online.target
[Service]
Type=simple
ExecStart=$BIN run -c $BASE/config.json
Restart=on-failure
RestartSec=3
NoNewPrivileges=true
PrivateTmp=true
ProtectSystem=strict
ProtectHome=true
[Install]
WantedBy=multi-user.target
EOFUNIT
chmod 644 "$UNIT"
install -d -m 755 "$(dirname "$HOOK")"
cat > "$HOOK" <<'EOFHOOK'
#!/bin/sh
# certbot executes deploy hooks after a successful renewal.
if systemctl is-active --quiet sing-box-anytls.service; then
  systemctl restart sing-box-anytls.service
fi
EOFHOOK
chmod 755 "$HOOK"
systemctl daemon-reload
systemctl enable --now sing-box-anytls.service
systemctl is-active --quiet sing-box-anytls.service || fail '服务未运行，请检查 journalctl -u sing-box-anytls'
printf '\n安装完成：%s，架构 %s，版本 %s，TCP 端口 %s\n' "$DOMAIN" "$ARCH" "${ASSET[2]}" "$PORT"
printf '分享链接（含密码，勿公开；v2rayN/NekoBox 可剪贴板直接导入）：\n  %s\n' "$SHARE_LINK"
printf '客户端出站配置（含密码，勿公开）：sudo cat %s/client-outbound.json\n' "$BASE"
printf '日志：sudo journalctl -u sing-box-anytls -e\n'
echo '请在系统防火墙和云安全组放行 TCP 80（签发/续期）及服务端口；本脚本不会更改防火墙。'
echo '请验证证书自动续期定时器以及客户端实际连接；已有 Web 服务占用 80 时需改用其他验证方式。'
