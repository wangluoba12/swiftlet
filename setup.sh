#!/bin/bash
# 在你自己的终端运行一次：填用户名，其余全自动（建仓库、push、触发编译）
set -e
USERNAME="${1:-你的GitHub用户名}"
REPO="swiftlet"
echo "使用账号: $USERNAME"

# 检查 gh 登录状态
if ! gh auth status >/dev/null 2>&1; then
  echo "先执行 gh auth login（浏览器设备码方式），完成后再运行本脚本"
  exit 1
fi

# 建仓库并推送
cd "$(dirname "$0")"
git init -q
git add .
git commit -q -m "swiftlet init" || true
gh repo create "$USERNAME/$REPO" --private --source=. --remote=origin --push
echo "完成：去 https://github.com/$USERNAME/$REPO/actions 下载 swiftlet-deb"
