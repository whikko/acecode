# 在 macOS 12 上从源码运行 ACECode 桌面端

## 一键脚本（推荐）

日常只用这一条命令：拉取指定版本 → 打适配补丁 → 编译 → 安装到 `~/Applications`。

```bash
./scripts/macos12_release.sh             # 上游 master 最新
./scripts/macos12_release.sh 1.0.55      # 指定版本（v 前缀可省）
./scripts/macos12_release.sh v1.0.55 --smoke   # 装完顺带启动一次确认到 ui_ready
```

常用开关：

| 开关 | 作用 |
| --- | --- |
| `--no-install` | 只编译，不安装 |
| `--no-build` | 只切换源码版本、打补丁，不编译 |
| `--smoke` | 安装后启动一次，等 `ui_ready` 再关掉；若装好的 app 已在运行（例如它正是当前会话所在的 ACECode Desktop）则安全跳过，不会打断会话 |
| `--install-to <dir>` | 换安装目录（默认 `~/Applications`） |
| `--build-dir <dir>` | 换构建目录（默认 `build/macos-x64-legacy`） |
| `--upstream <url>` | 换上游仓库（默认 `tmoonlight/acecode`） |

它会自动做的事（踩过的坑都已内置）：

- 从**真正的上游** `tmoonlight/acecode` 取代码（本仓 `origin` 是落后的 fork）。
- 拉取前先 `--reverse` 还原适配补丁、拉完再重打，所以不会被本地改动挡住 `git` 操作。
- 安全护栏：工作区若有本工具不认识的改动就**中止**，不会 `checkout` 覆盖你的工作。
- tag 是注解 tag，内部 peel 到 commit；`latest` 在当前分支上快进，指定旧版本则 detached 检出。
- 依赖已装时自动跳 vcpkg manifest 重装；前端锁文件没变就跳过 `pnpm install`；同一 commit 已构建过就跳过 vite 构建（`WEB_BUILD_FORCE=1` 强制重编前端）。
- 安装用 `ditto`，并校验三个 Mach-O 的 `minos` 与 `daemon --version`，不符则报错。

脚本本身幂等，可反复运行。只想编译当前源码树（不切版本）时用下一节的 `build_macos12_local.sh`。

## 为什么官方包不能用

官方 Release 的 `ACECode-*-macos-x64.dmg` / `update.zip` 在 `macos-15` runner 上构建，CMake  configure **没有设置 `CMAKE_OSX_DEPLOYMENT_TARGET`**，因此所有 Mach-O 的 `LC_BUILD_VERSION minos = 15.0`，尽管 `Info.plist` 的 `LSMinimumSystemVersion` 写的是 11.0。

本机实测（macOS 12.7.6 / x86_64）：

```
$ otool -l ACECode.app/Contents/MacOS/ACECode | grep minos
    minos 15.0
$ ./ACECode.app/Contents/MacOS/acecode-daemon --version
dyld: Symbol not found: (__ZNSt13exception_ptr31__from_native_exception_pointerEPv)
  Expected in: '/usr/lib/libc++.1.dylib'
$ open ACECode.app
_LSOpenURLsWithCompletionHandler() failed with error -10825   # = 系统版本不兼容
```

两个独立的失败原因：
1. `minos 15.0` 高于本机 12.7.6，LaunchServices 直接拒绝启动（-10825）。
2. daemon 引用了 SDK 15 libc++ 才有的 `__from_native_exception_pointer`，低版本系统 dyld 找不到。

仅改 `Info.plist` 或二进制 patch **无效**：符号缺失是真实链接进来的。唯一可靠做法是用低部署目标 + 本机 SDK **重新编译**。

## 方案概览

