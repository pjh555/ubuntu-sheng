#!/usr/bin/env bash
# 40-system-config.sh —— 系统级配置：主机名 / locale / 用户 / 密码 / 显示管理器 /
# 自动登录 / 网络 / fstab
#
# 对应上游 debian-sheng 的 Set Hostname、Configure Locale、Create User、Set Passwords、
# Configure GDM/SDDM(+Autologin)、Enable NetworkManager、Configure fstab、Clean APT Cache。
# 另加：Lomiri 的 greetd 会话配置，以及 libdeviceinfo 的设备形态 / 显示缩放。
#
# 环境变量：
#   /root/build.env 提供 HOSTNAME / USERNAME / LANGUAGE / AUTOLOGIN / DESKTOP /
#                    PLASMA_MOBILE / PARTITION_LABEL / QUIET_BOOT
#   ROOTFS_PASSWORD 由 workflow 通过 env 传入（不落盘；为空则回退到上游的 password）
#
# 在 chroot 内执行:
#   chroot "$MOUNT" env ROOTFS_PASSWORD=... /root/sheng-build/in-chroot/40-system-config.sh
set -euo pipefail

BUILD_DIR="${BUILD_DIR:-/root/sheng-build}"
# shellcheck source=/dev/null
source "$BUILD_DIR/common/distro-env.sh"
# shellcheck source=/dev/null
source "$BUILD_DIR/in-chroot/lib-apt.sh"

if [[ -f /root/build.env ]]; then
  # shellcheck source=/dev/null
  source /root/build.env
fi

: "${HOSTNAME:?需要 HOSTNAME}"
: "${USERNAME:?需要 USERNAME}"
DESKTOP="${DESKTOP:-server}"
AUTOLOGIN="${AUTOLOGIN:-false}"
PLASMA_MOBILE="${PLASMA_MOBILE:-false}"
LANGUAGE="${LANGUAGE:-None (C.UTF-8)}"
PARTITION_LABEL="${PARTITION_LABEL:-linux}"

# ---------------------------------------------------------------------------
# 1) 主机名
# ---------------------------------------------------------------------------
log "设置主机名: $HOSTNAME"
echo "$HOSTNAME" > /etc/hostname
if ! grep -q "127.0.1.1[[:space:]]*$HOSTNAME" /etc/hosts 2>/dev/null; then
  echo "127.0.1.1 $HOSTNAME" >> /etc/hosts
fi

# ---------------------------------------------------------------------------
# 2) locale（与上游一致：生成所选 locale + en_US.UTF-8，写 /etc/default/locale）
# ---------------------------------------------------------------------------
if [[ "$LANGUAGE" == "None (C.UTF-8)" ]]; then
  log "locale: 保持 C.UTF-8（跳过 locale-gen）"
else
  log "生成 locale: $LANGUAGE"
  apt_install locales
  sed -i 's/^# *\(en_US\.UTF-8\)/\1/' /etc/locale.gen
  esc="$(printf '%s' "$LANGUAGE" | sed 's/\./\\./g')"
  sed -i "s/^# *\(${esc}\)/\1/" /etc/locale.gen
  locale-gen
  # 生成结果校验：locale -a 的命名与 locale.gen 的写法不完全一致（zh_CN.UTF-8 → zh_CN.utf8），
  # 因此只做归一化后的比对并告警，不硬失败
  _want="$(printf '%s' "$LANGUAGE" | tr 'A-Z' 'a-z' | sed 's/utf-8/utf8/')"
  if ! locale -a 2>/dev/null | tr 'A-Z' 'a-z' | grep -qx "$_want"; then
    warn "locale -a 里没有找到 $_want（可能是命名差异），请人工确认 locale 是否生效"
  else
    log "locale 已生成: $_want"
  fi
  echo "LANG=$LANGUAGE" > /etc/default/locale   # Debian/Ubuntu 约定
  echo "LANG=$LANGUAGE" > /etc/locale.conf      # systemd 直接读取，双写更稳
fi

# ---------------------------------------------------------------------------
# 3) 用户与密码（上游语义：用户与 root 同密码）
# ---------------------------------------------------------------------------
if ! id "$USERNAME" >/dev/null 2>&1; then
  log "创建用户: $USERNAME（加入 sudo 组）"
  useradd -m -s /bin/bash -G sudo "$USERNAME"
fi

# 密码由 workflow 写入 /root/build.pw（600），读完即删，避免出现在命令行参数里
if [[ -z "${ROOTFS_PASSWORD:-}" && -f /root/build.pw ]]; then
  ROOTFS_PASSWORD="$(cat /root/build.pw)"
fi
if [[ -z "${ROOTFS_PASSWORD:-}" ]]; then
  warn "ROOTFS_PASSWORD 未设置，使用上游同样的默认密码: password"
  ROOTFS_PASSWORD="password"
