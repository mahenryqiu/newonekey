#!/usr/bin/env bash

#====================================================
#  newonekey - 3x-ui + Nginx (REALITY Fallback & Reverse Proxy)
#  Repo: https://github.com/mahenryqiu/newonekey
#  Supported OS: Debian 11+ / Ubuntu 20.04+
#====================================================

set -o pipefail

export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin

SCRIPT_VERSION="1.3.2"
REPO_RAW_URL="https://raw.githubusercontent.com/mahenryqiu/newonekey/main/install.sh"
XUI_INSTALL_URL="https://raw.githubusercontent.com/mhsanaei/3x-ui/master/install.sh"

NGINX_CONF_DIR="/etc/nginx/conf.d"
ACME_WEBROOT="/var/www/acme"
SITES_ROOT="/var/www/sites"
SSL_ROOT="/etc/nginx/ssl"
ACME_HOME="${HOME}/.acme.sh"

# Colors
GREEN="\033[32m"
RED="\033[31m"
YELLOW="\033[33m"
BLUE="\033[36m"
PLAIN="\033[0m"

OK="${GREEN}[OK]${PLAIN}"
WARN="${YELLOW}[WARN]${PLAIN}"
ERR="${RED}[ERROR]${PLAIN}"

# OS info (populated by check_os)
OS_ID=""
OS_VERSION_MAJOR=""
OS_CODENAME=""

print_ok()   { echo -e "${OK} $1"; }
print_warn() { echo -e "${WARN} $1"; }
print_err()  { echo -e "${ERR} $1"; }

die() {
  print_err "$1"
  exit 1
}

require_root() {
  if [[ "${EUID:-$(id -u)}" -ne 0 ]]; then
    die "请使用 root 用户运行本脚本 (sudo -i)"
  fi
}

check_os() {
  if [[ ! -f /etc/os-release ]]; then
    die "无法识别操作系统（缺少 /etc/os-release）"
  fi
  # shellcheck disable=SC1091
  source /etc/os-release
  OS_ID="${ID}"
  OS_VERSION_MAJOR="$(echo "${VERSION_ID}" | cut -d '.' -f1)"
  OS_CODENAME="${VERSION_CODENAME:-}"

  case "${OS_ID}" in
    debian)
      if [[ "${OS_VERSION_MAJOR}" -lt 11 ]]; then
        die "仅支持 Debian 11 及以上版本（当前：Debian ${VERSION_ID}）"
      fi
      ;;
    ubuntu)
      if [[ "${OS_VERSION_MAJOR}" -lt 20 ]]; then
        die "仅支持 Ubuntu 20.04 及以上版本（当前：Ubuntu ${VERSION_ID}）"
      fi
      ;;
    *)
      die "当前系统 ${OS_ID} ${VERSION_ID} 不在支持列表内（仅支持 Debian 11+ / Ubuntu 20.04+）"
      ;;
  esac

  if [[ -z "${OS_CODENAME}" ]] && command -v lsb_release >/dev/null 2>&1; then
    OS_CODENAME="$(lsb_release -cs)"
  fi
}

gen_random_path() {
  local len="${1:-10}"
  tr -dc 'a-z0-9' </dev/urandom | head -c "${len}"
}

normalize_path() {
  local p="$1"
  # Remove leading/trailing slashes then wrap cleanly as /path/
  p="${p#/}"
  p="${p%/}"
  if [[ -z "${p}" ]]; then
    echo ""
  else
    echo "/${p}/"
  fi
}

validate_domain() {
  local d="$1"
  if [[ ! "${d}" =~ ^[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?)+$ ]]; then
    return 1
  fi
  return 0
}

validate_port() {
  local p="$1"
  if [[ "${p}" =~ ^[0-9]+$ ]] && [[ "${p}" -ge 1 && "${p}" -le 65535 ]]; then
    return 0
  fi
  return 1
}

check_port_available() {
  local port="$1"
  local bind_desc="${2:-端口}"
  local listeners=""

  if command -v ss >/dev/null 2>&1; then
    listeners="$(ss -tulnp 2>/dev/null | grep -E "[:.]${port}[[:space:]]" || true)"
  elif command -v lsof >/dev/null 2>&1; then
    listeners="$(lsof -i:"${port}" -sTCP:LISTEN 2>/dev/null || true)"
  fi

  if [[ -n "${listeners}" ]]; then
    print_warn "${bind_desc} ${port} 当前已被占用："
    echo "${listeners}"
    read -rp "是否仍要继续？(y/N): " cont
    case "${cont}" in
      [yY]|[yY][eE][sS]) return 0 ;;
      *) return 1 ;;
    esac
  fi
  return 0
}

check_firewall_hint() {
  local ports=("$@")
  if command -v ufw >/dev/null 2>&1; then
    if ufw status 2>/dev/null | grep -qi "Status: active"; then
      print_warn "检测到 ufw 防火墙已启用（本脚本不会关闭防火墙）"
      read -rp "是否使用 ufw 放行端口 ${ports[*]}？(Y/n): " allow_ufw
      if [[ ! "${allow_ufw}" =~ ^[nN]$ ]]; then
        for p in "${ports[@]}"; do
          ufw allow "${p}/tcp" >/dev/null 2>&1 && print_ok "ufw 已放行 ${p}/tcp"
        done
      fi
    fi
  elif command -v firewall-cmd >/dev/null 2>&1; then
    if systemctl is-active --quiet firewalld 2>/dev/null; then
      print_warn "检测到 firewalld 防火墙已启用（本脚本不会关闭防火墙）"
      read -rp "是否使用 firewalld 放行端口 ${ports[*]}？(Y/n): " allow_fw
      if [[ ! "${allow_fw}" =~ ^[nN]$ ]]; then
        for p in "${ports[@]}"; do
          firewall-cmd --permanent --add-port="${p}/tcp" >/dev/null 2>&1
        done
        firewall-cmd --reload >/dev/null 2>&1 && print_ok "firewalld 已放行 ${ports[*]}"
      fi
    fi
  fi
}

get_public_ip() {
  local ip_ver="$1" # 4 or 6
  local ip=""
  for url in "https://api.ipify.org" "https://ifconfig.me/ip" "https://icanhazip.com"; do
    ip="$(curl -s"${ip_ver}" -m 5 "${url}" 2>/dev/null | tr -d '[:space:]')"
    if [[ -n "${ip}" ]]; then
      echo "${ip}"
      return 0
    fi
  done
  return 1
}

check_domain_dns() {
  local domain="$1"
  local v4 v6 resolved=""
  v4="$(get_public_ip 4 || true)"
  v6="$(get_public_ip 6 || true)"

  if command -v getent >/dev/null 2>&1; then
    resolved="$(getent ahosts "${domain}" 2>/dev/null | awk '{print $1}' | sort -u | tr '\n' ' ')"
  elif command -v dig >/dev/null 2>&1; then
    resolved="$(dig +short A "${domain}" AAAA "${domain}" 2>/dev/null | tr '\n' ' ')"
  fi

  echo -e "  本机公网 IPv4: ${BLUE}${v4:-无}${PLAIN}"
  echo -e "  本机公网 IPv6: ${BLUE}${v6:-无}${PLAIN}"
  echo -e "  域名当前解析 : ${BLUE}${resolved:-未解析到}${PLAIN}"

  if [[ -n "${v4}" && "${resolved}" == *"${v4}"* ]] || [[ -n "${v6}" && "${resolved}" == *"${v6}"* ]]; then
    print_ok "域名 DNS 解析与本机 IP 匹配"
    return 0
  fi

  print_warn "域名解析似乎与本机公网 IP 不一致（如果使用了 Cloudflare 橙云代理或 DNS-01 模式可忽略）"
  read -rp "是否继续？(y/N): " cont
  [[ "${cont}" =~ ^[yY]([eE][sS])?$ ]]
}

#====================================================
# 1. Debian/Ubuntu System Update & Security Hardening
#====================================================
detect_ssh_port() {
  local port=""
  if command -v sshd >/dev/null 2>&1; then
    port="$(sshd -T 2>/dev/null | awk '/^port / {print $2; exit}')"
  fi
  if [[ -z "${port}" && -f /etc/ssh/sshd_config ]]; then
    port="$(grep -E '^[[:space:]]*Port[[:space:]]+[0-9]+' /etc/ssh/sshd_config | awk '{print $2; exit}')"
  fi
  echo "${port:-22}"
}