```
官方源码 (git pull 保持干净)
   │
   ├─ scripts/macos12_compat_patch.py   ← 幂等文本补丁，可 --reverse
   │      · CMakeLists.txt: 加 ACECODE_MACOS12_COMPAT 选项 + 跳过两个 macOS 14 helper
   │      · cmake/acecode_desktop.cmake: 打包时不再复制被跳过的 helper
   │      · agent_browser_host_mac.mm: 3 处 macOS 14 数据store API 加编译宏保护
   │
   └─ scripts/build_macos12_local.sh    ← 一键：打补丁 → 前端 → 配置 → 构建
          CMake 参数：
            -DACECODE_MACOS12_COMPAT=ON
            -DCMAKE_OSX_DEPLOYMENT_TARGET=12.0
            -DACECODE_BUILD_DESKTOP=ON
            -DVCPKG_TARGET_TRIPLET=x64-osx
```

核心取舍（用户已确认可接受功能缺失）：

| 能力 | 本机行为 | 原因 |
|---|---|---|
| 主对话 / 会话 / 工具 / 多 workspace | 正常 | 纯 C++ + WKWebView，无 macOS 14 API |
| Agent Browser | 禁用（feature 报 unsupported） | `WKWebsiteDataStore dataStoreForIdentifier:` 是 macOS 14 API |
| Computer Use 电脑操控 | 禁用 | 依赖 ScreenCaptureKit 的 `SCScreenshotManager`（macOS 14） |
| iOS Simulator 预览 | 禁用 | helper 需 macOS 14 SDK + CoreSimulator |

运行期这几个功能本来就有 `@available(macOS 14)` 守卫，`supported()` 返回 false，前端会显示不支持，不会崩溃。

## 一次性环境准备

本机原本缺少 cmake / ninja / vcpkg，且 HTTP 代理会截断 GitHub 大文件下载，需按下述方式准备：

```bash
# 1. cmake + ninja（pip 预编译 wheel，避开 Homebrew 在 macOS 12 的 Tier 3 源码编译）
python3 -m pip install cmake ninja
export PATH="/Users/felix/.workbuddy/binaries/python/versions/3.13.12/bin:$PATH"

# 2. vcpkg：用 codeload tarball + 本地 git 仓库固定 baseline
#    （本机 git clone github 会 HTTP2 失败；走 HTTP 代理会拿到损坏的工具二进制）
unset HTTP_PROXY HTTPS_PROXY http_proxy https_proxy
curl -sL -o /tmp/vcpkg.tar.gz \
  https://codeload.github.com/microsoft/vcpkg/tar.gz/afeb285c9e2e015292985856b9382ea1d82a4492
mkdir -p ~/work/tools/vcpkg-base && tar xzf /tmp/vcpkg.tar.gz -C ~/work/tools/vcpkg-base --strip-components=1
cd ~/work/tools/vcpkg-base && git init -q && git add -A
git -c user.email=local@local -c user.name=local commit -qm "vcpkg baseline snapshot"
git tag afeb285c9e2e015292985856b9382ea1d82a4492
curl -sL -o ./vcpkg \
  https://github.com/microsoft/vcpkg-tool/releases/download/2026-04-08/vcpkg-macos
chmod +x ./vcpkg
shasum -a 512 ./vcpkg   # 应为 10ab6d2b...（官方 metadata 值）

# 3. 子模块（git submodule 走代理 502，用 codeload tarball 补齐）
curl -sL -o /tmp/ftxui.tar.gz \
  https://codeload.github.com/shaohaozhi286/FTXUI/tar.gz/62e7471b1e4155a33ee9e3caa0921afc8f7326e6
mkdir -p external/ftxui && tar xzf /tmp/ftxui.tar.gz -C external/ftxui --strip-components=1
```

前端 Node/pnpm 用本机已有的即可（`pnpm build` 生成 `web/dist`，CMake 会嵌入）。注意本机 node bin 目录默认不带 `pnpm`，用 corepack 生成 shim 即可：

```bash
corepack enable pnpm     # 在 node 的 bin 目录生成 pnpm/pnpx shim（一次即可）
```

