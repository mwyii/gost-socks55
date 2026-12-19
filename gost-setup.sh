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
ExecStart=${GOST_BIN} -L "socks5://${ACCOUNT}:${PASSWORD}@:${PORT}?udp=true&udpBufferSize=4194304"
Restart=always
RestartSec=5
LimitNOFILE=1048576
Nice=-10

[Install]
WantedBy=multi-user.target
EOF
chmod 644 /etc/systemd/system/gost.service

msg_warn "重载 systemd 并启动 ..."
systemctl daemon-reload
systemctl enable --now gost

# --- 网络参数优化（sysctl，全部持久化到 /etc/sysctl.d/，带中文注释便于查看）---
msg_warn "应用网络优化参数 ..."
mkdir -p /etc/sysctl.d
cat > /etc/sysctl.d/99-gost-optimize.conf <<'EOF'
# ============================================================
# 网络优化参数 —— 由 gost-setup.sh 生成
# 查看当前生效值：sysctl -a | grep 参数名
# ============================================================

# ---------- 一、缓冲区：加大收发缓冲，高带宽/弱网下提升吞吐、减少丢包 ----------
# 单个 socket 接收缓冲区上限 16MB
net.core.rmem_max = 16777216
# 单个 socket 发送缓冲区上限 16MB
net.core.wmem_max = 16777216
# 默认接收缓冲区 256KB
net.core.rmem_default = 262144
# 默认发送缓冲区 256KB
net.core.wmem_default = 262144
# TCP 接收缓冲：最小 4KB / 默认 87KB / 最大 16MB（自动调优）
net.ipv4.tcp_rmem = 4096 87380 16777216
# TCP 发送缓冲：最小 4KB / 默认 64KB / 最大 16MB（自动调优）
net.ipv4.tcp_wmem = 4096 65536 16777216
# UDP 接收缓冲最小值 16KB
net.ipv4.udp_rmem_min = 16384
# UDP 发送缓冲最小值 16KB
net.ipv4.udp_wmem_min = 16384

# ---------- 二、连接队列：抗突发连接，避免高并发时丢连接 ----------
# listen 队列最大长度（配合 gost 高并发）
net.core.somaxconn = 65535
# 网卡接收队列长度，抗瞬时突发流量
net.core.netdev_max_backlog = 250000
# SYN 半连接队列最大长度
net.ipv4.tcp_max_syn_backlog = 65535

# ---------- 三、TCP 特性：快开、防 MTU 黑洞、抗丢包 ----------
# TCP Fast Open：0 关闭 / 1 客户端 / 2 服务端 / 3 双向（减少握手往返）
net.ipv4.tcp_fastopen = 3
# MTU 探测：跨境链路 MTU 不匹配时自动探测，避免大包卡死
net.ipv4.tcp_mtu_probing = 1
# 启用时间戳：更精确的 RTT 计算，利于拥塞控制
net.ipv4.tcp_timestamps = 1
# 启用 SACK：选择性确认，丢包时只重传丢失段
net.ipv4.tcp_sack = 1

# ---------- 四、端口与 TIME_WAIT：减少端口耗尽，加快连接回收 ----------
# 本地可用端口范围
net.ipv4.ip_local_port_range = 1024 65535
# 复用 TIME_WAIT 连接，缓解端口耗尽
net.ipv4.tcp_tw_reuse = 1
# FIN 等待超时，从默认 60 秒缩短到 15 秒
net.ipv4.tcp_fin_timeout = 15
# keepalive 探测：首次探测 600 秒后开始
net.ipv4.tcp_keepalive_time = 600
# keepalive 探测间隔 30 秒
net.ipv4.tcp_keepalive_intvl = 30
# keepalive 探测 3 次无响应即断开
net.ipv4.tcp_keepalive_probes = 3

# ---------- 五、文件描述符：系统级上限 ----------
# 系统最大文件描述符数
fs.file-max = 2097152
EOF
# 逐条应用：跳过空行和注释行；个别内核不认识的参数自动忽略，不中断脚本
while IFS='=' read -r key val; do
  key="$(echo "$key" | xargs)"; val="$(echo "$val" | xargs)"
  case "$key" in ''|\#*) continue ;; esac
  sysctl -w "$key=$val" >/dev/null 2>&1
done < /etc/sysctl.d/99-gost-optimize.conf
msg_ok "基础网络参数已应用并持久化，以下为已应用的优化清单："
echo
cat /etc/sysctl.d/99-gost-optimize.conf
echo

# --- 开启 BBR + FQ（TCP 拥塞控制，内核支持才开）---
msg_warn "检查并开启 BBR + FQ ..."
if grep -q bbr /proc/sys/net/ipv4/tcp_available_congestion_control 2>/dev/null; then
  sysctl -w net.core.default_qdisc=fq >/dev/null 2>&1
  sysctl -w net.ipv4.tcp_congestion_control=bbr >/dev/null 2>&1
  cat > /etc/sysctl.d/99-bbr.conf <<'EOF'
# BBR + FQ 加速（由 gost-setup.sh 生成）
# 队列调度算法：fq（公平队列，BBR 官方推荐搭配）
net.core.default_qdisc = fq
# TCP 拥塞控制算法：bbr（替代 cubic，高延迟/丢包链路吞吐更高）
net.ipv4.tcp_congestion_control = bbr
EOF
  CC="$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null)"
  QD="$(sysctl -n net.core.default_qdisc 2>/dev/null)"
  if [ "$CC" = "bbr" ]; then
    msg_ok "BBR + FQ 已开启并生效（拥塞控制: $CC / 队列: $QD）："
    echo
    cat /etc/sysctl.d/99-bbr.conf
    echo
  else
    msg_warn "BBR 内核支持但设置未生效，当前: $CC"
  fi
else
  msg_warn "当前内核不支持 BBR，已跳过（其余优化仍生效，不影响代理使用）"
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
