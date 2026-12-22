#!/bin/zsh
set -euo pipefail

project_dir=${0:A:h:h}
cd "$project_dir"

# 本机环境沙盒被禁用（sandbox-exec: Operation not permitted），必须显式 --disable-sandbox。
SWIFTPM_ENABLE_SANDBOX=NO swift build --build-tests --disable-sandbox
source "$project_dir/scripts/test_bundle_lib.zsh"
typeset -a test_bundles
test_bundles=(${(f)"$(kongshan_all_test_bundles "$project_dir")"})
(( ${#test_bundles[@]} >= 1 )) || {
    print -u2 -- "找不到 XCTest bundle（两种布局都没命中）"
    exit 1
}
for test_bundle in $test_bundles; do
    print -- "运行测试包：${test_bundle:t}"
    xcrun xctest "$test_bundle"
done
KONGSHAN_KEEP_VERSION=${KONGSHAN_KEEP_VERSION:-1} zsh scripts/build_app.sh

app_path=${KONGSHAN_APP_PATH:-"$project_dir/.build/kongshan.app"}
app_binary="$app_path/Contents/MacOS/kongshan"
core_binary="$app_path/Contents/Resources/sing-box"

source "$project_dir/scripts/arch_lib.sh"
host_arch=$(kongshan_host_arch)
file "$app_binary" | grep -q "$host_arch"
file "$core_binary" | grep -q "$host_arch"
codesign --verify --deep --strict --verbose=2 "$app_path"
plutil -lint "$app_path/Contents/Info.plist"
expected_core="$(awk -F= '/^version=/{print $2; exit}' "$project_dir/scripts/build_sing_box.sh")-xhttp"
"$core_binary" version | grep -q "sing-box version $expected_core"

verification_dir=$(mktemp -d /tmp/kongshan-m3-verify.XXXXXX)
geosite_cn="$verification_dir/geosite-cn.srs"
geoip_cn="$verification_dir/geoip-cn.srs"
ads="$verification_dir/geosite-category-ads-all.srs"
rule_source="$verification_dir/rule-set.json"
tun_relaxed="$verification_dir/tun-relaxed.json"
tun_strict="$verification_dir/tun-strict.json"

cleanup() {
    unlink "$tun_relaxed" 2>/dev/null || true
    unlink "$tun_strict" 2>/dev/null || true
    unlink "$geosite_cn" 2>/dev/null || true
    unlink "$geoip_cn" 2>/dev/null || true
    unlink "$ads" 2>/dev/null || true
    unlink "$rule_source" 2>/dev/null || true
    rmdir "$verification_dir" 2>/dev/null || true
}
trap cleanup EXIT

compile_rule_set() {
    local output=$1
    local rule=$2
    print -r -- "{\"version\": 3, \"rules\": [$rule]}" > "$rule_source"
    "$core_binary" rule-set compile "$rule_source" -o "$output"
}

compile_rule_set "$geosite_cn" '{"domain_suffix": ["cn"]}'
compile_rule_set "$geoip_cn" '{"ip_cidr": ["1.0.1.0/24"]}'
compile_rule_set "$ads" '{"domain_suffix": ["ads.example"]}'

for rule_set in "$geosite_cn" "$geoip_cn" "$ads"; do
    [[ -s "$rule_set" ]]
    "$core_binary" rule-set decompile "$rule_set" -o /dev/null
done

write_tun_fixture() {
    local strict_route=$1
    local output=$2
    print -r -- "{
  \"log\": {\"disabled\": true},
  \"inbounds\": [{
    \"type\": \"tun\",
    \"tag\": \"tun-in\",
    \"interface_name\": \"kongshan-verify\",
    \"address\": [\"172.19.0.1/30\", \"fdfe:dcba:9876::1/126\"],
    \"mtu\": 9000,
    \"auto_route\": true,
    \"strict_route\": $strict_route,
    \"stack\": \"gvisor\",
    \"route_exclude_address\": [\"10.0.0.0/8\", \"192.168.0.0/16\"]
  }],
  \"outbounds\": [
    {\"type\": \"direct\", \"tag\": \"direct\"},
    {\"type\": \"block\", \"tag\": \"reject\"},
    {\"type\": \"selector\", \"tag\": \"手动选择\", \"outbounds\": [\"direct\"]},
    {\"type\": \"selector\", \"tag\": \"自动选择\", \"outbounds\": [\"direct\"]}
  ],
  \"route\": {
    \"auto_detect_interface\": true,
    \"rules\": [
      {\"domain_suffix\": [\"custom.example\"], \"action\": \"route\", \"outbound\": \"手动选择\"},
      {\"domain\": [\"localhost\"], \"domain_suffix\": [\"local\"], \"ip_cidr\": [\"192.168.0.0/16\"], \"action\": \"route\", \"outbound\": \"direct\"},
      {\"ip_is_private\": true, \"action\": \"route\", \"outbound\": \"direct\"},
      {\"rule_set\": \"geosite-category-ads-all\", \"action\": \"route\", \"outbound\": \"reject\"},
      {\"rule_set\": [\"geosite-cn\", \"geoip-cn\"], \"action\": \"route\", \"outbound\": \"direct\"}
    ],
    \"rule_set\": [
      {\"type\": \"local\", \"tag\": \"geosite-cn\", \"format\": \"binary\", \"path\": \"$geosite_cn\"},
      {\"type\": \"local\", \"tag\": \"geoip-cn\", \"format\": \"binary\", \"path\": \"$geoip_cn\"},
      {\"type\": \"local\", \"tag\": \"geosite-category-ads-all\", \"format\": \"binary\", \"path\": \"$ads\"}
    ],
    \"final\": \"自动选择\"
  }
}" > "$output"
}

write_tun_fixture false "$tun_relaxed"
write_tun_fixture true "$tun_strict"

for fixture in "$tun_relaxed" "$tun_strict"; do
    grep -q '"route_exclude_address"' "$fixture"
    grep -q '"auto_detect_interface": true' "$fixture"
    "$core_binary" check -c "$fixture"
done

print 'M3 automated verification passed'