fi
printf '%s:%s\n' "$USERNAME" "$ROOTFS_PASSWORD" | chpasswd
printf 'root:%s\n' "$ROOTFS_PASSWORD" | chpasswd
rm -f /root/build.pw
log "已设置 $USERNAME 与 root 的密码"

# ---------------------------------------------------------------------------
# 4) 网络
# ---------------------------------------------------------------------------
log "启用 NetworkManager"
systemctl enable NetworkManager.service || warn "启用 NetworkManager 失败"

# ---------------------------------------------------------------------------
# 5) 显示管理器 + 自动登录
# ---------------------------------------------------------------------------
case "$DESKTOP" in
  GNOME)
    if [[ "$AUTOLOGIN" == "true" ]]; then
      log "配置 GDM 自动登录: $USERNAME"
      # 路径很重要：Ubuntu 的 gdm3 只读 **/etc/gdm3/custom.conf**；上游 Debian 用的
      # /etc/gdm3/daemon.conf 在 Ubuntu 上是惰性文件（直接照搬会静默失效，登录界面照旧）。
      install -d /etc/gdm3
      if [[ -f /etc/gdm3/custom.conf ]]; then
        sed -i -E 's/^#[[:space:]]*AutomaticLoginEnable[[:space:]]*=.*/AutomaticLoginEnable=true/' /etc/gdm3/custom.conf
        sed -i -E "s/^#[[:space:]]*AutomaticLogin[[:space:]]*=.*/AutomaticLogin=${USERNAME}/" /etc/gdm3/custom.conf
      fi
      # 上面两条 sed 只有在文件里存在被注释掉的同名键时才生效；否则重写为最小 [daemon] 段
      if ! { grep -qE '^AutomaticLoginEnable' /etc/gdm3/custom.conf && grep -qE '^AutomaticLogin=' /etc/gdm3/custom.conf; }; then
        warn "custom.conf 结构不符合预期（缺少已注释的 AutomaticLogin* 键），重写为最小 [daemon] 段"
        printf '[daemon]\nAutomaticLoginEnable=true\nAutomaticLogin=%s\n' "$USERNAME" > /etc/gdm3/custom.conf
      fi
      # Debian 系兼容：Ubuntu 不读该文件，写出无害
      printf '[daemon]\nAutomaticLoginEnable=true\nAutomaticLogin=%s\n' "$USERNAME" > /etc/gdm3/daemon.conf

      # GDM 50 起还会优先读取 /run/gdm3/custom.conf。启动时由 gdm-runtime-config
      # 重新写入自动登录配置，避免任何静态 custom.conf 解析/权限差异导致回退登录界面。
      if [[ -x /usr/libexec/gdm-runtime-config ]]; then
        # Ubuntu 26.04 的 /usr/lib/systemd/system/gdm3.service 是指向 gdm.service
        # 的符号链接，实际加载的单元名可能是 gdm.service；两个名字都挂 drop-in，
        # 避免 systemd 规范化单元名后漏掉我们的 ExecStartPre。
        for gdm_unit in gdm.service gdm3.service; do
          install -d "/etc/systemd/system/${gdm_unit}.d"
          cat > "/etc/systemd/system/${gdm_unit}.d/10-sheng-autologin.conf" <<EOF
[Unit]
Wants=accounts-daemon.service
After=accounts-daemon.service

[Service]
ExecStartPre=/usr/libexec/gdm-runtime-config set daemon AutomaticLoginEnable true
ExecStartPre=/usr/libexec/gdm-runtime-config set daemon AutomaticLogin ${USERNAME}
EOF
        done
      else
        warn "未找到 /usr/libexec/gdm-runtime-config，仅依赖 /etc/gdm3/custom.conf"
      fi
    fi

    # AccountsService 把用户标记为普通交互账户，并让 GDM/.dmrc 默认选择 GNOME 会话。
    # 旧的自动登录失败案例里 /var/lib/AccountsService/users 是空的；补齐后即使
    # 自动登录被跳过，GDM 也能稳定列出用户并启动 gnome Wayland 会话。
    install -d -m 0755 /var/lib/AccountsService/users
    cat > "/var/lib/AccountsService/users/$USERNAME" <<EOF
[User]
Language=
Session=gnome
XSession=gnome
SystemAccount=false
EOF
    chown root:root "/var/lib/AccountsService/users/$USERNAME"
    chmod 0600 "/var/lib/AccountsService/users/$USERNAME"

    install -d -m 0700 -o "$USERNAME" -g "$USERNAME" "/home/$USERNAME/.config"
    cat > "/home/$USERNAME/.dmrc" <<'EOF'
