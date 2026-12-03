#!/usr/bin/env bash
# SPDX-License-Identifier: CC0-1.0
# Unit tests for setup/lib.sh. Plain bash, no dependencies beyond gpg for the round-trip cases.
# Run with: bash setup/test/run.sh
set -uo pipefail

test_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=setup/lib.sh
. "$test_dir/../lib.sh"
fixtures="$test_dir/fixtures"

AWS_FPR="98BCF336A3BE53B734E967C52E5BF49BD940F624"

tmp=$(mktemp -d "${TMPDIR:-/tmp}/setup-tests.XXXXXX")
trap 'rm -rf "$tmp"' EXIT

pass=0
fail=0

# ok <name> <command...>: the command must succeed.
ok() {
  local name=$1
  shift
  if "$@" >/dev/null 2>&1; then
    pass=$((pass + 1)); echo "PASS $name"
  else
    fail=$((fail + 1)); echo "FAIL $name"
  fi
}

# no <name> <command...>: the command must fail.
no() {
  local name=$1
  shift
  if "$@" >/dev/null 2>&1; then
    fail=$((fail + 1)); echo "FAIL $name (expected failure)"
  else
    pass=$((pass + 1)); echo "PASS $name"
  fi
}

# eq <name> <expected-stdout> <command...>: the command must succeed and print exactly the expected text.
eq() {
  local name=$1 want=$2 got
  shift 2
  if got=$("$@" 2>/dev/null) && [ "$got" = "$want" ]; then
    pass=$((pass + 1)); echo "PASS $name"
  else
    fail=$((fail + 1)); echo "FAIL $name (want '$want', got '${got:-}')"
  fi
}

# has_line <text> <line>: some line of text equals line exactly.
has_line() {
  printf '%s\n' "$1" | grep -qxF -- "$2"
}

# --- normalize_version ---
eq "normalize: 1.0.1036 is revision 1" "1.0.1036 1" normalize_version 1.0.1036
eq "normalize: v1.0.1036 is revision 1" "1.0.1036 1" normalize_version v1.0.1036
eq "normalize: 1.0.1036.1 is revision 1" "1.0.1036 1" normalize_version 1.0.1036.1
eq "normalize: 1.0.1036-1 is revision 1" "1.0.1036 1" normalize_version 1.0.1036-1
eq "normalize: 1.0.551.2 is revision 2" "1.0.551 2" normalize_version 1.0.551.2
no "normalize: rejects 1.0" normalize_version 1.0
no "normalize: rejects latest" normalize_version latest
no "normalize: rejects shell metacharacters" normalize_version "1.0.1036;id"
no "normalize: rejects command substitution" normalize_version "1.0.1036\$(id)"
no "normalize: rejects trailing space" normalize_version "1.0.1036 "
no "normalize: rejects five parts" normalize_version 1.0.1036.1.2
no "normalize: rejects empty" normalize_version ""

# --- latest_from_catalog ---
eq "latest: numeric sort picks 1.0.1036.1 over 1.0.999.1" "1.0.1036.1" latest_from_catalog "$fixtures/versions.json"
eq "latest: tolerates pretty-printed JSON" "1.0.1036.1" latest_from_catalog "$fixtures/versions-pretty.json"
printf '{"versions":[]}\n' > "$tmp/empty.json"
no "latest: empty catalog fails" latest_from_catalog "$tmp/empty.json"
no "latest: missing catalog fails" latest_from_catalog "$tmp/missing.json"

# --- architecture and package name ---
eq "arch: x86_64 is amd64" "amd64" deb_arch x86_64
eq "arch: aarch64 is arm64" "arm64" deb_arch aarch64
no "arch: armv7l is unsupported" deb_arch armv7l
eq "filename: arm64 package name" "aws-emulator_1.0.1036-1_arm64.deb" deb_filename 1.0.1036 1 arm64

