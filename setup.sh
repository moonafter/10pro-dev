#!/usr/bin/env bash
#
# setup.sh — 一加10Pro / DroidSpace Debian(aarch64) 固件开发环境一键配置
#
# 目标：在一部手机上同时搭建 ESP32(ESP-IDF)、BK7258(Armino)、STM32 三套交叉编译环境，
#       并且做到完全隔离、可重复执行（幂等）、可迁移复用。
#
# 隔离手段：
#   - 目录隔离：ESP 与 BK 的工具链、Python 环境、SDK 分别放在独立目录
#   - 环境变量隔离：不写入 .bashrc，只通过 source esp-env.sh / bk-env.sh 按需激活
#   - 工具链隔离：ESP 用 xtensa/riscv 工具链，BK 用 arm-none-eabi，互不混入全局 PATH
#
# 用法：
#   bash setup.sh                       # 默认安装到 $HOME/sdk
#   SDK_ROOT=/data/xxx bash setup.sh    # 自定义根目录
#   USE_CN_MIRROR=0 bash setup.sh       # 关闭国内镜像（海外网络）
#
set -euo pipefail

# ============================ 配置区（按需修改） ============================
SDK_ROOT="${SDK_ROOT:-$HOME/sdk}"                         # 所有环境的总根目录
USE_CN_MIRROR="${USE_CN_MIRROR:-1}"                       # 1=启用国内镜像加速
ESP_IDF_GIT_URL="${ESP_IDF_GIT_URL:-https://github.com/espressif/esp-idf.git}"
ESP_IDF_VERSION="${ESP_IDF_VERSION:-v5.5.1}"              # ESP-IDF 版本
ESP_TARGETS="${ESP_TARGETS:-esp32}"                       # 芯片目标，空格分隔，如 "esp32 esp32s3"
BK_AVDK_GIT_URL="${BK_AVDK_GIT_URL:-https://github.com/bekencorp/bk_avdk.git}"
BK_AVDK_BRANCH="${BK_AVDK_BRANCH:-release/v2.0.2}"        # Armino SDK 分支
ARM_TC_BASE="https://developer.arm.com/-/media/Files/downloads/gnu-rm/10.3-2021.10"
ARM_TC_FILE="gcc-arm-none-eabi-10.3-2021.10-aarch64-linux.tar.bz2"
ARM_TC_REV="rev=b748c39178c043b4915b04645d7774d8&hash=572217C8AFE83F1010753EA3E3A7EC2307DADD58"
STM32_INSTALL_PIO="${STM32_INSTALL_PIO:-1}"               # 1=安装 PlatformIO Core(pio run 一键编译)
# ============================================================================

ESP_ROOT="$SDK_ROOT/esp"
BK_ROOT="$SDK_ROOT/bk"
ESP_IDF="$ESP_ROOT/esp-idf"
ESP_TOOLS="$ESP_ROOT/tools"          # IDF_TOOLS_PATH
ESP_PYENV="$ESP_ROOT/python_env"     # IDF_PYTHON_ENV_PATH
BK_SDK="$BK_ROOT/bk_avdk"
BK_TOOLCHAIN="$BK_ROOT/toolchain"    # arm-none-eabi 工具链
BK_PYENV="$BK_ROOT/python_env"       # BK 专用 Python venv
STM32_ROOT="$SDK_ROOT/stm32"
STM32_TOOLCHAIN="$STM32_ROOT/toolchain"   # 软链复用 BK 的 arm-none-eabi
STM32_PYENV="$STM32_ROOT/python_env"      # STM32 专用 Python venv

log()  { printf '\033[1;32m[setup]\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m[warn]\033[0m %s\n' "$*"; }
die()  { printf '\033[1;31m[error]\033[0m %s\n' "$*" >&2; exit 1; }

# ---------- 0. 架构与前置校验 ----------
check_arch() {
  log "检查系统架构..."
  [ "$(uname -m)" = "aarch64" ] || die "本脚本针对 aarch64(一加10Pro) 设计，当前架构: $(uname -m)"
}

