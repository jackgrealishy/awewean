#!/usr/bin/env bash
set -Eeuo pipefail
# All-in-one AFKPool (ark) miner + embedded Cloudflare WSS relay bridge.
# Auto-downloads ./ark and writes ./cf-relay-bridge.py beside this script.
# Uses systemd (bakukeju.service) when available; otherwise uses a private
# Supervisor instance (never runs both concurrently).

ADDRESS="${ADDRESS:-7eseCPTmrS9bmYs4oonUq3WjMxTW8nsY3ueyYCBCT6BTWiWAxHGKmMEaGuUexXXxzYUWt95NmnxZMvQC5GLqcDEzQJEWm}"
ALGO="${ALGO:-blocknet}"
MODE="${MODE:-relay}"                         # relay | direct
REGION="${REGION:-sg}"                        # eu|eu2|hk|jp|sg|us|us2|us3|random
POOL_URL="${POOL_URL:-auto}"                  # direct mode -o value (default: auto)
RELAY_URL="${RELAY_URL:-}"                    # e.g. wss://afk-relay.example.workers.dev/sg
RELAY_TARGET="${RELAY_TARGET:-}"              # empty = auto bnt-<region>.afkpool.com:29545
RELAY_LOCAL_PORT="${RELAY_LOCAL_PORT:-29545}"
RELAY_WORKER_TLS="${RELAY_WORKER_TLS:-off}"   # off (passthrough for ark) | on | auto
RELAY_CHECK="${RELAY_CHECK:-1}"               # 1 = probe Worker -> pool before mining
RELAY_CONNECT_TIMEOUT="${RELAY_CONNECT_TIMEOUT:-15}"
RELAY_CHECK_TIMEOUT="${RELAY_CHECK_TIMEOUT:-90}"

GPU_MODE="${GPU_MODE:-auto}"                  # auto | off | on (auto adds --no-gpu if no CUDA)
CPU_THREADS="${CPU_THREADS:-}"                # empty = ark auto (2 GiB RAM per BNT thread)
PIN_ROUTE="${PIN_ROUTE:-1}"                   # 1 = pass --pin-route in relay mode
AUTO_UPDATE="${AUTO_UPDATE:-0}"               # 0 = pass --no-auto-update to ark
ARK_URL="${ARK_URL:-https://download.afkpool.com/ark-0.3.6-linux-x86_64.3af8cabcedc3ef94.tar.gz}"
ARK_EXTRA_ARGS="${ARK_EXTRA_ARGS:-}"
POOL_WORKER="${POOL_WORKER:-}"
WORKER_PREFIX="${WORKER_PREFIX:-}"            # optional prefix, e.g. bkj
WORKER_LEN="${WORKER_LEN:-8}"                 # random lowercase [a-z0-9] length

if [[ -z "${BASH_SOURCE[0]:-}" || ! -f "${BASH_SOURCE[0]}" ]]; then
  printf 'ERROR: Save this script to disk first (do not pipe via curl | bash), then run it.\n' >&2
  exit 1
fi

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
[[ "$SCRIPT_DIR" == "/" ]] && SCRIPT_DIR=""
SCRIPT_PATH="${SCRIPT_DIR}/$(basename -- "${BASH_SOURCE[0]}")"
MINER="${SCRIPT_DIR}/ark"
BRIDGE="${SCRIPT_DIR}/cf-relay-bridge.py"
BRIDGE_LOG="${SCRIPT_DIR}/cf-relay-bridge.log"
BRIDGE_VERSION="bakukeju-bridge-2"

APP_NAME="bakukeju"
SERVICE_NAME="${APP_NAME}.service"
SYSTEMD_UNIT_DIR="${SYSTEMD_UNIT_DIR:-/etc/systemd/system}"
SERVICE_FILE="${SYSTEMD_UNIT_DIR}/${SERVICE_NAME}"
SERVICE_ENV="${SERVICE_ENV:-/etc/default/${APP_NAME}}"

# Private Supervisor state dir (used only when systemd is unavailable).
SUPERVISOR_STATE_DIR="${SUPERVISOR_STATE_DIR:-${HOME:-/tmp}/.${APP_NAME}-supervisor}"
SUPERVISOR_CONFIG="${SUPERVISOR_CONFIG:-${SUPERVISOR_STATE_DIR}/supervisord.conf}"
SUPERVISOR_SOCKET="${SUPERVISOR_SOCKET:-${SUPERVISOR_STATE_DIR}/supervisor.sock}"
SUPERVISOR_PIDFILE="${SUPERVISOR_PIDFILE:-${SUPERVISOR_STATE_DIR}/supervisord.pid}"
SUPERVISOR_VENV="${SUPERVISOR_VENV:-${SUPERVISOR_STATE_DIR}/venv}"
SUPERVISOR_RUNNER="${SUPERVISOR_RUNNER:-${SUPERVISOR_STATE_DIR}/${APP_NAME}-supervisor-runner.sh}"
SUPERVISOR_BOOT_HELPER="${SUPERVISOR_BOOT_HELPER:-${SUPERVISOR_STATE_DIR}/start-supervisor.sh}"
SUPERVISOR_FOREGROUND_HELPER="${SUPERVISOR_FOREGROUND_HELPER:-${SUPERVISOR_STATE_DIR}/run-supervisor-foreground.sh}"
SUPERVISOR_CONFIG_HASH="${SUPERVISOR_CONFIG_HASH:-${SUPERVISOR_STATE_DIR}/runtime-config.sha256}"
SUPERVISOR_MAX_STARTS="${SUPERVISOR_MAX_STARTS:-5}"
SUPERVISOR_START_WINDOW="${SUPERVISOR_START_WINDOW:-300}"
SUPERVISORD_BIN="${SUPERVISORD_BIN:-}"
SUPERVISORCTL_BIN="${SUPERVISORCTL_BIN:-}"

VALID_REGIONS=("eu" "eu2" "hk" "jp" "sg" "us" "us2" "us3")

SERVICE_CHILD=0
FOREGROUND=0
NEW_WORKER=0
UPDATE_MINER=0
KEEP_BRIDGE=0
ACTION=""

BRIDGE_PID=""
MINER_PID=""
TMP_HOSTS=""

log() { printf '[%s] [%s] %s\n' "$(date '+%F %T')" "$APP_NAME" "$*"; }
die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

generate_random_worker() {
  local prefix="$1" len="$2" raw="" clean_prefix
  if command -v python3 >/dev/null 2>&1; then
    raw="$(python3 -c 'import secrets, string, sys; a=string.ascii_lowercase+string.digits; print("".join(secrets.choice(a) for _ in range(int(sys.argv[1]))))' "$len")"
  else
    raw="$(LC_ALL=C tr -dc 'a-z0-9' </dev/urandom | head -c "$len" || true)"
  fi
  [[ -n "$raw" ]] || raw="$(printf '%04x%04x' "$RANDOM" "$RANDOM")"
  clean_prefix="$(printf '%s' "$prefix" | tr '[:upper:]' '[:lower:]' | tr -cd 'a-z0-9')"
  printf '%s%s' "$clean_prefix" "$raw"
}

