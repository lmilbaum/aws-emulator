# SPDX-License-Identifier: CC0-1.0
# shellcheck shell=bash
# Helpers for setup.sh and its tests. Sourcing this file has no side effects.
# Keep it bash 3.2 compatible: macOS ships bash 3.2 at /bin/bash.

# one_line <text>
# Prints text on one line, with CR and LF replaced by spaces, so a value cannot start a new
# workflow command line.
one_line() {
  local s=$*
  s=${s//$'\r'/ }
  s=${s//$'\n'/ }
  printf '%s\n' "$s"
}

# normalize_version <version>
# Prints "<base> <revision>", for example "1.0.1036 1". Accepts v1.0.1036, 1.0.1036,
# 1.0.1036.1 and 1.0.1036-1. Returns 1 for anything else.
normalize_version() {
  local v=$1
  if [[ $v =~ ^v?([0-9]+\.[0-9]+\.[0-9]+)([.-]([0-9]+))?$ ]]; then
    printf '%s %s\n' "${BASH_REMATCH[1]}" "${BASH_REMATCH[3]:-1}"
  else
    return 1
  fi
}

# latest_from_catalog <versions.json>
# Prints the highest 4-part version in the LTS catalog, compared numerically field by field.
# Returns 1 when the catalog lists no versions.
latest_from_catalog() {
  local latest
  latest=$(grep -oE '"version"[[:space:]]*:[[:space:]]*"[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+"' "$1" 2>/dev/null \
    | sed -E 's/.*"([0-9.]+)"$/\1/' \
    | sort -t. -k1,1n -k2,2n -k3,3n -k4,4n \
    | tail -n 1)
  [ -n "$latest" ] || return 1
  printf '%s\n' "$latest"
}

# deb_arch <uname -m output>
# Prints the Debian architecture name. Returns 1 for unsupported machines.
deb_arch() {
  case $1 in
    x86_64) echo amd64 ;;
    aarch64) echo arm64 ;;
    *) return 1 ;;
  esac
}

# deb_filename <base> <revision> <arch>
deb_filename() {
  printf 'aws-emulator_%s-%s_%s.deb\n' "$1" "$2" "$3"
}

# check_signer <gpg-status-file> <fingerprint>
# Passes only when gpg reports a VALIDSIG whose last field (the primary key fingerprint)
# equals the pinned fingerprint exactly, and reports no BADSIG, ERRSIG, EXPKEYSIG or REVKEYSIG.
check_signer() {
  local status=$1 fpr=$2 line found=0
  [ -r "$status" ] || return 1
  while IFS= read -r line || [ -n "$line" ]; do
    case $line in
      "[GNUPG:] BADSIG "*|"[GNUPG:] ERRSIG "*|"[GNUPG:] EXPKEYSIG "*|"[GNUPG:] REVKEYSIG "*)
        return 1 ;;
      "[GNUPG:] VALIDSIG "*)
        [ "${line##* }" = "$fpr" ] && found=1 ;;
    esac
  done < "$status"
  [ "$found" -eq 1 ]
}

# verify_signature <package> <signature> <public-key-file> <fingerprint>
# Verifies a detached signature in a fresh GNUPGHOME that holds only the given key, then
# requires the signer to be the pinned primary key. Returns 0 only when both checks pass.
verify_signature() {
  local pkg=$1 sig=$2 keyfile=$3 fpr=$4 home err status rc=0
  home=$(mktemp -d "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/gnupg.XXXXXX") || return 1
  chmod 700 "$home"
  err="$home/gpg.err"
  status="$home/verify.status"
  # gpg's own output is kept quiet on success and shown in a group only when verification fails.
  if GNUPGHOME=$home gpg --batch --import "$keyfile" 2> "$err" \
    && GNUPGHOME=$home gpg --batch --status-fd 1 --verify "$sig" "$pkg" > "$status" 2>> "$err"; then
    check_signer "$status" "$fpr" || rc=1
  else
    rc=1
  fi
  if [ "$rc" -ne 0 ]; then
    {
      echo "::group::gpg output"
      cat "$err" "$status" 2>/dev/null || true
      echo "::endgroup::"
    } >&2
  fi
  GNUPGHOME=$home gpgconf --kill all >/dev/null 2>&1 || true
  rm -rf "$home"
  return $rc
}

# validate_port <port>: integer from 1 to 65535, no leading zeros.
validate_port() {
  [[ $1 =~ ^[1-9][0-9]{0,4}$ ]] && [ "$1" -le 65535 ]
}

# validate_switch <value>: on or off.
validate_switch() {
  [ "$1" = on ] || [ "$1" = off ]
}

# validate_bool <value>: true or false.
validate_bool() {
  [ "$1" = true ] || [ "$1" = false ]
}

# validate_region <region>: AWS region name such as us-east-1.
validate_region() {
  [[ $1 =~ ^[a-z]{2}(-[a-z]+)+-[0-9]+$ ]]
}

# emulator_dir <home> <port>
# Prints the folder the emulator writes its files to.
emulator_dir() {
  printf '%s/.aws/emulator/%s\n' "$1" "$2"
}

# env_lines <home> <port> <region> <auth on|off>
# Prints NAME=value lines for later steps. With auth on, the credentials file is exported and
# any AWS_ACCESS_KEY_ID, AWS_SECRET_ACCESS_KEY or AWS_SESSION_TOKEN already set is blanked so
# the emulator credentials are used.
env_lines() {
  local home=$1 port=$2 region=$3 auth=$4 dir name
  dir=$(emulator_dir "$home" "$port")
  printf '%s\n' \
    "AWS_ENDPOINT_URL=https://127.0.0.1:$port" \
    "AWS_CONFIG_FILE=$dir/config" \
    "AWS_CA_BUNDLE=$dir/ca.pem" \
    "AWS_EC2_METADATA_DISABLED=true" \
    "AWS_REGION=$region" \
    "AWS_DEFAULT_REGION=$region"
  if [ "$auth" = on ]; then
    printf 'AWS_SHARED_CREDENTIALS_FILE=%s\n' "$dir/emulator_credentials"
    for name in AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_SESSION_TOKEN; do
      if [ -n "${!name:-}" ]; then
        printf '%s=\n' "$name"
      fi
    done
  fi
}

# export_env <github-env-file> <export-env true|false>
# Reads NAME=value lines on stdin and appends them to the file only when enabled.
export_env() {
  local file=$1 enabled=$2
  if [ "$enabled" = true ]; then
    cat >> "$file"
  else
    cat > /dev/null
  fi
}
