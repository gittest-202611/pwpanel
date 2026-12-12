#!/usr/bin/env bash
# PW Panel 安装脚本（Linux）。
#
# 交付：本脚本 + 编译好的二进制，共两个文件，放同一目录即可。
# systemd 单元（agent-pwpanel / web-pwpanel）已内联在本脚本的 write_panel_units() 里，
# 不再单独发 .service 文件——分开交付时漏传会在[5/6] 才失败，留下「装好了但服务没注册」的中间态。
#
# 用法：
#   sudo bash install.sh ./pwpanel_linux_amd64             # 首次安装：端口默认 8888
#   sudo bash install.sh ./pwpanel_linux_amd64 8899        # 安装时指定面板端口
#   sudo bash install.sh --port 8899 ./pwpanel_linux_amd64 # 同上，写法更明确
#   sudo bash install.sh --entrance pwpanel ./pwpanel_linux_amd64 # 指定安全入口
#   sudo bash install.sh --password 'MyPass123' ./pwpanel_linux_amd64 # 指定管理员密码
#   sudo bash install.sh --keep-bt-soft ./pwpanel_linux_amd64 # 保留宝塔装的 nginx/mysql/php/redis
#   sudo bash install.sh --fresh [./pwpanel_linux_amd64] [端口]
#
# 端口优先级：命令行参数 > 环境变量 PWPANEL_PORT > 已装面板的 /etc/pwpanel/config.json。
# 8888 只是「首次安装」的默认值（--fresh 清空重装也算首次）：
# 覆盖安装不指定端口时沿用现有监听地址，不会被重置回 8888。
#
# 端口被宝塔占用时：脚本会先把宝塔面板改到 8888（8888 也不空则顺延到下一个空闲端口）
# 并重启宝塔，等旧端口释放后再用目标端口安装 pwpanel，安全入口固定为 /pwpanel/、
# 管理员固定为 admin/pwpanel（都可用 --entrance / --password 覆盖）；服务端强制首次登录改密。
# 「终端」里执行：
#   bash install.sh ./pwpanel_linux_amd64 <宝塔当前端口>
# 宝塔终端是面板进程自己 fork 的，重启宝塔会把它（以及里面的脚本）一起杀掉，
# 所以脚本会自动转入独立会话继续装，输出同时写 /var/log/pwpanel-install.log，
# 并在 /root/pwpanel-login.txt 记下地址与账号口令。
# 被其它进程占用（如 nginx 占 80）仍直接报错，不会静默换端口。
#
# 安装前会检测宝塔装的 nginx / mysql / php / redis 并强制卸载：它们和 pwpanel 抢同一批
# 目录（/www/server/*）与端口，留着就装不了。只清这四套程序目录，站点代码 /www/wwwroot
# 保留；数据与配置搬到 /var/backups/pwpanel/bt-purge-<时间>/ 而不是直接删。加 --keep-bt-soft 可跳过。
# 面板自己装的组件（unit 带 "managed by pwpanel"）会被识别出来跳过，不会误删。
#
# 已在 CentOS 7.9（systemd 219）实测通过；同类 systemd 老版本同样适用。
set -euo pipefail

CONF_DIR=/etc/pwpanel
CONF="$CONF_DIR/config.json"
BIN=/usr/local/bin/pwpanel

# 脚本修订号：排障时先确认输出里这一行是不是最新版。
# 用了旧 install.sh 的机器既没有端口预检也不会传 --entrance，表现就是
# 「宝塔端口没搬、面板还是随机入口」（排障记录 107）。
SCRIPT_REV=20261127d

# PWPANEL_DETACHED=1 表示本进程是「脱离宝塔终端」重跑的后半段：
# 宝塔终端由 BT-Panel 进程创建，`/etc/init.d/bt restart` 会连带杀死它和里面的脚本，
# 所以在重启宝塔之前必须把剩下的活交给 setsid 起的独立进程（排障记录 109）。
DETACHED="${PWPANEL_DETACHED:-0}"
INSTALL_LOG=/var/log/pwpanel-install.log

die() { echo "错误: $*" >&2; exit 1; }
valid_port() { [[ "$1" =~ ^[0-9]+$ ]] && [[ "$1" -ge 1 && "$1" -le 65535 ]]; }

# write_panel_units 生成两个 systemd 单元。
#
# 为什么内联在脚本里而不是随包发两个 .service 文件：
# 之前它们和 install.sh 分开交付，漏传就只在[5/6] 才失败——那时二进制已装好、init 已跑过，
# 服务却没注册，机器停在一个「装在但起不来」的中间态。unit 内容本来就随脚本一起演进
# （改 CAP_NET_BIND_SERVICE、去掉 PrivateTmp 都是真机踩出来的），合并成一个文件交付更不容易漏。
#
# 这里刻意用 [Service] 里逐行注释说明理由，升级时改参数的人能看到为什么不能动它们。
write_panel_units() {
  local dir=/etc/systemd/system
  # agent：特权执行器，root 身份但组是 pwpanel、umask 0002，
  # 这样它创建的 SQLite -wal/-shm 才能被非特权的 web 读写。
  cat >"$dir/agent-pwpanel.service" <<'UNIT_EOF'
# managed by pwpanel
[Unit]
Description=PW Panel Agent (privileged executor)
After=network.target
Before=web-pwpanel.service

[Service]
Type=simple
User=root
# 组用 pwpanel + umask 0002：agent 创建的文件（含 SQLite 的 -wal/-shm）才能被
# 非特权的 web 进程读写，否则 web 会因 "attempt to write a readonly database" 起不来。
Group=pwpanel
UMask=0002
ExecStart=/usr/local/bin/pwpanel agent --config /etc/pwpanel/config.json
Restart=always
RestartSec=3
LimitNOFILE=65535
# 面板是运维工具，必须看到真实文件系统。
# 不要加 PrivateTmp=true：它会让 host / web / agent 各自有一份 /tmp，
# 导致"文件明明存在但面板说没有"（真机踩过，见排障记录 22）。
# 也不要加 ProtectHome=true：它会把 /home、/root 变成空目录，文件管理与备份会误判。
RuntimeDirectory=pwpanel
RuntimeDirectoryMode=0755

[Install]
WantedBy=multi-user.target
UNIT_EOF

  # web：非特权用户，只需要 CAP_NET_BIND_SERVICE 这一项能力（监听 443 等低端口）。
  cat >"$dir/web-pwpanel.service" <<'UNIT_EOF'
# managed by pwpanel
[Unit]
Description=PW Panel Web (unprivileged)
After=network.target agent-pwpanel.service
Requires=agent-pwpanel.service

[Service]
Type=simple
User=pwpanel
Group=pwpanel
ExecStart=/usr/local/bin/pwpanel web --config /etc/pwpanel/config.json
Restart=always
RestartSec=3
LimitNOFILE=65535
ProtectSystem=full
# 面板以非特权用户跑，但允许监听 443 等 <1024 端口（浏览器习惯用 443 访问面板）。
# 只给这一个能力，其余全部裁掉；没有它 `bind: permission denied`（见排障记录 100）。
AmbientCapabilities=CAP_NET_BIND_SERVICE
CapabilityBoundingSet=CAP_NET_BIND_SERVICE
# 不加 PrivateTmp=true：见 agent unit 的说明，会让路径判断与实际文件系统不一致。
NoNewPrivileges=true

[Install]
WantedBy=multi-user.target
UNIT_EOF

  chmod 0644 "$dir/agent-pwpanel.service" "$dir/web-pwpanel.service"
}

