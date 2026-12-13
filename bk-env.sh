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
