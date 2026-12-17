# Zita
<img width="692" height="348" alt="image" src="https://github.com/user-attachments/assets/c455b9c6-da71-44b5-abf6-d1ae482c3046" />

极简、单进程、低内存的原生 Linux Wayland 中文输入法，使用 Zig (`0.17+`) 编写，基于 `librime`、`fcft`、`pixman-1` 与 `libsystemd` (`sd-bus`)。

不依赖 Fcitx5、IBus、Cairo、Pango 或 GTK。

## 特性

- **单进程单线程架构**：所有 Wayland 事件、按键连按定时器、候选框提示定时器、系统信号与托盘 D-Bus 消息统一复用单个 `poll()` 事件循环，无后台守护进程与 IPC 开销。
- **低内存占用**：裁剪 `librime` 可选模块并在部署/休眠时释放缓冲区与调用 `malloc_trim(0)`；私有堆约 `7 MB`，精简词库 mmap 约 `22 MB`，stripped 二进制约 `350 KB`。
- **单行 SDF 候选框**：拼音保留在应用行内（`preedit`），弹窗只绘制单行候选词；单趟有向距离场（SDF）直写 `wl_shm`（预乘 `ARGB8888`），支持同心圆角、1px 内高光描边、柔和投影与 `wp_fractional_scale_v1` / `wp_viewporter` 分数倍 HiDPI 缩放。
- **原生 SNI 系统托盘**：通过 `sd-bus` 直接接入 Waybar 等状态栏，渲染透明描边 `中` / `EN` / 禁用图标，并在状态栏重启时自动重新注册。
- **开箱即用词库**：首次运行自动通过 `curl` + `bsdtar` 拉取 `rime-ice` 雾凇拼音至 `$XDG_DATA_HOME/zita/rime-ice/`（离线时自动回退系统 `/usr/share/rime-data`）。
- **密码框硬直通**：当 `zwp_input_method_v2.content_type` 报告 `password` 或 `pin` 时，所有按键直接透传，不经过 Rime 也不改变输入状态。

## 快捷键与交互

| 操作 | 行为 |
| --- | --- |
| `Ctrl+Space` | 输入法总开关（开启 / 关闭 `OFF`）；关闭后单按 `Shift` 不会误触发切换，并释放弹窗缓冲区 |
| 单按 `Shift` | 在输入法开启时切换中文（`中`）/ 英文（`EN`），`Shift+<键>` 组合键不会误触发 |
| 点击托盘图标 | 切换中/英（若当前为 `OFF` 则重新开启） |
| 数字键 `1-9` / `Space` / `Enter` | 选词、上屏或确认（遵循 Rime 方案配置） |
| `-` / `=` 或 `,` / `.` | 候选词翻页（遵循 Rime 方案配置） |

## 环境要求

- **Wayland 合成器**：需支持 `zwp_input_method_v2`、`zwp_virtual_keyboard_v1`、`wl_compositor`、`wl_shm`、`wl_seat`（可选 `wp_viewporter` 与 `wp_fractional_scale_v1`），如 Niri、Hyprland、Sway、River、Labwc 等。不支持 X11 与纯 XWayland 应用。
- **构建依赖**：`zig >= 0.17`、`wayland-protocols`、`wayland`（提供 `wayland-scanner`）、`pkgconf`
- **运行依赖**：`librime`、`fcft`、`pixman`、`wayland`、`libxkbcommon`、`systemd-libs`
- **可选依赖**：`curl`、`libarchive`（`bsdtar`），用于首次运行自动下载 `rime-ice`

Arch Linux 安装依赖示例：

```bash
sudo pacman -S --needed librime fcft pixman wayland libxkbcommon systemd-libs \
  zig wayland-protocols pkgconf curl libarchive
```

## 安装

> Wayland 的 `zwp_input_method_v2` 每个 seat 仅允许一个活跃输入法，启用 Zita 前请先停止 `fcitx5`、`ibus` 等其他输入法。

### 方式一：Arch Linux 预编译包（GitHub Releases，最快）

从本仓库的 [Releases](../../releases) 页面下载 `zita-*-x86_64.pkg.tar.zst`，直接通过 `pacman` 安装：

```bash
sudo pacman -U zita-0.1.0-1-x86_64.pkg.tar.zst
```

启用 systemd 用户服务：

```bash
systemctl --user daemon-reload
systemctl --user enable --now zita.service
```

### 方式二：Arch Linux `makepkg`（从源码打包）

```bash
cd packaging/arch
makepkg -si
```

启用 systemd 用户服务：

```bash
systemctl --user daemon-reload
systemctl --user enable --now zita.service
```

升级与卸载：

```bash
# 升级
cd packaging/arch && makepkg -sif && systemctl --user restart zita.service

# 卸载
systemctl --user disable --now zita.service && sudo pacman -R zita
```

### 方式三：通用安装脚本（免 sudo）

```bash
./scripts/install.sh
systemctl --user enable --now zita.service
```

脚本选项：

- `--user`：安装到 `~/.local/bin/zita` 与 `~/.config/systemd/user/zita.service`（默认）
- `--system`：安装到 `/usr/local`（需 `sudo`）
- `--uninstall`：卸载二进制与 systemd 服务（保留用户配置与 Rime 数据）
- `--no-test`：跳过构建前的单元测试

### 手动编译与测试

```bash
# 运行纯 Zig 单元测试（无需 Wayland 合成器或 Rime 运行时）
zig build test

# 构建发布版
zig build -Doptimize=ReleaseFast -Dstrip=true
```

## 配置

默认读取 `$XDG_CONFIG_HOME/zita/zita.conf`（通常为 `~/.config/zita/zita.conf`），可从 [config/zita.conf.example](config/zita.conf.example) 复制：

```bash
mkdir -p ~/.config/zita
cp config/zita.conf.example ~/.config/zita/zita.conf
```

常用配置项：

```ini
# 字体（支持逗号分隔的 fontconfig 回退列表）
font = sans-serif:size=11

# 颜色（#RRGGBB 或 #RRGGBBAA）
bg_color = #28282bf5
fg_color = #e6e6eaff
border_color = #ffffff1a
selected_bg_color = #4a7dffff
selected_fg_color = #ffffffff
muted_color = #787880ff

# 几何间距（逻辑像素）
padding_x = 4
padding_y = 4
item_gap = 4
layout = horizontal

# 快捷键开关
toggle_shift = true
toggle_ctrl_space = true

# 可选：自定义 Rime 路径与方案
# rime_shared_dir = /home/user/.local/share/zita/rime-ice
# rime_user_dir = /home/user/.local/share/zita/rime-user
# rime_schema = rime_ice
```

## 命令行参数

```text
zita [选项]
  -c, --config <path>   指定配置文件路径（默认 ~/.config/zita/zita.conf）
  -d, --debug           向 stderr 输出按键与上屏调试日志
  -v, --version         显示版本并退出
  -h, --help            显示帮助信息
```

## 常见问题

**1. `zita.service` 未启动，提示 `ConditionEnvironment=WAYLAND_DISPLAY` 未满足**

若合成器未通过 `uwsm` 或 `dbus-update-activation-environment` 将环境变量导入 systemd 用户实例，先导入再重启服务：

```bash
systemctl --user import-environment WAYLAND_DISPLAY XDG_CURRENT_DESKTOP
systemctl --user restart zita.service
```

**2. 查看运行日志**

```bash
systemctl --user status zita.service
journalctl --user -u zita.service -f
```

## 致谢

本项目受到 [lxbme/Zeta](https://github.com/lxbme/Zeta) 的启发。

## 许可证

MIT