# supports_entrance 探测二进制是否认识 `init --entrance`（2026-11-27 才加入）。
# 旧二进制配新脚本是最坏组合：宝塔已经搬走，init 却因未知参数直接退出，
# 结果机器上宝塔换了端口、pwpanel 压根没起来。所以在搬宝塔之前就问清楚。
# 先 install 成临时可执行副本再问，避免源文件没有 x 位（从 Windows 拷过去很常见）。
# 注意按 `entrance` 而不是 `--entrance` 匹配：Go 的 flag 包在 --help 里打印单短横线
# （`-entrance string`），照双短横线匹配会把新二进制误判成旧版。
supports_entrance() {
  local src="$1" probe out rc=0
  # 探测副本放在 $BIN 同目录（/usr/local/bin）：/tmp 被挂成 noexec 的机器上
  # 放 /tmp 会执行失败，被误判成「旧二进制」。
  probe="${BIN%/*}/.pwpanel-probe-$$"
  if ! install -m 0755 "$src" "$probe" 2>/dev/null; then
    probe=$(mktemp) || return 1
    install -m 0755 "$src" "$probe" 2>/dev/null || { rm -f "$probe"; return 1; }
  fi
  out=$("$probe" init --help 2>&1) || rc=$?
  rm -f "$probe"
  # 126/127 = 无执行权限或无法执行（架构不符、文件损坏）：此时探不出能力，
  # 按不支持处理，调用方给「无法执行或不支持」的提示，而不是含糊地说「太旧」。
  [[ $rc -eq 0 ]] || return 1
  [[ "$out" == *entrance* ]]
}

# ---------------- 端口占用 / 宝塔面板 ----------------
# 宝塔企业版与社区版的面板端口都记在 port.pl，重启脚本固定是 /etc/init.d/bt。
BT_PANEL_DIR=/www/server/panel
BT_PORT_FILE=$BT_PANEL_DIR/data/port.pl
BT_INIT=/etc/init.d/bt

# port_lsn_line 打印监听该端口的 ss 行（没有则输出空）。
# 宝塔的「终端」里 PATH 可能不含 /usr/sbin，这里把绝对路径也试一遍。
port_lsn_line() {
  local p="$1" ss_cmd=""
  for c in ss /usr/sbin/ss /sbin/ss; do
    if command -v "$c" >/dev/null 2>&1; then ss_cmd="$c"; break; fi
  done
  [[ -n "$ss_cmd" ]] || return 0
  "$ss_cmd" -lntp 2>/dev/null | awk -v p=":$p" 'NR>1 && $4 ~ (p "$")' || true
}

port_in_use() { [[ -n "$(port_lsn_line "$1")" ]]; }

# port_holder_desc 从 ss 行里抠出「进程名(pid=...)」，用于报错与判断归属。
port_holder_desc() {
  local line
  line=$(port_lsn_line "$1")
  [[ -n "$line" ]] || { printf ''; return 0; }
  printf '%s\n' "$line" | sed -n 's/.*users:((\(.*\))).*/\1/p' | head -n1
}

bt_installed() { [[ -d "$BT_PANEL_DIR" ]] && [[ -f "$BT_PORT_FILE" || -x "$BT_INIT" ]]; }

bt_port() {
  [[ -f "$BT_PORT_FILE" ]] || return 0
  tr -dc '0-9' <"$BT_PORT_FILE" 2>/dev/null || true
}

# bt_owns_port 判断端口是不是宝塔面板本身在占：先看 port.pl，
# 再按进程判断（port.pl 与实际监听不一致时，进程名/路径更可靠）。
bt_owns_port() {
  local p="$1" cur desc
  bt_installed || return 1
  cur=$(bt_port)
  [[ -n "$cur" && "$cur" == "$p" ]] && return 0
  desc=$(port_holder_desc "$p")
  [[ "$desc" == *BT-Panel* || "$desc" == *BT-Task* || "$desc" == *"/www/server/panel"* ]]
}

# pick_free_port 找一个没被监听、且不在 $@ 排除列表里的端口：优先 8888。
pick_free_port() {
  local cand
  for cand in 8888 8889 8899 8900 9000 9090 18080 8080 8443 10000; do
    [[ " $* " == *" $cand "* ]] && continue
    port_in_use "$cand" || { printf '%s' "$cand"; return 0; }
  done
  for cand in $(seq 20000 20100); do
    [[ " $* " == *" $cand "* ]] && continue
    port_in_use "$cand" || { printf '%s' "$cand"; return 0; }
  done
  return 1
}

# BT_MOVED_FROM 记录宝塔被搬走前的端口，用于失败时给回退命令。
BT_MOVED_FROM=""
bt_moved_hint() {
  [[ -n "$BT_MOVED_FROM" ]] || return 0
  echo "提示：宝塔面板已从 ${BT_MOVED_FROM} 改到 $(bt_port)，本次安装未完成。回退宝塔端口：" >&2
  echo "      echo ${BT_MOVED_FROM} > $BT_PORT_FILE && $BT_INIT restart" >&2
}

# restart_bt 重启宝塔面板，让新端口生效。
# 关键：宝塔的「终端」是 BT-Panel 进程 fork 出来的，restart 会连终端带脚本一起杀掉，
# 所以这里必须放到独立会话里执行，并等它回来（最多 30s）再继续。
restart_bt() {
  if [[ -x "$BT_INIT" ]]; then
    setsid "$BT_INIT" restart >/dev/null 2>&1 &
  elif command -v bt >/dev/null 2>&1; then
    setsid bt restart >/dev/null 2>&1 &
  else
    return 0
  fi
  # 不收尸也无所谓：init 脚本自己会退出，这里只是别让信号顺着会话传过来。
  local pid=$! i
  for i in $(seq 1 30); do
    kill -0 "$pid" 2>/dev/null || return 0
    sleep 1
  done
  return 0
}

# run_detached 在「即将重启宝塔」的关口，把剩下的活交给独立会话重跑，当前进程只跟踪输出。
# 调用前必须先用 should_detach 判断，本函数只负责执行，不做任何判断。
# 重跑是安全的：前面的步骤全部幂等（装二进制/建用户/建目录/写配置/reload unit），
# 唯一的例外是 --fresh 的破坏性清理，所以这里把它剥掉，避免二次清库。
run_detached() {
  local self
  self="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/$(basename "${BASH_SOURCE[0]}")"
  mkdir -p "${INSTALL_LOG%/*}"
  : >"$INSTALL_LOG"
  echo "检测到当前是宝塔面板里的终端：重启宝塔会连带杀掉本脚本。"
  echo "已转入独立会话继续完成剩余步骤（输出同步到 $INSTALL_LOG），终端可能中断，属正常现象。"
  echo "中断后重新连回来查看进度: tail -f $INSTALL_LOG"
  echo
  local -a pass=()
  local a
  for a in "$@"; do
    case "$a" in
      --fresh|--skip-detach) continue ;;
    esac
    pass+=("$a")
  done
  PWPANEL_DETACHED=1 setsid bash "$self" --skip-detach ${pass[@]+"${pass[@]}"} \
    </dev/null >>"$INSTALL_LOG" 2>&1 &
  local pid=$! rc=0
  # 跟随输出，让用户仍能实时看到进度。tail 会因终端被杀提前结束，不算失败。
  tail -n +1 -f "$INSTALL_LOG" --pid="$pid" 2>/dev/null || true
  wait "$pid" || rc=$?
  echo
  echo "后台安装已结束（退出码 ${rc}）。完整输出: $INSTALL_LOG"
  return $rc
}

# should_detach 决定「现在要不要把活交给独立会话」。
# 四个否决条件任何一个成立都返回假，且**互不依赖**：
#   DETACHED=1 / PWPANEL_DETACH_GEN>=1  → 已经是后台重跑出来的进程
#   SKIP_DETACH=1                       → 命令行带了 --skip-detach
#   is_bt_terminal 为假                  → 本来就不在宝塔终端里，重启不会杀掉我们
# 这样即便参数传递丢了、或将来有人改坏了某个分支，也不可能出现无限自我重跑
# ——那种情况会把日志写到把磁盘占满（本项目实测踩过，见排障记录 109）。
should_detach() {
  [[ "${DETACHED:-0}" == "1" ]] && return 1
  [[ "${PWPANEL_DETACH_GEN:-0}" != "0" && "${PWPANEL_DETACH_GEN:-0}" != "" ]] && return 1
  [[ "${SKIP_DETACH:-0}" == "1" ]] && return 1
  is_bt_terminal
}