vcpkg 装依赖时若某个源码包下载超时（如 openssl 的 GitHub tarball），可手动下载后放进 `$VCPKG_ROOT/downloads/` 再重跑 cmake，vcpkg 会命中缓存：

```bash
# 例：openssl（文件名需与 vcpkg 日志里的 "Using cached <name>" 一致）
curl -sL -o ~/work/tools/vcpkg-base/downloads/openssl-openssl-openssl-3.6.1.tar.gz \
  https://github.com/openssl/openssl/archive/openssl-3.6.1.tar.gz
rm -f ~/work/tools/vcpkg-base/downloads/*.part
```

注意：本机 HTTP 代理会截断 GitHub 大文件，所有 GitHub 下载都要 `unset HTTP_PROXY HTTPS_PROXY http_proxy https_proxy` 走直连。

`sqlite.org` 在本机无论直连还是代理都不可达。已验证可用的国内镜像（文件与 vcpkg 要求的 SHA512 完全一致）：

```bash
curl -fsSL -o ~/work/tools/vcpkg-base/downloads/sqlite-autoconf-3530000.tar.gz \
  https://ftp.kaist.ac.kr/macports/distfiles/sqlite3/sqlite-autoconf-3530000.tar.gz
shasum -a 512 ~/work/tools/vcpkg-base/downloads/sqlite-autoconf-3530000.tar.gz
# 75a10065048df3f273f5deffaa6ee9c146bffc8cf7d10867649264e711abff91b7e9fcd0b95e5d8ca42b03e772dcc0d184a30a49d6ed42b932d9ea0092fc1c0c
```

另外 vcpkg 编译 openssl 会要求 `pkg-config`，而本机 Homebrew 是 Tier 3、装不了。openssl 构建并不真的查询它，给一个 stub 即可：

```bash
mkdir -p /tmp/tools
cat > /tmp/tools/pkg-config <<'SH'
#!/usr/bin/env bash
arg="${1:-}"
case "$arg" in
  --version) echo "0.29.2"; exit 0 ;;
  --modversion) echo "3.6.1"; exit 0 ;;
  *) exit 0 ;;
esac
SH
chmod +x /tmp/tools/pkg-config
export PATH="/tmp/tools:$PATH"
```

## 日常构建与上游更新

日常直接用顶部的 `macos12_release.sh`。下面是不切版本、只编当前源码树的 `build_macos12_local.sh` 用法（`macos12_release.sh` 内部也会调用它）：

```bash
cd /Users/felix/work/poj/acecode
python3 scripts/macos12_compat_patch.py --reverse   # 先还原本地改动
git pull --ff-only
./scripts/build_macos12_local.sh                    # 只编译
ACECODE_INSTALL_TO="$HOME/Applications" ./scripts/build_macos12_local.sh   # 编译并安装
```

脚本行为：
1. `python3 scripts/macos12_compat_patch.py` —— 幂等打补丁，重复运行无副作用。
2. 锁文件变了才 `pnpm install --frozen-lockfile`；`web/dist` 与当前 commit 一致则跳过 `pnpm build`。
3. `cmake -S . -B build/macos-x64-legacy ... -DCMAKE_OSX_DEPLOYMENT_TARGET=12.0`。
4. `cmake --build ... --target acecode acecode-desktop`。
5. 若设了 `ACECODE_INSTALL_TO`：`ditto` 安装并校验 `minos` 与 `daemon --version`；`ACECODE_SMOKE=1` 再启动一次等 `ui_ready`。

依赖树已存在时脚本自动传 `-DVCPKG_MANIFEST_INSTALL=OFF`（本机 vcpkg 从 codeload tarball 建成，重复安装会因抢锁报 EPERM）；改过 `vcpkg.json` 要重新解析时用 `VCPKG_MANIFEST_INSTALL=ON` 强制。前端想强制重建用 `WEB_BUILD_FORCE=1`。

### 远端说明（重要）

