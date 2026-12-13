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
