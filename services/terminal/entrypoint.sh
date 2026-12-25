#!/usr/bin/env bash
# Debian Web Terminal entrypoint. It runs as root under tini.
#
# 1. Checks PORT, USERNAME, PASSWORD and TERMINAL_FONT_SIZE. No value fails
#    the deploy: invalid ports, login names and font sizes fall back to the
#    defaults with a warning, and without a usable password (12-256 bytes,
#    one line) the login is locked with a random password nobody knows. This
#    template never serves an open shell.
# 2. Creates /home/debian on the Railway volume on first boot.
# 3. Writes the nginx config: basic auth on $PORT, an unauthenticated /healthz,
#    and a WebSocket proxy to ttyd. ttyd listens on loopback only.
# 4. Starts ttyd as user "debian" and nginx, then supervises both: one
#    that exits, and a ttyd that hangs, is started again without ending the shells. Railway
#    keeps calling /healthz on a live deploy and restarts the container when it
#    fails, so busy programs must not make it fail: when memory runs out, the
#    largest one is closed (guard_memory).
set -Eeuo pipefail

readonly LINUX_USER="debian"
readonly HOME_DIR="/home/${LINUX_USER}"
readonly TTYD_PORT="7681"
readonly AUTH_HEADER="X-WebAuth-User"
readonly CONFIG_DIR="/etc/debian-terminal"
readonly HTPASSWD_FILE="/etc/nginx/terminal.htpasswd"
readonly STATE_DIR="/var/log/debian-terminal"
readonly APT_LIST_FILE="${HOME_DIR}/.config/debian-terminal/apt-packages"
readonly MIN_PASSWORD_LENGTH=12
readonly MAX_PASSWORD_BYTES=256
readonly DEFAULT_PORT=8080
readonly DEFAULT_USERNAME="debian"
readonly DEFAULT_FONT_SIZE=15
readonly RUN_DIR="/run/web-terminal"
readonly RESTART_WINDOW=60
readonly MAX_RESTARTS=10
readonly TTYD_CHECK_INTERVAL=30
readonly TTYD_MAX_FAILURES=6
readonly PRESSURE_FILE="/sys/fs/cgroup/memory.pressure"
readonly PRESSURE_LIMIT=5
readonly STALL_MIN_US=100000 # 5 % of the 2 s between checks
readonly PRESSURE_MAX_CHECKS=2
readonly APP_CHECK_INTERVAL=2
readonly APP_OOM_SCORE=500
readonly APP_MIN_PAGES=4096 # 16 MiB in 4 KiB pages

TTYD_PID=""
NGINX_PID=""
WATCH_PID=""
GUARD_PID=""
LOGIN_LOCKED="false"

log() { printf '[debian-terminal] %s\n' "$*" >&2; }
die() { log "ERROR: $*"; exit 1; }

is_true() {
  case "${1,,}" in
    1 | true | yes | on) return 0 ;;
    *) return 1 ;;
  esac
}

as_user() {
  setpriv --reuid="$LINUX_USER" --regid="$LINUX_USER" --init-groups -- "$@"
}

# A start that exits on a variable value restart-loops until the healthcheck
# times out, and Railway counts the deploy as failed. Unusable values are
# replaced by safe ones with a warning instead.
lock_login() {
  log "WARNING: $* The login is locked with a random password nobody knows. Set PASSWORD (${MIN_PASSWORD_LENGTH}-${MAX_PASSWORD_BYTES} characters, one line) in the service Variables and redeploy."
  PASSWORD="$(openssl rand -hex 32)"
  LOGIN_LOCKED="true"
}