system_init_and_hardening() {
  require_root
  check_os

  local ssh_port
  ssh_port="$(detect_ssh_port)"

  echo ""
  echo -e "${BLUE}=== Debian/Ubuntu 系统更新与安全加固 (适配 Debian 12+) ===${PLAIN}"
  echo -e "  检测到当前系统 : ${GREEN}${OS_ID} ${OS_VERSION_MAJOR} (${OS_CODENAME})${PLAIN}"
  echo -e "  检测到 SSH 端口: ${GREEN}${ssh_port}${PLAIN}"
  echo ""

  # 1) System update & essential packages
  print_ok "[1/5] 更新系统软件包并安装基础安全工具..."
  export DEBIAN_FRONTEND=noninteractive
  apt-get update -y || die "apt-get update 失败"
  apt-get upgrade -y -o Dpkg::Options::="--force-confdef" -o Dpkg::Options::="--force-confold" \
    || print_warn "部分软件包升级未完成，继续执行后续步骤"
  apt-get install -y curl wget git vim ca-certificates gnupg lsb-release \
    cron socat iproute2 fail2ban ufw unattended-upgrades chrony \
    || die "安装基础工具失败"

  # Enable time sync (critical for REALITY / TLS handshakes)
  systemctl enable chrony >/dev/null 2>&1 || true
  systemctl restart chrony >/dev/null 2>&1 || true
  print_ok "时间同步服务 (chrony) 已启用"

  # 2) Automatic security updates (no auto-reboot)
  print_ok "[2/5] 配置无人值守安全更新 (unattended-upgrades)..."
  cat >/etc/apt/apt.conf.d/20auto-upgrades <<'EOF'
APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Unattended-Upgrade "1";
APT::Periodic::AutocleanInterval "7";
EOF
  cat >/etc/apt/apt.conf.d/51unattended-upgrades-local <<'EOF'
Unattended-Upgrade::Automatic-Reboot "false";
Unattended-Upgrade::Remove-Unused-Dependencies "true";
EOF
  systemctl enable unattended-upgrades >/dev/null 2>&1 || true
  systemctl restart unattended-upgrades >/dev/null 2>&1 || true
  print_ok "自动安全补丁更新已启用（已禁用自动重启，避免代理中断）"

  # 3) Fail2ban (Debian 12 systemd journal backend + nftables)
  print_ok "[3/5] 配置 Fail2ban 防 SSH 暴力破解（适配 Debian 12 systemd journal）..."
  local ban_action="nftables-multiport"
  if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -qi "Status: active"; then
    ban_action="ufw"
  elif ! command -v nft >/dev/null 2>&1; then
    ban_action="iptables-multiport"
  fi

  cat >/etc/fail2ban/jail.local <<EOF
[DEFAULT]
bantime   = 1h
findtime  = 10m
maxretry  = 5
backend   = systemd
banaction = ${ban_action}
ignoreip  = 127.0.0.1/8 ::1

[sshd]
enabled   = true
port      = ${ssh_port}
mode      = aggressive
EOF
  systemctl enable fail2ban >/dev/null 2>&1
  if systemctl restart fail2ban; then
    print_ok "Fail2ban 已启动（SSH 端口 ${ssh_port}，5 次失败封禁 1 小时，后端: systemd + ${ban_action}）"
  else
    print_warn "Fail2ban 启动失败，请运行 journalctl -u fail2ban -n 30 查看原因"
  fi

  # 4) Optional UFW firewall setup (safe: always allows current SSH port first)
  echo ""
  read -rp "[4/5] 是否启用 UFW 防火墙并自动放行 SSH(${ssh_port})、80、443 端口？(Y/n): " setup_ufw
  if [[ ! "${setup_ufw}" =~ ^[nN]$ ]]; then
    ufw default deny incoming >/dev/null 2>&1
    ufw default allow outgoing >/dev/null 2>&1
    ufw allow "${ssh_port}/tcp" comment 'SSH' >/dev/null 2>&1
    ufw allow 80/tcp comment 'HTTP/ACME' >/dev/null 2>&1
    ufw allow 443/tcp comment 'HTTPS/REALITY' >/dev/null 2>&1
    ufw --force enable >/dev/null 2>&1
    # Switch fail2ban banaction to ufw if ufw is now active
    sed -i 's/^banaction = .*/banaction = ufw/' /etc/fail2ban/jail.local
    systemctl restart fail2ban >/dev/null 2>&1 || true
    print_ok "UFW 已启用，当前放行规则："
    ufw status numbered
  else
    print_warn "已跳过 UFW 防火墙配置"
  fi

  # 5) Safe SSH hardening + BBR + file descriptor limits
  echo ""
  read -rp "[5/5] 是否应用基础 SSH 安全加固、文件句柄优化与原生 BBR？(Y/n): " apply_hardening
  if [[ ! "${apply_hardening}" =~ ^[nN]$ ]]; then
    mkdir -p /etc/ssh/sshd_config.d
    local disable_pw="no"
    if [[ -s /root/.ssh/authorized_keys ]]; then
      read -rp "检测到 /root/.ssh/authorized_keys 已配置公钥，是否禁用 SSH 密码登录（仅允许密钥登录）？(y/N): " ans_pw
      if [[ "${ans_pw}" =~ ^[yY]([eE][sS])?$ ]]; then
        disable_pw="yes"
      fi
    fi

    {
      echo "# Managed by newonekey"
      echo "PermitEmptyPasswords no"
      echo "MaxAuthTries 6"
      echo "X11Forwarding no"
      echo "ClientAliveInterval 60"
      echo "ClientAliveCountMax 3"
      if [[ "${disable_pw}" == "yes" ]]; then
        echo "PasswordAuthentication no"
        echo "KbdInteractiveAuthentication no"
      fi
    } >/etc/ssh/sshd_config.d/99-newonekey-hardening.conf

    if sshd -t 2>/dev/null; then
      systemctl reload ssh 2>/dev/null || systemctl reload sshd 2>/dev/null || true
      print_ok "SSH 基础安全配置已生效（密码登录禁用: ${disable_pw}）"
    else
      rm -f /etc/ssh/sshd_config.d/99-newonekey-hardening.conf
      print_warn "sshd -t 校验未通过，已自动回滚 SSH 加固配置以防断连"
    fi

    # File limits + BBR + basic sysctl tuning
    cat >/etc/security/limits.d/99-newonekey.conf <<'EOF'
* soft nofile 65535
* hard nofile 65535
root soft nofile 65535
root hard nofile 65535
EOF
    cat >/etc/sysctl.d/99-newonekey.conf <<'EOF'
net.core.default_qdisc = fq
net.ipv4.tcp_congestion_control = bbr
net.ipv4.tcp_syncookies = 1
net.ipv4.conf.all.rp_filter = 1
net.ipv4.conf.default.rp_filter = 1
EOF
    sysctl --system >/dev/null 2>&1
    print_ok "已开启原生 BBR、SYN Cookie 防护及 65535 文件句柄上限"
  fi

  echo ""
  print_ok "系统初始化与安全加固完成！常用状态检查命令："
  echo -e "  查看 Fail2ban 拦截状态 : ${BLUE}fail2ban-client status sshd${PLAIN}"
  echo -e "  查看防火墙规则         : ${BLUE}ufw status verbose${PLAIN}"
  echo -e "  查看 BBR 状态          : ${BLUE}sysctl net.ipv4.tcp_congestion_control${PLAIN}"
}