# --- check_signer ---
ok "signer: VALIDSIG with pinned fingerprint last passes" check_signer "$fixtures/gpg-valid.status" "$AWS_FPR"
no "signer: VALIDSIG from another key fails" check_signer "$fixtures/gpg-other-key.status" "$AWS_FPR"
no "signer: pinned fingerprint only in field 2 fails" check_signer "$fixtures/gpg-field2-only.status" "$AWS_FPR"
printf '[GNUPG:] VALIDSIG %s 2026-11-01 1793577600 0 4 0 22 8 00 %sA\n' "$AWS_FPR" "$AWS_FPR" > "$tmp/suffix.status"
no "signer: fingerprint as prefix of a longer last token fails" check_signer "$tmp/suffix.status" "$AWS_FPR"
printf '[GNUPG:] VALIDSIG %s 2026-11-01 1793577600 0 4 0 22 8 00 A%s\n' "$AWS_FPR" "$AWS_FPR" > "$tmp/substring.status"
no "signer: fingerprint as substring of last token fails" check_signer "$tmp/substring.status" "$AWS_FPR"
no "signer: GOODSIG without VALIDSIG fails" check_signer "$fixtures/gpg-goodsig-only.status" "$AWS_FPR"
no "signer: valid plus BADSIG fails" check_signer "$fixtures/gpg-badsig.status" "$AWS_FPR"
no "signer: valid plus ERRSIG fails" check_signer "$fixtures/gpg-errsig.status" "$AWS_FPR"
no "signer: valid plus EXPKEYSIG fails" check_signer "$fixtures/gpg-expkeysig.status" "$AWS_FPR"
no "signer: valid plus REVKEYSIG fails" check_signer "$fixtures/gpg-revkeysig.status" "$AWS_FPR"
no "signer: empty status file fails" check_signer "$fixtures/gpg-empty.status" "$AWS_FPR"
no "signer: missing status file fails" check_signer "$tmp/missing.status" "$AWS_FPR"

# --- verify_signature round trip with a throwaway key ---
if command -v gpg >/dev/null 2>&1; then
  if (
    export GNUPGHOME="$tmp/keyhome"
    mkdir -m 700 "$GNUPGHOME"
    gpg --batch --passphrase '' --quick-gen-key test@example.invalid ed25519 sign never >/dev/null 2>&1 || exit 1
    gpg --batch --armor --export test@example.invalid > "$tmp/throwaway.asc" || exit 1
    gpg --with-colons --fingerprint test@example.invalid 2>/dev/null | awk -F: '/^fpr:/ {print $10; exit}' > "$tmp/throwaway.fpr" || exit 1
    printf 'package payload\n' > "$tmp/pkg.deb"
    gpg --batch --yes --detach-sign --output "$tmp/pkg.sig" "$tmp/pkg.deb" || exit 1
    gpgconf --kill all >/dev/null 2>&1 || true
  ); then
    throw_fpr=$(cat "$tmp/throwaway.fpr")
    ok "gpg: signature by throwaway key verifies with its own fingerprint" \
      verify_signature "$tmp/pkg.deb" "$tmp/pkg.sig" "$tmp/throwaway.asc" "$throw_fpr"
    no "gpg: signature by throwaway key fails the AWS signer check" \
      verify_signature "$tmp/pkg.deb" "$tmp/pkg.sig" "$tmp/throwaway.asc" "$AWS_FPR"
    printf 'tampered payload\n' > "$tmp/tampered.deb"
    no "gpg: tampered package fails verification" \
      verify_signature "$tmp/tampered.deb" "$tmp/pkg.sig" "$tmp/throwaway.asc" "$throw_fpr"
  else
    fail=$((fail + 1)); echo "FAIL gpg: could not create the throwaway key"
  fi
else
  echo "::notice::SKIP gpg round trip: gpg is not installed"
fi

# --- env_lines and export_env ---
out_on=$(env_lines /h 9297 us-east-1 on)
out_off=$(env_lines /h 9297 us-east-1 off)
ok "env: endpoint is set" has_line "$out_on" "AWS_ENDPOINT_URL=https://127.0.0.1:9297"
ok "env: CA bundle is set" has_line "$out_on" "AWS_CA_BUNDLE=/h/.aws/emulator/9297/ca.pem"
ok "env: auth on includes AWS_SHARED_CREDENTIALS_FILE" \
  has_line "$out_on" "AWS_SHARED_CREDENTIALS_FILE=/h/.aws/emulator/9297/emulator_credentials"
no "env: auth off excludes AWS_SHARED_CREDENTIALS_FILE" \
  has_line "$out_off" "AWS_SHARED_CREDENTIALS_FILE=/h/.aws/emulator/9297/emulator_credentials"