# is_bt_terminal 判断当前会话是不是宝塔面板创建的。
# 判据是进程祖先里有 BT-Panel / BT-Task：宝塔的「终端」是面板进程 fork 出来的 pty，
# 面板一重启，这个会话连同里面的脚本一起被杀。
# 读 /proc/PID/status 的 Name/PPid 而不是 /proc/PID/stat：后者把进程名放在括号里，
# 名字含空格或斜杠时 sed 的贪婪匹配会取错（第一版就是这么写错的，实测才暴露）。
is_bt_terminal() {
  local p=$$ i comm ppid
  for i in $(seq 1 12); do
    [[ -r "/proc/$p/status" ]] || return 1
    comm=$(awk -F'\t' '$1=="Name:"{print $2; exit}' "/proc/$p/status" 2>/dev/null)
    ppid=$(awk -F'\t' '$1=="PPid:"{print $2; exit}' "/proc/$p/status" 2>/dev/null)
    case "$comm" in
      BT-Panel*|BT-Task*) return 0 ;;
      init|systemd) return 1 ;;
    esac
    [[ -n "$ppid" && "$ppid" != "0" ]] || return 1
    [[ "$ppid" == "$p" ]] && return 1
    p="$ppid"
  done
  return 1
}

# move_bt_off_port 把宝塔面板从 $1 挪走（目标优先 8888），等端口真正释放。
# 必须在启动 pwpanel 之前调用：端口没退干净，新面板会 bind 失败再被健康检查回滚。
move_bt_off_port() {
  local want="$1" old new i
  old=$(bt_port)
  new=$(pick_free_port "$want" "$old") || die "找不到空闲端口安置宝塔面板（$want 要留给 pwpanel）"
  BT_MOVED_FROM="${old:-}"
  echo "宝塔面板端口：${old:-未知} → ${new}（让出 ${want} 给 pwpanel）"
  printf '%s\n' "$new" >"$BT_PORT_FILE"
  if command -v firewall-cmd >/dev/null 2>&1 && firewall-cmd --state >/dev/null 2>&1; then
    firewall-cmd --permanent --add-port="${new}/tcp" >/dev/null 2>&1 || true
    firewall-cmd --reload >/dev/null 2>&1 || true
  fi
  restart_bt
  for i in $(seq 1 20); do
    if ! port_in_use "$want"; then
      echo "宝塔面板已切到 ${new}，端口 ${want} 已释放"
      return 0
    fi
    sleep 1
  done
  # init 脚本没能重启时兜底：杀掉主进程，宝塔的 init 会按新 port.pl 重新拉起
  pkill -f "$BT_PANEL_DIR/BT-Panel" 2>/dev/null || true
  pkill -f "$BT_PANEL_DIR/BT-Task" 2>/dev/null || true
  for i in $(seq 1 10); do
    if ! port_in_use "$want"; then
      echo "宝塔面板已切到 ${new}，端口 ${want} 已释放"
      return 0
    fi
    sleep 1
  done
  die "宝塔面板仍占用 ${want}（端口配置已改为 ${new}），请执行 bt restart 后重试"
}

# ---------------- 宝塔装的软件：检测并强制卸载 ----------------
# 目的：宝塔的 nginx / mysql / php / redis 与 pwpanel 抢同一批目录（/www/server/*）和端口
# （80 / 3306 / 6379）。留着它们，pwpanel 既装不上也起不来，所以安装前先清掉。
#
# 四条边界（每条都对应一次「删错了就无法挽回」，不能省）：
#  1. 只动这四套：不碰宝塔面板本体（/www/server/panel、BT-Panel），也不碰 /www/wwwroot；
#  2. 认得出「这是我自己装的」：pwpanel 生成的 unit 带 "# managed by pwpanel"，
#     有它说明是覆盖安装，跳过而不是删掉自己；
#  3. 数据与配置不当垃圾删：/etc/my.cnf、/var/lib/mysql、redis data 全部搬到备份目录；
#  4. 站点代码始终保留：/www/wwwroot 不在删除列表里，nginx 的站点 conf 也只在
#     「确认是宝塔的」时才随之移除（宝塔把它们放在 /www/server/panel/vhost）。
BT_SOFT_BACKUP=""

# bt_soft_probe 判断某个组件的安装特征是否成立。
# 命中任一特征即认为「装了」：目录存在、有对应 unit、init.d 脚本、端口在监听。
# 同样显式 return：case 分支末尾的 `port_in_use 80 && ... | grep -q` 会把结果丢掉，
# 因为函数最后还有一句 return 1（只在「确认没装」时才该走到那里）。
bt_soft_probe() {
  local d s
  case "$1" in
    nginx)
      [[ -x /www/server/nginx/sbin/nginx ]] && return 0
      [[ -f /etc/systemd/system/nginx.service ]] && return 0
      [[ -x /etc/init.d/nginx ]] && return 0
      if port_in_use 80; then
        port_holder_desc 80 | grep -q 'nginx' && return 0
      fi
      return 1
      ;;
    mysql)
      [[ -d /www/server/mysql ]] && [[ -x /www/server/mysql/bin/mysqld ]] && return 0
      [[ -f /etc/systemd/system/mysql.service ]] && return 0
      [[ -x /etc/init.d/mysqld ]] && return 0
      port_in_use 3306 && return 0
      return 1
      ;;
    php)
      # 宝塔把 PHP 放在 /www/server/php/<short>，每个版本一个前缀
      for d in /www/server/php/*/; do
        case "$d" in *.bt-disabled/*) continue ;; esac
        [[ -x "${d}sbin/php-fpm" || -x "${d}bin/php" ]] && return 0
      done
      # init.d 脚本存在也算（有的机器只留了脚本）。
      # 必须排除本脚本改过名的 *.bt-disabled：否则第二次运行会把「已停用」
      # 重新判成「还装着」，日志里出现 .bt-disabled.bt-disabled 这种叠后缀。
      for s in /etc/init.d/php-fpm-*; do
        case "$s" in *.bt-disabled) continue ;; esac
        [[ -f "$s" && -x "$s" ]] && return 0
      done
      return 1
      ;;
    redis)
      [[ -x /www/server/redis/bin/redis-server ]] && return 0
      [[ -f /etc/systemd/system/redis.service ]] && return 0
      [[ -x /etc/init.d/redis ]] && return 0
      port_in_use 6379 && return 0
      return 1
      ;;
  esac
  return 1
}

# bt_soft_is_ours 判断组件是不是 pwpanel 自己装的（覆盖安装时必须跳过）。
# 依据是 pwpanel 写进 settings 的坐标会生成带标记的 unit；四套各有各的痕迹。
bt_soft_is_ours() {
  local k="$1" f
  # 注意每个分支必须显式 return：
  # case 分支结束会继续执行函数末尾的 return 1，写成 `[[ -f ]] && grep -q ...`
  # 会把「匹配成功」的结果丢掉，最终返回「不是自己的」——覆盖安装时就会删掉自己。
  case "$k" in
    nginx)
      f=/etc/systemd/system/nginx.service
      if [[ -f "$f" ]] && grep -q 'managed by pwpanel' "$f" 2>/dev/null; then
        return 0
      fi
      return 1
      ;;
    mysql)
      if [[ -f /var/lib/mysql.pwpanel-managed ]]; then
        return 0
      fi
      f=/etc/systemd/system/mysql.service
      if [[ -f "$f" ]] && grep -q 'managed by pwpanel' "$f" 2>/dev/null; then
        return 0
      fi
      return 1
      ;;
    php)
      # 面板装的 PHP 用 systemd unit（php-fpm-<short>.service），宝塔用 init.d 脚本
      for f in /etc/systemd/system/php-fpm-*.service; do
        [[ -f "$f" ]] || continue
        if grep -q 'managed by pwpanel' "$f" 2>/dev/null; then
          return 0
        fi
      done
      return 1
      ;;
    redis)
      f=/etc/systemd/system/redis.service
      if [[ -f "$f" ]] && grep -q 'managed by pwpanel' "$f" 2>/dev/null; then
        return 0
      fi
      return 1
      ;;
  esac
  return 1
}

# bt_soft_stop 停掉该组件的所有进程。
# 用 pkill -f 按路径而不是按名字：宝塔的进程名和 pwpanel 的一样（nginx/mysqld），
# 只按名字会连自己的进程一起打。
bt_soft_stop() {
  local k="$1" u
  case "$k" in
    nginx)
      systemctl stop nginx 2>/dev/null || true
      [[ -x /etc/init.d/nginx ]] && /etc/init.d/nginx stop >/dev/null 2>&1 || true
      pkill -TERM -f '/www/server/nginx/sbin/nginx' 2>/dev/null || true
      ;;
    mysql)
      systemctl stop mysql 2>/dev/null || true
      systemctl stop mysqld 2>/dev/null || true
      [[ -x /etc/init.d/mysqld ]] && /etc/init.d/mysqld stop >/dev/null 2>&1 || true
      pkill -TERM -f '/www/server/mysql/bin/mysqld' 2>/dev/null || true
      ;;
    php)
      # 用 glob 而不是 compgen：compgen 是 bash 内建，在 `set -e` 下无匹配会返回 1
      local s
      for s in /etc/init.d/php-fpm-*; do
        case "$s" in *.bt-disabled) continue ;; esac
        [[ -f "$s" ]] || continue
        "$s" stop >/dev/null 2>&1 || true
      done
      for u in $(systemctl list-unit-files --type=service --no-legend 'php-fpm-*.service' 2>/dev/null | awk '{print $1}'); do
        # 面板自己管的 php-fpm unit 不在这里停（bt_soft_is_ours 已经跳过整个组件）
        systemctl stop "$u" 2>/dev/null || true
      done
      pkill -TERM -f '/www/server/php/.*/sbin/php-fpm' 2>/dev/null || true
      ;;
    redis)
      systemctl stop redis 2>/dev/null || true
      [[ -x /etc/init.d/redis ]] && /etc/init.d/redis stop >/dev/null 2>&1 || true
      pkill -TERM -f '/www/server/redis/bin/redis-server' 2>/dev/null || true
      ;;
  esac
}