validate_settings() {
  PORT="${PORT:-$DEFAULT_PORT}"
  if [[ ! "$PORT" =~ ^[1-9][0-9]{0,4}$ ]] || (( PORT > 65535 )); then
    log "WARNING: PORT must be a number between 1 and 65535 (got '${PORT:0:32}'). Using ${DEFAULT_PORT}."
    PORT="$DEFAULT_PORT"
  elif (( PORT == TTYD_PORT )); then
    log "WARNING: PORT ${TTYD_PORT} is reserved for the internal ttyd listener. Using ${DEFAULT_PORT}."
    PORT="$DEFAULT_PORT"
  fi

  USERNAME="${USERNAME:-$DEFAULT_USERNAME}"
  if [[ ! "$USERNAME" =~ ^[A-Za-z0-9._-]{1,64}$ ]]; then
    log "WARNING: USERNAME may only contain letters, digits, '.', '_' and '-' (1-64 characters). Signing in as '${DEFAULT_USERNAME}' instead."
    USERNAME="$DEFAULT_USERNAME"
  fi

  PASSWORD="${PASSWORD:-}"
  if (( ${#PASSWORD} < MIN_PASSWORD_LENGTH )); then
    lock_login "PASSWORD is empty or shorter than ${MIN_PASSWORD_LENGTH} characters."
  elif [[ "$PASSWORD" == *$'\n'* ]]; then
    lock_login "PASSWORD must be a single line."
  # openssl passwd silently truncates input longer than 256 bytes; count bytes, not characters.
  elif (( $(printf '%s' "$PASSWORD" | wc -c) > MAX_PASSWORD_BYTES )); then
    lock_login "PASSWORD is longer than ${MAX_PASSWORD_BYTES} bytes."
  fi

  TERMINAL_FONT_SIZE="${TERMINAL_FONT_SIZE:-$DEFAULT_FONT_SIZE}"
  if [[ ! "$TERMINAL_FONT_SIZE" =~ ^[1-9][0-9]?$ ]] || (( TERMINAL_FONT_SIZE < 8 || TERMINAL_FONT_SIZE > 40 )); then
    log "WARNING: TERMINAL_FONT_SIZE must be a number between 8 and 40 (got '${TERMINAL_FONT_SIZE:0:32}'). Using ${DEFAULT_FONT_SIZE}."
    TERMINAL_FONT_SIZE="$DEFAULT_FONT_SIZE"
  fi

  if is_true "${TERMINAL_TMUX:-true}"; then
    export TERMINAL_TMUX="true"
  else
    export TERMINAL_TMUX="false"
  fi
}

prepare_home() {
  if ! mountpoint -q /home; then
    log "WARNING: /home is not a mounted volume. Files will be lost on every redeploy."
  fi

  if [[ ! -d "$HOME_DIR" ]]; then
    log "First boot: creating ${HOME_DIR}."
    install -d -m 0750 -o "$LINUX_USER" -g "$LINUX_USER" "$HOME_DIR"
    cp -a /etc/skel/. "${HOME_DIR}/"
    chown -R "${LINUX_USER}:${LINUX_USER}" "$HOME_DIR"
  fi

  # Fix ownership of the top level only. A recursive chown of a large home
  # would slow every boot.
  if [[ "$(stat -c %u "$HOME_DIR")" != "$(id -u "$LINUX_USER")" ]]; then
    log "Repairing ownership of ${HOME_DIR}."
    chown "${LINUX_USER}:${LINUX_USER}" "$HOME_DIR"
  fi
}

write_proxy_config() {
  local hash listen_v6=""

  hash="$(printf '%s\n' "$PASSWORD" | openssl passwd -6 -stdin)" || die "Could not hash PASSWORD."
  [[ "$hash" == '$6$'* ]] || die "openssl returned an unexpected password hash format."
  (
    umask 0027
    printf '%s:%s\n' "$USERNAME" "$hash" > "$HTPASSWD_FILE"
  )
  chown root:www-data "$HTPASSWD_FILE"
  chmod 0640 "$HTPASSWD_FILE"

  # Same check as the official nginx image: listen on [::] only when the
  # container has IPv6.
  if [[ -s /proc/net/if_inet6 ]]; then
    listen_v6="listen [::]:${PORT} default_server;"
  else
    log "IPv6 is not available in this container. nginx listens on IPv4 only."
  fi

  sed -e "s|@PORT@|${PORT}|g" \
      -e "s|@TTYD_PORT@|${TTYD_PORT}|g" \
      -e "s|@AUTH_HEADER@|${AUTH_HEADER}|g" \
      -e "s|@HTPASSWD_FILE@|${HTPASSWD_FILE}|g" \
      -e "s|@LISTEN_V6@|${listen_v6}|g" \
      "${CONFIG_DIR}/nginx.conf.template" > /etc/nginx/nginx.conf
  nginx -t -q || die "nginx rejected the generated configuration."
}

# Prints the requested apt packages, one per line, from APT_PACKAGES and from
# ~/.config/debian-terminal/apt-packages ('#' starts a comment). Invalid names
# are skipped. The user already has sudo, so this file grants no extra rights.
collect_apt_packages() {
  local -a words=() parts=()
  local -A seen=()
  local line word

  if [[ -n "${APT_PACKAGES:-}" ]]; then
    read -r -a words <<< "${APT_PACKAGES//,/ }"
  fi
  # Symlinks are ignored so the list cannot point at another file.
  if [[ -f "$APT_LIST_FILE" && ! -L "$APT_LIST_FILE" ]]; then
    while IFS= read -r line || [[ -n "$line" ]]; do
      line="${line%%#*}"
      read -r -a parts <<< "$line"
      words+=("${parts[@]}")
    done < "$APT_LIST_FILE"
  fi

  for word in "${words[@]}"; do
    if [[ ! "$word" =~ ^[a-z0-9][a-z0-9+.-]+(=[A-Za-z0-9.+:~-]+)?$ ]]; then
      log "Skipping invalid apt package name: '${word:0:64}'"
      continue
    fi
    if [[ -z "${seen[$word]:-}" ]]; then
      seen[$word]=1
      printf '%s\n' "$word"
    fi
  done
}

# apt installs live outside the volume and vanish on redeploy. This puts the
# requested packages back in the background, so a slow mirror never delays the
# terminal or its healthcheck.
restore_apt_packages() {
  local -a pkgs=()
  local logfile="${STATE_DIR}/apt-restore.log"

  mapfile -t pkgs < <(collect_apt_packages)
  (( ${#pkgs[@]} > 0 )) || return 0

  log "Reinstalling ${#pkgs[@]} apt package(s) in the background: ${pkgs[*]} (log: ${logfile})"
  (
    if {
      DEBIAN_FRONTEND=noninteractive apt-get -o DPkg::Lock::Timeout=300 update &&
        DEBIAN_FRONTEND=noninteractive apt-get -o DPkg::Lock::Timeout=300 \
          install -y --no-install-recommends "${pkgs[@]}"
    } > "$logfile" 2>&1; then
      log "apt packages restored."
    else
      log "WARNING: restoring apt packages failed. See ${logfile}."
    fi
  ) &
}

start_ttyd() {
  # ttyd runs in auth-header mode: nginx does the password check and passes
  # the user name in AUTH_HEADER. With -c, ttyd 1.7.7 would print the
  # credential (base64) to the deploy logs. nginx also does the WebSocket
  # Origin check. ttyd's --check-origin compares Host and Origin including the
  # port, which breaks if the edge adds ":443" to Host.
  # -W: writable terminal. -a: ?arg=NAME selects the tmux session.
  local -a ttyd_args=(
    -i lo -p "$TTYD_PORT"
    -H "$AUTH_HEADER"
    -W -a
    -w "$HOME_DIR"
    -d 3
    -t "fontSize=${TERMINAL_FONT_SIZE}"
    /usr/local/bin/terminal-session
  )

  env -u PASSWORD -u USERNAME \
    HOME="$HOME_DIR" USER="$LINUX_USER" LOGNAME="$LINUX_USER" SHELL=/bin/bash \
    setpriv --reuid="$LINUX_USER" --regid="$LINUX_USER" --init-groups -- \
    /usr/local/bin/ttyd "${ttyd_args[@]}" &
  TTYD_PID=$!
  printf '%s\n' "$TTYD_PID" > "${RUN_DIR}/ttyd.pid"
}

wait_for_ttyd() {
  local attempt
  for attempt in $(seq 1 50); do
    if curl -fsS -o /dev/null -H "${AUTH_HEADER}: entrypoint" \
      "http://127.0.0.1:${TTYD_PORT}/token" 2>/dev/null; then
      return 0
    fi
    kill -0 "$TTYD_PID" 2>/dev/null || die "ttyd exited during startup."
    sleep 0.2
  done
  log "WARNING: ttyd did not answer within 10 seconds. Starting nginx anyway."
}

start_nginx() {
  # A session of its own makes nginx a process group, so workers that outlive a
  # crashed master, and still hold the port, can be ended with it.
  [[ -z "$NGINX_PID" ]] || kill -KILL -- "-${NGINX_PID}" 2> /dev/null || true
  setsid nginx &
  NGINX_PID=$!
}

# The two background loops below use bash builtins only. Starting a program can
# fail when the container is out of processes, which ends a bash subshell, and
# stalls when it is out of memory.

# pause SECONDS: sleep without a process. Needs an open TIMER_FD.
pause() {
  read -r -t "$1" -u "$TIMER_FD" || true
}

ttyd_answers() {
  local fd status=""
  { exec {fd}<> "/dev/tcp/127.0.0.1/${TTYD_PORT}"; } 2> /dev/null || return 1
  printf 'GET /token HTTP/1.0\r\nHost: 127.0.0.1\r\n%s: watchdog\r\n\r\n' "$AUTH_HEADER" >&"$fd" 2> /dev/null
  read -r -t 10 -u "$fd" status
  exec {fd}>&-
  [[ "$status" == HTTP/*" 200"* ]]
}

# Ends a ttyd that hangs; supervise() starts it again. tmux sessions survive.
watch_ttyd() {
  local failures=0 pid=""
  trap - TERM INT
  trap '' PIPE
  set +e
  exec {TIMER_FD}<> "${RUN_DIR}/watch-timer"
  while true; do
    pause "$TTYD_CHECK_INTERVAL"
    if ttyd_answers; then
      failures=0
    elif (( ++failures >= TTYD_MAX_FAILURES )); then
      log "WARNING: ttyd has not answered for $(( failures * TTYD_CHECK_INTERVAL )) s. Restarting it."
      read -r pid < "${RUN_DIR}/ttyd.pid" && kill -KILL "$pid" 2> /dev/null
      failures=0
    fi
  done
}

# Gives every larger program a high OOM score, so the kernel ends it before the
# terminal, and puts the largest one in APP_PID and APP_NAME. The terminal
# itself, shells and package installs are left alone.
mark_apps() {
  local dir name pages adj largest=0
  APP_PID="" APP_NAME=""
  for dir in /proc/[0-9]*; do
    { read -r _ pages _ < "${dir}/statm" && read -r name < "${dir}/comm" && read -r adj < "${dir}/oom_score_adj"; } 2> /dev/null || continue
    (( pages >= APP_MIN_PAGES )) || continue
    case "$name" in
      ttyd | nginx | tini | podman-init | tmux* | *-terminal-* | bash | sh | zsh | fish | sudo) continue ;;
      apt* | dpkg* | apk | pacman* | dnf* | rpm*) continue ;;
    esac
    if (( adj < APP_OOM_SCORE )); then
      { printf '%s' "$APP_OOM_SCORE" > "${dir}/oom_score_adj"; } 2> /dev/null
    fi
    if (( pages > largest )); then
      largest="$pages" APP_PID="${dir#/proc/}" APP_NAME="$name"
    fi
  done
}

# Share of the last 10 s in which every process waited for memory, in PRESSURE.
# That average falls slowly after memory is freed, so it only counts while the
# total stall time (in microseconds, kept in STALLED) still grows.
read_pressure() {
  local kind avg10 total _
  PRESSURE=0
  while read -r kind avg10 _ _ total; do
    if [[ "$kind" == full && "$avg10" =~ ^avg10=([0-9]+) ]]; then
      if (( ${total#total=} - STALLED >= STALL_MIN_US )); then
        PRESSURE="${avg10#avg10=}" PRESSURE="${PRESSURE%%.*}"
      fi
      STALLED="${total#total=}"
    fi
  done 2> /dev/null < "$PRESSURE_FILE"
}

# Just below its memory limit a container can stall for minutes, re-reading
# program code from disk, before the kernel's OOM killer acts. /healthz then
# times out and Railway restarts everything, so the largest program is closed
# first.
guard_memory() {
  local APP_PID="" APP_NAME="" PRESSURE=0 STALLED=0 checks=0
  trap - TERM INT
  set +e
  exec {TIMER_FD}<> "${RUN_DIR}/guard-timer"
  while true; do
    pause "$APP_CHECK_INTERVAL"
    mark_apps
    read_pressure
    if (( PRESSURE < PRESSURE_LIMIT )); then
      checks=0
    elif (( ++checks >= PRESSURE_MAX_CHECKS )) && [[ -n "$APP_PID" ]]; then
      log "WARNING: out of memory: closing '${APP_NAME}' (pid ${APP_PID}) to keep the terminal responsive. Give the service more RAM to run larger programs."
      kill -KILL "$APP_PID" 2> /dev/null
      checks=0
    fi
  done
}

stop_all() {
  kill "$WATCH_PID" "$GUARD_PID" 2> /dev/null || true
  # Hang up the tmux server first so shells exit cleanly and save their history.
  as_user env HOME="$HOME_DIR" tmux kill-server > /dev/null 2>&1 || true
  [[ -n "$TTYD_PID" ]] && kill -TERM "$TTYD_PID" 2> /dev/null || true
  [[ -n "$NGINX_PID" ]] && kill -TERM "$NGINX_PID" 2> /dev/null || true
  wait "$TTYD_PID" "$NGINX_PID" 2> /dev/null || true
}

on_signal() {
  trap - TERM INT
  log "Received $1. Stopping tmux sessions, ttyd and nginx."
  stop_all
  exit 0
}

supervise() {
  local failures=0 window=$SECONDS
  trap 'on_signal TERM' TERM
  trap 'on_signal INT' INT
  while true; do
    wait -n "$TTYD_PID" "$NGINX_PID" || true
    if (( SECONDS - window > RESTART_WINDOW )); then
      window=$SECONDS failures=0
    fi
    (( ++failures <= MAX_RESTARTS )) || break
    sleep 1
    if ! kill -0 "$TTYD_PID" 2> /dev/null; then
      log "WARNING: ttyd exited. Starting it again; tmux sessions keep running."
      start_ttyd
    fi
    if ! kill -0 "$NGINX_PID" 2> /dev/null; then
      log "WARNING: nginx exited. Starting it again."
      start_nginx
    fi
  done
  log "ttyd or nginx keeps exiting. Stopping the container so Railway restarts it."
  trap - TERM INT
  stop_all
  exit 1
}

main() {
  validate_settings
  install -d -m 0755 "$STATE_DIR"
  prepare_home
  write_proxy_config
  # Only the hash is kept. Neither ttyd, nginx nor the shells see the password.
  unset PASSWORD
  restore_apt_packages
  rm -rf "$RUN_DIR"
  install -d -m 0755 "$RUN_DIR"
  mkfifo -m 0600 "${RUN_DIR}/watch-timer" "${RUN_DIR}/guard-timer"
  start_ttyd
  wait_for_ttyd
  start_nginx
  watch_ttyd &
  WATCH_PID=$!
  guard_memory &
  GUARD_PID=$!
  log "Ready on port ${PORT}: browser login '${USERNAME}', Linux user '${LINUX_USER}', tmux sessions ${TERMINAL_TMUX}."
  if [[ "$LOGIN_LOCKED" == "true" ]]; then
    log "WARNING: the login is locked until PASSWORD is fixed (see the warning above)."
  fi
  supervise
}

main "$@"