`git remote -v` 里的 `origin` 是 `whikko/acecode`（fork），**不是**项目的真正上游。要拿最新版本必须显式从 `tmoonlight/acecode` 取：

```bash
unset HTTP_PROXY HTTPS_PROXY http_proxy https_proxy
git -c http.version=HTTP/1.1 fetch https://github.com/tmoonlight/acecode master
git merge --ff-only FETCH_HEAD
```

本机直连 GitHub 会间歇性出现 `HTTP2 framing layer` / `Recv failure: Operation timed out`；`-c http.version=HTTP/1.1` 通常能绕过（`git ls-remote` 也可能失败，可改用 `curl --http1.1 https://api.github.com/...` 核对）。

### 安装到用户目录

```bash
ditto build/macos-x64-legacy/ACECode.app ~/Applications/ACECode.app
```

用 `ditto` 而不是 `cp -R`：它保留 bundle 结构、资源分叉与符号链接。装好后 `open -a ~/Applications/ACECode.app` 可直接运行，安装版走**内嵌**前端（daemon 命令行不带 `--static-dir`），不依赖仓库里的 `web/dist`；构建目录里直接 open 则会带 `--static-dir` 走文件系统（`dev mode` 日志行）。

## 上游更新为何不会冲突

- 补丁是**文本锚点 + 幂等标记**，不是 `git apply` 的整块 diff；上游改了无关代码时锚点仍在，`git pull` 前工作区是干净的（`--reverse` 或直接 pull，因为改动可被脚本重放）。
- 若上游恰好修改了被锚定的那几行（例如 macos-15 CI 调整了 helper 定义），脚本会**明确报错**指出哪个锚点找不到，而不是静默错补丁。届时只需更新对应锚点字符串。
- 每次 `git pull` 后重新运行脚本即可，无需手工合并本地改动。
- 实测：从 `3bea3cb0`（v1.0.52）一次性更新到 `5fe11b82`（v1.0.54，12 个提交、183 个文件）时，只有 `CMakeLists.txt` 的版本号被上游改动，五个锚点全部仍然有效，脚本一次通过。
- 实测：v1.0.54 -> v1.0.55（`8e0fa990`，12 个提交）同样只有版本号被改动，锚点全部有效。**上游的正式 Release tag 与 master 同步**（`v1.0.55` = `master` = `8e0fa990`），所以拉 tag 即得发布版源码。

## 已验证

已在本机实测通过（macOS 12.7.6 / x86_64 / SDK 13.1 / AppleClang 14）：

