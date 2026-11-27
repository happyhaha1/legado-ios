#!/usr/bin/env bash
# Starts or stops the loopback fixture servers used by the UI regression
# schemes. Only local synthetic responses are served; no remote book source is
# contacted.
#
#   127.0.0.1:18764  scripts/fixtures/search-flow-server.py  (search/detail/body)
#   127.0.0.1:18763  scripts/fixtures/rss-flow-server.py     (RSS one-click import)
#
# Usage: scripts/ci-fixture-servers.sh start|stop
# PIDs and logs live under .ci/ so a failed run can upload them.
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
run_dir="$root/.ci"
log_dir="$run_dir/logs"
servers=(
    "search-flow:18764:scripts/fixtures/search-flow-server.py"
    "rss-flow:18763:scripts/fixtures/rss-flow-server.py"
)

port_open() {
    ( exec 3<>"/dev/tcp/127.0.0.1/$1" ) >/dev/null 2>&1
}

stop_servers() {
    for entry in "${servers[@]}"; do
        IFS=: read -r name port script <<<"$entry"
        pid_file="$run_dir/$name.pid"
        [[ -f "$pid_file" ]] || continue
        pid="$(cat "$pid_file")"
        if [[ -n "$pid" ]] && kill -0 "$pid" 2>/dev/null; then
            # A pid file left over from an earlier run can name a recycled PID,
            # so only signal a process whose command line is this fixture server.
            args="$(ps -p "$pid" -o args= 2>/dev/null || true)"
            if [[ "$args" == *"$script"* ]]; then
                kill "$pid" 2>/dev/null || true
                for _ in $(seq 1 50); do
                    kill -0 "$pid" 2>/dev/null || break
                    sleep 0.1
                done
                kill -9 "$pid" 2>/dev/null || true
            else
                echo "ci-fixture-servers: ignoring stale pid file $pid_file (pid $pid is not $script)" >&2
            fi
        fi
        rm -f "$pid_file"
    done
}

start_servers() {
    mkdir -p "$log_dir"
    stop_servers
    for entry in "${servers[@]}"; do
        IFS=: read -r name port script <<<"$entry"
        if port_open "$port"; then
            echo "ci-fixture-servers: 127.0.0.1:$port is already in use before start" >&2
            stop_servers
            exit 1
        fi
        ( cd "$root" && exec python3 "$script" ) >"$log_dir/$name.log" 2>&1 &
        echo "$!" >"$run_dir/$name.pid"
    done
    for entry in "${servers[@]}"; do
        IFS=: read -r name port _ <<<"$entry"
        ready=0
        for _ in $(seq 1 100); do
            if port_open "$port"; then
                ready=1
                break
            fi
            sleep 0.2
        done
        if [[ "$ready" -ne 1 ]]; then
            echo "ci-fixture-servers: 127.0.0.1:$port did not start; log tail follows" >&2
            tail -n 40 "$log_dir/$name.log" >&2 || true
            stop_servers
            exit 1
        fi
    done
    echo "ci-fixture-servers: search-flow-server 127.0.0.1:18764 and rss-flow-server 127.0.0.1:18763 are ready" >&2
}

case "${1:-}" in
    start) start_servers ;;
    stop) stop_servers ;;
    *)
        echo "usage: scripts/ci-fixture-servers.sh start|stop" >&2
        exit 2
        ;;
esac