# ---------- 1. 系统基础依赖 ----------
install_deps() {
  log "==> 安装系统基础依赖"
  export DEBIAN_FRONTEND=noninteractive
  apt update
  apt install -y \
    build-essential git curl wget ca-certificates file \
    bzip2 unzip tar xz-utils \
    cmake ninja-build \
    python3 python3-pip python3-venv python-is-python3 \
    flex bison gperf ccache \
    libncurses-dev libffi-dev libssl-dev \
    libusb-1.0-0 pkg-config
  
  # Armino 的打包器 beken_packager 是 x86-64 ELF；aarch64 主机必须靠 qemu binfmt + amd64 运行库。
  # 缺了它编译会一路成功到最后一步，才卡在 "Generating binary image" 拿不到 all-app.bin，
  # 现场极难定位，所以这里装完必须自校验。
  if [ "$(uname -m)" != "x86_64" ]; then
    log "==> 安装 amd64 运行库（供 x86-64 打包器 beken_packager）"
    dpkg --add-architecture amd64 || warn "dpkg --add-architecture amd64 失败"
    apt update -o Acquire::Retries=3 || warn "apt update(amd64) 失败，继续尝试安装"
    apt install -y libc6:amd64 libstdc++6:amd64 qemu-user-static binfmt-support \
      || warn "amd64 运行库安装失败，打包步骤会生成不了 all-app.bin"
    [ -f /lib/x86_64-linux-gnu/libc.so.6 ] \
      || warn "缺 /lib/x86_64-linux-gnu/libc.so.6：beken_packager 运行不了"
    [ -e /proc/sys/fs/binfmt_misc/qemu-x86_64 ] \
      || warn "qemu-x86_64 binfmt 未注册：可试 systemctl restart systemd-binfmt（容器内需宿主支持）"
  fi
  
  # BK SDK 要求 python 指向 python3
  if ! command -v python >/dev/null 2>&1; then
    ln -sf /usr/bin/python3 /usr/local/bin/python
  fi
}

# ---------- 2. ESP-IDF ----------
setup_esp() {
  log "==> 配置 ESP-IDF 环境（独立于 BK）"
  mkdir -p "$ESP_ROOT"
  mkdir -p "$ESP_PYENV"
  
  if [ ! -d "$ESP_IDF/.git" ]; then
    log "克隆 ESP-IDF $ESP_IDF_VERSION ..."
    git clone -b "$ESP_IDF_VERSION" "$ESP_IDF_GIT_URL" "$ESP_IDF"
  else
    log "ESP-IDF 已存在，跳过克隆"
  fi

  # 子模块（首次或缺失时补齐）
  if [ ! -d "$ESP_IDF/components/esp_wifi/.git" ] && [ ! -f "$ESP_IDF/components/esp_wifi/.git" ]; then
    log "拉取 ESP-IDF 子模块 ..."
    git -C "$ESP_IDF" submodule update --init --recursive \
      || warn "子模块拉取失败，稍后可进入 $ESP_IDF 重试: git submodule update --init --recursive"
  fi

  # 国内镜像 + 独立工具/Python 路径（实现与 BK 的完全隔离）
  if [ "$USE_CN_MIRROR" = "1" ]; then
    export IDF_GITHUB_ASSETS="dl.espressif.cn/github_assets"
    export PIP_INDEX_URL="https://mirrors.tuna.tsinghua.edu.cn/pypi/web/simple"
  fi
  export IDF_TOOLS_PATH="$ESP_TOOLS"
  export IDF_PYTHON_ENV_PATH="$ESP_PYENV"

  log "安装 ESP-IDF 工具链（目标: $ESP_TARGETS）..."
  ( cd "$ESP_IDF" && ./install.sh $ESP_TARGETS )

  log "ESP-IDF 完成。激活: source $SDK_ROOT/esp-env.sh"
}

