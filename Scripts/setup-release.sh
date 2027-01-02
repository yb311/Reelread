#!/bin/bash
# 一次性设置：让每次推送到 main 都自动打包、签名、发版。在“终端”里运行，只需要一次；证书或密码换了就再运行一次。
# 密码只在这里输入，直接加密存进 GitHub，不写进任何文件。
set -euo pipefail
cd "$(dirname "$0")/.."
SOURCE=yb311/Reelread
work=$(mktemp -d); trap 'rm -rf "$work"' EXIT
say() { printf '\n\033[1m%s\033[0m\n' "$1"; }
# 只认明确的 y 或 n：粘贴时多带的回车不算回答。
yes() {
  local answer
  while read -r -p "$1 (y/n) " answer; do
    case "$answer" in y|Y) return 0;; n|N) echo "好，到此为止。"; return 1;; esac
  done
  return 1
}
secret() { gh secret set "$1" --repo "$SOURCE"; }

gh auth status > /dev/null 2>&1 || { echo "先运行 gh auth login 登录 GitHub。"; exit 1; }

say "1/4 签名证书"
identities=$(security find-identity -v -p codesigning | grep "Developer ID Application" || true)
[ -n "$identities" ] || { echo "这台 Mac 上没有有效的 Developer ID Application 证书。在 Xcode → 设置 → Accounts 里创建后再运行。"; exit 1; }
echo "$identities" | sed 's/^ *//'
count=$(echo "$identities" | wc -l | tr -d ' ') number=1
[ "$count" = 1 ] || read -r -p "用第几个？" number
line=$(echo "$identities" | sed -n "${number}p")
identity=$(echo "$line" | grep -oE '[0-9A-F]{40}' | head -1) name=$(echo "$line" | sed 's/^[^"]*"//;s/"$//')
team=$(echo "$name" | sed 's/.*(\(.*\))$/\1/')
[ -n "$identity" ] || { echo "没有这一个。"; exit 1; }
expires=$(security find-certificate -a -Z -p -c "$name" | awk -v id="$identity" '/^SHA-1 hash/ {on = ($3 == id)} on && /BEGIN CERT/ {go = 1} go {print} /END CERT/ {go = 0}' | openssl x509 -noout -enddate | cut -d= -f2)
echo "到期：${expires}。到期后要换新证书才能再发版。"
echo "下载这个应用的人会看到这个名字：$name"
yes "你有权用这张证书发布 Reelread 吗？" || exit 1

say "2/4 Apple 公证"
echo "Apple 要先检查应用，别人的 Mac 才会放行。需要上面这张证书所属的 Apple 账号，和一个“App 专用密码”"
echo "（在 account.apple.com → 登录与安全 → App 专用密码 里创建）。"
while true; do
  account="" password=""
  while [ -z "$account" ]; do read -r -p "Apple 账号：" account; done
  while [ -z "$password" ]; do read -r -s -p "App 专用密码（输入时不显示）：" password; echo; done
  echo "正在问 Apple…"
  xcrun notarytool history --apple-id "$account" --password "$password" --team-id "$team" > "$work/notary" 2>&1 < /dev/null && break
  tail -3 "$work/notary"; echo "没有通过，再输一次（按 Control-C 退出）。"
done
echo "Apple 接受了。"

say "3/4 要做的事"
cat <<TEXT
- 从钥匙串导出上面这一张证书（macOS 会弹窗问你），连同公证密码加密存进 $SOURCE 的 Actions secrets。
- 生成一把更新专用的钥匙，存进 GitHub，并在这台 Mac 的钥匙串里留一份，名字是 “Reelread update key”。
- 之后每次推送到 main，都会在 https://github.com/$SOURCE/releases 公开发布新版。
TEXT
yes "继续？" || exit 1

say "4/4 设置"
swift -suppress-warnings Scripts/release-keys.swift export "$identity" "$work/signing.p12" <<< "$(uuidgen | tee "$work/password")"
base64 -i "$work/signing.p12" | secret SIGNING_CERTIFICATE
tr -d '\n' < "$work/password" | secret SIGNING_PASSWORD
printf %s "$identity" | secret SIGNING_IDENTITY
printf %s "$team" | secret SIGNING_TEAM
printf %s "$account" | secret NOTARY_APPLE_ID
printf %s "$password" | secret NOTARY_PASSWORD

# Copies in use only accept updates signed with the same key, so an existing one is kept.
if ! key=$(security find-generic-password -s "Reelread update key" -w 2> /dev/null); then
  key=$(swift -suppress-warnings Scripts/release-keys.swift new)
  printf 'add-generic-password -a reelread -s "Reelread update key" -w "%s"\n' "$key" | security -i
fi
printf %s "$key" | secret UPDATE_KEY

say "好了。以后推送到 main，新版会自动发布到 https://github.com/$SOURCE/releases"
if yes "现在就发第一版吗？"; then gh workflow run release.yml --repo "$SOURCE"; echo "已经开始，进度在 https://github.com/$SOURCE/actions"; fi