#====================================================
# 2. Install 3x-ui (MHSanaei/3x-ui)
#====================================================
install_3xui() {
  require_root
  print_ok "即将运行 MHSanaei/3x-ui 官方安装脚本..."
  bash <(curl -fsSL "${XUI_INSTALL_URL}")

  if [[ -x /usr/local/x-ui/x-ui ]]; then
    echo ""
    read -rp "是否现在自定义设置 3x-ui 面板登录账号和密码？(Y/n): " set_cred
    if [[ ! "${set_cred}" =~ ^[nN]$ ]]; then
      local xui_user="" xui_pass="" xui_pass2=""
      while [[ -z "${xui_user}" ]]; do
        read -rp "请输入 3x-ui 登录用户名: " xui_user
      done
      while true; do
        read -rsp "请输入 3x-ui 登录密码（输入时不显示）: " xui_pass
        echo ""
        if [[ -z "${xui_pass}" ]]; then
          print_warn "密码不能为空，请重新输入"
          continue
        fi
        read -rsp "请再次确认密码: " xui_pass2
        echo ""
        if [[ "${xui_pass}" != "${xui_pass2}" ]]; then
          print_warn "两次输入的密码不一致，请重新输入"
        else
          break
        fi
      done

      if /usr/local/x-ui/x-ui setting -username "${xui_user}" -password "${xui_pass}"; then
        systemctl restart x-ui
        print_ok "3x-ui 账号密码已更新（用户名: ${xui_user}）"
      else
        print_err "设置账号密码失败，你可稍后手动运行：/usr/local/x-ui/x-ui setting -username <账号> -password <密码>"
      fi
    fi
  fi
}

#====================================================
# 2. Install Nginx (official nginx.org repo)
#====================================================
ensure_nginx_base_config() {
  mkdir -p "${NGINX_CONF_DIR}" "${ACME_WEBROOT}" "${SITES_ROOT}" "${SSL_ROOT}"
  chmod 755 "${ACME_WEBROOT}" "${SITES_ROOT}"

  # Global helper map for safe WebSocket + HTTP/1.1 Connection header
  cat >"${NGINX_CONF_DIR}/00-websocket-map.conf" <<'EOF'
map $http_upgrade $connection_upgrade {
    default upgrade;
    ''      close;
}
EOF

  # Disable Nginx version disclosure globally if not already set
  if [[ -f /etc/nginx/nginx.conf ]]; then
    if ! grep -q "server_tokens" /etc/nginx/nginx.conf; then
      sed -i '/http {/a \    server_tokens off;' /etc/nginx/nginx.conf
    else
      sed -i 's/^[[:space:]]*#\?[[:space:]]*server_tokens.*/    server_tokens off;/' /etc/nginx/nginx.conf
    fi
  fi

  # Remove default site if it binds 80 and conflicts with ACME
  if [[ -f /etc/nginx/conf.d/default.conf ]]; then
    mv -f /etc/nginx/conf.d/default.conf /etc/nginx/conf.d/default.conf.bak
    print_ok "已备份默认配置 /etc/nginx/conf.d/default.conf -> default.conf.bak"
  fi
}

install_nginx() {
  require_root
  check_os

  print_ok "更新软件源并安装基础依赖..."
  apt-get update -y || die "apt-get update 失败"
  apt-get install -y curl gnupg2 ca-certificates lsb-release cron socat iproute2 || die "安装基础依赖失败"

  if [[ "${OS_ID}" == "debian" ]]; then
    apt-get install -y debian-archive-keyring
  else
    apt-get install -y ubuntu-keyring
  fi

  if [[ -z "${OS_CODENAME}" ]]; then
    OS_CODENAME="$(lsb_release -cs)"
  fi

  print_ok "配置 nginx.org 官方稳定源 (${OS_ID} ${OS_CODENAME})..."
  rm -f /etc/apt/sources.list.d/nginx.list /usr/share/keyrings/nginx-archive-keyring.gpg
  curl -fsSL https://nginx.org/keys/nginx_signing.key | gpg --dearmor --yes -o /usr/share/keyrings/nginx-archive-keyring.gpg \
    || die "导入 Nginx GPG 密钥失败"

  cat >/etc/apt/sources.list.d/nginx.list <<EOF
deb [signed-by=/usr/share/keyrings/nginx-archive-keyring.gpg] https://nginx.org/packages/${OS_ID} ${OS_CODENAME} nginx
EOF

  cat >/etc/apt/preferences.d/99nginx <<'EOF'
Package: *
Pin: origin nginx.org
Pin: release o=nginx
Pin-Priority: 900
EOF

  apt-get update -y || die "更新 Nginx 软件源失败"
  apt-get install -y nginx || die "安装 Nginx 失败"

  ensure_nginx_base_config

  systemctl enable nginx cron >/dev/null 2>&1
  systemctl start cron >/dev/null 2>&1

  if nginx -t; then
    systemctl restart nginx
    print_ok "Nginx $(nginx -v 2>&1 | awk -F/ '{print $2}') 安装并启动成功"
  else
    die "Nginx 配置检测失败，请运行 nginx -t 查看详情"
  fi
}

require_nginx() {
  if ! command -v nginx >/dev/null 2>&1; then
    print_warn "尚未安装 Nginx，将先自动安装 Nginx..."
    install_nginx
  else
    ensure_nginx_base_config
  fi
}

#====================================================
# ACME / SSL Certificate Management
#====================================================
install_acme_sh() {
  if [[ -x "${ACME_HOME}/acme.sh" ]]; then
    return 0
  fi
  print_ok "正在安装 acme.sh..."
  read -rp "请输入用于 Let's Encrypt 证书通知的邮箱（留空则自动生成占位邮箱）: " acme_email
  if [[ -z "${acme_email}" ]]; then
    acme_email="admin@$(hostname -f 2>/dev/null || echo 'example.com')"
  fi
  curl -fsSL https://get.acme.sh | sh -s email="${acme_email}" || die "安装 acme.sh 失败"
  "${ACME_HOME}/acme.sh" --set-default-ca --server letsencrypt
  "${ACME_HOME}/acme.sh" --upgrade --auto-upgrade
  print_ok "acme.sh 安装完成"
}

# Returns 0 on success; sets CERT_METHOD ("http" or "dns")
issue_ssl_cert() {
  local domain="$1"
  local cert_dir="${SSL_ROOT}/${domain}"
  local fullchain="${cert_dir}/fullchain.pem"
  local privkey="${cert_dir}/privkey.pem"

  install_acme_sh
  mkdir -p "${cert_dir}" "${ACME_WEBROOT}"
  chmod 755 "${ACME_WEBROOT}"

  echo ""
  echo -e "请选择 ${BLUE}${domain}${PLAIN} 的 SSL 证书申请方式："
  echo -e "  ${GREEN}1.${PLAIN} HTTP-01 (推荐，Nginx 80 端口独立目录 ${ACME_WEBROOT}，删改网站不影响续期)"
  echo -e "  ${GREEN}2.${PLAIN} DNS-01  (Cloudflare API Token，无需 80 端口，完全不依赖 webroot)"
  read -rp "请选择 [1-2] (默认 1): " method_choice
  method_choice="${method_choice:-1}"

  if [[ -f "${fullchain}" && -f "${privkey}" ]]; then
    print_warn "${domain} 的证书已存在于 ${cert_dir}"
    read -rp "是否跳过重新申请并直接复用现有证书？(Y/n): " reuse_cert
    if [[ ! "${reuse_cert}" =~ ^[nN]$ ]]; then
      if [[ "${method_choice}" == "2" ]]; then
        CERT_METHOD="dns"
      else
        CERT_METHOD="http"
      fi
      print_ok "复用现有证书：${cert_dir}"
      return 0
    fi
  fi

  "${ACME_HOME}/acme.sh" --set-default-ca --server letsencrypt >/dev/null 2>&1

  if [[ "${method_choice}" == "2" ]]; then
    CERT_METHOD="dns"
    echo ""
    echo -e "${YELLOW}提示：请先在 Cloudflare 创建具有 Zone:DNS:Edit 权限的 API Token${PLAIN}"
    read -rp "请输入 CF_Token: " cf_token
    [[ -z "${cf_token}" ]] && die "CF_Token 不能为空"
    read -rp "请输入 CF_Account_ID（可选，直接回车跳过）: " cf_account_id

    export CF_Token="${cf_token}"
    if [[ -n "${cf_account_id}" ]]; then
      export CF_Account_ID="${cf_account_id}"
    fi

    if ! "${ACME_HOME}/acme.sh" --issue --dns dns_cf -d "${domain}" -k ec-256 --force; then
      die "Cloudflare DNS-01 证书申请失败，请检查 Token 权限与域名是否托管在 Cloudflare"
    fi
  else
    CERT_METHOD="http"
    check_firewall_hint 80
    if ! check_port_available 80 "HTTP 80"; then
      die "已取消证书申请"
    fi

    # Write temporary HTTP-only ACME config so Nginx can serve /.well-known/acme-challenge/
    local tmp_conf="${NGINX_CONF_DIR}/${domain}.conf"
    cat >"${tmp_conf}" <<EOF
server {
    listen 80;
    listen [::]:80;
    server_name ${domain};

    location ^~ /.well-known/acme-challenge/ {
        root ${ACME_WEBROOT};
        default_type "text/plain";
    }

    location / {
        return 404;
    }
}
EOF
    nginx -t || die "临时 Nginx 80 配置有误"
    systemctl reload nginx || systemctl restart nginx

    if ! "${ACME_HOME}/acme.sh" --issue -d "${domain}" -k ec-256 --webroot "${ACME_WEBROOT}" --force; then
      rm -f "${tmp_conf}"
      systemctl reload nginx >/dev/null 2>&1 || true
      die "HTTP-01 证书申请失败，请确认域名已解析到本机且云安全组已放行 80 端口"
    fi
  fi

  # Install cert with safe reloadcmd (tests config before reloading Nginx)
  if ! "${ACME_HOME}/acme.sh" --install-cert -d "${domain}" --ecc \
    --fullchain-file "${fullchain}" \
    --key-file "${privkey}" \
    --reloadcmd "nginx -t && systemctl reload nginx"; then
    die "证书安装到 ${cert_dir} 失败"
  fi

  chmod 644 "${fullchain}"
  chmod 600 "${privkey}"
  print_ok "SSL 证书签发并配置自动续期成功：${cert_dir}"
}