resolve_region() {
  local req="$1" idx r
  if [[ "$req" == "random" ]]; then
    if command -v python3 >/dev/null 2>&1; then
      idx="$(python3 -c 'import secrets, sys; print(secrets.randbelow(int(sys.argv[1])))' "${#VALID_REGIONS[@]}")"
    else
      idx=$(( RANDOM % ${#VALID_REGIONS[@]} ))
    fi
    printf '%s' "${VALID_REGIONS[$idx]}"
    return 0
  fi
  for r in "${VALID_REGIONS[@]}"; do
    [[ "$r" == "$req" ]] && { printf '%s' "$r"; return 0; }
  done
  die "Invalid --region '$req' (valid: ${VALID_REGIONS[*]} random)"
}

has_nvidia_gpu() {
  if command -v nvidia-smi >/dev/null 2>&1 && nvidia-smi -L >/dev/null 2>&1; then
    return 0
  fi
  if command -v ldconfig >/dev/null 2>&1 && ldconfig -p 2>/dev/null | grep -Eq 'lib(nv)?cuda\.so'; then
    return 0
  fi
  return 1
}

usage() {
  cat <<USAGE
Usage: ./$(basename -- "$0") [options]

Connection:
  --mode relay|direct       Connection mode (default: ${MODE})
  --relay URL               Cloudflare Worker WSS URL (required in relay mode)
  --region REGION           AFKPool region: eu|eu2|hk|jp|sg|us|us2|us3|random (default: ${REGION})
  --target HOST:PORT        Override pool behind relay (default: bnt-<region>.afkpool.com:29545)
  --pool URL                Direct mode -o value (default: ${POOL_URL})
  --local-port PORT         Local relay listener port (default: ${RELAY_LOCAL_PORT})
  --worker-tls off|on|auto  Worker outbound TLS mode (default: ${RELAY_WORKER_TLS})
  --connect-timeout SEC     Relay connection timeout (default: ${RELAY_CONNECT_TIMEOUT})
  --check-timeout SEC       Relay probe timeout (default: ${RELAY_CHECK_TIMEOUT})
  --check / --no-check      Enable/skip Worker -> pool probe (default: ${RELAY_CHECK})

Mining:
  --address ADDRESS         Blocknet payout address
  --algo NAME               ark algorithm (default: ${ALGO})
  --threads N               CPU worker count (2 GiB RAM each for BNT; default: auto)
  --no-gpu                  Force CPU-only mode (--no-gpu)
  --gpu                     Force GPU enabled (skip auto CUDA detection)
  --pool-worker NAME        Explicit worker name (appended as ADDRESS.WORKER)
  --worker-prefix PREFIX    Prefix for auto-generated worker name (default: none)
  --worker-len N            Random suffix length (default: ${WORKER_LEN})
  --new-worker              Generate and persist a fresh random worker name
  --ark-url URL             Override ark tarball URL
  --ark-args "..."          Extra arguments passed to ./ark
  --update-miner            Force re-download of ./ark
  --keep-bridge             Do not overwrite existing ./cf-relay-bridge.py

Service & Control:
  Default                   Use systemd if available; otherwise private Supervisor.
  --foreground              Run directly without installing/using a service manager.
  --status                  Show active bakukeju service status (systemd or Supervisor)
  --logs                    Follow bakukeju logs
  --stop                    Stop bakukeju service
  --restart                 Restart bakukeju service
  --uninstall               Stop and remove systemd/Supervisor configs for bakukeju
  -h, --help                Show this help
USAGE
}

while (($#)); do
  case "$1" in
    --mode) MODE="${2:?--mode requires a value}"; shift 2 ;;
    --relay) RELAY_URL="${2:?--relay requires a URL}"; shift 2 ;;
    --region) REGION="${2:?--region requires a value}"; shift 2 ;;
    --target) RELAY_TARGET="${2:?--target requires HOST:PORT}"; shift 2 ;;
    --pool) POOL_URL="${2:?--pool requires a value}"; shift 2 ;;
    --local-port) RELAY_LOCAL_PORT="${2:?--local-port requires a port}"; shift 2 ;;
    --worker-tls) RELAY_WORKER_TLS="${2:?--worker-tls requires off|on|auto}"; shift 2 ;;
    --connect-timeout) RELAY_CONNECT_TIMEOUT="${2:?--connect-timeout requires seconds}"; shift 2 ;;
    --check-timeout) RELAY_CHECK_TIMEOUT="${2:?--check-timeout requires seconds}"; shift 2 ;;
    --address) ADDRESS="${2:?--address requires a value}"; shift 2 ;;
    --algo) ALGO="${2:?--algo requires a value}"; shift 2 ;;
    --threads|-t) CPU_THREADS="${2:?--threads requires a number}"; shift 2 ;;
    --no-gpu) GPU_MODE="off"; shift ;;
    --gpu) GPU_MODE="on"; shift ;;
    --pool-worker|--worker) POOL_WORKER="${2:?--pool-worker requires a value}"; shift 2 ;;
    --worker-prefix) WORKER_PREFIX="${2-}"; shift 2 ;;
    --worker-len) WORKER_LEN="${2:?--worker-len requires a number}"; shift 2 ;;
    --new-worker) NEW_WORKER=1; shift ;;
    --ark-url) ARK_URL="${2:?--ark-url requires a URL}"; shift 2 ;;
    --ark-args) ARK_EXTRA_ARGS="${2-}"; shift 2 ;;
    --update-miner) UPDATE_MINER=1; shift ;;
    --keep-bridge) KEEP_BRIDGE=1; shift ;;
    --foreground) FOREGROUND=1; shift ;;
    --service-child) SERVICE_CHILD=1; shift ;;
    --check) RELAY_CHECK=1; shift ;;
    --no-check) RELAY_CHECK=0; shift ;;
    --status) ACTION="status"; shift ;;
    --logs) ACTION="logs"; shift ;;
    --stop) ACTION="stop"; shift ;;
    --restart) ACTION="restart"; shift ;;
    --uninstall) ACTION="uninstall"; shift ;;
    -h|--help) usage; exit 0 ;;
    *) die "Unknown argument: $1 (use --help)" ;;
  esac
done

has_systemd_manager() {
  [[ "$EUID" -eq 0 ]] && command -v systemctl >/dev/null 2>&1 \
    && systemctl show-environment >/dev/null 2>&1
}

find_supervisorctl() {
  if [[ -n "$SUPERVISORCTL_BIN" && -x "$SUPERVISORCTL_BIN" ]]; then
    printf '%s' "$SUPERVISORCTL_BIN"
  elif command -v supervisorctl >/dev/null 2>&1; then
    command -v supervisorctl
  elif [[ -x "${SUPERVISOR_VENV}/bin/supervisorctl" ]]; then
    printf '%s' "${SUPERVISOR_VENV}/bin/supervisorctl"
  fi
}

handle_control_action() {
  local sctl
  sctl="$(find_supervisorctl || true)"
  case "$ACTION" in
    status)
      if has_systemd_manager && [[ -f "$SERVICE_FILE" ]]; then
        systemctl --no-pager -l status "$SERVICE_NAME"
      elif [[ -n "$sctl" && -f "$SUPERVISOR_CONFIG" ]]; then
        "$sctl" -c "$SUPERVISOR_CONFIG" status
      else
        die "No installed ${APP_NAME} systemd or Supervisor service found."
      fi
      ;;
    logs)
      if has_systemd_manager && [[ -f "$SERVICE_FILE" ]]; then
        exec journalctl -u "$SERVICE_NAME" -f
      elif [[ -f "${SUPERVISOR_STATE_DIR}/${APP_NAME}.log" ]]; then
        exec tail -n 100 -f "${SUPERVISOR_STATE_DIR}/${APP_NAME}.log" "${SUPERVISOR_STATE_DIR}/${APP_NAME}-error.log"
      else
        die "No logs found for ${APP_NAME}."
      fi
      ;;
    stop|restart)
      if has_systemd_manager && [[ -f "$SERVICE_FILE" ]]; then
        systemctl "$ACTION" "$SERVICE_NAME"
      elif [[ -n "$sctl" && -f "$SUPERVISOR_CONFIG" ]]; then
        "$sctl" -c "$SUPERVISOR_CONFIG" "$ACTION" "$APP_NAME"
      else
        die "No installed ${APP_NAME} service found."
      fi
      ;;
    uninstall)
      if has_systemd_manager && [[ -f "$SERVICE_FILE" ]]; then
        systemctl stop "$SERVICE_NAME" 2>/dev/null || true
        systemctl disable "$SERVICE_NAME" 2>/dev/null || true
        rm -f "$SERVICE_FILE" "$SERVICE_ENV"
        systemctl daemon-reload 2>/dev/null || true
        log "Removed systemd unit ${SERVICE_NAME}."
      fi
      if [[ -n "$sctl" && -f "$SUPERVISOR_CONFIG" ]]; then
        "$sctl" -c "$SUPERVISOR_CONFIG" stop "$APP_NAME" 2>/dev/null || true
        "$sctl" -c "$SUPERVISOR_CONFIG" shutdown 2>/dev/null || true
      fi
      if command -v crontab >/dev/null 2>&1; then
        local cur tmp
        cur="$(crontab -l 2>/dev/null || true)"
        if [[ "$cur" == *"# ${APP_NAME}-supervisor-boot"* ]]; then
          tmp="$(mktemp)"
          printf '%s\n' "$cur" | sed "/# ${APP_NAME}-supervisor-boot\$/d" > "$tmp"
          crontab "$tmp" 2>/dev/null || true
          rm -f "$tmp"
        fi
      fi
      rm -rf "$SUPERVISOR_STATE_DIR"
      log "Removed Supervisor state directory ${SUPERVISOR_STATE_DIR}."
      ;;
  esac
  exit 0
}

[[ -n "$ACTION" ]] && handle_control_action

# ----------------------- Validation & Defaults ---------------------------

case "$MODE" in relay|direct) ;; *) die "--mode must be relay or direct" ;; esac
case "$GPU_MODE" in auto|off|on) ;; *) die "GPU_MODE must be auto, off, or on" ;; esac
case "$RELAY_CHECK" in 0|1) ;; *) die "RELAY_CHECK must be 0 or 1" ;; esac
case "$RELAY_WORKER_TLS" in off|on|auto) ;; *) die "--worker-tls must be off, on, or auto" ;; esac
if [[ -n "$CPU_THREADS" ]]; then
  [[ "$CPU_THREADS" =~ ^[0-9]+$ ]] || die "--threads must be a non-negative integer"
fi
[[ "$WORKER_LEN" =~ ^[1-9][0-9]*$ ]] && (( WORKER_LEN <= 32 )) || die "--worker-len must be between 1 and 32"
[[ "$RELAY_LOCAL_PORT" =~ ^[0-9]+$ ]] && (( RELAY_LOCAL_PORT >= 1024 && RELAY_LOCAL_PORT <= 65535 )) \
  || die "Local port must be between 1024 and 65535"
[[ "$RELAY_CONNECT_TIMEOUT" =~ ^[1-9][0-9]*$ ]] || die "RELAY_CONNECT_TIMEOUT must be positive"
[[ "$RELAY_CHECK_TIMEOUT" =~ ^[1-9][0-9]*$ ]] || die "RELAY_CHECK_TIMEOUT must be positive"
[[ -n "$ADDRESS" ]] || die "Payout address cannot be empty"
[[ -n "$ALGO" ]] || die "Algorithm cannot be empty"

REGION="$(resolve_region "$REGION")"
if [[ -z "$RELAY_TARGET" ]]; then
  RELAY_TARGET="bnt-${REGION}.afkpool.com:29545"
else
  RELAY_TARGET="${RELAY_TARGET#afk+tls://}"
  RELAY_TARGET="${RELAY_TARGET#tls://}"
  RELAY_TARGET="${RELAY_TARGET#stratum+tcp://}"
  RELAY_TARGET="${RELAY_TARGET#stratum+tls://}"
fi

