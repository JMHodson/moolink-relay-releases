#!/usr/bin/env bash
# One-command update for the MooLink relay on Home Assistant OS.
# Runs in the official "Terminal & SSH" app. Keeps the installed app, its data,
# keys, pairing and Tailscale identity; it only replaces the program files.
#
#   moolink-update            update this relay to the newest approved version
#   moolink-update --check    show this relay's version and role; change nothing
#   moolink-update --install  first-time setup, or replace the download key
set -Eeuo pipefail
umask 077

REPO="${MOOLINK_REPO:-JMHodson/moolink-relay-releases}"
GITHUB="${MOOLINK_GITHUB_API:-https://api.github.com}"
SUPERVISOR="${MOOLINK_SUPERVISOR:-http://supervisor}"
# Private to the Terminal app: not on the Samba share, not visible to the relay.
HOME_DIR="${MOOLINK_HOME:-/data/moolink}"
PROFILE="${MOOLINK_PROFILE:-/data/.bash_profile}"
WAIT="${MOOLINK_WAIT_SECONDS:-240}"
POLL="${MOOLINK_POLL_SECONDS:-3}"
APP=local_moolink_relay

say() { printf '%s\n' "$*"; }
step() { printf '\n== %s\n' "$*"; }
die() { printf '\nSTOPPED: %s\n' "$*" >&2; exit 1; }

put_files() { # Replace the app's program files. The build needs ordinary read access.
  rm -rf "${source_dir:?}"
  cp -R "$1" "$source_dir"
  chmod -R u=rwX,go=rX "$source_dir"
}
work='' saved_options='' source_dir='' swapping=0
finish() {
  local code=$?
  trap - EXIT INT TERM HUP
  set +e
  # Interrupted while replacing the files, before the update itself began.
  if (( swapping )); then put_files "$work/old"; fi
  if [[ -n "$saved_options" ]]; then
    set_action none || printf '\nIMPORTANT: open the MooLink app configuration and set recovery_action to none.\n' >&2
  fi
  [[ -z "$work" ]] || rm -rf "$work"
  exit "$code"
}
trap finish EXIT
trap 'exit 130' INT
trap 'exit 143' TERM HUP