[Desktop]
Session=gnome
EOF
    chown "$USERNAME:$USERNAME" "/home/$USERNAME/.dmrc" "/home/$USERNAME/.config"
    chmod 0644 "/home/$USERNAME/.dmrc"
    chmod 0700 "/home/$USERNAME/.config"

    # -----------------------------------------------------------------------
    # GNOME 屏幕键盘：桌面用户与 GDM 登录界面都要默认开启
    # -----------------------------------------------------------------------
    log "配置 GNOME 屏幕键盘（桌面 + GDM greeter）"

    # 桌面会话读取系统级 dconf：/etc/dconf/profile/user 必须包含 system-db:local，
    # 且 local.d 需要编译为 /etc/dconf/db/local。
    install -d /etc/dconf/profile /etc/dconf/db/local.d
    if [[ ! -f /etc/dconf/profile/user ]]; then
      printf 'user-db:user\nsystem-db:local\n' > /etc/dconf/profile/user
    elif ! grep -qx 'system-db:local' /etc/dconf/profile/user; then
      if ! grep -q '^user-db:' /etc/dconf/profile/user; then
        printf 'user-db:user\n' >> /etc/dconf/profile/user
      fi
      printf 'system-db:local\n' >> /etc/dconf/profile/user
    fi
    cat > /etc/dconf/db/local.d/00-sheng-screen-keyboard <<'EOF'
[org/gnome/desktop/a11y/applications]
screen-keyboard-enabled=true
EOF
    if command -v dconf >/dev/null 2>&1; then
      dconf update || warn "dconf update 失败，尝试直接编译 local 数据库"
      if [[ ! -f /etc/dconf/db/local ]]; then
        dconf compile /etc/dconf/db/local /etc/dconf/db/local.d \
          || warn "dconf compile 失败（系统级屏幕键盘配置可能未编译）"
      fi
    else
      warn "dconf 命令不存在，无法编译系统级 dconf 数据库"
    fi

    # GDM greeter 使用独立的 dconf profile（gdm）；Ubuntu 上
    # /usr/share/gdm/dconf/90-debian-settings 软链到 /etc/gdm3/greeter.dconf-defaults。
    # gdm.service 启动时 generate-config 会把它编译成
    # /var/lib/gdm3/greeter-dconf-defaults，这里同时预编译一份用于校验和兜底。
    if [[ -f /etc/gdm3/greeter.dconf-defaults ]] \
       && ! grep -qE '^[[:space:]]*screen-keyboard-enabled[[:space:]]*=' /etc/gdm3/greeter.dconf-defaults; then
      if grep -q '^\[org/gnome/desktop/a11y/applications\]' /etc/gdm3/greeter.dconf-defaults; then
        sed -i '/^\[org\/gnome\/desktop\/a11y\/applications\]/a screen-keyboard-enabled=true' /etc/gdm3/greeter.dconf-defaults
      else
        printf '\n[org/gnome/desktop/a11y/applications]\nscreen-keyboard-enabled=true\n' >> /etc/gdm3/greeter.dconf-defaults
      fi
    fi
    if id gdm >/dev/null 2>&1; then
      install -d -m 0711 -o gdm -g gdm /var/lib/gdm3
      if command -v dconf >/dev/null 2>&1 && [[ -d /usr/share/gdm/dconf ]]; then
        if dconf compile /var/lib/gdm3/greeter-dconf-defaults /usr/share/gdm/dconf; then
          chown gdm:gdm /var/lib/gdm3/greeter-dconf-defaults
          chmod 0644 /var/lib/gdm3/greeter-dconf-defaults
        else
          warn "预编译 GDM greeter dconf 失败（启动时 generate-config 会重试）"
        fi
      fi
    fi

    systemctl enable gdm3.service || warn "启用 gdm3 失败"
    systemctl set-default graphical.target
    ;;
  "KDE Plasma")
    if [[ "$AUTOLOGIN" == "true" ]]; then
      if [[ "$PLASMA_MOBILE" == "true" ]]; then SDDM_SESSION="plasma-mobile"; else SDDM_SESSION="plasma"; fi
      log "配置 SDDM 自动登录: $USERNAME (session=$SDDM_SESSION)"
      install -d /etc/sddm.conf.d
      cat > /etc/sddm.conf.d/autologin.conf <<EOF
[Autologin]
User=$USERNAME
Session=$SDDM_SESSION
EOF
    fi
    systemctl enable sddm.service || warn "启用 sddm 失败"
    systemctl set-default graphical.target
    ;;
  Lomiri)
    # greetd 的 config.toml 里 [default_session] 的 command 就是会话命令本身，
    # 把它设成 lomiri-session 等价于自动登录（会话退出后 greetd 会重启它）。
    # 镜像里不放 greeter：lomiri-greeter 那个包是 LightDM 用的，对 greetd 无效。
    if [[ "$AUTOLOGIN" != "true" ]]; then
      warn "Lomiri 经 greetd 恒为自动登录（[default_session] 即会话命令），autologin=false 已忽略"
    fi
    log "配置 greetd 启动 Lomiri 会话: $USERNAME"
    install -d /etc/greetd
    cat > /etc/greetd/config.toml <<EOF