# bt_soft_disable 取消开机自启并删掉指向这些前缀的 unit。
# 只删 ExecStart 指向 /www/server/<软件> 的 unit —— 系统包（/usr/sbin/nginx）和
# pwpanel 自己的（带 managed 标记）都不动。
bt_soft_disable() {
  local k="$1" f names="" up init_script
  case "$k" in
    nginx) names="nginx" ;;
    mysql) names="mysql mysqld" ;;
    redis) names="redis" ;;
    php)
      # 宝塔的 PHP 用 SysV 脚本，没有 systemd unit；这里只处理 init.d。
      # 跳过已经带 .bt-disabled 后缀的，避免重复运行叠出 .bt-disabled.bt-disabled。
      for init_script in /etc/init.d/php-fpm-*; do
        case "$init_script" in *.bt-disabled) continue ;; esac
        [[ -f "$init_script" ]] || continue
        mv "$init_script" "${init_script}.bt-disabled" 2>/dev/null &&
          echo "  停用 init 脚本: $init_script → ${init_script}.bt-disabled"
      done
      systemctl daemon-reload 2>/dev/null || true
      return 0
      ;;
  esac

  for f in $names; do
    systemctl disable "$f" 2>/dev/null || true
    up="/etc/systemd/system/$f.service"
    [[ -f "$up" ]] || continue
    # 面板自己写的 unit 不删（bt_soft_is_ours 已把整组件跳过，这里再兜一道）
    grep -q 'managed by pwpanel' "$up" 2>/dev/null && continue
    # 系统包的 unit（ExecStart=/usr/sbin/nginx）也不能删，只删指向 /www/server 的
    if grep -qE "ExecStart=.*/www/server/(nginx|mysql|php|redis)" "$up" 2>/dev/null; then
      rm -f "$up" && echo "  删除 unit: $up"
    fi
  done
  # 宝塔的 SysV 脚本：改名而不是删，便于回滚
  case "$k" in
    nginx) init_script=/etc/init.d/nginx ;;
    mysql) init_script=/etc/init.d/mysqld ;;
    redis) init_script=/etc/init.d/redis ;;
  esac
  if [[ -n "$init_script" && -f "$init_script" ]]; then
    mv "$init_script" "${init_script}.bt-disabled" 2>/dev/null &&
      echo "  停用 init 脚本: $init_script → ${init_script}.bt-disabled"
  fi
  systemctl daemon-reload 2>/dev/null || true
}