ok "env: region is set" has_line "$out_on" "AWS_REGION=us-east-1"
ok "env: default region is set" has_line "$out_on" "AWS_DEFAULT_REGION=us-east-1"
ok "env: config file is set" has_line "$out_on" "AWS_CONFIG_FILE=/h/.aws/emulator/9297/config"
ok "env: EC2 metadata is disabled" has_line "$out_on" "AWS_EC2_METADATA_DISABLED=true"
no "env: auth off has no AWS_SHARED_CREDENTIALS_FILE line" grep -q '^AWS_SHARED_CREDENTIALS_FILE=' <<< "$out_off"

export AWS_ACCESS_KEY_ID=x
out_keys=$(env_lines /h 9297 us-east-1 on)
unset AWS_ACCESS_KEY_ID
ok "env: preset AWS_ACCESS_KEY_ID is blanked when auth is on" has_line "$out_keys" "AWS_ACCESS_KEY_ID="
no "env: preset AWS_ACCESS_KEY_ID value is not exported" has_line "$out_keys" "AWS_ACCESS_KEY_ID=x"

export AWS_ACCESS_KEY_ID=x
out_keys_off=$(env_lines /h 9297 us-east-1 off)
unset AWS_ACCESS_KEY_ID
no "env: preset AWS_ACCESS_KEY_ID is left alone when auth is off" has_line "$out_keys_off" "AWS_ACCESS_KEY_ID="

export AWS_SECRET_ACCESS_KEY=x AWS_SESSION_TOKEN=y
out_secret=$(env_lines /h 9297 us-east-1 on)
unset AWS_SECRET_ACCESS_KEY AWS_SESSION_TOKEN
ok "env: preset AWS_SECRET_ACCESS_KEY is blanked when auth is on" has_line "$out_secret" "AWS_SECRET_ACCESS_KEY="
ok "env: preset AWS_SESSION_TOKEN is blanked when auth is on" has_line "$out_secret" "AWS_SESSION_TOKEN="
no "env: preset AWS_SECRET_ACCESS_KEY value is not exported" has_line "$out_secret" "AWS_SECRET_ACCESS_KEY=x"

envfile="$tmp/github-env-off"
: > "$envfile"
env_lines /h 9297 us-east-1 on | export_env "$envfile" false
ok "export-env false: GITHUB_ENV stays empty" test ! -s "$envfile"

envfile="$tmp/github-env-on"
: > "$envfile"
env_lines /h 9297 us-east-1 on | export_env "$envfile" true
ok "export-env true: GITHUB_ENV receives the variables" \
  has_line "$(cat "$envfile")" "AWS_ENDPOINT_URL=https://127.0.0.1:9297"

# --- one_line (used for ::error:: messages) ---
eq "one_line: LF becomes a space" "x ::warning::x" one_line $'x\n::warning::x'
eq "one_line: CR becomes a space" "x y" one_line $'x\ry'
out_multi=$(one_line $'\n::warning::x\r::notice::y')
ok "one_line: output is one line" test "$(printf '%s\n' "$out_multi" | wc -l | tr -d ' ')" = 1
no "one_line: no output line starts with ::" grep -q '^::' <<< "$out_multi"

# --- input validation ---
ok "port: 9297 is valid" validate_port 9297
ok "port: 1 is valid" validate_port 1
ok "port: 65535 is valid" validate_port 65535
no "port: 0 is rejected" validate_port 0
no "port: 65536 is rejected" validate_port 65536
no "port: leading zero is rejected" validate_port 09297
no "port: text is rejected" validate_port abc
no "port: empty is rejected" validate_port ""
ok "switch: on is valid" validate_switch on
ok "switch: off is valid" validate_switch off
no "switch: ON is rejected" validate_switch ON
no "switch: yes is rejected" validate_switch yes
ok "bool: true is valid" validate_bool true
no "bool: yes is rejected" validate_bool yes
ok "region: us-east-1 is valid" validate_region us-east-1
ok "region: eu-north-1 is valid" validate_region eu-north-1
no "region: injection attempt is rejected" validate_region "us-east-1;x"
no "region: upper case is rejected" validate_region US-EAST-1
no "region: empty is rejected" validate_region ""

echo
echo "$pass passed, $fail failed"
[ "$fail" -eq 0 ]