# ---------- 3. BK7258 (Armino) ----------
fetch_bk_idk_tarball() {
  local out=/tmp/bk_idk.tgz
  local urls=(
    "https://codeload.github.com/bekencorp/bk_idk/tar.gz/$BK_AVDK_BRANCH"
    "https://ghfast.top/https://github.com/bekencorp/bk_idk/archive/refs/heads/$BK_AVDK_BRANCH.tar.gz"
  )
  local u i
  for u in "${urls[@]}"; do
    for i in 1 2; do
      log "下载 bk_idk（$i/2）: ${u%//*}"
      if curl -fL --connect-timeout 15 --retry 1 -o "$out" "$u" \
         && gzip -t "$out" 2>/dev/null; then
        rm -rf "$BK_SDK/bk_idk"; mkdir -p "$BK_SDK/bk_idk"
        tar -xzf "$out" -C "$BK_SDK/bk_idk" --strip-components=1
        rm -f "$out"
        # tarball 装的 bk_idk 是普通目录（无 .git），git submodule status 会显示前缀 '-'，
        # 属正常；后续脚本以功能文件 bk7258.defconfig 判定，不再依赖 git 状态。
        log "bk_idk 解包完成: $(du -sh "$BK_SDK/bk_idk" | cut -f1)"
        return 0
      fi
      warn "下载失败或包损坏，重试"
      rm -f "$out"
    done
  done
  return 1
}