# bt_soft_purge 删掉一个组件的程序目录，数据/配置先搬进备份目录。
# 绝不删除：/www/wwwroot（站点代码）、/www/server/panel（宝塔面板本体）。
bt_soft_purge() {
  local k="$1" bak="$2" p
  case "$k" in
    nginx)
      [[ -d /www/server/nginx ]] && move_to_backup /www/server/nginx "$bak" nginx
      # 宝塔的站点配置放在面板目录下，跟着 nginx 一起失效；只搬不删
      [[ -d /www/server/panel/vhost/nginx ]] &&
        move_to_backup /www/server/panel/vhost/nginx "$bak" bt-vhost-nginx
      ;;
    mysql)
      [[ -d /www/server/mysql ]] && move_to_backup /www/server/mysql "$bak" mysql
      # 数据目录：只有确认是宝塔的（宝塔会写 /www/server/panel/data/mysql_dir 之类），
      # 这里按「存在且不是 pwpanel 标记」处理：搬到备份，用户可自行恢复
      if [[ -d /var/lib/mysql ]] && [[ ! -f /var/lib/mysql.pwpanel-managed ]]; then
        move_to_backup /var/lib/mysql "$bak" mysql-datadir
      fi
      for p in /etc/my.cnf /etc/my.cnf.d; do
        [[ -e "$p" ]] && move_to_backup "$p" "$bak" "$(basename "$p")"
      done
      ;;
    php)
      for p in /www/server/php/*/; do
        [[ -d "$p" ]] || continue
        move_to_backup "${p%/}" "$bak" "php-$(basename "$p")"
      done
      [[ -d /www/server/php ]] && rmdir /www/server/php 2>/dev/null || true
      for p in /usr/local/bin/php /usr/local/bin/php-config /usr/local/bin/phpize; do
        # 只删指向这次搬走的前缀的软链
        [[ -L "$p" ]] || continue
        local tgt
        tgt=$(readlink "$p" 2>/dev/null || true)
        [[ "$tgt" == /www/server/php/* ]] && rm -f "$p" && echo "  删除软链: $p → $tgt"
      done
      ;;
    redis)
      [[ -d /www/server/redis ]] && move_to_backup /www/server/redis "$bak" redis
      ;;
  esac
}

move_to_backup() {
  local src="$1" bak="$2" name="$3"
  mkdir -p "$bak" 2>/dev/null || true
  if mv "$src" "$bak/$name" 2>/dev/null; then
    echo "  已移入备份: $src → $bak/$name"
    return 0
  fi
  # 备份失败（同一文件系统外、权限、占用中等）时退回删除，但要说清楚
  echo "  警告: 无法搬到备份（$src），改为直接删除" >&2
  rm -rf "$src" 2>/dev/null || true
}

# purge_bt_software 主流程：检测 → 跳过自己的 → 停 → 禁自启 → 搬目录 → 汇报。
# 返回 0 表示可以继续安装；返回非 0 表示有组件清不掉，调用方应中止。
purge_bt_software() {
  local k found=() ours=() purge=()
  for k in nginx mysql php redis; do
    bt_soft_probe "$k" || continue
    found+=("$k")
    if bt_soft_is_ours "$k"; then
      ours+=("$k")
    else
      purge+=("$k")
    fi
  done

  if [[ ${#found[@]} -eq 0 ]]; then
    echo "未检测到宝塔安装的 nginx / mysql / php / redis"
    return 0
  fi

  echo "检测到: ${found[*]}"
  if [[ ${#ours[@]} -gt 0 ]]; then
    echo "其中 ${ours[*]} 是面板自己装的（unit 带 managed by pwpanel 标记），保留"
  fi
  if [[ ${#purge[@]} -eq 0 ]]; then
    echo "没有需要卸载的宝塔组件"
    return 0
  fi

  echo "将强制卸载: ${purge[*]}"
  echo "  保留: /www/wwwroot（站点代码）、/www/server/panel（宝塔面板本体）、密码与证书"
  BT_SOFT_BACKUP="/var/backups/pwpanel/bt-purge-$(date +%Y%m%d-%H%M%S)"
  echo "  数据与配置备份到: $BT_SOFT_BACKUP"
  mkdir -p "$BT_SOFT_BACKUP" || die "无法创建备份目录 $BT_SOFT_BACKUP，已中止（未删除任何文件）"

  for k in "${purge[@]}"; do
    echo "-- 卸载 $k --"
    bt_soft_stop "$k"
    bt_soft_disable "$k"
    bt_soft_purge "$k" "$BT_SOFT_BACKUP"
  done

  # 清完再复核：还有进程活着说明没清干净，直接装上会抢端口
  sleep 1
  local left=()
  for k in "${purge[@]}"; do
    case "$k" in
      nginx) [[ -x /www/server/nginx/sbin/nginx ]] && left+=("nginx") ;;
      mysql) [[ -x /www/server/mysql/bin/mysqld ]] && left+=("mysql") ;;
      redis) [[ -x /www/server/redis/bin/redis-server ]] && left+=("redis") ;;
      php)
        local d
        for d in /www/server/php/*/; do
          [[ -x "${d}sbin/php-fpm" || -x "${d}bin/php" ]] && { left+=("php"); break; }
        done
        ;;
    esac
  done
  if [[ ${#left[@]} -gt 0 ]]; then
    die "以下软件仍存在，无法继续安装: ${left[*]}（备份在 $BT_SOFT_BACKUP）"
  fi
  for p in 80 3306 6379; do
    if port_in_use "$p"; then
      echo "提示: 端口 $p 仍被占用（$(port_holder_desc "$p")），如果不是宝塔的组件请手工处理"
    fi
  done
  echo "宝塔软件已清理完成"
  return 0
}

FRESH="${PWPANEL_FRESH:-0}"
BIN_SRC=""
PORT_ARG=""
ENTRANCE_ARG=""
ENTRANCE_NOTE=""
PASS_ARG=""
PASS_NOTE=""
BT_DEFAULT_CREDS=0
SKIP_DETACH=0
KEEP_BT_SOFT="${PWPANEL_KEEP_BT_SOFT:-0}"
ORIG_ARGS=("$@")
while [[ $# -gt 0 ]]; do
  case "$1" in
    --fresh) FRESH=1 ;;
    --skip-detach) SKIP_DETACH=1 ;;
    --keep-bt-soft) KEEP_BT_SOFT=1 ;;
    -p|--port) [[ $# -ge 2 ]] || die "--port 后面要跟端口号"; PORT_ARG="$2"; shift ;;
    --port=*) PORT_ARG="${1#*=}" ;;
    --entrance) [[ $# -ge 2 ]] || die "--entrance 后面要跟入口名"; ENTRANCE_ARG="$2"; shift ;;
    --entrance=*) ENTRANCE_ARG="${1#*=}" ;;
    --password) [[ $# -ge 2 ]] || die "--password 后面要跟密码"; PASS_ARG="$2"; shift ;;
    --password=*) PASS_ARG="${1#*=}" ;;
    -h|--help) sed -n '2,36p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 0 ;;
    -*) die "未知参数: $1（可用: --fresh / --port N / --entrance NAME / --password PW / --keep-bt-soft）" ;;
    *)
      if [[ -z "$BIN_SRC" ]]; then BIN_SRC="$1"
      elif [[ -z "$PORT_ARG" ]]; then PORT_ARG="$1"
      else die "多余的参数: $1"; fi ;;
  esac
  shift
done
BIN_SRC="${BIN_SRC:-./pwpanel_linux_amd64}"

# 环境变量算用户显式指定，与命令行同效
if [[ -z "$PORT_ARG" && -n "${PWPANEL_PORT:-}" ]]; then PORT_ARG="$PWPANEL_PORT"; fi
if [[ -z "$ENTRANCE_ARG" && -n "${PWPANEL_ENTRANCE:-}" ]]; then ENTRANCE_ARG="$PWPANEL_ENTRANCE"; fi
if [[ -z "$PASS_ARG" && -n "${PWPANEL_PASSWORD:-}" ]]; then PASS_ARG="$PWPANEL_PASSWORD"; fi

