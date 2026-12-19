#!/usr/bin/env bash
# ============================================================
# gost SOCKS5 一键部署脚本（systemd 开机自启）
# 用法：传到 VPS 后执行  bash gost-setup.sh
# 运行脚本时会依次要求输入端口、账号、密码
# ============================================================

# 颜色
C_OK='\033[0;32m'; C_WARN='\033[1;33m'; C_ERR='\033[0;31m'; C_OFF='\033[0m'
msg_ok(){   echo -e "${C_OK}[OK]${C_OFF} $*"; }
msg_warn(){ echo -e "${C_WARN}[*]${C_OFF} $*"; }
msg_err(){  echo -e "${C_ERR}[错误]${C_OFF} $*"; }

# --- 环境检查 ---
if [ "$(id -u)" -ne 0 ]; then
  msg_err "请用 root 运行（先执行 sudo -i）"
  exit 1
fi

# --- 安装 gost（未安装时自动下载）---
GOST_VERSION="3.2.6"

if ! command -v gost >/dev/null 2>&1; then
  msg_warn "未检测到 gost，开始自动安装 v${GOST_VERSION} ..."

  # 依赖检查
  command -v wget >/dev/null 2>&1 || { command -v curl >/dev/null 2>&1 || { msg_err "wget/curl 都不存在，请先安装：apt update && apt install -y wget"; exit 1; }; }

  # 判断架构
  case "$(uname -m)" in
    x86_64|amd64)  ARCH="amd64" ;;
    aarch64|arm64) ARCH="arm64" ;;
    *) msg_err "不支持的架构：$(uname -m)"; exit 1 ;;
  esac

  FILE="gost_${GOST_VERSION}_linux_${ARCH}.tar.gz"
  URL="https://github.com/go-gost/gost/releases/download/v${GOST_VERSION}/${FILE}"
  MIRROR="https://gh-proxy.com/${URL}"

  cd /tmp || exit 1
  rm -f "$FILE" gost

  # 优先走镜像，失败则回退 GitHub 源站
  msg_warn "下载 gost（镜像）..."
  if command -v wget >/dev/null 2>&1; then
    wget -q --show-progress -O "$FILE" "$MIRROR" || wget -q --show-progress -O "$FILE" "$URL"
  else
    curl -fL -o "$FILE" "$MIRROR" || curl -fL -o "$FILE" "$URL"
  fi

  if [ ! -s "$FILE" ]; then
    msg_err "gost 下载失败，请手动下载后放到 /usr/local/bin/gost"
    exit 1
  fi

  tar -xzf "$FILE" gost || { msg_err "解压失败"; exit 1; }
  mv gost /usr/local/bin/gost && chmod +x /usr/local/bin/gost
  rm -f "$FILE"
  msg_ok "gost 安装完成：$(/usr/local/bin/gost -V 2>&1 | head -1)"
fi

GOST_BIN="$(command -v gost)"

# --- 生成随机端口（10000-59999，避开已占用）---
rand_port(){
  local p
  while :; do
    p="$(od -An -N2 -tu2 /dev/urandom | tr -d ' ')"
    p=$(( p % 50000 + 10000 ))
    if ! ss -lnt 2>/dev/null | grep -q ":${p} "; then
      echo "$p"
      return
    fi
  done
}
RP="$(rand_port)"

echo
msg_warn "===== gost SOCKS5 部署 ====="
echo

# --- 1. 端口（回车 = 随机）---
read -rp "监听端口（直接回车 = 随机 ${RP}）: " PORT
PORT="${PORT:-$RP}"
if ! [[ "$PORT" =~ ^[0-9]+$ ]] || [ "$PORT" -lt 1 ] || [ "$PORT" -gt 65535 ]; then
  msg_err "端口不合法：$PORT"
  exit 1
fi
if ss -lnt 2>/dev/null | grep -q ":${PORT} "; then
  msg_err "端口 $PORT 已被占用，请换一个"
  exit 1
fi

# --- 2. 账号（必填）---
read -rp "请输入 SOCKS5 账号: " ACCOUNT
if [ -z "$ACCOUNT" ]; then
  msg_err "账号不能为空"
  exit 1
