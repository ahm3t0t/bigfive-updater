#!/usr/bin/env bats
# Release verification tests: real gpg, throw-away keys, faked downloads.
# Nothing is installed on the machine that runs them.

setup_file() {
  command -v gpg > /dev/null || skip "gpg not installed"
  export KEYS="$BATS_FILE_TMPDIR/keys"
  mkdir -p "$KEYS"
  local who fpr
  for who in ours other; do
    mkdir -m 700 "$KEYS/$who"
    gpg --homedir "$KEYS/$who" --batch --quiet --passphrase '' --quick-generate-key "$who <$who@example.invalid>" ed25519 cert never 2> /dev/null
    fpr="$(gpg --homedir "$KEYS/$who" --batch --with-colons --list-keys 2> /dev/null | awk -F: '$1=="fpr"{print $10; exit}')"
    gpg --homedir "$KEYS/$who" --batch --quiet --passphrase '' --quick-add-key "$fpr" ed25519 sign never 2> /dev/null
    echo "$fpr" > "$KEYS/$who.fpr"
    gpg --homedir "$KEYS/$who" --batch --armor --export > "$KEYS/$who.asc" 2> /dev/null
  done
}

teardown_file() {
  local who
  for who in ours other; do gpgconf --homedir "$KEYS/$who" --kill all 2> /dev/null || true; done
}

setup() {
  ROOT="${BATS_TEST_DIRNAME}/.."
  W="$BATS_TEST_TMPDIR"
  SRV="$W/srv"
  mkdir -p "$SRV" "$W/bin" "$W/prog"
}

checksums() {
  (cd "$SRV" && sha256sum guncel install.sh guncel.bash guncel.8 tr.sh en.sh > SHA256SUMS)
}

# sign <ours|other|none>
sign() {
  rm -f "$SRV/SHA256SUMS.asc"
  [ "$1" = none ] || gpg --homedir "$KEYS/$1" --batch --yes --quiet --armor --output "$SRV/SHA256SUMS.asc" --detach-sign "$SRV/SHA256SUMS" 2> /dev/null
}

# publish <version> <ours|other|none>: fills the fake download server
publish() {
  sed "s/^VERSION=.*/VERSION=\"$1\"/" "$ROOT/guncel" > "$SRV/guncel"
  cp "$ROOT/install.sh" "$ROOT/completions/guncel.bash" "$ROOT/docs/guncel.8" "$ROOT/lang/tr.sh" "$ROOT/lang/en.sh" "$SRV/"
  checksums
  cp "$KEYS/ours.asc" "$SRV/pubkey.asc"
  sign "$2"
}

# update <installed version> [auto: true|false]: runs only the self-update of the program under test.
# GUNCEL_UNDER_TEST may name another guncel, e.g. the released 6.5.1.
update() {
  sed "s/^VERSION=.*/VERSION=\"$1\"/" "${GUNCEL_UNDER_TEST:-$ROOT/guncel}" > "$W/prog/guncel"
  cp "$W/prog/guncel" "$W/before"
  cat > "$W/run.sh" << 'R'
set -Eeuo pipefail
P="$1" SRV="$2" W="$3" KEYS="$4" AUTO_MODE="$5"
LOG_FILE="$W/log" RED="" GREEN="" YELLOW="" BLUE="" BOLD="" NC=""
DRY_RUN=false QUIET_MODE=false VERBOSE_MODE=false JSON_MODE=none ORIGINAL_ARGS=() ACTIVE_LANG=tr
add_json_error() { :; }
eval "$(grep -E '^(VERSION|GITHUB_[A-Z0-9_]+)=' "$P")"
RELEASE_KEY_FPR="$(cat "$KEYS/ours.fpr")"
UPDATE_NOT_VERIFIED=""
[ "${QUIET:-}" = 1 ] && QUIET_MODE=true
[ "${JSON:-}" = 1 ] && JSON_MODE=full
add_json_warning() { :; }
echo start >> "$LOG_FILE"
eval "$(for f in safe_mktemp print_error print_error_with_hint print_warning print_warning_with_hint print_info print_success print_header say report_unverified_update finish_logging version_is_older gpg_status_ok verify_gpg_signature verify_release check_self_update; do
  sed -n "/^$f() {/,/^}/p" "$P"
done | sed "s#\"\$0\"#\"$P\"#g; s#\${0}#$P#g")"
download_file() { [ -f "$SRV/${1##*/}" ] && cp "$SRV/${1##*/}" "$2"; }
exec() { echo "INSTALLED"; exit 77; }
declare -F finish_logging > /dev/null && trap finish_logging EXIT
check_self_update
echo "CONTINUES"
R
  run env -u GNUPGHOME PATH="${TESTPATH:-$PATH}" "$BASH" "$W/run.sh" "$W/prog/guncel" "$SRV" "$W" "$KEYS" "${2:-true}" < /dev/null
}