# 旧配置里的监听地址：覆盖安装要沿用它，不能把改过端口的机器重置回 8888
CONF_LISTEN=""
if [[ -f "$CONF" ]]; then
  # || true：pipefail 下 head 提前关管道会让 sed 报 141，不该因此中断安装
  CONF_LISTEN=$(sed -n 's/.*"listen"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$CONF" | head -n1 || true)
fi
OLD_PORT=""
if [[ -n "$CONF_LISTEN" ]]; then OLD_PORT="${CONF_LISTEN##*:}"; fi

# 是否已装过（配置/数据库/web unit 任一存在即算），只用来给提示与兜底
# 同时认旧名 pwpanel-web.service：老机器覆盖安装时要按“已装”处理，不能当成全新机器。
INSTALLED=0
if [[ -f "$CONF" || -f /var/lib/pwpanel/panel.db \
      || -f /etc/systemd/system/web-pwpanel.service \
      || -f /etc/systemd/system/pwpanel-web.service ]]; then
  INSTALLED=1
fi

if [[ -n "$PORT_ARG" ]]; then
  valid_port "$PORT_ARG" || die "面板端口必须是 1-65535 的整数: $PORT_ARG"
  LISTEN="0.0.0.0:${PORT_ARG}"
  LISTEN_NOTE="命令行指定"
elif [[ "$FRESH" == "1" ]]; then
  # --fresh 会删掉 /etc/pwpanel，等价于首次安装：不指定端口就用默认 8888
  LISTEN="0.0.0.0:8888"
  LISTEN_NOTE="全新安装，默认端口"
elif [[ -n "$CONF_LISTEN" ]]; then
  LISTEN="$CONF_LISTEN"
  LISTEN_NOTE="覆盖安装，沿用现有配置"
elif [[ "$INSTALLED" == "1" ]]; then
  LISTEN="0.0.0.0:8888"
  LISTEN_NOTE="已有安装但读不到旧监听地址，退回默认端口（可用 --port 指定）"
else
  LISTEN="0.0.0.0:8888"
  LISTEN_NOTE="首次安装，默认端口"
fi
PORT="${LISTEN##*:}"
valid_port "$PORT" || die "配置里的监听地址不合法: $LISTEN（可用 --port 指定端口）"

[[ $(id -u) -eq 0 ]] || { echo "请用 root 运行"; exit 1; }
[[ -f "$BIN_SRC" ]] || { echo "找不到二进制: $BIN_SRC"; exit 1; }

# 任何会动宝塔端口的路径都要先把「二进制认不认识 --entrance」问清楚：
# 否则宝塔搬完了、init 才因为未知参数失败，机器就停在一个谁也不占目标端口的中间态。
# 入口探测放在搬宝塔之前，是这里最关键的顺序约束。
ENTRANCE_SUPPORTED=0
if supports_entrance "$BIN_SRC"; then
  ENTRANCE_SUPPORTED=1
fi
if [[ -n "$ENTRANCE_ARG" && "$ENTRANCE_SUPPORTED" != "1" ]]; then
  die "当前二进制无法执行或不支持 --entrance（$(basename "$BIN_SRC")）。
  用新版安装包里的 pwpanel_linux_amd64 覆盖后重跑（新版 \`pwpanel init --help\` 里能看到 entrance）；
  若文件是从 Windows 拷来的，先确认架构是 amd64：file $(basename "$BIN_SRC")。"
fi

# == 宝塔软件清理 ==
# 放在端口预检之前：清掉 80/3306/6379 的占用者，后面判断「端口被谁占」才准确；
# 也避免装机过程中 nginx/mysql 被 init 自动拉起、跟新面板抢目录。
echo "== 检测宝塔安装的软件 =="
if [[ "$KEEP_BT_SOFT" == "1" ]]; then
  echo "已指定 --keep-bt-soft，跳过（保留宝塔的 nginx / mysql / php / redis）"
  echo "提示：它们与 pwpanel 共用 /www/server 与 80/3306/6379 端口，可能导致后续启动失败"
else
  purge_bt_software
fi

echo "== 面板端口预检：$PORT =="
echo "install.sh 修订: $SCRIPT_REV（旧版脚本没有端口搬迁与安全入口能力，可用此值确认）"
# NEED_BT_PORT=1 表示目标端口被宝塔占着：宝塔必须让位，但**不是现在**。
# 先照着「让位后」的配置把面板装完，最后一步才动宝塔——
# 中途任何一步失败，宝塔仍在原端口照常服务，不会出现「宝塔搬走了、面板没起来」。
NEED_BT_PORT=0
if port_in_use "$PORT"; then
  HOLDER=$(port_holder_desc "$PORT")
  if [[ "$HOLDER" == *pwpanel* ]]; then
    # 覆盖安装：旧 web 正占着这个端口，restart 会先停它，不算冲突
    echo "端口 $PORT 由当前面板进程占用（${HOLDER}），覆盖安装会先停旧进程，继续"
  elif bt_owns_port "$PORT"; then
    echo "端口 $PORT 被宝塔面板占用：会先装好 pwpanel，最后一步再让宝塔搬到别处"
    if [[ "$ENTRANCE_SUPPORTED" != "1" ]]; then
      die "当前二进制无法执行或不支持 --entrance（$(basename "$BIN_SRC")），无法固定安全入口。
  搬宝塔之前就停下来，宝塔未做任何改动。
  解决：用新版安装包里的 pwpanel_linux_amd64 覆盖 $(basename "$BIN_SRC") 后重跑本脚本
       （新版 \`pwpanel init --help\` 里能看到 entrance）。"
    fi
    NEED_BT_PORT=1
    # 让位是一次性搬机器：随机入口会让用户下次翻日志找地址；
    # 固定成可预期的 /pwpanel/（显式传 --entrance 时不覆盖）
    if [[ -z "$ENTRANCE_ARG" ]]; then
      ENTRANCE_ARG=pwpanel
      ENTRANCE_NOTE="（宝塔让位场景默认）"
    fi
    # 密码同理：宝塔终端经常把后面的输出刷掉，用户翻不到随机密码。
    # 预置成 admin/pwpanel 先能进去；服务端会强制首次登录改密（至少 8 位）。
    if [[ -z "$PASS_ARG" ]]; then
      PASS_ARG=pwpanel
      PASS_NOTE="（宝塔让位场景默认）"
      BT_DEFAULT_CREDS=1
    fi
  else
    die "端口 $PORT 已被占用（${HOLDER:-未知进程}）。
  换端口重装: sudo bash install.sh $BIN_SRC 8899
  查看占用: ss -lntp | grep ':${PORT} '"
  fi
fi
if [[ -d "$BT_PANEL_DIR" ]]; then
  echo "提示：检测到宝塔面板本体（$BT_PANEL_DIR），已保留未动；"
  echo "      它的 nginx/php/mysql/redis 若存在，本次已按上方结果清理并备份。"
fi

echo "[1/6] 安装二进制"
echo "面板监听: $LISTEN（$LISTEN_NOTE）"
# 覆盖安装时旧进程还在跑 /usr/local/bin/pwpanel。直接 install 会原地截断这个文件，
# 正在运行的 agent/web 会拿到「Text file busy」或半截映像（升级中途会莫名其妙失败）。
# 所以先写同目录临时名再原子 rename：新旧 inode 分离，跑着的进程不受影响。
BIN_TMP="${BIN%/*}/.pwpanel.install-$$"
rm -f "$BIN_TMP"
if ! install -m 0755 "$BIN_SRC" "$BIN_TMP"; then
  rm -f "$BIN_TMP"
  die "写入 $BIN 失败（磁盘满或无权限？）"
fi
mv -f "$BIN_TMP" "$BIN"
"$BIN" version

echo "[2/6] 创建运行用户（web 用它跑，agent 仍为 root）"
if ! id pwpanel >/dev/null 2>&1; then
  useradd --system --shell /sbin/nologin --home-dir /var/lib/pwpanel -M pwpanel
fi

echo "[3/6] 创建目录"
if [[ "$FRESH" == "1" ]]; then
  BACKUP="/var/backups/pwpanel/fresh-$(date +%Y%m%d-%H%M%S)"
  echo "全新安装：清空面板/运行环境/MySQL 数据；备份文件保存到 $BACKUP"
  echo "仅保留：/www/wwwroot 站点代码"
  mkdir -p "$BACKUP"
  if [[ -d /var/lib/pwpanel/backups ]]; then
    cp -a /var/lib/pwpanel/backups "$BACKUP/backups" || { echo "备份面板备份目录失败，已中止（数据未删除）"; exit 1; }
  fi
  if [[ -d /www/server/redis/data ]]; then
    cp -a /www/server/redis/data "$BACKUP/redis-data" || { echo "备份 Redis 数据失败，已中止（数据未删除）"; exit 1; }
  fi
  # 新名与旧名都停一遍：老机器升级上来时还在跑 pwpanel-web/pwpanel-agent
  systemctl stop web-pwpanel.service agent-pwpanel.service \
    pwpanel-web.service pwpanel-agent.service 2>/dev/null || true
  for u in nginx mysql redis pwftpd; do systemctl stop "$u" 2>/dev/null || true; done
  for u in $(systemctl list-unit-files --type=service --no-legend 'php-fpm-*.service' 2>/dev/null | awk '{print $1}'); do
    systemctl stop "$u" 2>/dev/null || true
  done
  # unit 被手工拉起/已被删除时 systemd 停不到，按路径兜底
  pkill -TERM -f 'pwpanel (web|agent)' 2>/dev/null || true
  pkill -TERM -f '/www/server/nginx/sbin/nginx' 2>/dev/null || true
  pkill -TERM -f '/www/server/php/.*/sbin/php-fpm' 2>/dev/null || true
  pkill -TERM -f '/www/server/mysql/bin/mysqld' 2>/dev/null || true
  pkill -TERM -f '/www/server/redis/bin/redis-server' 2>/dev/null || true
  sleep 1
  # 只删除面板托管的 unit，系统自带的 nginx/mysql 不动
  for f in /etc/systemd/system/nginx.service /etc/systemd/system/mysql.service /etc/systemd/system/redis.service /etc/systemd/system/pwftpd.service /etc/systemd/system/php-fpm-*.service; do
    [[ -f "$f" ]] || continue
    if grep -q 'managed by pwpanel' "$f" 2>/dev/null; then
      systemctl disable "$(basename "$f")" 2>/dev/null || true
      rm -f "$f"
    fi
  done
  if [[ -f /etc/vsftpd/pwpanel.conf ]]; then
    if [[ -f /etc/vsftpd/pwpanel.users ]]; then
      while read -r u; do
        [[ -n "$u" && "$u" != \#* ]] && userdel "$u" 2>/dev/null || true
      done < /etc/vsftpd/pwpanel.users
    fi
    rm -f /etc/vsftpd/pwpanel.conf /etc/vsftpd/pwpanel.users
    [[ -f /etc/pam.d/vsftpd.pwpanel.bak ]] && cp -a /etc/pam.d/vsftpd.pwpanel.bak /etc/pam.d/vsftpd || true
    rpm -q vsftpd >/dev/null 2>&1 && yum remove -y vsftpd >/dev/null 2>&1 || true
  fi
  systemctl daemon-reload 2>/dev/null || true
  rm -rf /var/lib/pwpanel /etc/pwpanel /var/log/pwpanel
  rm -rf /www/server/nginx /www/server/php /www/server/mysql /www/server/redis
  rm -rf /var/lib/mysql
  for n in php php-config phpize; do
    [[ -L "/usr/local/bin/$n" ]] && rm -f "/usr/local/bin/$n"
  done
  if [[ -f /etc/my.cnf.d/pwpanel.cnf ]]; then
    rm -f /etc/my.cnf /etc/my.cnf.d/pwpanel.cnf
  fi
  rm -rf /run/pwpanel
  if command -v firewall-cmd >/dev/null 2>&1 && firewall-cmd --state >/dev/null 2>&1; then
    # OLD_PORT 是清空前从旧配置读到的端口：--fresh 会换成默认/指定端口，旧放行规则也要一起清
    for p in "${OLD_PORT:-$PORT}" "${PORT}" 80 443 21 39000-40000; do
      [[ -n "$p" ]] || continue
      firewall-cmd --permanent --remove-port="${p}/tcp" >/dev/null 2>&1 || true
    done
    firewall-cmd --reload >/dev/null 2>&1 || true
  fi
fi
install -d -m 0750 -o pwpanel -g pwpanel /var/lib/pwpanel
# 日志目录归 root:pwpanel，web 只读。若归 pwpanel 所有，web 可预置 task-<id>.log /
# cron-<id>.log 软链，让 root agent 打开时截断任意文件（P1-01）。
install -d -m 0750 -o root -g pwpanel /var/log/pwpanel
# /etc/pwpanel 必须让 pwpanel 组可进入，否则 web 读不到 config.json
install -d -m 0750 -o root -g pwpanel /etc/pwpanel

echo "[4/6] 生成配置与管理员账号"
# init 可重复执行：配置已存在则沿用，账号已存在则跳过；
# 只有显式指定端口/入口（且与现值不同）时才会改写，改前会留一份 config.json.bak-时间戳
if [[ -f /var/lib/pwpanel/panel.db || -f "$CONF" ]]; then
  echo "检测到旧面板数据：本次按覆盖升级处理，沿用旧配置与管理账号。"
  echo "如需全新安装：重新运行本脚本并加 --fresh（清空面板/运行环境/MySQL 数据）。"
fi
INIT_ARGS=(--config "$CONF_DIR" --listen "$LISTEN")
if [[ -n "$ENTRANCE_ARG" ]]; then INIT_ARGS+=(--entrance "$ENTRANCE_ARG"); fi
if [[ -n "$PASS_ARG" ]]; then INIT_ARGS+=(--password "$PASS_ARG" --user admin); fi
"$BIN" init "${INIT_ARGS[@]}"
if [[ -n "$ENTRANCE_ARG" ]]; then
  ENT_SHOW=$(printf '%s' "$ENTRANCE_ARG" | tr -d '[:space:]' | sed 's#^/*##; s#/*$##')
  case "$(printf '%s' "$ENT_SHOW" | tr '[:upper:]' '[:lower:]')" in
    off|none|disable|0) echo "安全入口: 已关闭" ;;
    "") ;;
    *) echo "安全入口: /${ENT_SHOW}/${ENTRANCE_NOTE}" ;;
  esac
fi
if [[ -n "$PASS_ARG" ]]; then
  echo "管理员账号: admin"
  echo "管理员密码: ${PASS_ARG}${PASS_NOTE}"
fi
# 配置只给 root 写、pwpanel 组读；数据库交回 pwpanel（web 也要写会话与审计）
chown root:pwpanel "$CONF"
chmod 0640 "$CONF"
chown -R pwpanel:pwpanel /var/lib/pwpanel
# 日志目录只给 pwpanel 组读权限，不能给它写权限（web 以 pwpanel 身份运行）。
chown -R root:pwpanel /var/log/pwpanel
chmod 0750 /var/log/pwpanel

echo "[5/6] 注册 systemd 服务与 pw 管理命令"
# 老机器上的旧 unit 必须先摘掉：同一个人命名的两个 unit 会争同一个端口与 /run/pwpanel。
systemctl disable pwpanel-agent.service pwpanel-web.service 2>/dev/null || true
rm -f /etc/systemd/system/pwpanel-agent.service /etc/systemd/system/pwpanel-web.service \
      /etc/systemd/system/multi-user.target.wants/pwpanel-agent.service \
      /etc/systemd/system/multi-user.target.wants/pwpanel-web.service
write_panel_units
ln -sfn "$BIN" /usr/local/bin/pw
systemctl daemon-reload
systemctl enable agent-pwpanel.service web-pwpanel.service
systemctl restart agent-pwpanel.service
sleep 1

# 让宝塔让出端口放在最后：此前没有任何步骤碰过宝塔，失败也不影响它继续服务。
if [[ "$NEED_BT_PORT" == "1" ]]; then
  echo
  echo "== 让宝塔让出 ${PORT}（安装已完成，只差这一步）=="
  # 若当前是宝塔自己的终端，restart 会把本脚本一起杀掉——先把剩下的活交给独立会话。
  # 注意这里的「转移」是最后动作：转移成功就 exit，转移不成立就继续在本进程完成。
  if should_detach; then
    echo "当前是宝塔面板里的终端：接下来重启宝塔会断开这个终端，属正常现象。"
    echo "面板已装好，剩余的只是「搬宝塔 + 启动面板」，交给独立会话完成。"
    run_detached ${ORIG_ARGS[@]+"${ORIG_ARGS[@]}"}
    exit $?
  fi
  move_bt_off_port "$PORT"
  echo "继续启动面板（端口已空出来）"
fi

# 覆盖安装时旧 web 进程正占着端口：先停掉它，否则新进程 bind 失败
systemctl stop web-pwpanel.service 2>/dev/null || true
systemctl restart web-pwpanel.service

echo "[6/6] 健康检查"
# 面板端口放行（卸载时会移除，这里保持对称）
if command -v firewall-cmd >/dev/null 2>&1 && firewall-cmd --state >/dev/null 2>&1; then
  firewall-cmd --permanent --add-port="${PORT}/tcp" >/dev/null 2>&1 || true
  firewall-cmd --reload >/dev/null 2>&1 || true
fi
sleep 2
# 监听在 0.0.0.0/:: 时走环回；指定了具体网卡地址就用它探测
PROBE_HOST="${LISTEN%:*}"
case "$PROBE_HOST" in ""|"0.0.0.0"|"::"|"[::]") PROBE_HOST=127.0.0.1 ;; esac
# 面板开了 HTTPS（config 里有 tlsCert/tlsKey）时必须用 https 探测：
# 对 TLS 端口发 http:// 会得到 400，覆盖安装会被误判成「健康检查失败」
# （真机 2026-12-12 踩到：面板明明在跑，脚本 exit 1）。
SCHEME=http
CURL_TLS=""
TLS_CERT=$(sed -n 's/.*"tlsCert"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$CONF" | head -n1 || true)
TLS_KEY=$(sed -n 's/.*"tlsKey"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$CONF" | head -n1 || true)
if [[ -n "$TLS_CERT" && -n "$TLS_KEY" ]]; then
  SCHEME=https
  CURL_TLS="-k" # 面板证书常是自签的，只确认端口能服务
fi
ok=0
for i in 1 2 3 4 5; do
  if curl -fsS $CURL_TLS --max-time 5 "${SCHEME}://${PROBE_HOST}:${PORT}/healthz" >/tmp/pwpanel-health.json 2>/dev/null; then
    ok=1
    break
  fi
  sleep 2
done
if [[ $ok -eq 1 ]]; then
  echo "健康检查通过: $(cat /tmp/pwpanel-health.json)"
else
  echo "健康检查失败，请查看: journalctl -u web-pwpanel -n 50 ; journalctl -u agent-pwpanel -n 50"
  # 走到这里说明配置或进程没起来。宝塔若已被搬走，不主动回退（面板可能只差一步就起来），
  # 但必须把回退命令打出来，否则用户只看到「宝塔换了端口、面板没装好」。
  bt_moved_hint
  exit 1
fi

# == 落地校验：确认「写进去的配置」与「跑起来的进程」一致 ==
# 只打印成功是不够的：旧二进制会无视 --listen/--entrance，脚本报「完成」但端口和入口都没变，
# 用户只能靠自己发现（排障记录 107）。这里用实际响应反证，对不上就明说哪里没生效。
CONF_LISTEN_NOW=$(sed -n 's/.*"listen"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$CONF" | head -n1 || true)
CONF_ENT_NOW=$(sed -n 's/.*"entrance"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$CONF" | head -n1 || true)
EXPECT_ENT=$(printf '%s' "${ENTRANCE_ARG:-}" | tr -d '[:space:]' | sed 's#^/*##; s#/*$##' || true)
case "$(printf '%s' "$EXPECT_ENT" | tr '[:upper:]' '[:lower:]')" in
  off|none|disable|0) EXPECT_ENT="" ;;
esac

FAILED=""
if [[ "$CONF_LISTEN_NOW" != "$LISTEN" ]]; then
  FAILED="${FAILED}
  - 监听地址未生效：配置里是「${CONF_LISTEN_NOW:-空}」，脚本要求「$LISTEN」"
fi
if [[ -n "$EXPECT_ENT" && "$CONF_ENT_NOW" != "$EXPECT_ENT" ]]; then
  FAILED="${FAILED}
  - 安全入口未生效：配置里是「${CONF_ENT_NOW:-空}」，脚本要求「$EXPECT_ENT」"
fi
# 入口生效的实证：/ 必须 404，/{entrance}/ 必须不是 404
if [[ -n "$CONF_ENT_NOW" ]]; then
  ROOT_CODE=$(curl -s $CURL_TLS -o /dev/null -w '%{http_code}' --max-time 5 "${SCHEME}://${PROBE_HOST}:${PORT}/" || true)
  ENT_CODE=$(curl -s $CURL_TLS -o /dev/null -w '%{http_code}' --max-time 5 "${SCHEME}://${PROBE_HOST}:${PORT}/${CONF_ENT_NOW}/" || true)
  if [[ "$ENT_CODE" == "404" || -z "$ENT_CODE" ]]; then
    FAILED="${FAILED}
  - 安全入口 /${CONF_ENT_NOW}/ 访问失败（HTTP ${ENT_CODE:-无响应}）"
  fi
  if [[ "$ROOT_CODE" != "404" ]]; then
    FAILED="${FAILED}
  - 访问 / 返回 HTTP ${ROOT_CODE:-无响应}（应 404），入口形同虚设"
  fi
fi
if [[ -n "$FAILED" ]]; then
  echo "安装未达到预期：$FAILED"
  echo "  多半是 /usr/local/bin/pwpanel 不是本次安装包里的版本，先确认："
  echo "    /usr/local/bin/pwpanel version    # 与安装包 build 号应一致"
  echo "    ss -lntp | grep ':${PORT} '"
  bt_moved_hint
  exit 1
fi
# 成功也留一行实证：出问题时用户贴日志就能看出这一步到底跑没跑过。
if [[ -n "$CONF_ENT_NOW" ]]; then
  echo "落地校验通过: ${CONF_LISTEN_NOW} 入口 /${CONF_ENT_NOW}/（/ → ${ROOT_CODE:-?}，入口 → ${ENT_CODE:-?}）"
else
  echo "落地校验通过: ${CONF_LISTEN_NOW}（未启用安全入口）"
fi

echo
echo "完成。面板地址："
# 外网 / 内网分开打印：云服务器（ECS 等）的公网 IP 是 NAT 映射，网卡上只有 172.x 内网地址，
# 只用 `hostname -I` 会让人以为装到了内网（排障记录 102）。探测不到公网时退回旧行为。
ADDR_OUT="$(/usr/local/bin/pwpanel addresses 2>/dev/null || true)"
ADDR_OUT="${ADDR_OUT%$'\n'}"
if [ -n "$ADDR_OUT" ]; then
  printf '%s\n' "$ADDR_OUT" | sed 's/^/  /'
else
  echo "  http://$(hostname -I | awk '{print $1}'):${PORT}/"
fi
echo "下一步：登录后到「环境 → 运行环境」安装 Nginx（面板自编译，不依赖系统源）。"
echo "查看日志: journalctl -u web-pwpanel -f"
echo "管理命令: sudo pw    （输入数字：状态/启停/日志/改密/改端口/卸载）"
echo "指定端口重新安装: sudo bash install.sh ./pwpanel_linux_amd64 8899"
echo "全新重装: sudo bash install.sh --fresh ./pwpanel_linux_amd64 [端口]"
echo "          会清空面板/运行环境/MySQL 数据，仅保留站点代码与备份文件"

if [[ -n "$PASS_ARG" ]]; then
  # 宝塔终端经常把长输出刷掉/滚回去看不到，凭据必须能事后取回：
  # 0600 root-only，内容只有地址与账号口令，不带会话令牌。
  CRED=/root/pwpanel-login.txt
  ENT_SHOW="${ENT_SHOW:-}"
  {
    echo "PW Panel 登录信息（$(date '+%Y-%m-%d %H:%M:%S')）"
    echo "面板地址: $(printf '%s\n' "$ADDR_OUT" | head -n1 | sed 's/^ *//')"
    echo "账号: admin"
    echo "密码: ${PASS_ARG}"
    if [[ -n "$CONF_ENT_NOW" ]]; then echo "安全入口: /${CONF_ENT_NOW}/"; fi
    if [[ "$BT_DEFAULT_CREDS" == "1" ]]; then
      echo
      echo "注意: 这是宝塔让位场景的预置口令，短于网页端 8 位下限，仅用于首次登录。"
      echo "      登录后请到「用户」改密码、到「安全」改入口，并删除本文件。"
    fi
  } >"$CRED" 2>/dev/null && chmod 0600 "$CRED" 2>/dev/null || true
  echo
  echo "登录信息已保存到 $CRED（终端输出被刷掉时执行: cat $CRED）"
  if [[ "$BT_DEFAULT_CREDS" == "1" ]]; then
    echo "预置账号 admin / 密码 pwpanel（首次登录必须改密）；请同时修改安全入口，并删除该文件"
  fi
fi