# --- Supervisor -----------------------------------------------------------
# The key goes through a pipe, never the command line, where other processes could read it.
supervisor() { # method path [json]
  local args=(--silent --show-error --max-time 3600 --request "$1")
  [[ -z "${SUPERVISOR_SOCKET:-}" ]] || args+=(--unix-socket "$SUPERVISOR_SOCKET")
  [[ $# -lt 3 ]] || args+=(--header 'Content-Type: application/json' --data-binary "$3")
  curl "${args[@]}" --config <([[ -z "${SUPERVISOR_TOKEN:-}" ]] || printf 'header = "Authorization: Bearer %s"\n' "$SUPERVISOR_TOKEN") "$SUPERVISOR$2"
}
call() { # as above; prints .data, fails with Home Assistant's own message
  local reply
  reply="$(supervisor "$@")" || die "Home Assistant did not answer ($2)."
  if [[ "$(jq -r '.result? // "error"' <<<"$reply" 2>/dev/null)" != ok ]]; then
    printf 'Home Assistant refused %s: %s\n' "$2" "$(jq -r '.message? // "unknown error"' <<<"$reply" 2>/dev/null)" >&2
    return 1
  fi
  jq -c '.data // {}' <<<"$reply"
}
info() { call GET "/addons/$APP/info"; }
set_action() {
  call POST "/addons/$APP/options" "$(jq -c --arg a "$1" \
    '{options: (. + {recovery_action: $a, recovery_arguments: "{}"})}' <<<"$saved_options")" >/dev/null || return 1
  [[ "$1" != none ]] || saved_options=''
}
# The relay prints its status once per start while the action is "status".
role='' generation='' seen_log=''
read_status() {
  local log flat rest deadline=$(( SECONDS + WAIT ))
  role='' generation=''
  while (( SECONDS < deadline )); do
    log="$(supervisor GET "/addons/$APP/logs/latest" 2>/dev/null || true)"
    flat="$(tr '\n' ' ' <<<"$log")"
    # Until the new start has logged something, Home Assistant still returns the
    # previous start's log. That must not pass as the updated relay's answer.
    if [[ -z "$seen_log" || "$flat" != "$seen_log"* ]] &&
       [[ "$flat" =~ \"role\":[[:space:]]*\"(active|standby)\" ]]; then
      role="${BASH_REMATCH[1]}" rest="${flat#*"${BASH_REMATCH[0]}"}"
      if [[ "$rest" =~ \"generation\":[[:space:]]*([0-9]+)[^0-9] ]]; then
        generation="${BASH_REMATCH[1]}" seen_log="$flat"
        return 0
      fi
    fi
    sleep "$POLL"
  done
  return 1
}

# --- Downloads ------------------------------------------------------------
github() { # accept url output
  curl --fail --silent --show-error --location --max-time 900 --retry 2 --header "Accept: $1" \
    --header 'X-GitHub-Api-Version: 2022-11-28' --output "$3" \
    --config <(printf 'header = "Authorization: Bearer %s"\n' "$(<"$HOME_DIR/download-key")") "$2"
}

install_updater() {
  mkdir -p "$HOME_DIR"
  local key="${MOOLINK_KEY:-}"
  if [[ -z "$key" ]]; then
    read -rsp 'Paste the read-only download key, then press Enter: ' key; printf '\n'
  fi
  [[ "$key" =~ ^[A-Za-z0-9_]{20,255}$ ]] || die 'That does not look like a GitHub key. Nothing was saved.'
  local previous=''
  [[ ! -f "$HOME_DIR/download-key" ]] || previous="$(<"$HOME_DIR/download-key")"
  printf '%s' "$key" >"$HOME_DIR/download-key"
  if ! github application/vnd.github+json "$GITHUB/repos/$REPO/contents/moolink-update.sh" /dev/null; then
    if [[ -n "$previous" ]]; then printf '%s' "$previous" >"$HOME_DIR/download-key"; else rm -f "$HOME_DIR/download-key"; fi
    die "GitHub did not accept that key for $REPO."
  fi
  if [[ "$(readlink -f "$0")" != "$(readlink -f "$HOME_DIR/moolink-update.sh")" ]]; then
    cp "$0" "$HOME_DIR/moolink-update.sh"
  fi
  touch "$PROFILE"
  if ! grep -q 'moolink-update()' "$PROFILE"; then
    printf '\nmoolink-update() { bash %q "$@"; }\n' "$HOME_DIR/moolink-update.sh" >>"$PROFILE"
  fi
  say 'Installed. Close this Terminal tab with the command: exit'
  say 'Open Terminal again, then type: moolink-update --check'
}

case "${1:-}" in
  --install) install_updater; exit 0 ;;
  ''|--check) ;;
  *) die 'Use moolink-update, moolink-update --check or moolink-update --install.' ;;
esac
[[ -s "$HOME_DIR/download-key" ]] || die 'Run moolink-update --install first.'

# Never let two copies replace files at once.
exec 9>"$HOME_DIR/lock"
flock -n 9 || die 'Another MooLink update is already running.'
work="$(mktemp -d "$HOME_DIR/work.XXXXXX")"

step 'Looking at this relay'
now="$(info)" || die 'The MooLink relay was not found on this Home Assistant.'
version="$(jq -r .version <<<"$now")"
[[ "$(jq -r .state <<<"$now")" == started ]] || die 'The relay is not running. Start it and check its log first.'
[[ "$(jq -r '.options.recovery_action // "none"' <<<"$now")" == none ]] ||
  die 'recovery_action is not "none". Finish that action, set it back to none, then try again.'
say "Installed version: $version"

step 'Looking for an approved version'
github application/vnd.github+json "$GITHUB/repos/$REPO/releases/latest" "$work/release.json" ||
  die 'Could not reach the downloads. Check the internet connection, or the key with moolink-update --install.'
target="$(jq -r '.tag_name // ""' "$work/release.json")"; target="${target#v}"
[[ "$target" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || die 'The newest download has no usable version number.'
say "Newest approved version: $target"
newest="$(printf '%s\n%s\n' "$version" "$target" | sort -t. -k1,1n -k2,2n -k3,3n | tail -n 1)"
if [[ "${1:-}" != --check ]]; then
  if [[ "$version" == "$target" ]]; then say 'This relay is already up to date. Nothing was changed.'; exit 0; fi
  # Security history written by a newer version cannot be read by an older one.
  [[ "$newest" == "$target" ]] || die "The download ($target) is older than this relay ($version). Going back is not safe."

  step 'Downloading and checking it'
  name="moolink-home-assistant-$target.zip"
  for asset in "$name" "$name.sha256"; do
    url="$(jq -r --arg n "$asset" '[.assets[] | select(.name == $n) | .url][0] // ""' "$work/release.json")"
    [[ -n "$url" ]] || die "The release is missing $asset."
    github application/octet-stream "$url" "$work/$asset" || die "Could not download $asset."
  done
  expected="$(awk 'NR==1{print $1}' "$work/$name.sha256")"
  [[ "$expected" =~ ^[a-f0-9]{64}$ && "$(sha256sum "$work/$name" | awk '{print $1}')" == "$expected" ]] ||
    die 'The download is damaged. Nothing was changed; try again.'
  mkdir "$work/unpacked"
  unzip -q "$work/$name" -d "$work/unpacked"
  fresh="$work/unpacked/moolink-home-assistant/moolink_relay"
  [[ -f "$fresh/SHA256SUMS" ]] || die 'The download is not a MooLink relay package.'
  (cd "$fresh" && sha256sum -c SHA256SUMS >/dev/null 2>&1) || die 'A file in the download is damaged. Nothing was changed.'
  [[ "$(jq -r '.slug + " " + .version' "$fresh/config.json")" == "moolink_relay $target" ]] ||
    die 'The download does not match its version number. Nothing was changed.'
  say 'The download is complete and undamaged.'

  for folder in ${MOOLINK_APPS_DIR:-/local_apps /addons}; do
    [[ -d "$folder" ]] || continue
    while IFS= read -r config; do
      [[ "$(jq -r '.slug? // ""' "$config" 2>/dev/null)" == moolink_relay ]] || continue
      [[ -z "$source_dir" ]] || die 'There are two MooLink relay folders in local_apps. Remove the old copy first.'
      source_dir="$(dirname "$config")"
    done < <(find "$folder" -mindepth 2 -maxdepth 4 -name config.json)
    [[ -z "$source_dir" ]] || break
  done
  [[ -n "$source_dir" ]] || die 'The moolink_relay folder was not found in local_apps.'
fi

step 'Reading the relay role (restarts it for about a minute)'
saved_options="$(jq -c .options <<<"$now")"
set_action status || die 'Could not ask the relay for its status.'
call POST "/addons/$APP/restart" >/dev/null || die 'The relay did not restart. Check its log.'
read_status || die 'The relay did not report its role. Nothing was updated; check its log.'
old_role="$role" old_generation="$generation"
say "Role: $old_role (generation $old_generation)"
if [[ "${1:-}" == --check ]]; then set_action none || exit 1; say 'Nothing was updated.'; exit 0; fi

if [[ "$old_role" == active ]]; then
  say 'This is the main relay. The standby must be updated first.'
  read -rp "Does the standby already show version $target? Type yes to continue: " answer
  [[ "$answer" == yes ]] || die 'Update the standby first. This relay was not updated.'
fi

step 'Backing up the relay (it pauses for this)'
backup="$(call POST /backups/new/partial "$(jq -nc --arg n "MooLink $version before $target" --arg a "$APP" '{name: $n, addons: [$a]}')")" ||
  die 'The backup failed, so the relay was not updated.'
backup="$(jq -r '.slug // ""' <<<"$backup")"
[[ -n "$backup" ]] || die 'Home Assistant did not confirm the backup, so the relay was not updated.'
say "Saved in Home Assistant as: MooLink $version before $target"

step "Installing $target (several minutes on a Raspberry Pi; keep this page open)"
cp -R "$source_dir" "$work/old"
restore_files() { put_files "$work/old"; swapping=0; call POST /store/reload >/dev/null || true; }
swapping=1
put_files "$fresh"
call POST /store/reload >/dev/null || { restore_files; die 'Home Assistant did not read the new files. The old version is still in place.'; }
if [[ "$(info | jq -r .version_latest)" != "$target" ]]; then
  restore_files; die 'Home Assistant did not notice the new version. The old version is still in place.'
fi
swapping=0
if ! call POST "/store/addons/$APP/update" '{"backup": false}' >/dev/null; then
  after="$(info | jq -r .version)" || after=unknown
  if [[ "$after" == "$version" ]]; then
    restore_files; die "The new version could not be built. The relay is still on $version."
  fi
  die "The update did not finish cleanly (installed: $after). Check the MooLink log before doing anything else."
fi

step 'Checking the relay after the update'
installed="$(info | jq -r .version)"
[[ "$installed" == "$target" ]] || die "Installed version is $installed, not $target. Check the MooLink log."
read_status || die "Version $target is installed but did not report its role. Check the MooLink log. Do not update the other relay."
say "Version: $installed"
say "Role: $role (generation $generation)"
[[ "$role" == "$old_role" && "$generation" == "$old_generation" ]] ||
  die "The role changed from $old_role/$old_generation. Do not update the other relay. Keep the backup and ask for help."
set_action none || exit 1
step "Done. This relay is on $target."
if [[ "$role" == standby ]]; then say 'Now run moolink-update on the main relay.'
else say 'Open MooLink Settings tomorrow and check that the standby backup is fresh.'; fi