setup_bk() {
  log "==> 配置 BK7258(Armino) 环境（独立于 ESP）"
  mkdir -p "$BK_ROOT"

  # 3.1 arm-none-eabi 工具链
  if [ ! -x "$BK_TOOLCHAIN/bin/arm-none-eabi-gcc" ]; then
    log "下载 arm-none-eabi 工具链(aarch64)..."
    local tmp="/tmp/$ARM_TC_FILE"
    if curl -fL --retry 3 -o "$tmp" "$ARM_TC_BASE/$ARM_TC_FILE?$ARM_TC_REV"; then
      mkdir -p "$BK_TOOLCHAIN"
      tar -xjf "$tmp" --strip-components=1 -C "$BK_TOOLCHAIN"
      rm -f "$tmp"
    else
      warn "自动下载失败（ARM 官网可能要求登录）。"
      warn "请手动从 https://developer.arm.com/downloads/-/gnu-rm 下载"
      warn "  $ARM_TC_FILE 放到 /tmp/ 后重跑本脚本。"
    fi
  else
    log "arm-none-eabi 工具链已存在，跳过"
  fi

  # 3.2 Armino SDK
  if [ ! -f "$BK_SDK/tools/build_main.mk" ]; then
    log "克隆 Armino SDK ($BK_AVDK_BRANCH) ..."
    git clone --depth 1 -b "$BK_AVDK_BRANCH" "$BK_AVDK_GIT_URL" "$BK_SDK" \
      || die "克隆 bk_avdk 失败，检查网络后重跑（可设 BK_AVDK_GIT_URL 走代理）"
  else
    log "Armino SDK 已存在，跳过克隆"
  fi

  # 3.2.1 子模块：浅拉 + 有失败就重试一次
  if [ ! -f "$BK_SDK/bk_idk/middleware/soc/bk7258/bk7258.defconfig" ]; then
    log "拉取 bk_idk 子模块（浅）..."
    git -C "$BK_SDK" submodule update --init --depth 1 bk_idk \
      || warn "git 子模块失败，转 tarball 兜底"
  fi

  # 3.2.2 兜底：直接下 tarball 解包（绕开 git 传输，可断点重下但代理不支持 Range，故做整体重试）
  if [ ! -f "$BK_SDK/bk_idk/middleware/soc/bk7258/bk7258.defconfig" ]; then
    fetch_bk_idk_tarball || die "bk_idk 仍不可用。请手工把 bk_idk 源码放到 $BK_SDK/bk_idk/ 后重跑"
  fi

  # 3.2.3 最终校验（这一条能挡住所有"看起来成功其实空目录"）
  [ -f "$BK_SDK/bk_idk/middleware/soc/bk7258/bk7258.defconfig" ] \
    || die "bk_idk 不完整（缺 bk7258.defconfig）"
  log "bk_idk 就绪: $(du -sh "$BK_SDK/bk_idk" | cut -f1)"
  
  # 3.3 修正 defconfig 里的工具链路径
  # Armino 的 soc_config.mk 把工具链硬编码为 /opt/gcc-arm-none-eabi-10.3-2021.10/bin，
  # 且用 := 赋值、环境变量无效；建软链是最小侵入方案
  local TC_LINK="/opt/gcc-arm-none-eabi-10.3-2021.10"
  if [ -x "$BK_TOOLCHAIN/bin/arm-none-eabi-gcc" ]; then
    if [ -w /opt ]; then
      ln -sfn "$BK_TOOLCHAIN" "$TC_LINK"
      log "已建工具链软链: $TC_LINK -> $BK_TOOLCHAIN"
    else
      warn "无 /opt 写权限，未建软链。Armino 编译前需手工: sudo ln -sfn $BK_TOOLCHAIN $TC_LINK"
    fi
  fi

  # 3.4 独立 Python venv（与 ESP 完全隔离）
  # 注意 setuptools 必须显式安装：Python 3.12+ 已移除标准库 distutils，
  # 而 Armino 的 tools/build_tools/armino_actions/create_ext.py 首行就 import distutils，
  # 只有 setuptools 提供的兼容层能顶上。缺它时 build 会报 "No module named 'distutils'"。
  if [ ! -x "$BK_PYENV/bin/python" ]; then
    log "创建 BK 专用 Python venv ..."
    python3 -m venv "$BK_PYENV"
  fi

  # 依赖每次校验式补齐（幂等）：venv 已存在也补，避免旧 venv 里缺 setuptools
  local pip="$BK_PYENV/bin/pip"
  local -a pip_opt=(-q)
  if [ "$USE_CN_MIRROR" = "1" ]; then
    pip_opt+=(-i https://mirrors.tuna.tsinghua.edu.cn/pypi/web/simple)
  fi
  "$pip" install "${pip_opt[@]}" -U pip >/dev/null 2>&1 || warn "升级 pip 失败，继续"
  if ! "$pip" install "${pip_opt[@]}" \
        setuptools wheel packaging \
        pyelftools pyserial pexpect \
        pycryptodome click click_option_group future \
        cryptography jinja2 PyYAML cbor2 intelhex; then
    warn "BK venv 依赖安装失败（网络？），编译前请手动补装"
  fi

  # 导入自检：这 4 个是 build 流程真正用到的，缺一个都会在编译中途才炸
  if "$BK_PYENV/bin/python" -c \
       'import setuptools, distutils.dir_util, click, yaml' >/dev/null 2>&1; then
    log "BK venv 依赖自检通过（setuptools/distutils + click + yaml）"
  else
    die "BK venv 依赖不全（缺 setuptools->distutils 或 click/yaml），先修好再继续"
  fi

  log "BK 完成。激活: source $SDK_ROOT/bk-env.sh"
}

# ---------- 3.5 STM32 ----------
setup_stm32() {
  log "==> 配置 STM32 环境（独立于 ESP/BK）"
  mkdir -p "$STM32_ROOT"

  # 1) arm-none-eabi 工具链：STM32 与 BK 是同一套 ARM GCC，
  #    优先软链复用 BK 那份以省约 500MB；BK 缺失时则独立下载。
  if [ ! -x "$STM32_TOOLCHAIN/bin/arm-none-eabi-gcc" ]; then
    if [ -x "$BK_ROOT/toolchain/bin/arm-none-eabi-gcc" ]; then
      log "复用 BK 已装的 arm-none-eabi 工具链（软链）"
      ln -s "$BK_ROOT/toolchain" "$STM32_TOOLCHAIN"
    else
      log "下载 arm-none-eabi 工具链(aarch64)..."
      local tmp="/tmp/$ARM_TC_FILE"
      if curl -fL --retry 3 -o "$tmp" "$ARM_TC_BASE/$ARM_TC_FILE?$ARM_TC_REV"; then
        mkdir -p "$STM32_TOOLCHAIN"
        tar -xjf "$tmp" --strip-components=1 -C "$STM32_TOOLCHAIN"
        rm -f "$tmp"
      else
        warn "arm-none-eabi 下载失败，请手动下载 $ARM_TC_FILE 放到 /tmp/ 后重跑本脚本。"
      fi
    fi
  else
    log "STM32 工具链已就绪，跳过"
  fi

  # 2) 独立 Python venv（与 ESP/BK 隔离）
  if [ ! -x "$STM32_PYENV/bin/python" ]; then
    log "创建 STM32 专用 Python venv ..."
    python3 -m venv "$STM32_PYENV"
  fi

  # 3) 可选：PlatformIO Core（一键编译 STM32，framework/工具链按需自动下载）
  if [ "$STM32_INSTALL_PIO" = "1" ]; then
    if [ ! -x "$STM32_PYENV/bin/pio" ]; then
      log "安装 PlatformIO Core ..."
      local pip="$STM32_PYENV/bin/pip"
      if [ "$USE_CN_MIRROR" = "1" ]; then
        "$pip" install -q -i https://mirrors.tuna.tsinghua.edu.cn/pypi/web/simple -U pip
        "$pip" install -q -i https://mirrors.tuna.tsinghua.edu.cn/pypi/web/simple platformio
      else
        "$pip" install -q platformio
      fi
    else
      log "PlatformIO 已安装，跳过"
    fi
  fi

  log "STM32 完成。激活: source $SDK_ROOT/stm32-env.sh"
}

# ---------- 4. 生成环境激活脚本 ----------
write_env_scripts() {
  log "==> 生成环境激活脚本"

  cat > "$SDK_ROOT/esp-env.sh" <<'EOF'
#!/usr/bin/env bash
# ESP-IDF 环境激活：进入 ESP 项目目录后执行  source $HOME/sdk/esp-env.sh
SDK_ROOT="${SDK_ROOT:-$HOME/sdk}"
export IDF_PATH="$SDK_ROOT/esp/esp-idf"
export IDF_TOOLS_PATH="$SDK_ROOT/esp/tools"
export IDF_PYTHON_ENV_PATH="$SDK_ROOT/esp/python_env"
if [ ! -f "$IDF_PATH/export.sh" ]; then
  echo "[esp-env] 未找到 ESP-IDF，请先运行 setup.sh" >&2
  return 1 2>/dev/null || exit 1
fi
source "$IDF_PATH/export.sh" "$@"
EOF

  cat > "$SDK_ROOT/bk-env.sh" <<'EOF'
#!/usr/bin/env bash
# BK Armino 环境激活（独立模板，可单独 scp 到手机使用）
# 用法：cd $HOME/sdk/bk/bk_avdk 后执行  source $HOME/sdk/bk-env.sh
#       （Armino 只能在 bk_avdk 根目录 make；项目软链在 bk_avdk/projects/<项目名>）
SDK_ROOT="${SDK_ROOT:-$HOME/sdk}"
BK_ROOT="$SDK_ROOT/bk"
AVDK="$BK_ROOT/bk_avdk"

export PATH="$BK_ROOT/toolchain/bin:$PATH"

# Armino 的 bk_idk/middleware/soc/<soc>/soc_config.mk 里是
#   COMPILER_TOOLCHAIN_PATH := /opt/gcc-arm-none-eabi-10.3-2021.10/bin
# := 立即赋值，export CONFIG_TOOLCHAIN_PATH 之类完全无效（旧版本脚本那句是死代码），
# 真正生效的是 setup.sh 建的 /opt 软链，这里只做存在性告警。
if [ ! -e /opt/gcc-arm-none-eabi-10.3-2021.10 ]; then
  echo "[bk-env] 警告: 缺 /opt/gcc-arm-none-eabi-10.3-2021.10 软链，Armino 找不到编译器" >&2
  echo "[bk-env]       修复: ln -sfn $BK_ROOT/toolchain /opt/gcc-arm-none-eabi-10.3-2021.10" >&2
fi
if [ ! -f "$AVDK/bk_idk/middleware/soc/bk7258/bk7258.defconfig" ]; then
  echo "[bk-env] 警告: bk_idk 不完整（缺 bk7258.defconfig），make 会报 No rule to make target" >&2
fi

if [ -f "$BK_ROOT/python_env/bin/activate" ]; then
  source "$BK_ROOT/python_env/bin/activate"
fi

echo "[bk-env] $(arm-none-eabi-gcc --version 2>/dev/null | head -1)"
echo "[bk-env] SDK: $AVDK"
echo "[bk-env] 编译: cd $AVDK && make bk7258 PROJECT=<项目名>"
echo "[bk-env]       或 $SDK_ROOT/build.sh bk <项目目录>"
EOF

  cat > "$SDK_ROOT/stm32-env.sh" <<'EOF'
#!/usr/bin/env bash
# STM32 环境激活：进入 STM32 工程目录后执行  source $HOME/sdk/stm32-env.sh
SDK_ROOT="${SDK_ROOT:-$HOME/sdk}"
STM32_ROOT="$SDK_ROOT/stm32"
export PATH="$STM32_ROOT/toolchain/bin:$PATH"
if [ -f "$STM32_ROOT/python_env/bin/activate" ]; then
  source "$STM32_ROOT/python_env/bin/activate"
fi
echo "[stm32-env] $(arm-none-eabi-gcc --version 2>/dev/null | head -1)"
command -v pio >/dev/null 2>&1 && echo "[stm32-env] PlatformIO: $(pio --version 2>/dev/null)"
echo "[stm32-env] 裸编译: arm-none-eabi-gcc | 一键编译: pio run"
EOF

  cat > "$SDK_ROOT/build.sh" <<'EOF'
#!/usr/bin/env bash
# 统一编译入口（供 WorkBuddy / 人类一键调用）
# 用法: build.sh {esp|bk|stm32} [项目目录] [编译参数...]
# 示例: build.sh bk  /root/projects/bk/bk7258_recorder
#       build.sh bk            # 需已 export PROJECT=<项目名>
#       build.sh bk <SDK根> PROJECT=<项目名>   # 旧写法兼容：此时 $1 当工作目录，不建软链
#       build.sh esp /path/to/proj
#       build.sh stm32 /path/to/proj
set -euo pipefail
SDK_ROOT="${SDK_ROOT:-$HOME/sdk}"
BK_TARGET="${BK_TARGET:-bk7258}"
TARGET="${1:-}"
if [ $# -gt 0 ]; then shift; fi
usage() { echo "用法: $0 {esp|bk|stm32} [项目目录] [编译参数...]" >&2; exit 1; }
[ -n "$TARGET" ] || usage
case "$TARGET" in
  esp)   ENV="$SDK_ROOT/esp-env.sh";;
  bk)    ENV="$SDK_ROOT/bk-env.sh";;
  stm32) ENV="$SDK_ROOT/stm32-env.sh";;
  *)     usage;;