[terminal]
vt = 1

[default_session]
command = "/usr/bin/lomiri-session"
user = "$USERNAME"
EOF
    # getty 默认占住 tty1，会和 greetd 的 vt = 1 抢同一个终端。真机上的表现是
    # 屏幕上停着 tty1 的登录提示、Lomiri 永远起不来，所以必须 mask 掉。
    systemctl mask getty@tty1.service || warn "mask getty@tty1 失败"
    systemctl enable greetd.service || warn "启用 greetd 失败"
    systemctl set-default graphical.target
    ;;
  server)
    log "server 模式：不配置显示管理器"
    ;;
esac

# ---------------------------------------------------------------------------
# 5b) 设备形态与显示缩放（libdeviceinfo）
# ---------------------------------------------------------------------------
# lomiri-session 的 GRID_UNIT_PX 取自 `device-info get GridUnit`，而
# /etc/deviceinfo/default.yaml 的兜底档位是 desktop（GridUnit 8，即参考表里
# “96–150 PPI 普通笔记本”那一行）。sheng 是 12.4" 3048x2032 = 295 PPI 平板，
# 按 UBports 的参考表（299 PPI 的 Nexus 10 用 20）应为 20–21。
# 不配置的后果：整套 UI 只有应有尺寸的 1/2.6，触控命中区域小到没法用。
#
# 匹配方式：拿 /proc/device-tree/model 去比 yaml 里的 Names，
# sheng 的 DT model 是 “Xiaomi Pad 6S Pro 12.4”。
log "写入设备形态与显示参数（libdeviceinfo）"
install -d /etc/deviceinfo/devices
cat > /etc/deviceinfo/devices/sheng.yaml <<'EOF'
sheng:
  Names:
    - "Xiaomi Pad 6S Pro 12.4"
    - "xiaomi,sheng"
    - "Xiaomi-Pad6SPro"
    - "sheng"
  PrettyName: "Xiaomi Pad 6S Pro 12.4"
  DeviceType: tablet
  GridUnit: 21
  WebkitDpr: 2
  SupportedOrientations:
    - Portrait
    - InvertedPortrait
    - Landscape
    - InvertedLandscape
  PrimaryOrientation: Landscape
EOF
# FORM_FACTOR 取的是 chassis，hostnamectl 读 /etc/machine-info
printf 'CHASSIS=tablet\n' > /etc/machine-info

if [[ "$DESKTOP" == "Lomiri" ]]; then
  # lomiri-session 开头就 source 这个文件，DEFAULT_GRID_UNIT_PX 会直接短路掉
  # device-info 探测（脚本里是 ${DEFAULT_GRID_UNIT_PX:-$(device-info ...)}）。
  # 这是保底：即便上面那份 yaml 因 DT model 改名而匹配不上，缩放依然正确。
  log "写入 Lomiri 会话缩放覆盖 GRID_UNIT_PX=21"
  cat > /etc/default/lomiri-desktop-session <<'EOF'
# 由 /usr/bin/lomiri-session 开头 source；DEFAULT_* 优先级高于 device-info 探测。
DEFAULT_GRID_UNIT_PX=21
DEFAULT_NATIVE_ORIENTATION=Landscape
EOF
fi

# ---------------------------------------------------------------------------
# 6) fstab（PARTLABEL 定位根分区；x-systemd.growfs 首启自动扩容）
# ---------------------------------------------------------------------------
log "写入 fstab: PARTLABEL=$PARTITION_LABEL"
cat > /etc/fstab <<EOF
# <file system>            <mount point>  <type>  <options>                          <dump> <pass>
PARTLABEL=$PARTITION_LABEL /              ext4    defaults,x-systemd.growfs         0      1
EOF

# ---------------------------------------------------------------------------
# 7) machine-id：清空为空文件，让设备首启由 systemd 生成唯一 ID
#    （若在构建期就生成了 ID，所有同版本镜像会共用同一个 machine-id）
# ---------------------------------------------------------------------------
: > /etc/machine-id

# ---------------------------------------------------------------------------
# 8) 清理
# ---------------------------------------------------------------------------
log "清理 apt 缓存"
apt-get clean
rm -rf /var/lib/apt/lists/* /tmp/* 2>/dev/null || true

# chroot 内的 policy-rc.d 只用于阻止 postinst 启服务，出厂前必须移除
rm -f /usr/sbin/policy-rc.d

log "系统配置完成"