- 官方包确实因 minos=15 + libc++ 符号在 macOS 12 无法启动（根因确认）。
- 最小实验：`-mmacosx-version-min=11.0` + 条件宏能产出 minos=11 的二进制。
- 补丁脚本幂等、可还原、`--check` 正确；`--reverse` 后再 apply 能逐字节重建同一棵树。
- **完整构建成功**：`acecode` 与 `acecode-desktop` 两个目标都链接通过，产物 `ACECode.app` 内三个 Mach-O（`ACECode` / `acecode-cli` / `acecode-daemon`）全部 `minos=12.0`，且只依赖系统框架（无自带 dylib）。
- **v1.0.54 / v1.0.55 同样通过**：两个版本都在本机编译链接成功，只有 `NSRoundLineJoinStyle` 与 `SecKeychain*`（v1.0.55 新增桌面账号代码）这类无害的弃用警告。
- **GUI 真实启动成功**：`open ACECode.app` 后桌面壳与 daemon 子进程正常运行，启动打点一路到 `ui_ready`（`first_contentful_paint` → `daemon_connected` → `ui_ready`，约 2.7 秒），`desktop_*.log` 零 error/warn。
- daemon HTTP API 正常：`/api/health` 返回 `version 1.0.55`，`/` 返回完整 Web UI（200），`/api/skills`、`/api/loops` 正常。
- **已安装并实跑**：`~/Applications/ACECode.app`（v1.0.55）用内嵌前端启动成功（daemon 命令行无 `--static-dir`，说明走内嵌资源而非仓库 `web/dist`）。
- **一键脚本实测**：`./scripts/macos12_release.sh 1.0.55` 一次完成「切版本→打补丁→编译→安装→校验」，`INSTALL_OK`（三个 Mach-O 全 `minos=12.0`，`daemon --version` 1.0.55）；`--smoke` 跑到 `SMOKE_OK`（`ui_ready`）。同版本重跑因跳过 web 构建与补丁循环约 40 秒；无关改动会被安全护栏拦下。
- **v1.0.56（`b029cd62`，134 个文件 / 11728 行）也通过**：`./scripts/macos12_release.sh 1.0.56 --smoke` 冷构建约 22 分钟完成，`master` 从 `8e0fa990`（v1.0.55）快进合并到 `b029cd62`；六个补丁锚点全部有效，仅出现 `SecKeychain*` 弃用警告；`INSTALL_OK`（三 Mach-O 全 `minos=12.0`，`daemon --version` 1.0.56），安装到 `~/Applications/ACECode.app`。启动该版本后 `desktop_*.log` 打点至 `ui_ready`（约 1.4 秒），`/api/health` 返回 `version 1.0.56`，零 error。
- **v1.0.58（`9c16b092`，34 个提交 / 542 个文件）已合并并实装**：本地 master 有自有提交（`cf5ede12` 工作流、`b209cd3a` 合并 v1.0.57），这次用 `git merge --no-ff v1.0.58` 得到合并提交 `982e3ce7`。`git diff v1.0.58 HEAD` 只剩 5 个工作流文件（全在 `OWN_UNTRACKED`），所以 `macos12_release.sh 1.0.58` 的「target 是祖先 + 额外文件都是自己的」判定成立、会原地构建，不会 detach。补丁六个锚点全部有效：v1.0.58 只改 `CMakeLists.txt` 的版本号，`vcpkg.json` 只改版本号，`web/package.json` 只改 test script。构建前把 `web/node_modules/.acecode-deps-stamp` 更新到新哈希（lockfile 未变，避免不必要的 `pnpm install`）。`ACECODE_INSTALL_TO=$HOME/Applications ACECODE_SMOKE=1 ./scripts/build_macos12_local.sh` → `INSTALL_OK`，三 Mach-O `minos=12.0`，`daemon --version` 1.0.58，`/api/health` 1.0.58。
- **首启慢的一次观察（v1.0.58）**：装完第一次 `--smoke` 45 秒内没看到 `ui_ready`；日志里 `daemon_connected` 之后立刻触发 `home-intent` 模型调用（`model_ms` 29454），40 秒时前端 WS 心跳超时强制重连，随后冒烟脚本把 app 杀了。之后两次手动 `open -a` 都在 3 秒内到 `ui_ready`（`dom_ready`/`ui_ready` 都有），`/api/health` 正常 → app 本身没问题，是首启的 home-intent 生成占了时间。重跑 smoke 前不要再依赖 45 秒窗口能兜住首启。
- **v1.0.61（`268660dc`，128 个文件）已合并并实装**：`git merge --no-ff v1.0.61` 得到合并提交 `b4b7b259`；六个补丁锚点全部有效（v1.0.61 未改被锚定的 CMake 片段），`./scripts/macos12_release.sh 1.0.61` 一次通过，`INSTALL_OK`：三 Mach-O 全 `minos=12.0`，`daemon --version` / `acecode-cli --version` 均为 1.0.61，安装到 `~/Applications/ACECode.app`。
- **v1.0.60（`710d0d94`，88 个文件）已合并并实装**：本地 master 经 `git merge --no-ff v1.0.60` 得到合并提交 `164a0c74`。上游 v1.0.59 引入 Linux Computer Use，把 `CMakeLists.txt` 的电脑操控依赖守卫从 `if(WIN32 OR APPLE)` 改成了 `if(TARGET acecode-computer-use)`；补丁脚本已兼容新旧两种锚点（`if(TARGET acecode-computer-use AND NOT ACECODE_MACOS12_COMPAT)`），其余五个锚点不变。`./scripts/macos12_release.sh 1.0.60` 通过，`INSTALL_OK`：三个 Mach-O 全 `minos=12.0`，`daemon --version` 与 `acecode-cli --version` 均为 1.0.60，安装到 `~/Applications/ACECode.app`（`Info.plist` 版本 1.0.60）。
- **`--smoke` 的单实例行为**：桌面壳强制单实例。若装好的 app 已在运行（包括当前 AGENT 会话就运行在该 app 里），旧脚本会 `pkill` 后重开，既可能杀到当前会话又拿不到新的 `ui_ready`。现已改为：检测到已在运行就输出 `SMOKE_SKIPPED_ALREADY_RUNNING` 并跳过重开；只有无实例在跑时才启动、等 `ui_ready` 后再关掉自己启动的进程。检测用 `ps -axo pid=,command=` 而非 `pgrep -f`（本机 BSD `pgrep -f` 对长 argv 不可靠）。


