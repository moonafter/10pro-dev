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