#====================================================
# Unique Static Camouflage Site Generator
#====================================================
generate_static_site() {
  local domain="$1"
  local site_dir="${SITES_ROOT}/${domain}"

  if [[ -d "${site_dir}" ]] && [[ -n "$(ls -A "${site_dir}" 2>/dev/null)" ]]; then
    print_warn "站点目录 ${site_dir} 已存在文件"
    read -rp "是否覆盖生成新的静态伪装页？(y/N，选 N 保留你现有的网站文件): " overwrite
    if [[ ! "${overwrite}" =~ ^[yY]([eE][sS])?$ ]]; then
      print_ok "已保留现有站点目录：${site_dir}"
      return 0
    fi
  fi

  mkdir -p "${site_dir}"
  chmod 755 "${site_dir}"

  # Randomize palette, theme copy, and unique build signature so no two sites share a fingerprint
  local palettes=(
    "#0f172a|#1e293b|#38bdf8|#e2e8f0"
    "#18181b|#27272a|#a78bfa|#f4f4f5"
    "#0c1412|#13221d|#34d399|#ecfdf5"
    "#1c1917|#292524|#f59e0b|#fafaf9"
    "#f8fafc|#ffffff|#2563eb|#0f172a"
    "#fafaf9|#ffffff|#0d9488|#1c1917"
  )
  local titles=(
    "Engineering Notes & Architecture"
    "Independent Software Studio"
    "Distributed Systems & Cloud Lab"
    "Minimalist Digital Workshop"
    "Research & Technical Journal"
  )
  local subtitles=(
    "Documenting reliable infrastructure, observability, and backend engineering practices."
    "Building focused developer tools, clean interfaces, and resilient web services."
    "Field notes on Linux networking, storage internals, and automation workflows."
    "Selected essays, benchmarks, and open-source experiments."
    "Practical guides on performance tuning, security hygiene, and systems design."
  )

  local p_idx=$((RANDOM % ${#palettes[@]}))
  local t_idx=$((RANDOM % ${#titles[@]}))
  local s_idx=$((RANDOM % ${#subtitles[@]}))
  local year
  year="$(date +%Y)"
  local build_id
  build_id="$(gen_random_path 12)"
  local site_name="${domain%%.*}"
  site_name="$(echo "${site_name}" | awk '{print toupper(substr($0,1,1)) substr($0,2)}')"

  IFS='|' read -r bg_color card_color accent_color text_color <<<"${palettes[${p_idx}]}"
  local title="${titles[${t_idx}]}"
  local subtitle="${subtitles[${s_idx}]}"

  cat >"${site_dir}/style.css" <<EOF
/* build:${build_id} */
:root {
  --bg: ${bg_color};
  --card: ${card_color};
  --accent: ${accent_color};
  --text: ${text_color};
}
* { box-sizing: border-box; margin: 0; padding: 0; }
body {
  font-family: -apple-system, BlinkMacSystemFont, "Segoe UI", Roboto, Inter, sans-serif;
  background: var(--bg);
  color: var(--text);
  line-height: 1.65;
  min-height: 100vh;
  display: flex;
  flex-direction: column;
}
.wrap {
  width: 100%;
  max-width: 820px;
  margin: 0 auto;
  padding: 48px 24px;
  flex: 1;
}
header {
  display: flex;
  justify-content: space-between;
  align-items: center;
  padding-bottom: 36px;
  border-bottom: 1px solid rgba(128,128,128,0.2);
}
.brand { font-weight: 700; font-size: 1.15rem; letter-spacing: 0.02em; }
.badge {
  font-size: 0.78rem;
  padding: 4px 10px;
  border-radius: 999px;
  border: 1px solid var(--accent);
  color: var(--accent);
}
.hero { padding: 48px 0 32px; }
h1 { font-size: 2rem; line-height: 1.25; margin-bottom: 14px; }
.lead { opacity: 0.82; max-width: 640px; }
.grid {
  display: grid;
  grid-template-columns: repeat(auto-fit, minmax(220px, 1fr));
  gap: 18px;
  margin-top: 28px;
}
.card {
  background: var(--card);
  border: 1px solid rgba(128,128,128,0.18);
  border-radius: 12px;
  padding: 20px;
}
.card h2 { font-size: 1.02rem; margin-bottom: 8px; color: var(--accent); }
.card p { font-size: 0.9rem; opacity: 0.82; }
footer {
  text-align: center;
  padding: 24px;
  font-size: 0.82rem;
  opacity: 0.65;
}
EOF

  cat >"${site_dir}/index.html" <<EOF
<!DOCTYPE html>
<html lang="en">
<head>
  <meta charset="UTF-8">
  <meta name="viewport" content="width=device-width, initial-scale=1.0">
  <meta name="generator" content="static-${build_id}">
  <title>${site_name} — ${title}</title>
  <link rel="stylesheet" href="/style.css?v=${build_id}">
</head>
<body>
  <div class="wrap">
    <header>
      <div class="brand">${domain}</div>
      <span class="badge">Status: Online</span>
    </header>
    <main class="hero">
      <h1>${title}</h1>
      <p class="lead">${subtitle}</p>
      <section class="grid">
        <article class="card">
          <h2>Architecture</h2>
          <p>Clean service boundaries, predictable latency budgets, and minimal operational overhead.</p>
        </article>
        <article class="card">
          <h2>Observability</h2>
          <p>Structured telemetry, automated health checks, and fast root-cause diagnostics.</p>
        </article>
        <article class="card">
          <h2>Automation</h2>
          <p>Reproducible deployments, declarative configuration, and zero-downtime certificate rotation.</p>
        </article>
      </section>
    </main>
  </div>
  <footer>
    &copy; ${year} ${domain} &middot; Ref ${build_id}
  </footer>
</body>
</html>
EOF

  cat >"${site_dir}/robots.txt" <<'EOF'
User-agent: *
Disallow: /
EOF

  chmod -R a+rX "${site_dir}"
  print_ok "已生成独立静态伪装站：${site_dir}（可随时替换为任意你自己的静态网站文件）"
}

#====================================================
# 3. Add REALITY Fallback + 3x-ui Panel/Sub Reverse Proxy
#====================================================
add_reality_site() {
  require_root
  require_nginx

  echo ""
  echo -e "${BLUE}=== 新增 REALITY 自建回落站 + 3x-ui 面板/订阅反代 ===${PLAIN}"
  read -rp "请输入你的域名 (例如 site.example.com): " domain
  validate_domain "${domain}" || die "域名格式不正确：${domain}"

  check_domain_dns "${domain}" || die "已取消配置"

  read -rp "Nginx 本机回落端口 (供 3x-ui REALITY dest 连接，默认 8443): " fallback_port
  fallback_port="${fallback_port:-8443}"
  validate_port "${fallback_port}" || die "端口无效：${fallback_port}"
  if [[ "${fallback_port}" == "443" ]]; then
    print_warn "443 端口需留给 3x-ui REALITY 直接监听，强烈建议本机回落端口改为 8443 等非 443 端口！"
    read -rp "确认仍要设为 443 吗？(y/N): " confirm_443
    [[ "${confirm_443}" =~ ^[yY]$ ]] || die "请重新运行并设置非 443 回落端口（如 8443）"
  fi

  # 3x-ui panel reverse proxy
  local enable_panel="n"
  local panel_port=""
  local panel_path=""
  read -rp "是否配置隐藏路径反向代理 3x-ui 面板？(Y/n): " ans_panel
  if [[ ! "${ans_panel}" =~ ^[nN]$ ]]; then
    enable_panel="y"
    read -rp "请输入 3x-ui 面板本机端口 (默认 2053): " panel_port
    panel_port="${panel_port:-2053}"
    validate_port "${panel_port}" || die "面板端口无效：${panel_port}"
    local default_panel_path="/henry/"
    read -rp "请输入 3x-ui 面板根路径 WebBasePath (默认 ${default_panel_path}): " panel_path
    panel_path="$(normalize_path "${panel_path:-${default_panel_path}}")"
  fi

  # 3x-ui subscription reverse proxy
  local enable_sub="n"
  local sub_port=""
  local sub_path=""
  read -rp "是否同时反向代理 3x-ui 订阅服务？(y/N): " ans_sub
  if [[ "${ans_sub}" =~ ^[yY]([eE][sS])?$ ]]; then
    enable_sub="y"
    read -rp "请输入 3x-ui 订阅本机端口 (例如 2096): " sub_port
    validate_port "${sub_port}" || die "订阅端口无效：${sub_port}"
    local default_sub_path="/$(gen_random_path 12)/"
    read -rp "请输入订阅路径 (留空自动生成 ${default_sub_path}): " sub_path
    sub_path="$(normalize_path "${sub_path:-${default_sub_path}}")"
  fi

  # Issue SSL cert (sets CERT_METHOD)
  CERT_METHOD="http"
  issue_ssl_cert "${domain}"

  # Generate unique camouflage static site
  generate_static_site "${domain}"

  # Check if port 443 is currently unoccupied (chicken-and-egg before first REALITY inbound)
  local temp_443="n"
  if ! ss -tulnp 2>/dev/null | grep -qE '[:.]443[[:space:]]'; then
    echo ""
    print_warn "检测到公网 443 端口当前尚未被 3x-ui REALITY 监听。"
    read -rp "是否让 Nginx 临时监听 443，以便你直接浏览器访问 https://${domain}${panel_path:-/} 建好 REALITY 入站？(Y/n): " ans_temp443
    if [[ ! "${ans_temp443}" =~ ^[nN]$ ]]; then
      temp_443="y"
    fi
  fi

  # Build final Nginx config
  local conf_file="${NGINX_CONF_DIR}/${domain}.conf"
  local cert_dir="${SSL_ROOT}/${domain}"
  local site_dir="${SITES_ROOT}/${domain}"
  local panel_path_no_slash="${panel_path%/}"
  local sub_path_no_slash="${sub_path%/}"

  {
    echo "# newonekey-type: reality-fallback"
    echo "# newonekey-domain: ${domain}"
    echo "# newonekey-cert-method: ${CERT_METHOD}"
    echo "# newonekey-fallback-port: ${fallback_port}"
    [[ "${enable_panel}" == "y" ]] && echo "# newonekey-panel: 127.0.0.1:${panel_port}${panel_path}"
    [[ "${enable_sub}" == "y" ]] && echo "# newonekey-sub: 127.0.0.1:${sub_port}${sub_path}"
    echo ""
    echo "server {"
    echo "    listen 127.0.0.1:${fallback_port} ssl;"
    if [[ "${temp_443}" == "y" ]]; then
      echo "    listen 443 ssl; # newonekey-temp-443"
      echo "    listen [::]:443 ssl; # newonekey-temp-443"
    fi
    cat <<EOF
    http2 on;
    server_name ${domain};

    ssl_certificate     ${cert_dir}/fullchain.pem;
    ssl_certificate_key ${cert_dir}/privkey.pem;
    ssl_protocols       TLSv1.3;
    ssl_ecdh_curve      X25519:P-256:P-384;
    ssl_session_cache   shared:SSL:10m;
    ssl_session_timeout 1d;
    ssl_session_tickets off;

    server_tokens off;
    port_in_redirect off;
    absolute_redirect off;
    add_header Strict-Transport-Security "max-age=63072000; includeSubDomains" always;
    add_header X-Content-Type-Options "nosniff" always;
    add_header X-Frame-Options "SAMEORIGIN" always;

    root  ${site_dir};
    index index.html index.htm;

    location / {
        try_files \$uri \$uri/ =404;
    }
EOF

    if [[ "${enable_panel}" == "y" ]]; then
      cat <<EOF

    # 3x-ui Panel Reverse Proxy
    location = ${panel_path_no_slash} {
        return 301 ${panel_path};
    }
    location ^~ ${panel_path} {
        proxy_pass http://127.0.0.1:${panel_port}${panel_path};
        proxy_http_version 1.1;
        proxy_redirect off;
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto \$scheme;
        proxy_set_header Upgrade \$http_upgrade;
        proxy_set_header Connection \$connection_upgrade;
        proxy_read_timeout 86400s;
    }
EOF
    fi

    if [[ "${enable_sub}" == "y" ]]; then
      cat <<EOF

    # 3x-ui Subscription Reverse Proxy
    location = ${sub_path_no_slash} {
        return 301 ${sub_path};
    }
    location ^~ ${sub_path} {
        proxy_pass http://127.0.0.1:${sub_port}${sub_path};
        proxy_http_version 1.1;
        proxy_redirect off;
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto \$scheme;
    }
EOF
    fi

    echo "}"

    if [[ "${CERT_METHOD}" == "http" ]]; then
      cat <<EOF

server {
    listen 80;
    listen [::]:80;
    server_name ${domain};

    server_tokens off;

    # Dedicated ACME HTTP-01 endpoint (independent of static site directory)
    location ^~ /.well-known/acme-challenge/ {
        root ${ACME_WEBROOT};
        default_type "text/plain";
    }

    location / {
        return 301 https://\$host\$request_uri;
    }
}
EOF
    fi
  } >"${conf_file}"

  nginx -t || die "生成的 Nginx 配置校验失败：${conf_file}"
  systemctl reload nginx || systemctl restart nginx
  check_firewall_hint 443

  # Optionally sync 3x-ui panel settings directly via CLI (no HTTP login needed!)
  if [[ "${enable_panel}" == "y" && -x /usr/local/x-ui/x-ui ]]; then
    echo ""
    read -rp "检测到本机已安装 3x-ui，是否自动通过命令行将面板设为 127.0.0.1:${panel_port}${panel_path} 并关闭面板自身 TLS？(Y/n): " sync_xui
    if [[ ! "${sync_xui}" =~ ^[nN]$ ]]; then
      /usr/local/x-ui/x-ui setting -listenIP 127.0.0.1 -port "${panel_port}" -webBasePath "${panel_path}" \
        && /usr/local/x-ui/x-ui cert -reset >/dev/null 2>&1 \
        && systemctl restart x-ui \
        && print_ok "3x-ui 面板配置已自动同步并重启，可直接 HTTPS 访问，无需 HTTP 明文登录" \
        || print_warn "自动同步 3x-ui 失败，你可手动执行：/usr/local/x-ui/x-ui setting -listenIP 127.0.0.1 -port ${panel_port} -webBasePath ${panel_path}"
    fi
  fi

  echo ""
  echo -e "${GREEN}==================== 配置完成 ====================${PLAIN}"
  echo -e "Nginx 配置文件 : ${BLUE}${conf_file}${PLAIN}"
  echo -e "静态网站目录   : ${BLUE}${site_dir}${PLAIN} (可随意替换为你自己的网页)"
  echo -e "ACME 隔离目录  : ${BLUE}${ACME_WEBROOT}${PLAIN} (勿删，与网站完全隔离)"
  echo -e "证书存放路径   : ${BLUE}${cert_dir}/${PLAIN}"
  echo ""
  echo -e "${YELLOW}>>> 请在 3x-ui 面板中按以下参数配置 VLESS-REALITY 入站：${PLAIN}"
  echo -e "  监听端口 (Port)        : ${GREEN}443${PLAIN}"
  echo -e "  安全 (Security)        : ${GREEN}Reality${PLAIN}"
  echo -e "  目标网站 (Target/Dest) : ${GREEN}127.0.0.1:${fallback_port}${PLAIN}"
  echo -e "  可选域名 (Server Names): ${GREEN}${domain}${PLAIN}"
  echo -e "  Xver                   : ${GREEN}0${PLAIN}"
  if [[ "${enable_panel}" == "y" ]]; then
    echo ""
    echo -e "${YELLOW}>>> 3x-ui 面板反代设置（面板设置 -> 面板配置）：${PLAIN}"
    echo -e "  面板监听 IP   : ${GREEN}127.0.0.1${PLAIN}（隐藏公网端口）"
    echo -e "  面板监听端口  : ${GREEN}${panel_port}${PLAIN}"
    echo -e "  面板根路径    : ${GREEN}${panel_path}${PLAIN}"
    echo -e "  面板 TLS 证书 : ${GREEN}留空关闭${PLAIN}（由 Nginx 终止 TLS）"
    echo -e "  浏览器访问地址: ${BLUE}https://${domain}${panel_path}${PLAIN}"
  fi
  if [[ "${enable_sub}" == "y" ]]; then
    echo ""
    echo -e "${YELLOW}>>> 3x-ui 订阅反代设置（面板设置 -> 订阅设置）：${PLAIN}"
    echo -e "  订阅监听 IP   : ${GREEN}127.0.0.1${PLAIN}"
    echo -e "  订阅监听端口  : ${GREEN}${sub_port}${PLAIN}"
    echo -e "  订阅根路径    : ${GREEN}${sub_path}${PLAIN}"
    echo -e "  订阅 URL 域名 : ${BLUE}https://${domain}${sub_path}${PLAIN}"
  fi
  if [[ "${temp_443}" == "y" ]]; then
    echo ""
    echo -e "${YELLOW}>>> 临时 443 模式已开启：${PLAIN}"
    echo -e "  1. 现在即可直接打开 ${BLUE}https://${domain}${panel_path:-/}${PLAIN} 登录 3x-ui，建好上述 443 REALITY 入站并保存。"
    echo -e "  2. 建好后，回到本脚本运行菜单 ${GREEN}[5. 释放 Nginx 临时 443 端口给 3x-ui REALITY]${PLAIN}，即可无缝移交 443 端口！"
  fi
  echo -e "${GREEN}==================================================${PLAIN}"
}

#====================================================
# Release Temporary Nginx 443 Port for 3x-ui REALITY
#====================================================
release_temp_443() {
  require_root
  local found=0
  local modified_files=()
  shopt -s nullglob
  for f in "${NGINX_CONF_DIR}"/*.conf; do
    if grep -q "# newonekey-temp-443" "${f}"; then
      found=1
      cp -a "${f}" "${f}.temp443.bak"
      modified_files+=("${f}")
      sed -i '/# newonekey-temp-443/d' "${f}"
      print_ok "已移除临时 443 监听：${f}"
    fi
  done
  shopt -u nullglob

  if [[ "${found}" -eq 0 ]]; then
    print_warn "未检测到带有临时 443 标记的 Nginx 配置"
    return 0
  fi

  nginx -t || die "Nginx 配置检测失败，请检查 ${NGINX_CONF_DIR}"
  systemctl reload nginx || systemctl restart nginx
  print_ok "Nginx 已释放 443 端口，正在重启 3x-ui 接管 443..."

  if systemctl list-unit-files 2>/dev/null | grep -q '^x-ui\.service'; then
    systemctl restart x-ui
    sleep 2
    if ss -tulnp 2>/dev/null | grep -qE '[:.]443[[:space:]]'; then
      for f in "${modified_files[@]}"; do rm -f "${f}.temp443.bak"; done
      print_ok "移交成功！当前 443 端口监听状态："
      ss -tulnp 2>/dev/null | grep -E '[:.]443[[:space:]]'
    else
      print_warn "检测到 3x-ui 尚未在 443 端口监听（可能还未在面板中创建/启用 443 的 REALITY 入站）"
      print_warn "为防止面板失联，已自动恢复 Nginx 临时 443 监听！请先在面板建好 443 REALITY 入站后再执行菜单 5。"
      for f in "${modified_files[@]}"; do
        mv -f "${f}.temp443.bak" "${f}"
      done
      nginx -t && systemctl reload nginx
    fi
  else
    for f in "${modified_files[@]}"; do rm -f "${f}.temp443.bak"; done
  fi
}

#====================================================
# 5. Add Generic Reverse Proxy Site (Docker / Netdisk / Web App)
#====================================================
add_proxy_site() {
  require_root
  require_nginx

  echo ""
  echo -e "${BLUE}=== 新增通用反向代理站点 (Docker / 网盘 / 自建小网站) ===${PLAIN}"
  read -rp "请输入你的域名 (例如 pan.example.com): " domain
  validate_domain "${domain}" || die "域名格式不正确：${domain}"

  check_domain_dns "${domain}" || die "已取消配置"

  read -rp "请输入本机服务端口 (例如 Alist 5244 / Cloudreve 5212): " app_port
  validate_port "${app_port}" || die "本机端口无效：${app_port}"

  echo ""
  echo -e "请选择 Nginx 监听模式："
  echo -e "  ${GREEN}1.${PLAIN} 复用 REALITY 443 回落端口 (推荐，监听 127.0.0.1:8443，浏览器直接访问 https://${domain} 无需端口)"
  echo -e "  ${GREEN}2.${PLAIN} 独立对外 HTTPS 监听端口 (如 443 或 CF 端口 2083/2096/8444)"
  read -rp "请选择 [1-2] (默认 1): " bind_mode
  bind_mode="${bind_mode:-1}"

  local listen_directives=""
  local listen_desc=""
  local need_fw_port=""

  if [[ "${bind_mode}" == "2" ]]; then
    read -rp "请输入对外 HTTPS 监听端口 (默认 443): " ext_port
    ext_port="${ext_port:-443}"
    validate_port "${ext_port}" || die "端口无效：${ext_port}"
    if ! check_port_available "${ext_port}" "HTTPS"; then
      die "已取消配置"
    fi
    listen_directives="    listen ${ext_port} ssl;\n    listen [::]:${ext_port} ssl;"
    listen_desc="对外端口 ${ext_port}"
    need_fw_port="${ext_port}"
  else
    read -rp "请输入与 REALITY 一致的本机回落端口 (默认 8443): " fb_port
    fb_port="${fb_port:-8443}"
    validate_port "${fb_port}" || die "端口无效：${fb_port}"
    listen_directives="    listen 127.0.0.1:${fb_port} ssl;"
    listen_desc="127.0.0.1:${fb_port} (经 443 REALITY SNI 回落)"
  fi

  # Issue SSL cert (sets CERT_METHOD)
  CERT_METHOD="http"
  issue_ssl_cert "${domain}"

  local conf_file="${NGINX_CONF_DIR}/${domain}.conf"
  local cert_dir="${SSL_ROOT}/${domain}"

  {
    echo "# newonekey-type: reverse-proxy"
    echo "# newonekey-domain: ${domain}"
    echo "# newonekey-cert-method: ${CERT_METHOD}"
    echo "# newonekey-listen-desc: ${listen_desc}"
    echo "# newonekey-proxy: http://127.0.0.1:${app_port}"
    echo ""
    echo "server {"
    echo -e "${listen_directives}"
    cat <<EOF
    http2 on;
    server_name ${domain};

    ssl_certificate     ${cert_dir}/fullchain.pem;
    ssl_certificate_key ${cert_dir}/privkey.pem;
    ssl_protocols       TLSv1.2 TLSv1.3;
    ssl_ecdh_curve      X25519:P-256:P-384;
    ssl_session_cache   shared:SSL:10m;
    ssl_session_timeout 1d;

    server_tokens off;
    port_in_redirect off;
    absolute_redirect off;
    add_header Strict-Transport-Security "max-age=63072000" always;
    add_header X-Content-Type-Options "nosniff" always;

    # Optimized for netdisk / Docker apps (unlimited upload + streaming + WebSocket)
    client_max_body_size 0;
    proxy_buffering off;
    proxy_request_buffering off;

    location / {
        proxy_pass http://127.0.0.1:${app_port};
        proxy_http_version 1.1;
        proxy_redirect off;
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto \$scheme;
        proxy_set_header Range \$http_range;
        proxy_set_header If-Range \$http_if_range;
        proxy_set_header Upgrade \$http_upgrade;
        proxy_set_header Connection \$connection_upgrade;
        proxy_read_timeout 86400s;
        proxy_send_timeout 86400s;
    }
}
EOF

    if [[ "${CERT_METHOD}" == "http" ]]; then
      cat <<EOF

server {
    listen 80;
    listen [::]:80;
    server_name ${domain};

    server_tokens off;

    location ^~ /.well-known/acme-challenge/ {
        root ${ACME_WEBROOT};
        default_type "text/plain";
    }

    location / {
        return 301 https://\$host\$request_uri;
    }
}
EOF
    fi
  } >"${conf_file}"

  nginx -t || die "生成的 Nginx 配置校验失败：${conf_file}"
  systemctl reload nginx || systemctl restart nginx
  [[ -n "${need_fw_port}" ]] && check_firewall_hint "${need_fw_port}"

  echo ""
  echo -e "${GREEN}==================== 反代站点配置完成 ====================${PLAIN}"
  echo -e "Nginx 配置文件 : ${BLUE}${conf_file}${PLAIN}"
  echo -e "监听方式       : ${BLUE}${listen_desc}${PLAIN}"
  echo -e "后端目标       : ${GREEN}http://127.0.0.1:${app_port}${PLAIN}"
  echo -e "大文件上传/WS  : ${GREEN}已开启 (client_max_body_size 0 + WebSocket)${PLAIN}"
  if [[ "${bind_mode}" == "2" && "${ext_port}" != "443" ]]; then
    echo -e "访问地址       : ${BLUE}https://${domain}:${ext_port}${PLAIN}"
  else
    echo -e "访问地址       : ${BLUE}https://${domain}${PLAIN}"
  fi
  echo -e "${GREEN}==========================================================${PLAIN}"
}

#====================================================
# 6. Add VLESS + WS + TLS Node (Optional / CDN Fallback)
#====================================================
add_ws_site() {
  require_root
  require_nginx

  echo ""
  echo -e "${BLUE}=== 新增 VLESS + WS + TLS 节点 Nginx 配置 (适合过 CDN) ===${PLAIN}"
  read -rp "请输入你的域名 (例如 ws.example.com): " domain
  validate_domain "${domain}" || die "域名格式不正确：${domain}"

  check_domain_dns "${domain}" || die "已取消配置"

  read -rp "Nginx 对外 HTTPS 监听端口 (如 443 被 REALITY 占用，可选 CF 支持端口 2053/2083/2087/2096/8443，默认 8443): " listen_port
  listen_port="${listen_port:-8443}"
  validate_port "${listen_port}" || die "端口无效：${listen_port}"
  if ! check_port_available "${listen_port}" "HTTPS"; then
    die "已取消配置"
  fi

  local default_ws_port=$((RANDOM % 20000 + 20000))
  read -rp "3x-ui WS 入站本机端口 (默认随机 ${default_ws_port}): " ws_port
  ws_port="${ws_port:-${default_ws_port}}"
  validate_port "${ws_port}" || die "WS 入站端口无效：${ws_port}"

  local default_ws_path="/$(gen_random_path 10)/"
  read -rp "WebSocket 伪装路径 (留空自动生成 ${default_ws_path}): " ws_path
  ws_path="$(normalize_path "${ws_path:-${default_ws_path}}")"

  CERT_METHOD="http"
  issue_ssl_cert "${domain}"
  generate_static_site "${domain}"

  local conf_file="${NGINX_CONF_DIR}/${domain}.conf"
  local cert_dir="${SSL_ROOT}/${domain}"
  local site_dir="${SITES_ROOT}/${domain}"

  {
    echo "# newonekey-type: ws-tls"
    echo "# newonekey-domain: ${domain}"
    echo "# newonekey-cert-method: ${CERT_METHOD}"
    echo "# newonekey-listen-port: ${listen_port}"
    echo "# newonekey-ws: 127.0.0.1:${ws_port}${ws_path}"
    echo ""
    cat <<EOF
server {
    listen ${listen_port} ssl;
    listen [::]:${listen_port} ssl;
    http2 on;
    server_name ${domain};

    ssl_certificate     ${cert_dir}/fullchain.pem;
    ssl_certificate_key ${cert_dir}/privkey.pem;
    ssl_protocols       TLSv1.2 TLSv1.3;
    ssl_ecdh_curve      X25519:P-256:P-384;
    ssl_session_cache   shared:SSL:10m;
    ssl_session_timeout 1d;

    server_tokens off;
    add_header Strict-Transport-Security "max-age=63072000" always;

    root  ${site_dir};
    index index.html index.htm;

    location / {
        try_files \$uri \$uri/ =404;
    }

    location = ${ws_path} {
        if (\$http_upgrade != "websocket") {
            return 404;
        }
        proxy_redirect off;
        proxy_pass http://127.0.0.1:${ws_port};
        proxy_http_version 1.1;
        proxy_set_header Upgrade \$http_upgrade;
        proxy_set_header Connection "upgrade";
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_read_timeout 86400s;
    }
}
EOF

    if [[ "${CERT_METHOD}" == "http" ]]; then
      cat <<EOF

server {
    listen 80;
    listen [::]:80;
    server_name ${domain};

    server_tokens off;

    location ^~ /.well-known/acme-challenge/ {
        root ${ACME_WEBROOT};
        default_type "text/plain";
    }

    location / {
        return 301 https://\$host\$request_uri;
    }
}
EOF
    fi
  } >"${conf_file}"

  nginx -t || die "生成的 Nginx 配置校验失败：${conf_file}"
  systemctl reload nginx || systemctl restart nginx
  check_firewall_hint "${listen_port}"

  echo ""
  echo -e "${GREEN}==================== WS+TLS 配置完成 ====================${PLAIN}"
  echo -e "域名 / 对外端口 : ${BLUE}${domain}:${listen_port}${PLAIN}"
  echo -e "3x-ui 监听地址  : ${GREEN}127.0.0.1${PLAIN}"
  echo -e "3x-ui 入站端口  : ${GREEN}${ws_port}${PLAIN}"
  echo -e "WS 伪装路径     : ${GREEN}${ws_path}${PLAIN}"
  echo -e "传输安全        : ${GREEN}3x-ui 侧选 None（由 Nginx 终止 TLS）${PLAIN}"
  echo -e "${GREEN}=========================================================${PLAIN}"
}

#====================================================
# 5. List Sites
#====================================================
list_sites() {
  echo ""
  echo -e "${BLUE}=== 已配置的 Nginx 站点列表 ===${PLAIN}"
  local found=0
  shopt -s nullglob
  for f in "${NGINX_CONF_DIR}"/*.conf; do
    local base
    base="$(basename "${f}")"
    [[ "${base}" == "00-websocket-map.conf" || "${base}" == "default.conf" ]] && continue
    found=1
    local domain="${base%.conf}"
    local stype cert_m fb_port l_port l_desc panel ws sub proxy_to
    stype="$(grep -m1 '^# newonekey-type:' "${f}" | awk '{print $3}')"
    cert_m="$(grep -m1 '^# newonekey-cert-method:' "${f}" | awk '{print $3}')"
    fb_port="$(grep -m1 '^# newonekey-fallback-port:' "${f}" | awk '{print $3}')"
    l_port="$(grep -m1 '^# newonekey-listen-port:' "${f}" | awk '{print $3}')"
    l_desc="$(grep -m1 '^# newonekey-listen-desc:' "${f}" | cut -d' ' -f3-)"
    panel="$(grep -m1 '^# newonekey-panel:' "${f}" | awk '{print $3}')"
    sub="$(grep -m1 '^# newonekey-sub:' "${f}" | awk '{print $3}')"
    ws="$(grep -m1 '^# newonekey-ws:' "${f}" | awk '{print $3}')"
    proxy_to="$(grep -m1 '^# newonekey-proxy:' "${f}" | awk '{print $3}')"

    echo -e "${GREEN}* ${domain}${PLAIN} [${stype:-custom}] (证书: ${cert_m:-unknown})"
    [[ -n "${fb_port}" ]]  && echo -e "    REALITY 回落目标 : 127.0.0.1:${fb_port}"
    [[ -n "${l_port}" ]]   && echo -e "    HTTPS 监听端口   : ${l_port}"
    [[ -n "${l_desc}" ]]   && echo -e "    监听方式         : ${l_desc}"
    [[ -n "${proxy_to}" ]] && echo -e "    反代后端地址     : ${proxy_to}"
    [[ -n "${panel}" ]]    && echo -e "    3x-ui 面板反代   : ${panel}"
    [[ -n "${sub}" ]]      && echo -e "    3x-ui 订阅反代   : ${sub}"
    [[ -n "${ws}" ]]       && echo -e "    WS 节点反代      : ${ws}"
  done
  shopt -u nullglob

  if [[ "${found}" -eq 0 ]]; then
    print_warn "当前 ${NGINX_CONF_DIR} 下没有站点配置"
  fi
}

#====================================================
# 6. Delete Site (with optional cert & acme cleanup)
#====================================================
delete_site() {
  require_root
  list_sites
  echo ""
  read -rp "请输入要删除的域名 (直接回车取消): " domain
  [[ -z "${domain}" ]] && return 0

  local conf_file="${NGINX_CONF_DIR}/${domain}.conf"
  if [[ ! -f "${conf_file}" ]]; then
    print_err "未找到配置文件：${conf_file}"
    return 1
  fi

  rm -f "${conf_file}"
  print_ok "已删除 Nginx 配置：${conf_file}"

  read -rp "是否同时删除该域名的 SSL 证书并移除 acme.sh 自动续期任务？(y/N): " del_cert
  if [[ "${del_cert}" =~ ^[yY]([eE][sS])?$ ]]; then
    rm -rf "${SSL_ROOT:?}/${domain}"
    if [[ -x "${ACME_HOME}/acme.sh" ]]; then
      "${ACME_HOME}/acme.sh" --remove -d "${domain}" --ecc >/dev/null 2>&1 || true
      rm -rf "${ACME_HOME}/${domain}_ecc"
    fi
    print_ok "已清理 ${domain} 的证书与续期任务"
  fi

  read -rp "是否同时删除静态网站目录 ${SITES_ROOT}/${domain}？(y/N): " del_site
  if [[ "${del_site}" =~ ^[yY]([eE][sS])?$ ]]; then
    rm -rf "${SITES_ROOT:?}/${domain}"
    print_ok "已删除网站目录：${SITES_ROOT}/${domain}"
  fi

  if nginx -t; then
    systemctl reload nginx || systemctl restart nginx
    print_ok "Nginx 已重新加载"
  else
    print_err "Nginx 配置检测异常，请运行 nginx -t 检查"
  fi
}

#====================================================
# 7. Renew SSL & Check Status
#====================================================
renew_ssl_certs() {
  require_root
  if [[ ! -x "${ACME_HOME}/acme.sh" ]]; then
    print_err "未检测到 acme.sh（${ACME_HOME}/acme.sh）"
    return 1
  fi
  echo -e "${BLUE}=== 当前 acme.sh 管理的证书列表 ===${PLAIN}"
  "${ACME_HOME}/acme.sh" --list
  echo ""
  read -rp "是否立即执行一次证书续期检查？(Y/n): " do_renew
  if [[ ! "${do_renew}" =~ ^[nN]$ ]]; then
    "${ACME_HOME}/acme.sh" --cron --home "${ACME_HOME}"
    if command -v nginx >/dev/null 2>&1 && nginx -t >/dev/null 2>&1; then
      systemctl reload nginx
      print_ok "证书续期检查完成并已平滑重载 Nginx"
    fi
  fi
}

#====================================================
# 8. Enable Native Kernel BBR
#====================================================
enable_bbr() {
  require_root
  local cur_cc
  cur_cc="$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || echo 'unknown')"
  echo -e "当前拥塞控制算法：${BLUE}${cur_cc}${PLAIN}"

  if [[ "${cur_cc}" == "bbr" ]]; then
    print_ok "系统已启用 BBR"
    return 0
  fi

  cat >/etc/sysctl.d/99-bbr.conf <<'EOF'
net.core.default_qdisc = fq
net.ipv4.tcp_congestion_control = bbr
EOF
  sysctl --system >/dev/null 2>&1
  cur_cc="$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || echo 'unknown')"
  if [[ "${cur_cc}" == "bbr" ]]; then
    print_ok "原生内核 BBR 开启成功"
  else
    print_err "开启 BBR 失败，当前内核可能不支持（$(uname -r)）"
  fi
}

#====================================================
# 9. Self-Update from mahenryqiu/newonekey
#====================================================
update_script() {
  print_ok "正在从 ${REPO_RAW_URL} 检查更新..."
  local tmp_file
  tmp_file="$(mktemp)"
  if ! curl -fsSL "${REPO_RAW_URL}" -o "${tmp_file}"; then
    rm -f "${tmp_file}"
    print_err "下载最新版本失败"
    return 1
  fi
  local remote_ver
  remote_ver="$(grep -m1 '^SCRIPT_VERSION=' "${tmp_file}" | cut -d'"' -f2)"
  if [[ -z "${remote_ver}" ]]; then
    rm -f "${tmp_file}"
    print_err "无法解析远程版本号"
    return 1
  fi
  if [[ "${remote_ver}" == "${SCRIPT_VERSION}" ]]; then
    rm -f "${tmp_file}"
    print_ok "当前已是最新版本 (${SCRIPT_VERSION})"
    return 0
  fi
  mv -f "${tmp_file}" "$0"
  chmod +x "$0"
  print_ok "已更新至版本 ${remote_ver}，请重新运行 bash $0"
  exit 0
}

#====================================================
# Main Menu
#====================================================
show_menu() {
  clear 2>/dev/null || true
  echo -e "${BLUE}=================================================${PLAIN}"
  echo -e "  ${GREEN}newonekey${PLAIN} v${SCRIPT_VERSION}  (3x-ui + REALITY + Nginx)"
  echo -e "  Repo: https://github.com/mahenryqiu/newonekey"
  echo -e "${BLUE}=================================================${PLAIN}"
  echo -e "  ${GREEN}1.${PLAIN} Debian/Ubuntu 一键系统更新与安全加固 (Fail2ban/UFW/BBR/自动安全更新)"
  echo -e "  ${GREEN}2.${PLAIN} 安装 / 更新 3x-ui (MHSanaei/3x-ui 官方脚本)"
  echo -e "  ${GREEN}3.${PLAIN} 安装 Nginx (官方源 + 安全基础配置)"
  echo -e "  ${GREEN}4.${PLAIN} 新增 REALITY 自建回落站 + 3x-ui 面板/订阅反代"
  echo -e "  ${GREEN}5.${PLAIN} 释放 Nginx 临时 443 端口给 3x-ui REALITY (建好入站后执行)"
  echo -e "  ${GREEN}6.${PLAIN} 新增通用反代站点 (Docker / 网盘 / 自建应用，填本机端口即用)"
  echo -e "  ${GREEN}7.${PLAIN} 新增 VLESS + WS + TLS 节点 Nginx 配置 (备用/过 CDN)"
  echo -e "  ${GREEN}8.${PLAIN} 查看已配置的 Nginx 站点与反代信息"
  echo -e "  ${GREEN}9.${PLAIN} 删除指定域名 Nginx 配置（可选清理证书）"
  echo -e "  ${GREEN}10.${PLAIN} 查看 SSL 证书状态 / 手动触发续期"
  echo -e "  ${GREEN}11.${PLAIN} 单独开启原生内核 BBR"
  echo -e "  ${GREEN}12.${PLAIN} 更新本脚本"
  echo -e "  ${GREEN}0.${PLAIN} 退出"
  echo -e "${BLUE}=================================================${PLAIN}"
  read -rp "请输入选项 [0-12]: " choice
  case "${choice}" in
    1) system_init_and_hardening ;;
    2) install_3xui ;;
    3) install_nginx ;;
    4) add_reality_site ;;
    5) release_temp_443 ;;
    6) add_proxy_site ;;
    7) add_ws_site ;;
    8) list_sites ;;
    9) delete_site ;;
    10) renew_ssl_certs ;;
    11) enable_bbr ;;
    12) update_script ;;
    0) exit 0 ;;
    *) print_err "无效选项，请输入 0-12" ;;
  esac
}

while true; do
  show_menu
  echo ""
  read -rp "按回车键返回主菜单..." _
done