esac
[ -f "$ENV" ] || { echo "未找到 $ENV，请先运行 setup.sh" >&2; exit 1; }
source "$ENV"

case "$TARGET" in
  esp)
    if [ $# -gt 0 ] && [ -d "$1" ]; then cd "$1"; shift; fi
    exec idf.py build "$@"
    ;;
  bk)
    # 关键差异：Armino 的 Makefile 只有一行 -include tools/build_main.mk，
    # 只能在 bk_avdk 根目录跑 make；cd 进项目目录会报
    #   project_main.mk not exist, please check sdk directory
    # 且 tools/build_main.mk 里是 PROJECT_DIR := ../projects/$(PROJECT)，
    # 所以项目要软链到 bk_avdk/projects/<项目名>（不是 bk_idk/projects/）。
    AVDK="$SDK_ROOT/bk/bk_avdk"
    [ -f "$AVDK/tools/build_main.mk" ] \
      || { echo "未找到 Armino SDK: $AVDK（先跑 setup.sh）" >&2; exit 1; }
    # $1 的语义：默认是"工程目录"（自动软链到 bk_avdk/projects/<名>）。
    # 但旧版 build.sh 的 $1 是"工作目录"，历史调用方传过 $AVDK 本身
    #   （build.sh bk $HOME/sdk/bk/bk_avdk PROJECT=xxx），此时 $1 不是工程。
    # 若不拦，basename 会算成 bk_avdk，在 projects/ 留一条自指的垃圾软链。
    # 用物理路径比较（pwd -P），避免 sdk 是软链、/root 与 $HOME 写法不同导致误判。

    # (1) 先把命令行里的 PROJECT=xxx 摘出来，$@ 只留真正的编译参数（-j8、V=1 等）
    CLI_PROJECT=""
    _args=()
    for _a in "$@"; do
      case "$_a" in
        PROJECT=?*) CLI_PROJECT="${_a#PROJECT=}" ;;
        *)          _args+=("$_a") ;;
      esac
    done
    set -- ${_args[@]+"${_args[@]}"}   # 空数组在 set -u 下的安全写法

    # (2) 第一个参数是目录：不等于 $AVDK 的当工程；等于 $AVDK 的是旧语义的工作目录。
    #     两种情况都要 shift 掉，否则它会作为 make 的额外 target 传下去
    #     （报 No rule to make target '/root/sdk/bk/bk_avdk'）。
    PROJ=""
    if [ $# -gt 0 ] && [ -d "$1" ]; then
      if [ "$(cd "$1" && pwd -P)" != "$(cd "$AVDK" && pwd -P)" ]; then
        PROJ="$(cd "$1" && pwd)"
      fi
      shift
    fi

    # (3) PROJECT 优先级：工程目录 > 命令行 PROJECT= > 环境变量
    if [ -n "$PROJ" ]; then
      project="$(basename "$PROJ")"
      if [ -n "$CLI_PROJECT" ]; then
        echo "[build] 警告: 同时给了工程目录与 PROJECT=$CLI_PROJECT，以目录名 $project 为准" >&2
      fi
      mkdir -p "$AVDK/projects"
      ln -sfn "$PROJ" "$AVDK/projects/$project"
      PROJECT="$project"
    else
      PROJECT="${CLI_PROJECT:-${PROJECT:-}}"
      if [ -z "$PROJECT" ]; then
        echo "用法: $0 bk <项目目录> [编译参数...]" >&2
        echo "      或: $0 bk <SDK根|留空> PROJECT=<项目名>（项目须已软链到 $AVDK/projects/）" >&2
        exit 1
      fi
      [ -d "$AVDK/projects/$PROJECT" ] \
        || { echo "项目未软链到 $AVDK/projects/$PROJECT" >&2; exit 1; }
    fi
    cd "$AVDK"
    echo "[build] Armino target=$BK_TARGET PROJECT=$PROJECT cwd=$AVDK"
    exec make "$BK_TARGET" PROJECT="$PROJECT" "$@"
    ;;
  stm32)
    if [ $# -gt 0 ] && [ -d "$1" ]; then cd "$1"; shift; fi
    exec pio run "$@"
    ;;
esac
EOF

  cat > "$SDK_ROOT/check_env.sh" <<'EOF'
#!/usr/bin/env bash
# check_env.sh — 根据目标芯片型号判断编译环境是否就绪
# 用法: check_env.sh esp32 | esp32s3 | esp32c3 | bk7258 | stm32
# 退出码: 0=就绪 1=未就绪 2=未知芯片
set -uo pipefail
SDK_ROOT="${SDK_ROOT:-$HOME/sdk}"
ESP_TOOLS="$SDK_ROOT/esp/tools"
STM32_TC="$SDK_ROOT/stm32/toolchain/bin"
CHIP="${1:-}"
if [ -z "$CHIP" ]; then
  echo "用法: $0 <芯片型号>  例: esp32 / esp32s3 / esp32c3 / bk7258 / stm32" >&2
  exit 2
fi
have() { ls "$1" >/dev/null 2>&1; }
case "${CHIP,,}" in
  esp32|esp32s2|esp32s3)
    if have "$ESP_TOOLS/tools/xtensa-esp-elf/"*/xtensa-esp-elf/bin/xtensa-esp-elf-gcc; then
      echo "[OK] $CHIP 就绪（xtensa-esp-elf 工具链已安装）"
    else
      echo "[NG] $CHIP 未就绪：缺 xtensa-esp-elf 工具链；请在 setup.sh 的 ESP_TARGETS 加入 $CHIP 后重跑" >&2
      exit 1
    fi
    ;;
  esp32c2|esp32c3|esp32c6|esp32h2|esp32p4)
    if have "$ESP_TOOLS/tools/riscv32-esp-elf/"*/riscv32-esp-elf/bin/riscv32-esp-elf-gcc; then
      echo "[OK] $CHIP 就绪（riscv32-esp-elf 工具链已安装）"
    else
      echo "[NG] $CHIP 未就绪：缺 riscv32-esp-elf 工具链；请在 setup.sh 的 ESP_TARGETS 加入 $CHIP 后重跑" >&2
      exit 1
    fi
    ;;
  bk*)
    RC=0
    BK_ROOT="$SDK_ROOT/bk"
    AVDK="$BK_ROOT/bk_avdk"
    ng() { echo "[NG] $1" >&2; RC=1; }
    [ -x "$BK_ROOT/toolchain/bin/arm-none-eabi-gcc" ] \
      || ng "缺 arm-none-eabi 工具链（重跑 setup.sh）"
    [ -e /opt/gcc-arm-none-eabi-10.3-2021.10 ] \
      || ng "缺 /opt/gcc-arm-none-eabi-10.3-2021.10 软链（Armino soc_config.mk 用 := 写死该路径，环境变量覆盖不了）"
    [ -f "$AVDK/tools/build_main.mk" ] \
      || ng "Armino SDK 不完整（缺 tools/build_main.mk）"
    [ -f "$AVDK/bk_idk/middleware/soc/bk7258/bk7258.defconfig" ] \
      || ng "bk_idk 不完整（缺 bk7258.defconfig，重跑 setup.sh 走 tarball 兜底）"
    if [ -x "$BK_ROOT/python_env/bin/python" ]; then
      "$BK_ROOT/python_env/bin/python" -c \
        'import setuptools, distutils.dir_util, click, yaml' >/dev/null 2>&1 \
        || ng "BK venv 缺依赖（重点：setuptools 提供 Python 3.12+ 已移除的 distutils）"
    else
      ng "BK venv 不存在（重跑 setup.sh）"
    fi
    if [ "$(uname -m)" != "x86_64" ]; then
      [ -f /lib/x86_64-linux-gnu/libc.so.6 ] \
        || ng "缺 amd64 运行库（x86-64 打包器跑不了，生成不了 all-app.bin）"
    fi
    if [ $RC -eq 0 ]; then
      echo "[OK] $CHIP 就绪（工具链 / /opt 软链 / Armino SDK / bk_idk / venv 依赖 / 打包器运行库）"
    else
      echo "[NG] $CHIP 未就绪，见上方各项" >&2
    fi
    exit $RC
    ;;
  stm32*)
    if [ -x "$STM32_TC/arm-none-eabi-gcc" ]; then
      echo "[OK] $CHIP 就绪（arm-none-eabi 工具链已安装）"
    else
      echo "[NG] $CHIP 未就绪：缺 arm-none-eabi 工具链（STM32 复用 BK 工具链，请先确保 BK 已装）" >&2
      exit 1
    fi
    ;;
  *)
    echo "[?] 未知芯片: $CHIP" >&2
    echo "    支持: esp32 esp32s2 esp32s3 esp32c2 esp32c3 esp32c6 esp32h2 esp32p4 bk* stm32*" >&2
    exit 2
    ;;