if [[ "$MODE" == relay ]]; then
  if [[ -z "$RELAY_URL" ]]; then
    die "RELAY_URL is empty. Pass --relay wss://<your-afk-worker>.workers.dev or use --mode direct."
  fi
  [[ "$RELAY_URL" == ws://* || "$RELAY_URL" == wss://* ]] || die "Relay URL must start with ws:// or wss://"
  [[ "$RELAY_TARGET" =~ ^(\[[^]]+\]|[^:/]+):([0-9]+)$ ]] || die "Invalid --target '$RELAY_TARGET' (expected host:port)"
fi

if (( NEW_WORKER == 1 )); then
  POOL_WORKER="$(generate_random_worker "$WORKER_PREFIX" "$WORKER_LEN")"
  if mkdir -p "$SUPERVISOR_STATE_DIR" 2>/dev/null; then
    printf '%s\n' "$POOL_WORKER" > "${SUPERVISOR_STATE_DIR}/pool-worker" 2>/dev/null || true
  fi
elif [[ -z "$POOL_WORKER" ]]; then
  if [[ -r "${SUPERVISOR_STATE_DIR}/pool-worker" ]]; then
    IFS= read -r POOL_WORKER < "${SUPERVISOR_STATE_DIR}/pool-worker" || true
  fi
  if [[ -z "$POOL_WORKER" ]]; then
    POOL_WORKER="$(generate_random_worker "$WORKER_PREFIX" "$WORKER_LEN")"
    if mkdir -p "$SUPERVISOR_STATE_DIR" 2>/dev/null; then
      printf '%s\n' "$POOL_WORKER" > "${SUPERVISOR_STATE_DIR}/pool-worker" 2>/dev/null || true
    fi
  fi
fi
[[ "$POOL_WORKER" =~ ^[A-Za-z0-9_-]{1,48}$ ]] || die "Invalid worker name: '$POOL_WORKER'"

# --------------------- Provision ark & bridge ----------------------------

download_file() {
  local url="$1" dest="$2"
  if command -v curl >/dev/null 2>&1; then
    curl -fsSL --retry 3 --connect-timeout 15 -o "$dest" "$url"
  elif command -v wget >/dev/null 2>&1; then
    wget -q --tries=3 --timeout=15 -O "$dest" "$url"
  else
    die "Neither curl nor wget is available to download ${url}"
  fi
}

ensure_ark_binary() {
  if [[ -x "$MINER" && "$UPDATE_MINER" -eq 0 ]]; then
    return 0
  fi
  command -v tar >/dev/null 2>&1 || die "tar is required to extract ark archive"

  local tmp_dir archive found found_dir so_file magic dest_dir
  dest_dir="${SCRIPT_DIR:-/}"
  tmp_dir="$(mktemp -d "${TMPDIR:-/tmp}/${APP_NAME}-ark-XXXXXX")"
  archive="${tmp_dir}/ark.tar.gz"
  log "Downloading ark from ${ARK_URL}"
  if ! download_file "$ARK_URL" "$archive"; then
    rm -rf "$tmp_dir"
    die "Failed to download ark from ${ARK_URL}"
  fi
  if ! tar -xzf "$archive" -C "$tmp_dir"; then
    rm -rf "$tmp_dir"
    die "Failed to extract ${archive}"
  fi

  found="$(find "$tmp_dir" -type f -name 'ark' | head -n 1 || true)"
  if [[ -z "$found" ]]; then
    rm -rf "$tmp_dir"
    die "Could not find 'ark' binary inside downloaded archive"
  fi

  magic="$(od -An -tx1 -N4 "$found" 2>/dev/null | tr -d ' \n' || true)"
  if [[ -n "$magic" && "$magic" != "7f454c46" ]]; then
    rm -rf "$tmp_dir"
    die "Downloaded 'ark' is not a valid Linux ELF binary (magic=${magic})"
  fi

  install -m 0755 "$found" "${MINER}.tmp"
  mv -f "${MINER}.tmp" "$MINER"

  found_dir="$(dirname -- "$found")"
  while IFS= read -r -d '' so_file; do
    cp -af "$so_file" "${dest_dir}/"
  done < <(find "$found_dir" -maxdepth 1 \( -type f -o -type l \) -name '*.so*' -print0 2>/dev/null)

  rm -rf "$tmp_dir"
  log "Installed ark binary: ${MINER}"
}

ensure_bridge_script() {
  [[ "$MODE" == relay ]] || return 0
  command -v python3 >/dev/null 2>&1 || die "python3 is required for relay mode"
  if [[ -f "$BRIDGE" && "$KEEP_BRIDGE" -eq 1 ]]; then
    return 0
  fi
  if [[ -f "$BRIDGE" ]] && grep -Fq "# BRIDGE_VERSION=${BRIDGE_VERSION}" "$BRIDGE" 2>/dev/null; then
    return 0
  fi

  local tmp
  tmp="$(mktemp "${BRIDGE}.XXXXXX")"
  cat > "$tmp" <<'PYEOF'
#!/usr/bin/env python3
# BRIDGE_VERSION=bakukeju-bridge-2
"""TCP/SOCKS5 <-> WebSocket bridge for Cloudflare AFKPool/Stratum relay."""

import argparse
import base64
import hashlib
import json
import os
import re
import signal
import socket
import ssl
import struct
import sys
import threading
import time

WS_GUID = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"
MAX_FRAME_BYTES = 8 * 1024 * 1024
MAX_HTTP_HEADER_BYTES = 64 * 1024
SOCKS5_HANDSHAKE_TIMEOUT = 10.0


def log(message):
    print(f"[{time.strftime('%F %T')}] [bridge] {message}", flush=True)


def log_error(message):
    print(f"[{time.strftime('%F %T')}] [bridge] ERROR: {message}", file=sys.stderr, flush=True)


class ConnectionClosed(Exception):
    pass


class ProtocolError(Exception):
    pass


def parse_target(value):
    text = value.strip()
    scheme = None
    m_scheme = re.match(r"^([a-zA-Z][a-zA-Z0-9+.-]*)://(.*)$", text)
    if m_scheme:
        scheme = m_scheme.group(1).lower()
        text = m_scheme.group(2)

    m = re.match(r"^(\[[^\]]+\]|[^:/]+):(\d+)$", text)
    if not m:
        raise argparse.ArgumentTypeError(f"expected host:port or <scheme>://host:port, got {value!r}")

    host = m.group(1)
    port = int(m.group(2))
    if host.startswith("[") and host.endswith("]"):
        host = host[1:-1]
    if not host or not 1 <= port <= 65535:
        raise argparse.ArgumentTypeError(f"invalid target {value!r}")
    return host, port, scheme


def parse_listen(value):
    text = value.strip()
    if text.isdigit():
        text = f"127.0.0.1:{text}"
    m = re.match(r"^(\[[^\]]+\]|[^:]+):(\d+)$", text)
    if not m:
        raise argparse.ArgumentTypeError(f"expected host:port, got {value!r}")
    host = m.group(1)
    port = int(m.group(2))
    if host.startswith("[") and host.endswith("]"):
        host = host[1:-1]
    if not host or not 1 <= port <= 65535:
        raise argparse.ArgumentTypeError(f"invalid listen address {value!r}")
    return host, port


def parse_ws_url(value):
    m = re.match(r"^(ws|wss)://(\[[^\]]+\]|[^:/]+)(?::(\d+))?(/[^\s]*)?$", value.strip(), re.IGNORECASE)
    if not m:
        raise argparse.ArgumentTypeError(f"invalid WebSocket URL {value!r}")
    scheme = m.group(1).lower()
    host = m.group(2)
    if host.startswith("[") and host.endswith("]"):
        host = host[1:-1]
    port = int(m.group(3)) if m.group(3) else (443 if scheme == "wss" else 80)
    path = m.group(4) or "/"
    if not 1 <= port <= 65535:
        raise argparse.ArgumentTypeError(f"invalid port in {value!r}")
    return scheme, host, port, path


def resolve_worker_tls(mode, target_scheme):
    if mode == "on":
        return True
    if mode == "off":
        return False
    if target_scheme and (
        target_scheme.endswith("+tls")
        or target_scheme.endswith("+ssl")
        or target_scheme in ("tls", "ssl")
    ):
        return False
    return None


def add_query(url, key, value):
    return f"{url}{'&' if '?' in url else '?'}{key}={value}"


def close_socket(sock, shutdown=False):
    if sock is None:
        return
    if shutdown:
        try:
            sock.shutdown(socket.SHUT_RDWR)
        except OSError:
            pass
    try:
        sock.close()
    except OSError:
        pass


def recv_exact_sock(sock, count):
    buf = bytearray()
    while len(buf) < count:
        chunk = sock.recv(count - len(buf))
        if not chunk:
            raise ConnectionClosed("client closed socket during handshake")
        buf.extend(chunk)
    return bytes(buf)


class WSConn:
    def __init__(self, sock, initial=b""):
        self.sock = sock
        self.buffer = bytearray(initial)
        self.send_lock = threading.Lock()

    def _recv_exact(self, count):
        while len(self.buffer) < count:
            try:
                chunk = self.sock.recv(max(4096, count - len(self.buffer)))
            except ssl.SSLError as exc:
                raise ConnectionError(f"TLS read failed: {exc}") from exc
            if not chunk:
                raise ConnectionClosed("WebSocket closed by peer")
            self.buffer.extend(chunk)
        result = bytes(self.buffer[:count])
        del self.buffer[:count]
        return result

    def _read_frame(self):
        first, second = self._recv_exact(2)
        fin = bool(first & 0x80)
        if first & 0x70:
            raise ProtocolError("reserved WebSocket bits are set")
        opcode = first & 0x0F
        masked = bool(second & 0x80)
        length = second & 0x7F
        if length == 126:
            length = struct.unpack(">H", self._recv_exact(2))[0]
        elif length == 127:
            length = struct.unpack(">Q", self._recv_exact(8))[0]
            if length & (1 << 63):
                raise ProtocolError("invalid WebSocket payload length")
        if length > MAX_FRAME_BYTES:
            raise ProtocolError(f"WebSocket frame too large ({length} bytes)")
        if opcode >= 0x8 and (not fin or length > 125):
            raise ProtocolError("invalid control frame")
        mask = self._recv_exact(4) if masked else None
        payload = self._recv_exact(length) if length else b""
        if mask:
            payload = bytes(b ^ mask[i & 3] for i, b in enumerate(payload))
        return fin, opcode, payload

    def recv_message(self):
        fragments = []
        message_opcode = None
        total = 0
        while True:
            fin, opcode, payload = self._read_frame()
            if opcode == 0x9:
                self.send_frame(payload, 0xA)
                continue
            if opcode == 0xA:
                continue
            if opcode == 0x8:
                code = struct.unpack(">H", payload[:2])[0] if len(payload) >= 2 else None
                reason = payload[2:].decode("utf-8", "replace") if len(payload) > 2 else ""
                try:
                    self.send_frame(payload[:125], 0x8)
                except Exception:
                    pass
                raise ConnectionClosed(f"WebSocket closed (code={code}, reason={reason!r})")
            if opcode in (0x1, 0x2):
                if message_opcode is not None:
                    raise ProtocolError("unexpected new data frame during fragmentation")
                message_opcode = opcode
                fragments = [payload]
                total = len(payload)
            elif opcode == 0x0:
                if message_opcode is None:
                    raise ProtocolError("unexpected continuation frame")
                fragments.append(payload)
                total += len(payload)
                if total > MAX_FRAME_BYTES:
                    raise ProtocolError("WebSocket message too large")
            else:
                raise ProtocolError(f"unsupported opcode 0x{opcode:x}")
            if fin:
                return message_opcode, b"".join(fragments)

    def send_frame(self, payload, opcode=0x2):
        if isinstance(payload, str):
            payload = payload.encode("utf-8")
        length = len(payload)
        header = bytearray([0x80 | opcode])
        if length < 126:
            header.append(0x80 | length)
        elif length <= 0xFFFF:
            header.append(0x80 | 126)
            header.extend(struct.pack(">H", length))
        else:
            header.append(0x80 | 127)
            header.extend(struct.pack(">Q", length))
        mask = os.urandom(4)
        header.extend(mask)
        masked = bytes(b ^ mask[i & 3] for i, b in enumerate(payload))
        with self.send_lock:
            self.sock.sendall(bytes(header) + masked)

    def send_binary(self, payload):
        self.send_frame(payload, 0x2)

    def close(self):
        try:
            self.send_frame(b"", 0x8)
        except Exception:
            pass
        close_socket(self.sock)


def ws_connect(relay_url, target_host, target_port, connect_timeout=10.0, insecure=False, worker_tls=None):
    scheme, host, port, path = parse_ws_url(relay_url)
    raw = socket.create_connection((host, port), timeout=connect_timeout)
    for opt in ((socket.IPPROTO_TCP, socket.TCP_NODELAY, 1), (socket.SOL_SOCKET, socket.SO_KEEPALIVE, 1)):
        try:
            raw.setsockopt(*opt)
        except OSError:
            pass

    if scheme == "wss":
        ctx = ssl.create_default_context()
        if insecure:
            ctx.check_hostname = False
            ctx.verify_mode = ssl.CERT_NONE
        try:
            sock = ctx.wrap_socket(raw, server_hostname=host)
        except Exception:
            close_socket(raw)
            raise
    else:
        sock = raw

    try:
        key = base64.b64encode(os.urandom(16)).decode("ascii")
        host_hdr = f"[{host}]" if ":" in host and not host.startswith("[") else host
        if port not in (80, 443):
            host_hdr = f"{host_hdr}:{port}"
        req = (
            f"GET {path} HTTP/1.1\r\n"
            f"Host: {host_hdr}\r\n"
            f"Upgrade: websocket\r\n"
            f"Connection: Upgrade\r\n"
            f"Sec-WebSocket-Key: {key}\r\n"
            f"Sec-WebSocket-Version: 13\r\n"
            f"User-Agent: bakukeju-cf-relay/2.0\r\n\r\n"
        )
        sock.sendall(req.encode("ascii"))

        resp = bytearray()
        while b"\r\n\r\n" not in resp:
            chunk = sock.recv(4096)
            if not chunk:
                raise ConnectionError("WebSocket handshake closed prematurely")
            resp.extend(chunk)
            if len(resp) > MAX_HTTP_HEADER_BYTES:
                raise ConnectionError("WebSocket response headers too large")

        hdr_bytes, leftover = bytes(resp).split(b"\r\n\r\n", 1)
        lines = hdr_bytes.split(b"\r\n")
        status_line = lines[0].decode("latin-1", "replace")
        if " 101 " not in f"{status_line} ":
            raise ConnectionError(f"WebSocket rejected: {status_line} {leftover.decode('latin-1', 'replace').strip()}".strip())

        headers = {}
        for line in lines[1:]:
            if b":" in line:
                k, v = line.split(b":", 1)
                headers[k.decode("latin-1").strip().lower()] = v.decode("latin-1").strip()
        expected = base64.b64encode(hashlib.sha1((key + WS_GUID).encode("ascii")).digest()).decode("ascii")
        if headers.get("sec-websocket-accept") != expected:
            raise ConnectionError("bad Sec-WebSocket-Accept")

        conn = WSConn(sock, initial=leftover)
        hs = {"host": target_host, "port": target_port}
        if worker_tls is not None:
            hs["tls"] = worker_tls
        conn.send_frame(json.dumps(hs, separators=(",", ":")).encode("utf-8"), 0x1)
        return conn
    except Exception:
        close_socket(sock)
        raise


def socks5_handshake(client_sock):
    client_sock.settimeout(SOCKS5_HANDSHAKE_TIMEOUT)
    try:
        ver, nmethods = recv_exact_sock(client_sock, 2)
        if ver != 0x05:
            raise ProtocolError(f"unsupported SOCKS version {ver}")
        methods = recv_exact_sock(client_sock, nmethods)
        if 0x00 not in methods:
            client_sock.sendall(b"\x05\xff")
            raise ProtocolError("SOCKS5 client requires auth")
        client_sock.sendall(b"\x05\x00")

        ver, cmd, _rsv, atyp = recv_exact_sock(client_sock, 4)
        if ver != 0x05 or cmd != 0x01:
            client_sock.sendall(b"\x05\x07\x00\x01\x00\x00\x00\x00\x00\x00")
            raise ProtocolError(f"unsupported SOCKS5 request ver={ver} cmd={cmd}")
        if atyp == 0x01:
            dst_host = socket.inet_ntop(socket.AF_INET, recv_exact_sock(client_sock, 4))
        elif atyp == 0x03:
            dst_host = recv_exact_sock(client_sock, recv_exact_sock(client_sock, 1)[0]).decode("utf-8", "strict")
        elif atyp == 0x04:
            dst_host = socket.inet_ntop(socket.AF_INET6, recv_exact_sock(client_sock, 16))
        else:
            client_sock.sendall(b"\x05\x08\x00\x01\x00\x00\x00\x00\x00\x00")
            raise ProtocolError(f"unsupported SOCKS5 atyp 0x{atyp:02x}")
        dst_port = struct.unpack(">H", recv_exact_sock(client_sock, 2))[0]
        return dst_host, dst_port
    finally:
        client_sock.settimeout(None)


def run_check(args):
    target_host, target_port, target_scheme = args.target
    worker_tls = resolve_worker_tls(args.worker_tls, target_scheme)
    url = add_query(args.relay, "probe", "1")
    log(f"checking relay: {args.relay} -> {target_host}:{target_port} (worker_tls={worker_tls})")
    conn = None
    try:
        conn = ws_connect(url, target_host, target_port, args.connect_timeout, args.insecure, worker_tls)
        conn.sock.settimeout(args.check_timeout)
        while True:
            opcode, payload = conn.recv_message()
            if opcode == 0x1:
                text = payload.decode("utf-8", "replace").strip()
                if text == "[RELAY] connected" or text.startswith("[RELAY] connected "):
                    log(f"relay check OK: {text}")
                    return 0
                if text.startswith("[RELAY]"):
                    log_error(f"relay check FAILED: {text}")
                    return 1
                if text:
                    log(f"relay said: {text}")
                continue
            log(f"relay check OK: pool sent {len(payload)} bytes")
            return 0
    except Exception as exc:
        log_error(f"relay check FAILED: {exc}")
        return 1
    finally:
        if conn is not None:
            conn.close()


def handle_client(client_sock, args):
    try:
        peer = client_sock.getpeername()
    except OSError:
        peer = "unknown"
    for opt in ((socket.IPPROTO_TCP, socket.TCP_NODELAY, 1), (socket.SOL_SOCKET, socket.SO_KEEPALIVE, 1)):
        try:
            client_sock.setsockopt(*opt)
        except OSError:
            pass

    if args.socks5:
        try:
            target_host, target_port = socks5_handshake(client_sock)
        except Exception as exc:
            log_error(f"socks5 handshake from {peer} failed: {exc}")
            close_socket(client_sock)
            return
        worker_tls = resolve_worker_tls(args.worker_tls, None)
    else:
        target_host, target_port, target_scheme = args.target
        worker_tls = resolve_worker_tls(args.worker_tls, target_scheme)

    log(f"client {peer} -> {target_host}:{target_port} via {args.relay}")
    conn = None
    last_error = None
    for attempt in range(1, args.retries + 1):
        try:
            conn = ws_connect(args.relay, target_host, target_port, args.connect_timeout, args.insecure, worker_tls)
            conn.sock.settimeout(None)
            break
        except Exception as exc:
            last_error = exc
            log_error(f"relay connect {attempt}/{args.retries} failed: {exc}")
            if attempt < args.retries:
                time.sleep(args.retry_delay)

    if conn is None:
        log_error(f"giving up on {peer}: {last_error}")
        if args.socks5:
            try:
                client_sock.sendall(b"\x05\x01\x00\x01\x00\x00\x00\x00\x00\x00")
            except OSError:
                pass
        close_socket(client_sock)
        return

    if args.socks5:
        try:
            client_sock.sendall(b"\x05\x00\x00\x01\x00\x00\x00\x00\x00\x00")
        except OSError:
            conn.close()
            close_socket(client_sock)
            return

    stop = threading.Event()

    def relay_to_tcp():
        try:
            while not stop.is_set():
                opcode, payload = conn.recv_message()
                if opcode == 0x1:
                    text = payload.decode("utf-8", "replace").strip()
                    if text:
                        log(f"relay: {text}")
                    if text.startswith("[RELAY]"):
                        break
                    continue
                if payload:
                    client_sock.sendall(payload)
        except Exception as exc:
            if not stop.is_set():
                log_error(f"relay -> tcp: {exc}")
        finally:
            stop.set()
            close_socket(conn.sock)
            close_socket(client_sock, shutdown=True)

    t = threading.Thread(target=relay_to_tcp, daemon=True)
    t.start()
    try:
        while not stop.is_set():
            data = client_sock.recv(65536)
            if not data:
                break
            conn.send_binary(data)
    except Exception as exc:
        if not stop.is_set():
            log_error(f"tcp -> relay: {exc}")
    finally:
        stop.set()
        close_socket(client_sock, shutdown=True)
        close_socket(conn.sock)
        t.join(timeout=2)
        log(f"client {peer} closed")


def serve(args):
    host, port = args.listen
    family = socket.AF_INET6 if ":" in host else socket.AF_INET
    listener = socket.socket(family, socket.SOCK_STREAM)
    listener.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    try:
        listener.bind((host, port))
        listener.listen(128)
        listener.settimeout(1.0)
    except OSError:
        close_socket(listener)
        raise

    stop = threading.Event()

    def request_stop(signum, _frame):
        log(f"received signal {signum}; stopping")
        stop.set()
        close_socket(listener)

    signal.signal(signal.SIGINT, request_stop)
    signal.signal(signal.SIGTERM, request_stop)

    if args.socks5:
        log(f"listening (SOCKS5) on {host}:{port} via {args.relay}")
    else:
        log(f"listening on {host}:{port} -> {args.target[0]}:{args.target[1]} via {args.relay}")

    try:
        while not stop.is_set():
            try:
                client_sock, _ = listener.accept()
            except socket.timeout:
                continue
            except OSError:
                if stop.is_set():
                    break
                raise
            threading.Thread(target=handle_client, args=(client_sock, args), daemon=True).start()
    finally:
        close_socket(listener)
        log("stopped")
    return 0


def main():
    p = argparse.ArgumentParser(description="TCP/SOCKS5 <-> WebSocket bridge for AFKPool/Stratum.")
    p.add_argument("--relay", required=True)
    p.add_argument("--target", type=parse_target)
    p.add_argument("--listen", type=parse_listen, default=("127.0.0.1", 29545))
    p.add_argument("--socks5", action="store_true")
    p.add_argument("--worker-tls", choices=("auto", "on", "off"), default="auto")
    p.add_argument("--check", action="store_true")
    p.add_argument("--check-timeout", type=float, default=15.0)
    p.add_argument("--connect-timeout", type=float, default=10.0)
    p.add_argument("--retries", type=int, default=3)
    p.add_argument("--retry-delay", type=float, default=1.0)
    p.add_argument("--insecure", action="store_true")
    args = p.parse_args()

    if not args.socks5 and args.target is None:
        p.error("--target is required unless --socks5 is set")
    if args.check and args.target is None:
        p.error("--target is required for --check")

    try:
        if args.check:
            return run_check(args)
        return serve(args)
    except KeyboardInterrupt:
        return 130
    except Exception as exc:
        log_error(str(exc))
        return 1


if __name__ == "__main__":
    raise SystemExit(main())
PYEOF
  chmod 0755 "$tmp"
  mv -f "$tmp" "$BRIDGE"
  log "Wrote relay bridge: ${BRIDGE}"
}

ensure_ark_binary
ensure_bridge_script

# ------------------------- systemd installation --------------------------

systemd_quote_arg() {
  local value="$1" escaped
  [[ "$value" != *$'\n'* && "$value" != *$'\r'* ]] \
    || die 'Newline characters are not allowed in systemd arguments.'
  escaped="$(printf '%s' "$value" | sed 's/\\/\\\\/g; s/"/\\"/g; s/%/%%/g')"
  printf '"%s"' "$escaped"
}

systemd_path_value() {
  local value="$1"
  value=${value//\\/\\x5c}
  value=${value// /\\x20}
  value=${value//$'\t'/\\x09}
  value=${value//%/%%}
  printf '%s' "$value"
}

systemd_env_quote() {
  local value="$1" escaped
  [[ "$value" != *$'\n'* && "$value" != *$'\r'* ]] \
    || die 'Configuration values must not contain newline characters.'
  escaped="$(printf '%s' "$value" | sed 's/\\/\\\\/g; s/"/\\"/g')"
  printf '"%s"' "$escaped"
}

install_systemd_service() {
  local unit_tmp env_tmp sctl
  has_systemd_manager || die 'No system systemd manager is available; use --foreground instead.'

  sctl="$(find_supervisorctl || true)"
  if [[ -n "$sctl" && -f "$SUPERVISOR_CONFIG" ]]; then
    "$sctl" -c "$SUPERVISOR_CONFIG" stop "$APP_NAME" >/dev/null 2>&1 || true
  fi

  install -d -o root -g root "${SYSTEMD_UNIT_DIR}" "$(dirname -- "$SERVICE_ENV")"
  unit_tmp="$(mktemp)"
  env_tmp="$(mktemp)"
  {
    printf 'ADDRESS=%s\n' "$(systemd_env_quote "$ADDRESS")"
    printf 'ALGO=%s\n' "$(systemd_env_quote "$ALGO")"
    printf 'MODE=%s\n' "$(systemd_env_quote "$MODE")"
    printf 'REGION=%s\n' "$(systemd_env_quote "$REGION")"
    printf 'POOL_URL=%s\n' "$(systemd_env_quote "$POOL_URL")"
    printf 'RELAY_URL=%s\n' "$(systemd_env_quote "$RELAY_URL")"
    printf 'RELAY_TARGET=%s\n' "$(systemd_env_quote "$RELAY_TARGET")"
    printf 'RELAY_LOCAL_PORT=%s\n' "$(systemd_env_quote "$RELAY_LOCAL_PORT")"
    printf 'RELAY_WORKER_TLS=%s\n' "$(systemd_env_quote "$RELAY_WORKER_TLS")"
    printf 'RELAY_CHECK=%s\n' "$(systemd_env_quote "$RELAY_CHECK")"
    printf 'RELAY_CONNECT_TIMEOUT=%s\n' "$(systemd_env_quote "$RELAY_CONNECT_TIMEOUT")"
    printf 'RELAY_CHECK_TIMEOUT=%s\n' "$(systemd_env_quote "$RELAY_CHECK_TIMEOUT")"
    printf 'GPU_MODE=%s\n' "$(systemd_env_quote "$GPU_MODE")"
    printf 'CPU_THREADS=%s\n' "$(systemd_env_quote "$CPU_THREADS")"
    printf 'PIN_ROUTE=%s\n' "$(systemd_env_quote "$PIN_ROUTE")"
    printf 'AUTO_UPDATE=%s\n' "$(systemd_env_quote "$AUTO_UPDATE")"
    printf 'ARK_URL=%s\n' "$(systemd_env_quote "$ARK_URL")"
    printf 'ARK_EXTRA_ARGS=%s\n' "$(systemd_env_quote "$ARK_EXTRA_ARGS")"
    printf 'POOL_WORKER=%s\n' "$(systemd_env_quote "$POOL_WORKER")"
  } > "$env_tmp"

  cat > "$unit_tmp" <<EOF_UNIT
[Unit]
Description=AFKPool Blocknet Miner (${APP_NAME}) with optional WSS relay
Wants=network-online.target
After=network-online.target
StartLimitIntervalSec=300
StartLimitBurst=5

[Service]
Type=simple
User=root
WorkingDirectory=$(systemd_path_value "${SCRIPT_DIR:-/}")
EnvironmentFile=${SERVICE_ENV}
Environment=LANG=C
Environment=LC_ALL=C
ExecStartPre=/bin/sh -c 'sync; echo 3 > /proc/sys/vm/drop_caches 2>/dev/null || true; echo 1 > /proc/sys/vm/compact_memory 2>/dev/null || true'
ExecStart=/bin/bash $(systemd_quote_arg "$SCRIPT_PATH") --service-child
Restart=always
RestartSec=10s
OOMPolicy=continue
LimitNOFILE=65536
KillSignal=SIGINT
KillMode=control-group
TimeoutStopSec=30s
StandardOutput=journal
StandardError=journal

[Install]
WantedBy=multi-user.target
EOF_UNIT

  if ! install -o root -g root -m 0600 "$env_tmp" "$SERVICE_ENV"; then
    rm -f "$unit_tmp" "$env_tmp"
    die "Could not install service environment file: $SERVICE_ENV"
  fi
  if ! install -o root -g root -m 0644 "$unit_tmp" "$SERVICE_FILE"; then
    rm -f "$unit_tmp" "$env_tmp"
    die "Could not install systemd unit: $SERVICE_FILE"
  fi
  rm -f "$unit_tmp" "$env_tmp"

  systemctl daemon-reload
  systemctl enable "$SERVICE_NAME"
  if systemctl is-active --quiet "$SERVICE_NAME"; then
    log "Restarting existing ${SERVICE_NAME} with updated configuration."
    if ! systemctl restart "$SERVICE_NAME"; then
      journalctl -u "$SERVICE_NAME" -n 40 --no-pager >&2 || true
      die "Could not restart ${SERVICE_NAME}."
    fi
  else
    log "Starting and enabling ${SERVICE_NAME} at boot."
    if ! systemctl start "$SERVICE_NAME"; then
      journalctl -u "$SERVICE_NAME" -n 40 --no-pager >&2 || true
      die "Could not start ${SERVICE_NAME}."
    fi
  fi
  log "${SERVICE_NAME} is active. Worker: ${ADDRESS}.${POOL_WORKER}"
  log "Check logs: journalctl -u ${SERVICE_NAME} -f"
}

# ------------------------- Supervisor fallback ---------------------------

supervisor_env_quote() {
  local value="$1" escaped
  [[ "$value" != *$'\n'* && "$value" != *$'\r'* ]] || return 1
  escaped="$(printf '%s' "$value" | sed 's/\\/\\\\/g; s/"/\\"/g; s/%/%%/g')"
  printf '"%s"' "$escaped"
}

supervisor_command_quote() {
  local value="$1" escaped
  escaped="$(printf '%s' "$value" | sed 's/\\/\\\\/g; s/"/\\"/g; s/%/%%/g')"
  printf '"%s"' "$escaped"
}

supervisor_conf_path() {
  printf '%s' "$1" | sed 's/%/%%/g'
}

shell_single_quote() {
  local value="$1"
  value=${value//\'/\'\\\'\'}
  printf "'%s'" "$value"
}

ensure_supervisor() {
  local venv_python
  SUPERVISORD_BIN="${SUPERVISORD_BIN:-$(command -v supervisord 2>/dev/null || true)}"
  SUPERVISORCTL_BIN="${SUPERVISORCTL_BIN:-$(command -v supervisorctl 2>/dev/null || true)}"
  if [[ -x "$SUPERVISORD_BIN" && -x "$SUPERVISORCTL_BIN" ]]; then
    return 0
  fi

  if [[ "$EUID" -eq 0 ]] && command -v apt-get >/dev/null 2>&1; then
    log 'Supervisor is missing; trying apt-get install supervisor.'
    if ! DEBIAN_FRONTEND=noninteractive apt-get install -y supervisor; then
      log 'Refreshing apt indexes and retrying supervisor install.'
      DEBIAN_FRONTEND=noninteractive apt-get update && DEBIAN_FRONTEND=noninteractive apt-get install -y supervisor || true
    fi
  fi

  SUPERVISORD_BIN="$(command -v supervisord 2>/dev/null || true)"
  SUPERVISORCTL_BIN="$(command -v supervisorctl 2>/dev/null || true)"
  if [[ -x "$SUPERVISORD_BIN" && -x "$SUPERVISORCTL_BIN" ]]; then
    return 0
  fi

  command -v python3 >/dev/null 2>&1 || {
    log 'Python 3 is unavailable; cannot install Supervisor into a venv.'
    return 1
  }
  mkdir -p "$SUPERVISOR_STATE_DIR" || return 1
  if [[ ! -x "${SUPERVISOR_VENV}/bin/supervisord" || ! -x "${SUPERVISOR_VENV}/bin/supervisorctl" ]]; then
    log "Installing Supervisor into ${SUPERVISOR_VENV}."
    python3 -m venv "$SUPERVISOR_VENV" || return 1
    venv_python="${SUPERVISOR_VENV}/bin/python"
    "$venv_python" -m pip install --disable-pip-version-check --upgrade supervisor || return 1
  fi
  SUPERVISORD_BIN="${SUPERVISOR_VENV}/bin/supervisord"
  SUPERVISORCTL_BIN="${SUPERVISOR_VENV}/bin/supervisorctl"
  [[ -x "$SUPERVISORD_BIN" && -x "$SUPERVISORCTL_BIN" ]]
}

write_supervisor_runner() {
  local tmp
  tmp="$(mktemp "${SUPERVISOR_RUNNER}.XXXXXX")" || return 1
  {
    printf '#!/usr/bin/env bash\nset -u\nSCRIPT_PATH=%q\nAPP_NAME=%q\n' "$SCRIPT_PATH" "$APP_NAME"
    printf 'MAX_STARTS=%q\nWINDOW_SECONDS=%q\n' "$SUPERVISOR_MAX_STARTS" "$SUPERVISOR_START_WINDOW"
    cat <<'RUNNER_BODY'
start_times=()
child_pid=""
sleep_pid=""
stopping=0

stop_runner() {
  stopping=1
  [[ -n "$child_pid" ]] && kill -TERM "$child_pid" 2>/dev/null || true
  [[ -n "$sleep_pid" ]] && kill -TERM "$sleep_pid" 2>/dev/null || true
}
trap stop_runner INT TERM

prune_start_times() {
  local now ts
  local -a recent=()
  now="$(date +%s)"
  for ts in "${start_times[@]}"; do
    if (( now - ts < WINDOW_SECONDS )); then
      recent+=("$ts")
    fi
  done
  start_times=("${recent[@]}")
}

while :; do
  (( stopping )) && exit 0
  prune_start_times
  if (( ${#start_times[@]} >= MAX_STARTS )); then
    printf '[%s] [%s] Restart limit reached (%s starts in %s seconds); leaving stopped.\n' \
      "$(date '+%F %T')" "$APP_NAME" "$MAX_STARTS" "$WINDOW_SECONDS" >&2
    exit 0
  fi

  started_at="$(date +%s)"
  start_times+=("$started_at")
  printf '[%s] [%s] Launching service child (attempt %s/%s in rolling window).\n' \
    "$(date '+%F %T')" "$APP_NAME" "${#start_times[@]}" "$MAX_STARTS" >&2
  /bin/bash "$SCRIPT_PATH" --service-child &
  child_pid=$!
  wait "$child_pid"
  child_status=$?
  child_pid=""
  (( stopping )) && exit 0

  printf '[%s] [%s] Service child exited with status %s.\n' \
    "$(date '+%F %T')" "$APP_NAME" "$child_status" >&2
  prune_start_times
  if (( ${#start_times[@]} >= MAX_STARTS )); then
    printf '[%s] [%s] Restart limit reached; stopping retries until manually restarted.\n' \
      "$(date '+%F %T')" "$APP_NAME" >&2
    exit 0
  fi

  delay=$((5 * (2 ** (${#start_times[@]} - 1))))
  (( delay > 60 )) && delay=60
  printf '[%s] [%s] Retrying in %s seconds.\n' "$(date '+%F %T')" "$APP_NAME" "$delay" >&2
  sleep "$delay" &
  sleep_pid=$!
  wait "$sleep_pid" || true
  sleep_pid=""
  (( stopping )) && exit 0
done
RUNNER_BODY
  } > "$tmp" || { rm -f "$tmp"; return 1; }
  chmod 700 "$tmp" && mv -f "$tmp" "$SUPERVISOR_RUNNER"
}

write_supervisor_foreground_helper() {
  local tmp
  tmp="$(mktemp "${SUPERVISOR_FOREGROUND_HELPER}.XXXXXX")" || return 1
  {
    printf '#!/usr/bin/env bash\nset -Eeuo pipefail\n'
    printf 'SUPERVISORD_BIN=%q\nSUPERVISOR_CONFIG=%q\n' "$SUPERVISORD_BIN" "$SUPERVISOR_CONFIG"
    cat <<'FOREGROUND_BODY'
# Container PID 1 helper when the container has no init system.
exec "$SUPERVISORD_BIN" -n -c "$SUPERVISOR_CONFIG"
FOREGROUND_BODY
  } > "$tmp" || { rm -f "$tmp"; return 1; }
  chmod 700 "$tmp" && mv -f "$tmp" "$SUPERVISOR_FOREGROUND_HELPER"
}

write_supervisor_boot_helper() {
  local tmp
  tmp="$(mktemp "${SUPERVISOR_BOOT_HELPER}.XXXXXX")" || return 1
  {
    printf '#!/usr/bin/env bash\nset -Eeuo pipefail\n'
    printf 'SUPERVISORD_BIN=%q\nSUPERVISORCTL_BIN=%q\nSUPERVISOR_CONFIG=%q\n' \
      "$SUPERVISORD_BIN" "$SUPERVISORCTL_BIN" "$SUPERVISOR_CONFIG"
    printf 'SUPERVISOR_PIDFILE=%q\nSUPERVISOR_SOCKET=%q\nSTATE_DIR=%q\n' \
      "$SUPERVISOR_PIDFILE" "$SUPERVISOR_SOCKET" "$SUPERVISOR_STATE_DIR"
    cat <<'BOOT_BODY'
mkdir -p "$STATE_DIR"
if "$SUPERVISORCTL_BIN" -c "$SUPERVISOR_CONFIG" pid >/dev/null 2>&1; then
  exit 0
fi
if [[ -f "$SUPERVISOR_PIDFILE" ]]; then
  old_pid="$(cat "$SUPERVISOR_PIDFILE" 2>/dev/null || true)"
  if [[ "$old_pid" =~ ^[0-9]+$ ]] && kill -0 "$old_pid" 2>/dev/null; then
    for _ in {1..50}; do
      "$SUPERVISORCTL_BIN" -c "$SUPERVISOR_CONFIG" pid >/dev/null 2>&1 && exit 0
      sleep 0.2
    done
    printf '[%s] Existing supervisord PID %s is alive but socket is unavailable.\n' \
      "$(date '+%F %T')" "$old_pid" >&2
    exit 1
  fi
  rm -f "$SUPERVISOR_PIDFILE" "$SUPERVISOR_SOCKET"
else
  rm -f "$SUPERVISOR_SOCKET"
fi
"$SUPERVISORD_BIN" -c "$SUPERVISOR_CONFIG"
for _ in {1..50}; do
  "$SUPERVISORCTL_BIN" -c "$SUPERVISOR_CONFIG" pid >/dev/null 2>&1 && exit 0
  sleep 0.2
done
printf '[%s] supervisord did not become ready from boot helper.\n' "$(date '+%F %T')" >&2
exit 1
BOOT_BODY
  } > "$tmp" || { rm -f "$tmp"; return 1; }
  chmod 700 "$tmp" && mv -f "$tmp" "$SUPERVISOR_BOOT_HELPER"
}

cron_is_running() {
  if command -v pgrep >/dev/null 2>&1; then
    pgrep -x cron >/dev/null 2>&1 || pgrep -x crond >/dev/null 2>&1
    return $?
  fi
  ps -eo comm= 2>/dev/null | grep -Eq '^(cron|crond)$'
}

install_cron_package_if_needed() {
  command -v crontab >/dev/null 2>&1 && return 0
  [[ "$EUID" -eq 0 ]] || return 1
  if command -v apt-get >/dev/null 2>&1; then
    DEBIAN_FRONTEND=noninteractive apt-get install -y cron || true
  elif command -v apk >/dev/null 2>&1; then
    apk add --no-cache dcron || true
  elif command -v dnf >/dev/null 2>&1; then
    dnf install -y cronie || true
  elif command -v yum >/dev/null 2>&1; then
    yum install -y cronie || true
  fi
  command -v crontab >/dev/null 2>&1
}

ensure_cron_boot_service() {
  if [[ "$EUID" -eq 0 ]]; then
    if command -v rc-update >/dev/null 2>&1 && command -v rc-service >/dev/null 2>&1; then
      rc-update add crond default >/dev/null 2>&1 || rc-update add cron default >/dev/null 2>&1 || true
      rc-service crond start >/dev/null 2>&1 || rc-service cron start >/dev/null 2>&1 || true
    elif command -v update-rc.d >/dev/null 2>&1; then
      update-rc.d cron defaults >/dev/null 2>&1 || true
      service cron start >/dev/null 2>&1 || cron >/dev/null 2>&1 || true
    elif command -v chkconfig >/dev/null 2>&1; then
      chkconfig crond on >/dev/null 2>&1 || true
      service crond start >/dev/null 2>&1 || crond >/dev/null 2>&1 || true
    elif command -v service >/dev/null 2>&1; then
      service cron start >/dev/null 2>&1 || service crond start >/dev/null 2>&1 || true
    elif command -v cron >/dev/null 2>&1; then
      cron >/dev/null 2>&1 || true
    elif command -v crond >/dev/null 2>&1; then
      crond -b >/dev/null 2>&1 || true
    fi
  fi
  if cron_is_running; then
    log 'Cron daemon is running for @reboot Supervisor startup.'
  else
    log 'WARNING: @reboot crontab registered, but no cron daemon is currently running.'
  fi
}

install_supervisor_boot_hook() {
  local existing tmp boot_line tag
  tag="# ${APP_NAME}-supervisor-boot"
  install_cron_package_if_needed || { log 'No crontab available; skipping @reboot hook.'; return 1; }
  write_supervisor_boot_helper || return 1
  boot_line="@reboot /bin/bash $(shell_single_quote "$SUPERVISOR_BOOT_HELPER") >> $(shell_single_quote "${SUPERVISOR_STATE_DIR}/boot.log") 2>&1 ${tag}"
  existing="$(crontab -l 2>/dev/null || true)"
  tmp="$(mktemp)" || return 1
  {
    if [[ -n "$existing" ]]; then
      printf '%s\n' "$existing" | sed "/${tag}\$/d"
    fi
    printf '%s\n' "$boot_line"
  } > "$tmp"
  if ! crontab "$tmp"; then
    rm -f "$tmp"
    return 1
  fi
  rm -f "$tmp"
  ensure_cron_boot_service
  log "Supervisor boot helper: ${SUPERVISOR_BOOT_HELPER}"
}

supervisor_runtime_fingerprint() {
  local launcher_hash
  launcher_hash="$(sha256sum "$SCRIPT_PATH" | awk '{print $1}')" || return 1
  printf '%s\0' \
    "$ADDRESS" "$ALGO" "$MODE" "$REGION" "$POOL_URL" "$RELAY_URL" \
    "$RELAY_TARGET" "$RELAY_LOCAL_PORT" "$RELAY_WORKER_TLS" "$RELAY_CHECK" \
    "$RELAY_CONNECT_TIMEOUT" "$RELAY_CHECK_TIMEOUT" "$GPU_MODE" \
    "$CPU_THREADS" "$PIN_ROUTE" "$AUTO_UPDATE" "$ARK_URL" \
    "$ARK_EXTRA_ARGS" "$POOL_WORKER" "$SUPERVISOR_MAX_STARTS" \
    "$SUPERVISOR_START_WINDOW" "$launcher_hash" | sha256sum | awk '{print $1}'
}

install_supervisor_service() {
  local ready status_output runtime_hash saved_hash pid_before pid_after
  ensure_supervisor || { log 'Supervisor unavailable and automatic installation failed.'; return 1; }
  mkdir -p "$SUPERVISOR_STATE_DIR" || return 1
  chmod 700 "$SUPERVISOR_STATE_DIR" 2>/dev/null || true
  [[ "$SUPERVISOR_MAX_STARTS" =~ ^[1-9][0-9]*$ ]] || { log 'SUPERVISOR_MAX_STARTS must be positive.'; return 1; }
  [[ "$SUPERVISOR_START_WINDOW" =~ ^[1-9][0-9]*$ ]] || { log 'SUPERVISOR_START_WINDOW must be positive.'; return 1; }
  write_supervisor_runner || return 1

  cat > "$SUPERVISOR_CONFIG" <<EOF_SUPERVISOR
[unix_http_server]
file=$(supervisor_conf_path "$SUPERVISOR_SOCKET")
chmod=0700

[supervisord]
logfile=$(supervisor_conf_path "${SUPERVISOR_STATE_DIR}/supervisord.log")
logfile_maxbytes=10MB
logfile_backups=3
pidfile=$(supervisor_conf_path "$SUPERVISOR_PIDFILE")
childlogdir=$(supervisor_conf_path "$SUPERVISOR_STATE_DIR")
nodaemon=false

[rpcinterface:supervisor]
supervisor.rpcinterface_factory=supervisor.rpcinterface:make_main_rpcinterface

[supervisorctl]
serverurl=unix://$(supervisor_conf_path "$SUPERVISOR_SOCKET")

[program:${APP_NAME}]
command=/bin/bash $(supervisor_command_quote "$SUPERVISOR_RUNNER")
directory=$(supervisor_conf_path "${SCRIPT_DIR:-/}")
autostart=true
autorestart=unexpected
exitcodes=0
startsecs=5
startretries=5
stopsignal=INT
stopwaitsecs=45
stopasgroup=true
killasgroup=true
stdout_logfile=$(supervisor_conf_path "${SUPERVISOR_STATE_DIR}/${APP_NAME}.log")
stdout_logfile_maxbytes=10MB
stdout_logfile_backups=3
stderr_logfile=$(supervisor_conf_path "${SUPERVISOR_STATE_DIR}/${APP_NAME}-error.log")
stderr_logfile_maxbytes=10MB
stderr_logfile_backups=3
redirect_stderr=false
environment=ADDRESS=$(supervisor_env_quote "$ADDRESS"),ALGO=$(supervisor_env_quote "$ALGO"),MODE=$(supervisor_env_quote "$MODE"),REGION=$(supervisor_env_quote "$REGION"),POOL_URL=$(supervisor_env_quote "$POOL_URL"),RELAY_URL=$(supervisor_env_quote "$RELAY_URL"),RELAY_TARGET=$(supervisor_env_quote "$RELAY_TARGET"),RELAY_LOCAL_PORT=$(supervisor_env_quote "$RELAY_LOCAL_PORT"),RELAY_WORKER_TLS=$(supervisor_env_quote "$RELAY_WORKER_TLS"),RELAY_CHECK=$(supervisor_env_quote "$RELAY_CHECK"),RELAY_CONNECT_TIMEOUT=$(supervisor_env_quote "$RELAY_CONNECT_TIMEOUT"),RELAY_CHECK_TIMEOUT=$(supervisor_env_quote "$RELAY_CHECK_TIMEOUT"),GPU_MODE=$(supervisor_env_quote "$GPU_MODE"),CPU_THREADS=$(supervisor_env_quote "$CPU_THREADS"),PIN_ROUTE=$(supervisor_env_quote "$PIN_ROUTE"),AUTO_UPDATE=$(supervisor_env_quote "$AUTO_UPDATE"),ARK_URL=$(supervisor_env_quote "$ARK_URL"),ARK_EXTRA_ARGS=$(supervisor_env_quote "$ARK_EXTRA_ARGS"),POOL_WORKER=$(supervisor_env_quote "$POOL_WORKER")
EOF_SUPERVISOR

  if ! "$SUPERVISORCTL_BIN" -c "$SUPERVISOR_CONFIG" pid >/dev/null 2>&1; then
    if [[ -f "$SUPERVISOR_PIDFILE" ]]; then
      local old_pid
      old_pid="$(cat "$SUPERVISOR_PIDFILE" 2>/dev/null || true)"
      if [[ "$old_pid" =~ ^[0-9]+$ ]] && kill -0 "$old_pid" 2>/dev/null; then
        log 'Supervisor appears to be starting; waiting for control socket.'
      else
        rm -f "$SUPERVISOR_PIDFILE" "$SUPERVISOR_SOCKET"
      fi
    else
      rm -f "$SUPERVISOR_SOCKET"
    fi
    "$SUPERVISORD_BIN" -c "$SUPERVISOR_CONFIG" || return 1
  fi

  ready=0
  for ((attempt=0; attempt<50; attempt++)); do
    if "$SUPERVISORCTL_BIN" -c "$SUPERVISOR_CONFIG" pid >/dev/null 2>&1; then
      ready=1
      break
    fi
    sleep 0.2
  done
  if (( ready == 0 )); then
    log 'Supervisor control socket did not become ready. Recent log:'
    tail -n 40 "${SUPERVISOR_STATE_DIR}/supervisord.log" >&2 2>/dev/null || true
    return 1
  fi

  pid_before="$("$SUPERVISORCTL_BIN" -c "$SUPERVISOR_CONFIG" pid "$APP_NAME" 2>/dev/null || true)"
  "$SUPERVISORCTL_BIN" -c "$SUPERVISOR_CONFIG" reread || return 1
  "$SUPERVISORCTL_BIN" -c "$SUPERVISOR_CONFIG" update || return 1

  runtime_hash="$(supervisor_runtime_fingerprint)"
  saved_hash="$(cat "$SUPERVISOR_CONFIG_HASH" 2>/dev/null || true)"
  status_output="$("$SUPERVISORCTL_BIN" -c "$SUPERVISOR_CONFIG" status "$APP_NAME" 2>/dev/null || true)"

  if [[ "$status_output" == *RUNNING* || "$status_output" == *STARTING* ]]; then
    if [[ "$runtime_hash" == "$saved_hash" ]]; then
      log 'Supervisor configuration is unchanged; leaving running process untouched.'
    else
      pid_after="$("$SUPERVISORCTL_BIN" -c "$SUPERVISOR_CONFIG" pid "$APP_NAME" 2>/dev/null || true)"
      if [[ -n "$pid_before" && -n "$pid_after" && "$pid_before" != "$pid_after" ]]; then
        log "Supervisor update already restarted ${APP_NAME} with new settings."
      elif [[ -z "$pid_before" && -n "$pid_after" ]]; then
        log "Supervisor started ${APP_NAME} with new settings."
      else
        log "Runtime settings changed; restarting ${APP_NAME}."
        if ! "$SUPERVISORCTL_BIN" -c "$SUPERVISOR_CONFIG" restart "$APP_NAME"; then
          "$SUPERVISORCTL_BIN" -c "$SUPERVISOR_CONFIG" tail "$APP_NAME" 50 >&2 2>/dev/null || true
          return 1
        fi
      fi
    fi
  else
    if ! "$SUPERVISORCTL_BIN" -c "$SUPERVISOR_CONFIG" start "$APP_NAME"; then
      "$SUPERVISORCTL_BIN" -c "$SUPERVISOR_CONFIG" tail "$APP_NAME" 50 >&2 2>/dev/null || true
      return 1
    fi
  fi

  printf '%s\n' "$runtime_hash" > "${SUPERVISOR_CONFIG_HASH}.tmp"
  mv -f "${SUPERVISOR_CONFIG_HASH}.tmp" "$SUPERVISOR_CONFIG_HASH"

  log "Supervisor is managing ${APP_NAME}. Worker: ${ADDRESS}.${POOL_WORKER}"
  log "Status: ${SUPERVISORCTL_BIN} -c '${SUPERVISOR_CONFIG}' status"
  log "Logs:   ${SUPERVISOR_STATE_DIR}/${APP_NAME}.log"
  write_supervisor_foreground_helper && log "Container PID 1 helper: ${SUPERVISOR_FOREGROUND_HELPER}" || true
  install_supervisor_boot_hook || log 'WARNING: Automatic reboot startup was not fully registered.'
}

# Prefer systemd; only fall back to Supervisor if systemd is absent/unavailable.
if (( SERVICE_CHILD == 0 && FOREGROUND == 0 )); then
  if has_systemd_manager; then
    install_systemd_service
    exit 0
  fi
  log 'System systemd manager unavailable (or not root); falling back to private Supervisor.'
  if install_supervisor_service; then
    exit 0
  fi
  die 'Could not configure Supervisor. Install Supervisor manually or run with --foreground.'
fi

# --------------------- Foreground / Service Child ------------------------

cleanup() {
  if [[ -n "$MINER_PID" ]] && kill -0 "$MINER_PID" 2>/dev/null; then
    log 'Stopping ark miner.'
    kill -TERM "$MINER_PID" 2>/dev/null || true
    wait "$MINER_PID" 2>/dev/null || true
  fi
  MINER_PID=""
  if [[ -n "$BRIDGE_PID" ]] && kill -0 "$BRIDGE_PID" 2>/dev/null; then
    log 'Stopping relay bridge.'
    kill -TERM "$BRIDGE_PID" 2>/dev/null || true
    wait "$BRIDGE_PID" 2>/dev/null || true
  fi
  BRIDGE_PID=""
  if [[ -n "$TMP_HOSTS" && -f "$TMP_HOSTS" ]]; then
    rm -f "$TMP_HOSTS" 2>/dev/null || true
  fi
  TMP_HOSTS=""
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

EFFECTIVE_POOL="$POOL_URL"
TARGET_HOST=""
TARGET_PORT=""
UNSHARE_FLAGS=()

if [[ "$MODE" == relay ]]; then
  TARGET_HOST="${RELAY_TARGET%:*}"
  TARGET_HOST="${TARGET_HOST#[}"
  TARGET_HOST="${TARGET_HOST%]}"
  TARGET_PORT="${RELAY_TARGET##*:}"

  command -v unshare >/dev/null 2>&1 \
    || die "'unshare' (util-linux) is required in relay mode for zero-OS-edit TLS SNI routing."

  if [[ "$EUID" -eq 0 ]]; then
    UNSHARE_FLAGS=(-m)
  else
    UNSHARE_FLAGS=(-r -m)
  fi

  if ! unshare "${UNSHARE_FLAGS[@]}" -- /bin/true 2>/dev/null; then
    die "unshare ${UNSHARE_FLAGS[*]} is blocked by this kernel/container (AppArmor userns or seccomp). Run as root, grant CAP_SYS_ADMIN, or use --mode direct."
  fi

  if [[ "$RELAY_CHECK" == 1 ]]; then
    log "Checking relay path: ${RELAY_URL} -> tls://${TARGET_HOST}:${TARGET_PORT} (worker-tls=${RELAY_WORKER_TLS})"
    python3 -u "$BRIDGE" --check \
      --relay "$RELAY_URL" \
      --target "tls://${TARGET_HOST}:${TARGET_PORT}" \
      --worker-tls "$RELAY_WORKER_TLS" \
      --connect-timeout "$RELAY_CONNECT_TIMEOUT" \
      --check-timeout "$RELAY_CHECK_TIMEOUT" \
      || die 'Relay health check failed. Verify Worker URL/deployment or pass --no-check.'
  fi

  : > "$BRIDGE_LOG"
  log "Starting local relay listener on 127.0.0.1:${RELAY_LOCAL_PORT}."
  python3 -u "$BRIDGE" \
    --listen "127.0.0.1:${RELAY_LOCAL_PORT}" \
    --relay "$RELAY_URL" \
    --target "tls://${TARGET_HOST}:${TARGET_PORT}" \
    --worker-tls "$RELAY_WORKER_TLS" \
    --connect-timeout "$RELAY_CONNECT_TIMEOUT" \
    >> "$BRIDGE_LOG" 2>&1 &
  BRIDGE_PID=$!

  ready=0
  for ((attempt=0; attempt<50; attempt++)); do
    if grep -Fq "listening on 127.0.0.1:${RELAY_LOCAL_PORT}" "$BRIDGE_LOG"; then
      ready=1
      break
    fi
    if ! kill -0 "$BRIDGE_PID" 2>/dev/null; then
      break
    fi
    sleep 0.2
  done
  if (( ready == 0 )); then
    log 'Relay bridge did not become ready. Recent bridge log:'
    tail -n 30 "$BRIDGE_LOG" >&2 || true
    die 'Relay bridge startup failed.'
  fi

  TMP_HOSTS="$(mktemp "${TMPDIR:-/tmp}/${APP_NAME}-hosts-XXXXXX")"
  chmod 0644 "$TMP_HOSTS"
  [[ -r /etc/hosts ]] && cat /etc/hosts > "$TMP_HOSTS" || true
  printf '\n127.0.0.1 %s\n' "$TARGET_HOST" >> "$TMP_HOSTS"

  EFFECTIVE_POOL="tls://${TARGET_HOST}:${RELAY_LOCAL_PORT}"
fi

USER_SPEC="${ADDRESS}.${POOL_WORKER}"
MINER_ARGS=(
  -a "$ALGO"
  -o "$EFFECTIVE_POOL"
  -u "$USER_SPEC"
)

if [[ "$MODE" == relay && "$PIN_ROUTE" == 1 ]]; then
  MINER_ARGS+=(--pin-route)
fi

if [[ "$GPU_MODE" == off ]]; then
  MINER_ARGS+=(--no-gpu)
elif [[ "$GPU_MODE" == auto ]]; then
  if ! has_nvidia_gpu; then
    log 'No NVIDIA GPU/libcuda detected; enabling --no-gpu (CPU mining).'
    MINER_ARGS+=(--no-gpu)
  fi
fi

[[ -n "$CPU_THREADS" ]] && MINER_ARGS+=(-t "$CPU_THREADS")
[[ "$AUTO_UPDATE" == 0 ]] && MINER_ARGS+=(--no-auto-update)

if [[ -n "$ARK_EXTRA_ARGS" ]]; then
  read -r -a EXTRA_ARR <<< "$ARK_EXTRA_ARGS"
  MINER_ARGS+=("${EXTRA_ARR[@]}")
fi

log "Starting ark (${APP_NAME})."
if [[ "$MODE" == relay ]]; then
  log "Relay endpoint : ${RELAY_URL} -> ${TARGET_HOST}:${TARGET_PORT}"
  log "Miner target   : ${EFFECTIVE_POOL} (scoped ${TARGET_HOST} -> 127.0.0.1)"
  log "Bridge log     : ${BRIDGE_LOG}"
else
  log "Direct target  : ${EFFECTIVE_POOL}"
fi
log "Account        : ${USER_SPEC}"
log "Command        : ${MINER} ${MINER_ARGS[*]}"

if [[ "$MODE" == relay ]]; then
  unshare "${UNSHARE_FLAGS[@]}" -- /bin/sh -c \
    'mount --bind "$1" /etc/hosts && shift && exec "$@"' \
    "${APP_NAME}-ns" "$TMP_HOSTS" "$MINER" "${MINER_ARGS[@]}" &
  MINER_PID=$!
else
  "$MINER" "${MINER_ARGS[@]}" &
  MINER_PID=$!
fi

if [[ "$MODE" == relay ]]; then
  while kill -0 "$MINER_PID" 2>/dev/null; do
    if ! kill -0 "$BRIDGE_PID" 2>/dev/null; then
      log 'Relay bridge exited unexpectedly; stopping ark so the service manager restarts both.'
      kill -TERM "$MINER_PID" 2>/dev/null || true
      wait "$MINER_PID" 2>/dev/null || true
      MINER_PID=""
      die 'Relay bridge exited unexpectedly.'
    fi
    sleep 1
  done
fi

miner_status=0
wait "$MINER_PID" || miner_status=$?
MINER_PID=""
exit "$miner_status"
