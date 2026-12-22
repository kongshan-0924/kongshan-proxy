#!/bin/zsh
set -euo pipefail

project_dir=${0:A:h:h}
cd "$project_dir"

fail() {
    print -u2 -- "M4 verification failed: $*"
    exit 1
}

if [[ ${KONGSHAN_VERIFY_SKIP_BUILD:-0} != 1 ]]; then
    zsh scripts/verify_m3.sh
fi

app_path=${KONGSHAN_VERIFY_APP_PATH:-${KONGSHAN_APP_PATH:-"$project_dir/.build/kongshan.app"}}
app_binary="$app_path/Contents/MacOS/kongshan"
core_binary="$app_path/Contents/Resources/sing-box"

[[ -d "$app_path" ]] || fail "app bundle is missing: $app_path"
[[ -x "$app_binary" ]] || fail "app executable is missing"
[[ -x "$core_binary" ]] || fail "bundled sing-box is missing"
[[ -f "$app_path/Contents/Info.plist" ]] || fail "Info.plist is missing"
[[ -f "$app_path/Contents/Resources/THIRD_PARTY_NOTICES.md" ]] || fail "third-party notices are missing"

# 架构断言按主机来：Apple Silicon 上仍是 arm64，Intel Mac 上为本机架构。
# 公开发布的产物固定是 arm64，那由 release.sh 的 verify_artifacts 单独把关。
source "$project_dir/scripts/arch_lib.sh"
host_arch=$(kongshan_host_arch) || fail "unsupported host architecture: $(uname -m)"
file "$app_binary" | grep -q "$host_arch" || fail "app executable is not $host_arch"
file "$core_binary" | grep -q "$host_arch" || fail "sing-box is not $host_arch"
codesign --verify --deep --strict --verbose=2 "$app_path"
plutil -lint "$app_path/Contents/Info.plist"
expected_core="$(awk -F= '/^version=/{print $2; exit}' "$project_dir/scripts/build_sing_box.sh")-xhttp"
"$core_binary" version | grep -q "sing-box version $expected_core" || fail "unexpected sing-box version (expected $expected_core)"
# 免密码助手安装时要算内置内核的 cdhash，没签名就按设计拒绝安装（官方 amd64 包不带签名，见 build_app.sh）。
codesign -dv --verbose=4 "$core_binary" 2>&1 | grep '^CDHash=' >/dev/null || { print -u2 -- "内置 sing-box 没有签名，免密码助手将无法安装"; exit 1; }

if [[ ${KONGSHAN_VERIFY_SKIP_TESTS:-0} != 1 ]]; then
    source "$project_dir/scripts/test_bundle_lib.zsh"
    run_gate_test() {
        local test_id=$1 bundle
        bundle=$(kongshan_bundle_for_test "$project_dir" "$test_id") \
            || fail "找不到承载 $test_id 的 XCTest bundle"
        xcrun xctest -XCTest "$test_id" "$bundle"
    }
    run_gate_test KongshanCoreTests.DNSConfigTests/testSystemAndTUNDefaultAndCustomDNSPassBundledCoreCheck
    run_gate_test KongshanCoreTests.ClashStreamingTests/testConsumerCancellationClosesUnderlyingDataStream
    run_gate_test KongshanCoreTests.CrashRestartTests
    run_gate_test KongshanAppTests.AppStateTests/testDashboardMonitoringKeepsSixtyPointsAndIsIdempotent
    run_gate_test KongshanAppTests.AppStateTests/testLogMonitoringKeepsTwoThousandEntriesAndIsIdempotent
    run_gate_test KongshanAppTests.AppStateTests/testInitializeOnlyReadsLoginItemStatusWithoutRegistering
fi

max_rss_kb=${KONGSHAN_VERIFY_MAX_RSS_KB:-153600}
max_average_cpu=${KONGSHAN_VERIFY_MAX_AVERAGE_CPU:-1.0}
max_sample_cpu=${KONGSHAN_VERIFY_MAX_SAMPLE_CPU:-5.0}
verification_root=$(mktemp -d /tmp/kongshan-verify-m4.XXXXXX)
verification_home="$verification_root/home"
support_dir="$verification_root/support"
app_stdout="$verification_root/app.stdout"
app_stderr="$verification_root/app.stderr"
app_pid=""