esac
EOF

  chmod +x "$SDK_ROOT/esp-env.sh" "$SDK_ROOT/bk-env.sh" "$SDK_ROOT/stm32-env.sh" "$SDK_ROOT/build.sh" "$SDK_ROOT/check_env.sh"

  # 若脚本同目录带有 WORKBUDDY.md，则复制到 SDK_ROOT 供 WorkBuddy 阅读
  local src_workbuddy
  src_workbuddy="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/WORKBUDDY.md"
  if [ -f "$src_workbuddy" ]; then
    cp "$src_workbuddy" "$SDK_ROOT/WORKBUDDY.md"
    log "已放置 AI 规则说明: $SDK_ROOT/WORKBUDDY.md"
  fi
}

# ---------- 主流程 ----------
main() {
  log "SDK 根目录: $SDK_ROOT"
  mkdir -p "$SDK_ROOT"
  check_arch
  install_deps
  setup_esp
  setup_bk
  setup_stm32
  write_env_scripts
  echo
  log "全部完成 ✔"
  echo "  ESP  环境: source $SDK_ROOT/esp-env.sh"
  echo "  BK   环境: source $SDK_ROOT/bk-env.sh"
  echo "  STM32环境: source $SDK_ROOT/stm32-env.sh"
  echo "  统一编译: $SDK_ROOT/build.sh {esp|bk|stm32} [项目目录]"
  echo "  给 AI 的规则: 把 $SDK_ROOT/WORKBUDDY.md 内容告知 WorkBuddy"
  echo "  目录结构与排障见 README.md"
}

main "$@"
