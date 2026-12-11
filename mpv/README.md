# ∂mpv 配置

> 以现用 macOS 配置为母版，融合 Windows 便携版的便携功能，适配 Apple M4 / 16 GiB / 4K 60 Hz 和 mpv 0.42+。
>
> English version: [README.en.md](README.en.md)

---

## ✨ 特性

| 模块 | 说明 |
|---|---|
| **渲染** | `gpu-next` + Vulkan via Metal；高质量缩放，普通 SDR 8-bit 视频自动去色带，HDR 按显示器能力直通或映射到 SDR |
| **硬解** | macOS 优先 VideoToolbox，其余平台使用安全自动检测；不强制使用软件滤镜 |
| **字体** | 字幕/弹幕用**霞鹜文楷等宽 Medium**，统计信息也用 LXGW；界面/菜单用**思源黑体 SC Medium**（uosc 走 `osd-font`） |
| **字幕** | 暖白 `#FFF1E6` + 适度深色描边，可读性优先 |
| **OSC** | [uosc](https://github.com/tomasklaen/uosc) 现代化控制栏 + 上下文菜单，简体中文界面 |
| **弹幕** | [uosc_danmaku](https://github.com/Tony15246/uosc_danmaku)，弹弹play/多源搜索、自动匹配、来源管理、延迟与样式设置 |
| **在线字幕** | [sub-assrt](https://github.com/dyphire/mpv-sub-assrt) 伪射手字幕搜索 |
| **超分** | 12 套原有 Anime4K 快捷预设，另有 FSR、FSRCNNX、NNEDI3、ACNet、RAVU、ArtCNN 和 SSIM 按需加载 |
| **插帧** | 一键循环关闭 / 电影 / 动漫 / 极致丝滑；默认关闭，8K 默认减少渲染负担 |
| **书签与预览** | [Visual Bookmark v0.2.1](https://github.com/PiliPili-Squad/mpv-visual-bookmark/releases/tag/v0.2.1) + [Stream Cache v0.2.0](https://github.com/PiliPili-Squad/mpv-stream-cache/releases/tag/v0.2.0)，本地/支持 HTTP Range 的网络缩略图、时间轴书签、下一集预缓存 |
| **播放器工具** | 历史/最近播放、目录自动续播、剪贴板、系统打开对话框、悬浮小窗、网速面板、导出内封字幕和自动对轴 |
| **本机状态** | 书签与历史在 `files/`，续播进度留在 `watch_later/`；默认不写详细日志，排查时用 `--profile=debug-log` |

---

## 📁 目录结构

```
mpv/
├── mpv.conf / profiles.conf # 主配置、自动画质与手动着色器预设
├── input.conf              # 键鼠绑定
├── script-opts/            # 各脚本配置
│   ├── uosc.conf            # OSC / 界面（含弹幕按钮）
│   ├── console.conf         # 命令控制台字体（思源黑体 SC Medium）
│   ├── stats.conf           # 统计信息字体（LXGW Medium）
│   ├── uosc_danmaku.conf    # 弹幕
│   └── thumbfast.conf       # 缩略图
├── scripts/                # Lua 脚本
│   ├── interp_switch.lua    # 插帧切换（自定义）
│   ├── uosc/                # 锁定的上游源码 + 显式补丁，不直接编辑
│   ├── uosc_bridge.lua      # 独立定制：动态菜单与只检查更新的入口
│   ├── uosc_danmaku/        # 官方上游源码 + 保留功能的显式补丁
│   └── visual_bookmark/ / stream-cache-proxy.lua / thumbfast.lua / 播放工具
├── bin/                    # ff2mpv 本机宿主；缓存代理由引导脚本安装，不进 Git
├── bootstrap-stream-cache.sh
├── update-upstream.py      # 检查、重建和事务式更新上游组件
├── upstream.lock.json      # 来源、版本、校验值与受管理文件清单
├── patches/                # 无公开扩展接口的定制补丁
├── shaders/                # Anime4K 和便携版其余 GLSL 着色器
├── fonts/                  # uosc 图标 / 纹理字体
└── log/                    # 运行日志（git 忽略）
```

两个插件来自上面链接的发行版，保留在 `licenses/` 的授权说明。`thumbfast.lua` 只加载增强版，不并行加载原版。

---

## ⌨️ 快捷键

### 播放控制
| 按键 | 功能 |
|---|---|
| `Space` / 鼠标中键 | 播放 / 暂停 |
| `→` / `←` | 快进 / 快退 5 秒 |
| `Shift+→` / `Shift+←` | 快进 / 快退 60 秒 |
| `.` / `,` | 逐帧前进 / 后退 |
| `[` / `]` | 减速 / 加速 |
| `Backspace` | 恢复正常速度 |
| `PageUp` / `PageDown` | 下/上一章节 |
| `<` / `>` | 上/下一个文件 |

### 音量
| 按键 | 功能 |
|---|---|
| `↑` / `↓` | 音量 +5 / -5 |
| `m` | 静音切换 |

### 画面 / 窗口
| 按键 | 功能 |
|---|---|
| `Ctrl+=` / `Ctrl+-` | 放大 / 缩小 |
| `Ctrl+0` | 重置缩放 |
| `Ctrl+r` | 旋转画面（0/90/180/270） |
| `a` | 切换纵横比 |
| `f` / `Enter` / 双击左键 | 全屏切换 |
| `Esc` | 退出全屏 |
| `Ctrl+t` | 窗口置顶 |
| `Alt+z` | 切换 OSD 详细程度 |

### 字幕 / 音轨
| 按键 | 功能 |
|---|---|
| `v` | 显示 / 隐藏字幕 |
| `j` / `J` | 下/上一字幕轨 |
| `z` / `Z` | 字幕提前 / 延后 0.1s |
| `Ctrl+←` / `Ctrl+→` | 音频提前 / 延后 0.1s |
| `Alt+a` | 切换音轨 |
| `Alt+f` | 在线搜索字幕 |

### 弹幕
| 按键 | 功能 |
|---|---|
| `Ctrl+d` | 搜索弹幕 |
| `d` | 显示 / 隐藏弹幕 |
| `Alt+d` | 弹幕总开关菜单 |

### 截图 / 信息 / 菜单
| 按键 | 功能 |
|---|---|
| `s` | 截图（含字幕） |
| `S` | 截图（不含字幕/OSD） |
| `i` | 切换统计信息浮层 |
| 鼠标右键 | 上下文菜单 |

### Anime4K 超分 / 插帧
| 按键 | 功能 |
|---|---|
| `Alt+F1`~`Alt+F6` | 高画质模式 A/B/C/A+A/B+B/C+A |
| `Alt+F7`~`Alt+F12` | 低开销模式 A/B/C/A+A/B+B/C+A |
| `Alt+Del` | 清除全部着色器 |
| `n` | 循环插帧：关闭 → 电影 → 动漫 → 极致丝滑 |

### 书签、缓存与工具

| 按键 | 功能 |
|---|---|
| `h` / `g` / `Ctrl+g` | 书签网格 / 保存当前进度 / 仅收藏文件 |
| 进度条右键 | 在鼠标位置添加或删除书签；画面右键仍开菜单 |
| `Ctrl+Shift+s` / `Ctrl+Shift+t` | 共享缓存统计 / 切换仅缓存和按需补拉 |
| `H` / `r` / `c` | 历史 / 最近播放 / 剪贴板菜单 |
| `Cmd+o` / `Cmd+Shift+o` | macOS 文件 / 文件夹选择 |
| `F9` / `N` / `p` | 切换 mpv 内置和 uosc 右键菜单 / 测速详情 / 悬浮小窗 |
| `Ctrl+Shift+m` | 字幕对轴：`alass-cli` 或 `ffsubsync` |
| `Cmd+s` / `Cmd+Shift+s` | 含字幕 / 不含字幕的截图复制到剪贴板 |

播放器内存缓存仍是前向 256 MiB、后向 96 MiB，网络目标 45 秒；本地文件只预读 3 秒。代理临时磁盘上限为 1 GiB，下一集预取 16 MiB，再按需扩展至 192 MiB。`cache_only` 的普通未命中不回源，但 [v0.2.0 允许首尾索引块补拉](https://github.com/PiliPili-Squad/mpv-stream-cache/blob/v0.2.0/src/session.rs#L855-L878)；下一集预缓存也会请求上游。可用 `prefetch_deny_hosts` 禁止指定域名预缓存。HLS/DASH 和未经过代理的网络流不显示缩略图。

### 依赖与浏览器

- macOS：`brew install mpv ffmpeg yt-dlp alass`；另一对轴引擎用 `uv tool install --python 3.12 ffsubsync`。伪射手自有 API token 可写入不进 Git 的 `script-opts/sub_assrt.conf`（`api_token=…`）。
- 新机器运行 `sh mpv/bootstrap-stream-cache.sh` 安装匹配的缓存代理。脚本校验固定发行包的 SHA-256，不覆盖 Lua 脚本或配置。
- 如需覆盖本机偏好，创建 `mpv_user.conf` 并取消主配置末尾的两行注释。要覆盖自动硬解设置，在本机配置中使用 `[macos]` 节。
- Chrome 接管网页链接需安装 [ff2mpv 浏览器扩展](https://chromewebstore.google.com/detail/ff2mpv/ephjcajbkgplkjmelpglennepbpmdpjg)；本机宿主已注册。`mpv-handler://` 需网页使用相应 scheme 或安装 [Play with mpv](https://greasyfork.org/scripts/416271) 用户脚本。本配置不修改系统默认播放器。
- `mpv --no-config <文件>` 启动纯净模式；`mpv --profile=benchmark <文件>` 测试渲染；`mpv --profile=debug-log <文件>` 生成 `log/mpv.log`。着色器和 ICC 缓存走系统缓存目录，现有本机状态不搬迁。

### 上游组件更新

需要 Python 3、Git；安装 `luac` 时重建会额外检查 Lua 语法。在仓库根目录执行：

```sh
python3 mpv/update-upstream.py check
python3 mpv/update-upstream.py outdated uosc uosc_danmaku
python3 mpv/update-upstream.py sync --dry-run
python3 mpv/update-upstream.py sync
python3 mpv/update-upstream.py update uosc --ref 5.13.0 --dry-run
python3 mpv/update-upstream.py update uosc --ref 5.13.0
```

- `check` 离线检测源码、补丁的本地漂移；`outdated` 只查询，不改版本。`sync` 从固定来源重建当前锁定版本；`update` 必须明确组件和上游 tag/commit，不会静默追踪最新版。示例使用当前版本，升级时替换 `--ref`。
- 下载包和补丁均校验 SHA-256。先在临时目录准备全部组件、应用补丁和检查语法，再安装并更新锁文件；补丁冲突、校验失败或本地源码被修改时不覆盖现有安装。安装失败回滚；进程中断后，下次 `sync` 恢复。
- 不执行工作区 `git reset`，不覆盖 `script-opts/`、`mpv.conf`、`input.conf`、凭据、历史、观看进度及缓存。运行中的 mpv 不热重载；更新完成后重启播放器。
- uosc 的动态菜单、只检查更新入口已拆到伴随脚本，通过消息接口集成。控件布局、书签章节、鼠标隔离、弹幕内部逻辑、缩略图及持久化安全修正没有完整公开接口，仍使用 `patches/`，不是完全无补丁。组件自带的覆盖式更新入口不用于安装。
- `upstream.lock.json` 管理 uosc、官方 [Tony15246/uosc_danmaku](https://github.com/Tony15246/uosc_danmaku)、Visual Bookmark、Stream Cache、sub-assrt、autosubsync，以及自动加载、历史/剪贴板、动态菜单等第三方脚本。Stream Cache 二进制仍由独立的 `bootstrap-stream-cache.sh` 固定版本安装，不与 Lua 组件联动升级。
- 已独立重写的本机脚本（如 `inputevent`、`recentmenu`、`persist_properties`、`clipshot`、系统代理、网速、菜单切换及插帧）和混合来源着色器继续由本仓库维护，不交给第三方更新覆盖。
- 修改定制时，优先改配置或伴随脚本；必须修改内部实现时，同步重生成对应补丁、补丁校验值和安装文件清单，再用 `sync --dry-run` 校验。不要直接编辑受管理源码后依赖更新脚本丢弃修改。
- 当前 uosc 为 5.13.0；弹幕和 autosubsync 分别锁定官方最新源码 `74ade6cbed91`、`a6dc1bbf86d8`。已有较新源码的组件不回退到陈旧稳定标签，其余组件保持已核对的最新发行版或 HEAD。版本与下载校验值以锁文件为准。查询和显式更新使用 Git ref 与发行包地址，不依赖 GitHub REST API 的匿名配额。

针对性检查：`python3 -m unittest discover -s mpv/tests -p 'test_*.py'`；Lua 兼容检查位于 `mpv/tests/*.lua`，逐个用 `lua` 运行。

---

## 🔤 字体依赖

| 字体 | 用途 | 安装 |
|---|---|---|
| 霞鹜文楷等宽 (LXGW WenKai Mono) | 字幕 / OSD / 弹幕 / 统计信息 | [LXGW/LxgwWenKai](https://github.com/lxgw/LxgwWenKai) |
| 思源黑体 SC Medium (Source Han Sans SC) | uosc 界面 / 菜单（`osd-font`） | `brew install --cask font-source-han-sans-vf`（再实例化出 Medium，见下） |

> 思源黑体官方仅提供可变字体（VF），libass 无法直接选中 Medium 字重，因此从 VF 实例化出静态 `Source Han Sans SC Medium` 安装到 `~/Library/Fonts`。若需重建：
> ```bash
> python3 -c "from fontTools.ttLib import TTCollection; from fontTools.varLib.instancer import instantiateVariableFont as I; \
> c=TTCollection('~/Library/Fonts/SourceHanSans-VF.otf.ttc'); f=c.fonts[2]; I(f,{'wght':500},inplace=True); f.save('out.otf')"
> ```

---

## 🐧 Linux（实验性）

基础配置已通过 `auto` 检测做到跨平台。在 Linux 上额外应用：

```bash
mpv --profile=linux <file>
```

如需指定硬解：NVIDIA 可用 `--hwdec=nvdec-copy`，Intel/AMD 可用 `--hwdec=vaapi`。`[linux]` 预设位于 `profiles.conf`。

---

## 🙏 致谢

[mpv](https://mpv.io) · [uosc](https://github.com/tomasklaen/uosc) · [uosc_danmaku](https://github.com/Tony15246/uosc_danmaku) · [thumbfast](https://github.com/po5/thumbfast) · [Anime4K](https://github.com/bloc97/Anime4K) · [mpv-sub-assrt](https://github.com/Sorrow446/mpv-sub-assrt)