terminate_app() {
    [[ -n "$app_pid" ]] || return 0
    local pid=$app_pid
    if kill -0 "$pid" 2>/dev/null; then
        kill -TERM "$pid" 2>/dev/null || true
        for _ in {1..50}; do
            kill -0 "$pid" 2>/dev/null || break
            sleep 0.1
        done
    fi
    if kill -0 "$pid" 2>/dev/null; then
        kill -KILL "$pid" 2>/dev/null || true
        wait "$pid" 2>/dev/null || true
        app_pid=""
        return 1
    fi
    wait "$pid" 2>/dev/null || true
    app_pid=""
}

cleanup() {
    terminate_app >/dev/null 2>&1 || true
    if [[ "$verification_root" == /tmp/kongshan-verify-m4.* ]]; then
        rm -rf "$verification_root"
    fi
}
trap cleanup EXIT

mkdir -p "$verification_home" "$support_dir"
if [[ ${KONGSHAN_VERIFY_INJECT_RECOVERY:-0} == 1 ]]; then
    print -r -- '{"capturedAt":0,"services":[]}' > "$support_dir/proxy-recovery.json"
fi
KONGSHAN_TEST_SUPPORT_DIRECTORY="$support_dir" \
    CFFIXED_USER_HOME="$verification_home" \
    "$app_binary" >"$app_stdout" 2>"$app_stderr" &
app_pid=$!

for _ in {1..50}; do
    kill -0 "$app_pid" 2>/dev/null && break
    sleep 0.1
done
kill -0 "$app_pid" 2>/dev/null || fail "release app exited during launch"
# `ps %cpu` 是衰减平均值。应用启动要建主窗口并首次渲染仪表盘，
# 只等 2 秒会把这段启动开销算进读数。红线针对的是空闲稳态，因此先让它稳定下来。
sleep ${KONGSHAN_VERIFY_SETTLE_SECONDS:-15}

[[ -d "$support_dir" ]] || fail "app did not use the isolated support directory"

typeset -a cpu_samples
max_rss_observed=0
for index in {1..5}; do
    sample=$(ps -p "$app_pid" -o %cpu=,rss=)
    [[ -n "$sample" ]] || fail "release app exited before sample $index"
    read -r cpu rss <<< "$sample"
    cpu_samples+=("$cpu")
    (( rss > max_rss_observed )) && max_rss_observed=$rss
    (( rss < max_rss_kb )) || fail "RSS ${rss} KB exceeds ${max_rss_kb} KB"
    awk -v value="$cpu" -v limit="$max_sample_cpu" 'BEGIN { exit !(value <= limit) }' \
        || fail "CPU sample ${cpu}% exceeds ${max_sample_cpu}%"
    print -- "M4 idle sample $index: CPU ${cpu}% RSS ${rss} KB"
    sleep 1
done

average_cpu=$(print -l -- "${cpu_samples[@]}" | awk '{ total += $1 } END { printf "%.3f", total / NR }')
awk -v value="$average_cpu" -v limit="$max_average_cpu" 'BEGIN { exit !(value <= limit) }' \
    || fail "average CPU ${average_cpu}% exceeds ${max_average_cpu}%"

tcp_sockets=$(lsof -nP -a -p "$app_pid" -iTCP 2>/dev/null || true)
[[ -z "$tcp_sockets" ]] || fail "no-node app retained TCP sockets"
child_pids=$(pgrep -P "$app_pid" || true)
[[ -z "$child_pids" ]] || fail "no-node app retained child processes: $child_pids"
[[ ! -e "$support_dir/proxy-recovery.json" ]] || fail "proxy recovery residue exists"
[[ ! -e "$support_dir/tun-recovery.json" ]] || fail "TUN recovery residue exists"
fifo_path=$(find "$verification_home" -type p -print -quit)
[[ -z "$fifo_path" ]] || fail "FIFO residue exists: $fifo_path"

terminate_app || fail "release app did not exit after TERM"
print -- "M4 idle summary: average CPU ${average_cpu}% max RSS ${max_rss_observed} KB"
print 'M4 automated verification passed'
