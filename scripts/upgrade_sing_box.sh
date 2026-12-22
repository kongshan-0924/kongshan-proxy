#!/bin/zsh
# 半自动升级内置 sing-box 内核：查上游 tag 提交、改 build_sing_box.sh、跑 XHTTP 单测并编译双架构、校验版本与配置单测。
# 用法：zsh scripts/upgrade_sing_box.sh <版本号，如 1.14.10>
set -euo pipefail

project_dir=${0:A:h:h}
cd "$project_dir"

target_version=${1:-}
target_version=${target_version#v}
[[ -n "$target_version" && "$target_version" == <->.<->.<->* ]] || {
    print -u2 -- "用法：zsh scripts/upgrade_sing_box.sh <版本号，如 1.14.10>"
    exit 64
}

print -- "查询 SagerNet/sing-box v$target_version 上游提交…"
upstream_commit=$(python3 - "$target_version" <<'PY'
import json, sys, urllib.request

version = sys.argv[1]
def fetch(url):
    req = urllib.request.Request(url, headers={"User-Agent": "kongshan-upgrade-sing-box"})
    with urllib.request.urlopen(req, timeout=15) as resp:
        return json.loads(resp.read().decode())

ref = fetch(f"https://api.github.com/repos/SagerNet/sing-box/git/ref/tags/v{version}")
obj = ref["object"]
if obj.get("type") == "tag":
    sha = fetch(obj["url"])["object"]["sha"]
else:
    sha = obj["sha"]
print(sha)
PY
)
[[ "$upstream_commit" == [0-9a-f](#c40) ]] || {
    print -u2 -- "无法解析 v$target_version 的提交哈希：$upstream_commit"
    exit 1
}

print -- "更新 scripts/build_sing_box.sh：$target_version ($upstream_commit)"
sed -E -i '' "s/^version=.*/version=$target_version/" scripts/build_sing_box.sh
sed -E -i '' "s/^upstream_commit=.*/upstream_commit=$upstream_commit/" scripts/build_sing_box.sh

print -- "运行 XHTTP 单测并编译双架构内核…"
KONGSHAN_SINGBOX_TEST=1 zsh scripts/build_sing_box.sh all

"Vendor/sing-box/sing-box" version | grep -q "sing-box version $target_version-xhttp" || {
    print -u2 -- "编译后的内核版本不符合预期：$target_version-xhttp"
    exit 1
}

print -- "运行内置内核 DNSConfigTests 回归校验…"
SWIFTPM_ENABLE_SANDBOX=NO swift test --disable-sandbox --filter DNSConfigTests

print -- "升级准备完成：sing-box $target_version-xhttp。请继续跑分流矩阵验证并核对 Kernel/xhttp/README.md 与 README.md。"