unchanged() { cmp -s "$W/before" "$W/prog/guncel"; }

no_gpg_path() {
  local c
  for c in bash env sed grep awk cat cp mv rm mktemp sha256sum install chmod date head tail timeout sort cut tr stat dirname wc mkdir id uname ln basename; do
    ln -sf "$(command -v "$c")" "$W/bin/$c"
  done
  TESTPATH="$W/bin"
}

temp_count() {
  find /tmp -maxdepth 1 \( -name 'bigfive_gpg_*' -o -name 'gpg_pubkey_*' -o -name 'guncel_remote_*' -o -name 'guncel_sha256*' \) | wc -l
}

@test "self-update: good signature installs the new version" {
  publish 9.9.9 ours
  update 6.5.2
  [ "$status" -eq 77 ]
  grep -q '^VERSION="9.9.9"' "$W/prog/guncel"
}

@test "self-update: missing signature installs nothing, the program goes on" {
  publish 9.9.9 none
  update 6.5.2
  unchanged
  [ "$status" -eq 0 ]
  [[ "$output" == *CONTINUES* ]]
}

@test "self-update: missing checksums installs nothing, the program goes on" {
  publish 9.9.9 ours
  rm "$SRV/SHA256SUMS"
  update 6.5.2
  unchanged
  [ "$status" -eq 0 ]
}

@test "self-update: missing public key installs nothing, the program goes on" {
  publish 9.9.9 ours
  rm "$SRV/pubkey.asc"
  update 6.5.2
  unchanged
  [ "$status" -eq 0 ]
}

@test "self-update: broken signature stops" {
  publish 9.9.9 ours
  echo "# changed" >> "$SRV/guncel"
  checksums
  update 6.5.2
  unchanged
  [ "$status" -eq 1 ]
}

@test "self-update: another key with its own valid signature stops" {
  publish 9.9.9 other
  cp "$KEYS/other.asc" "$SRV/pubkey.asc"
  update 6.5.2
  unchanged
  [ "$status" -eq 1 ]
}

@test "self-update: both keys offered, signed by the other one, stops" {
  publish 9.9.9 other
  cat "$KEYS/ours.asc" "$KEYS/other.asc" > "$SRV/pubkey.asc"
  update 6.5.2
  unchanged
  [ "$status" -eq 1 ]
}

@test "self-update: good signature, but the program does not match the checksums, stops" {
  publish 9.9.9 ours
  echo "# changed" >> "$SRV/guncel"
  update 6.5.2
  unchanged
  [ "$status" -eq 1 ]
}

@test "self-update: signed checksums without the program stops" {
  publish 9.9.9 ours
  sed -i '/  guncel$/d' "$SRV/SHA256SUMS"
  sign ours
  update 6.5.2
  unchanged
  [ "$status" -eq 1 ]
}

@test "self-update: an older release with a good signature is not installed" {
  publish 6.5.1 ours
  update 6.5.2
  unchanged
  [ "$status" -eq 0 ]
}

@test "self-update: 6.10.0 is newer than 6.9.9" {
  publish 6.10.0 ours
  update 6.9.9
  [ "$status" -eq 77 ]
}

@test "self-update: without gpg nothing is installed, the program goes on" {
  publish 9.9.9 ours
  no_gpg_path
  update 6.5.2
  unchanged
  [ "$status" -eq 0 ]
  [[ "$output" == *CONTINUES* ]]
}

@test "self-update: leaves no temporary files behind" {
  local n
  n="$(temp_count)"
  publish 9.9.9 other
  update 6.5.2
  publish 9.9.9 none
  update 6.5.2
  [ "$(temp_count)" -le "$n" ]
}

@test "release key: program and installer carry the fingerprint of pubkey.asc" {
  local h f
  h="$W/h"
  mkdir -m 700 "$h"
  gpg --homedir "$h" --batch --quiet --import "$ROOT/pubkey.asc" 2> /dev/null
  f="$(gpg --homedir "$h" --batch --with-colons --list-keys 2> /dev/null | awk -F: '$1=="fpr"{print $10; exit}')"
  gpgconf --homedir "$h" --kill all 2> /dev/null || true
  [ -n "$f" ]
  grep -q "^RELEASE_KEY_FPR=\"$f\"" "$ROOT/guncel"
  grep -q "^RELEASE_KEY_FPR=\"$f\"" "$ROOT/install.sh"
}

@test "addresses: program, installer and language files use the owner's repository" {
  run grep -n 'CalmKernelTR' "$ROOT/guncel" "$ROOT/install.sh" "$ROOT/lang/tr.sh" "$ROOT/lang/en.sh"
  [ "$status" -eq 1 ]
}