fi

# --- 3. 密码（必填，明文显示便于确认）---
read -rp "请输入 SOCKS5 密码: " PASSWORD
if [ -z "$PASSWORD" ]; then
  msg_err "密码不能为空"
  exit 1
fi

# --- 4. 确认 ---
echo
echo "---------- 配置确认 ----------"
echo "端口　　: $PORT"
echo "账号　　: $ACCOUNT"
echo "密码　　: $PASSWORD"
echo "监听　　: [::]（IPv6 + IPv4 双栈）"
echo "UDP　　 : 开启"
echo "自启动　: 开启（enabled）"
echo "------------------------------"
read -rp "确认部署？[Y/n] " YES
case "$YES" in
  n|N|no|NO) msg_warn "已取消，未做任何改动"
             exit 0 ;;
  *) ;;
esac

# --- 5. 清理旧服务（含 masked）+ 写服务文件 + 启动 ---
msg_warn "清理旧服务 / 解除 masked ..."
systemctl unmask   gost >/dev/null 2>&1 || true
systemctl stop      gost >/dev/null 2>&1 || true
systemctl disable   gost >/dev/null 2>&1 || true
rm -f /etc/systemd/system/gost.service

msg_warn "写入服务文件 ..."
cat > /etc/systemd/system/gost.service <<EOF
[Unit]
Description=GOST SOCKS5
After=network.target

[Service]
Type=simple
ExecStart=${GOST_BIN} -L "socks5://${ACCOUNT}:${PASSWORD}@:${PORT}?udp=true&udpBufferSize=65535"
Restart=always
RestartSec=5

[Install]
WantedBy=multi-user.target
EOF
chmod 644 /etc/systemd/system/gost.service

msg_warn "重载 systemd 并启动 ..."
systemctl daemon-reload
systemctl enable --now gost

# --- 开启 BBR（TCP 拥塞控制，提升传输性能）---
msg_warn "检查并开启 BBR ..."
if grep -q bbr /proc/sys/net/ipv4/tcp_available_congestion_control 2>/dev/null; then
  # 即时生效
  sysctl -w net.core.default_qdisc=fq >/dev/null 2>&1
  sysctl -w net.ipv4.tcp_congestion_control=bbr >/dev/null 2>&1
  # 持久化：写独立配置文件，避免重复追加
  mkdir -p /etc/sysctl.d
  cat > /etc/sysctl.d/99-bbr.conf <<'EOF'
net.core.default_qdisc = fq
net.ipv4.tcp_congestion_control = bbr
EOF
  CC="$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null)"
  if [ "$CC" = "bbr" ]; then
    msg_ok "BBR 已开启并生效（当前: $CC）"
  else
    msg_warn "BBR 内核支持但设置未生效，当前: $CC"
  fi
else
  msg_warn "当前内核不支持 BBR，已跳过（不影响代理使用）"
fi

# --- 6. 最后一步：显示运行状态 ---
echo
msg_ok "部署完成，服务状态如下："
echo
systemctl status gost --no-pager
echo
# --- 获取公网 IP（用于连接信息）---
IP4=""; IP6=""
if command -v curl >/dev/null 2>&1; then
  IP4="$(curl -4 -s --max-time 5 https://api.ipify.org 2>/dev/null || curl -4 -s --max-time 5 https://ifconfig.me/ip 2>/dev/null)"
  IP6="$(curl -6 -s --max-time 5 https://api64.ipify.org 2>/dev/null || curl -6 -s --max-time 5 https://ifconfig.me/ip 2>/dev/null)"
fi

msg_ok "连接信息："
[ -n "$IP4" ] && echo "  IPv4 地址: $IP4" || echo "  IPv4 地址: 未获取到"
[ -n "$IP6" ] && echo "  IPv6 地址: [$IP6]" || echo "  IPv6 地址: 未获取到（客户端若无 IPv6 请用 IPv4）"
echo "  端口: $PORT"
echo "  账号: $ACCOUNT"
echo "  密码: $PASSWORD"
echo
msg_warn "密码若含 @ : & # \$ ! 空格等特殊字符，可能导致连接失败，建议改用纯字母数字。"
