#!/usr/bin/env bash
# 统一编译入口（供 WorkBuddy / 人类一键调用）
# 用法: build.sh {esp|bk|stm32} [项目目录] [编译参数...]
# 示例: build.sh bk  /root/projects/bk/bk7258_recorder
#       build.sh bk            # 需已 export PROJECT=<项目名>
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
    PROJ=""
    if [ $# -gt 0 ] && [ -d "$1" ]; then
      PROJ="$(cd "$1" && pwd)"; shift
    fi
    if [ -n "$PROJ" ]; then
      project="$(basename "$PROJ")"
      mkdir -p "$AVDK/projects"
      ln -sfn "$PROJ" "$AVDK/projects/$project"
      PROJECT="$project"
    else
      PROJECT="${PROJECT:-}"
      if [ -z "$PROJECT" ]; then
        echo "用法: $0 bk <项目目录> [编译参数...]（或先 export PROJECT=<项目名>）" >&2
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