@test "self-update: a version that was not installed is the last thing on the screen and stands in the log" {
  publish 9.9.9 none
  update 6.5.2
  [[ "$(tail -n 2 <<< "$output")" == *"KURULMADI"* ]]
  grep -q 'SELF-UPDATE NOT VERIFIED' "$W/log"
}

@test "self-update: quiet and JSON mode report it too" {
  publish 9.9.9 none
  QUIET=1 update 6.5.2
  [[ "$output" == *"KURULMADI"* ]]
  JSON=1 update 6.5.2
  [[ "$output" == *"KURULMADI"* ]]
}

@test "self-update: a good update reports nothing at the end" {
  publish 9.9.9 ours
  update 6.5.2
  [[ "$output" != *"!!!"* ]]
}

@test "install.sh: from a pipe it takes no file from the current folder" {
  mkdir -p "$W/trap/lang"
  echo '#!/bin/bash' > "$W/trap/guncel"
  echo 'echo foreign' > "$W/trap/lang/tr.sh"
  sed -n '1,/^# 2. TEMP DOSYALAR/p' "$ROOT/install.sh" > "$W/head.sh"
  echo 'echo "SOURCE=[$SOURCE_FILE]"; if [ -f "$SCRIPT_DIR/lang/tr.sh" ]; then echo FOREIGN; fi; exit 0' >> "$W/head.sh"
  run bash -c 'cd "$1" && cat "$2" | bash' _ "$W/trap" "$W/head.sh"
  [ "$output" = "SOURCE=[]" ]
  run bash -c 'cd "$1" && bash <(cat "$2")' _ "$W/trap" "$W/head.sh"
  [ "$output" = "SOURCE=[]" ]
  run bash -c 'cd "$1" && bash "$2"' _ "$W/trap" "$W/head.sh"
  [ "$output" = "SOURCE=[]" ]
  cp "$W/head.sh" "$W/trap/install.sh"
  run bash -c 'cd / && bash "$1/install.sh"' _ "$W/trap"
  [[ "$output" == *"$W/trap/guncel"* ]]
}

@test "self-update: a blocked program file is reported at the end, too" {
  publish 9.9.9 ours
  rm "$SRV/guncel"
  update 6.5.2
  unchanged
  [ "$status" -eq 0 ]
  [[ "$(tail -n 2 <<< "$output")" == *"denetlenemedi"* ]]
  echo "<html>login</html>" > "$SRV/guncel"
  update 6.5.2
  [[ "$(tail -n 2 <<< "$output")" == *"denetlenemedi"* ]]
}

@test "self-update: nothing is reported when the installed version is the current one" {
  publish 6.5.2 ours
  update 6.5.2
  cp "$W/before" "$SRV/guncel"
  update 6.5.2
  [ "$status" -eq 0 ]
  [[ "$output" != *"!!!"* ]]
}

@test "self-update: when the program stops, the last line says that nothing was updated" {
  publish 9.9.9 other
  cp "$KEYS/other.asc" "$SRV/pubkey.asc"
  update 6.5.2
  [ "$status" -eq 1 ]
  [[ "$(tail -n 2 <<< "$output")" == *"program durdu; sistem güncellemesi de yapılmadı"* ]]
  publish 9.9.9 ours
  echo "# changed" >> "$SRV/guncel"
  update 6.5.2
  [ "$status" -eq 1 ]
  [[ "$(tail -n 2 <<< "$output")" == *"program durdu; sistem güncellemesi de yapılmadı"* ]]
  [[ "$output" == *"SELF_UPDATE_DISABLED=true"* ]]
}

@test "check_connectivity: no complaint when the person has switched the self-update off" {
  sed -n '/^check_connectivity() {/,/^}/p; /^say() {/,/^}/p' "$ROOT/guncel" > "$W/fn.sh"
  cat > "$W/c.sh" << 'R'
set -Eeuo pipefail
QUIET_MODE=true YELLOW="" GREEN="" RED="" BLUE="" NC="" UPDATE_NOT_VERIFIED="" VERSION=6.5.2 GITHUB_RAW_URL=https://github.com/x
print_warning() { :; }
source "$1"
ping() { return 0; }
curl() { case "$*" in *githubusercontent* | *github.com*) return 1 ;; esac; return 0; }
wget() { return 1; }
check_connectivity || true
echo "[$UPDATE_NOT_VERIFIED]"
R
  run env SELF_UPDATE_DISABLED=true bash "$W/c.sh" "$W/fn.sh"
  [ "${lines[-1]}" = "[]" ]
  run env -u SELF_UPDATE_DISABLED bash "$W/c.sh" "$W/fn.sh"
  [[ "${lines[-1]}" == *"denetlenemedi"* ]]
}