### 构建过程中修掉的代码问题

补丁最初只处理 CMake 的 helper 目标，实际构建暴露了两类**上游在更新 clang 上能编、AppleClang 14 编不过**的问题，现已并入补丁脚本：

1. **C++17 禁止 lambda 捕获结构化绑定**（C++20 才放开）：
   - `src/adapters/plugin_install/plugin_install.cpp`
   - `src/host/channels/core/host.cpp`（3 处）
2. **`acecode-desktop` 仍引用被跳过的 helper**：
   - 源清单里 `ios_simulator_view_mac.mm` 会 `#import` CoreSimulator helper 头（`sim_core.h` / `sim_framebuffer.h`），而该 helper 目标已被跳过 → 改用平台中立的 `ios_simulator_view.cpp`，iOS 预览面板照常报不支持、Web 侧继续走 JPEG 流。
   - `target_link_libraries(... acecode_ios_sim_native ...)` 同一原因加了守卫。

## 网络问题备忘

vcpkg 依赖已全部装好（openssl、curl、cpr、crow、libzip、zlib、nlohmann-json、ftxui、sqlite3 等）。`sqlite.org` 在本机不可达时，按上文用镜像手动放入 `$VCPKG_ROOT/downloads/` 即可命中缓存。

后续增量构建建议加 `-DVCPKG_MANIFEST_INSTALL=OFF`：依赖已在 `build/<dir>/vcpkg_installed`，跳过重复安装可避免 vcpkg manifest 抢锁失败（`take_exclusive_file_lock(...): Operation not permitted`）。

## 只做临时还原

```bash
python3 scripts/macos12_compat_patch.py --reverse
git status --short   # 应只剩未跟踪的脚本/文档
```

> [!NOTE]
> `--reverse` 只在设置了 `VCPKG_LOCAL_BASELINE` 时才会还原 `vcpkg-configuration.json`，与 apply 的条件对称，不会误丢本地手改。

## 关键文件

- `.acecode/skills/macos12-desktop-build/SKILL.md` —— 把这套流程固化成可复用 skill（触发即可照做）
- `scripts/macos12_release.sh` —— 一键：拉取指定版本 → 打补丁 → 编译 → 安装（推荐入口）
- `scripts/build_macos12_local.sh` —— 只编当前源码树（可选安装）
- `scripts/macos12_compat_patch.py` —— 本地适配补丁（幂等 / 可逆 / 可校验）
- `CMakeLists.txt` / `cmake/acecode_desktop.cmake` / `src/apps/desktop/agent_browser_host_mac.mm` / `src/adapters/plugin_install/plugin_install.cpp` / `src/host/channels/core/host.cpp` / `vcpkg-configuration.json` —— 被补丁修改的上游文件
