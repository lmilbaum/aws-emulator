#!/usr/bin/env bash
# SPDX-License-Identifier: CC0-1.0
# Installs, verifies and starts AWS Emulator for the composite action in setup/action.yml.
# Inputs arrive only as INPUT_* environment variables and are never interpolated into code.
set -euo pipefail

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=setup/lib.sh
. "$here/lib.sh"

BASE_URL="https://downloads.aws.com/aws-emulator/packages/aws-emulator/LTS"
KEY_URL="https://downloads.aws.com/keys/gpg/current.asc"
# Primary key that signs AWS Emulator packages. Pinned here and never taken from an input.
AWS_SIGNING_FPR="98BCF336A3BE53B734E967C52E5BF49BD940F624"

die() {
  echo "::error::$(one_line "$*")"
  exit 1
}

version_in=${INPUT_VERSION:-latest}
port=${INPUT_PORT:-9297}
telemetry=${INPUT_TELEMETRY:-off}
auth=${INPUT_AUTH:-on}
region=${INPUT_REGION:-us-east-1}
export_env_in=${INPUT_EXPORT_ENV:-true}
timeout=${INPUT_STARTUP_TIMEOUT:-60}

validate_port "$port" || die "port must be an integer from 1 to 65535"
validate_switch "$telemetry" || die "telemetry must be on or off"
validate_switch "$auth" || die "auth must be on or off"
validate_bool "$export_env_in" || die "export-env must be true or false"
validate_region "$region" || die "region must be an AWS Region name such as us-east-1"
[[ $timeout =~ ^[1-9][0-9]{0,3}$ ]] || die "startup-timeout must be a positive number of seconds"

for tool in curl gpg dpkg apt-get; do
  command -v "$tool" >/dev/null 2>&1 || die "$tool is required; this action supports Debian-based Linux runners"
done

# Fail fast, before any download, when something already listens on the port.
if curl -sk --connect-timeout 2 --max-time 2 -o /dev/null "https://127.0.0.1:$port/__admin/health"; then
  die "port $port already has a listener; choose another port"
fi

work="${RUNNER_TEMP:?RUNNER_TEMP is not set}/aws-emulator"
mkdir -p "$work"

# Resolve the requested version to a package base and revision.
if [ "$version_in" = latest ]; then
  curl -fsSL --retry 3 --retry-connrefused -o "$work/versions.json" "$BASE_URL/versions.json"
  requested=$(latest_from_catalog "$work/versions.json") || die "no versions found in $BASE_URL/versions.json"
else
  requested=$version_in
fi
normalized=$(normalize_version "$requested") || die "version '$requested' is not recognised; use latest or a version such as 1.0.1036"
base=${normalized% *}
rev=${normalized#* }

arch=$(deb_arch "$(uname -m)") || die "unsupported architecture $(uname -m); supported: x86_64, aarch64"
deb=$(deb_filename "$base" "$rev" "$arch")

# Download the package, its signature and the signing key.
curl -fsSL --retry 3 --retry-connrefused -o "$work/$deb" "$BASE_URL/$deb"
curl -fsSL --retry 3 --retry-connrefused -o "$work/$deb.sig" "$BASE_URL/$deb.sig"
curl -fsSL --retry 3 --retry-connrefused -o "$work/signing-key.asc" "$KEY_URL"

verify_signature "$work/$deb" "$work/$deb.sig" "$work/signing-key.asc" "$AWS_SIGNING_FPR" \
  || die "$deb is not signed by the AWS Emulator signing key $AWS_SIGNING_FPR"

# Install. Use sudo only when not already root.
if [ "$(id -u)" -eq 0 ]; then
  apt-get install -y "$work/$deb"
else
  sudo apt-get install -y "$work/$deb"
fi

command -v aws-emulator >/dev/null 2>&1 || die "aws-emulator is not on PATH after installing $deb"
installed=$(aws-emulator -v | sed -n 's/^Version: //p')
installed_base=$(normalize_version "$installed" | cut -d' ' -f1) \
  || die "could not parse the installed version '$installed'"
[ "$installed_base" = "$base" ] || die "installed version $installed_base does not match requested $base"

# Start the emulator and wait until it is healthy and has written its files.
dir=$(emulator_dir "$HOME" "$port")
log="$work/emulator-$port.log"

# Remove files left by an unclean earlier run, so readiness cannot see stale state.
rm -f "$dir/config" "$dir/emulator_credentials" "$dir/ca.pem"

nohup aws-emulator --port "$port" --telemetry "$telemetry" --auth "$auth" < /dev/null > "$log" 2>&1 &
pid=$!

fail_start() {
  kill "$pid" 2>/dev/null || true
  echo "::group::aws-emulator log"
  cat "$log" || true
  echo "::endgroup::"
  die "$1"
}

# Health alone can pass before the config and credentials files are written, so require them too.
emulator_ready() {
  curl -sf --connect-timeout 2 --max-time 2 --cacert "$dir/ca.pem" \
    "https://127.0.0.1:$port/__admin/health" > /dev/null 2>&1 \
    && [ -s "$dir/config" ] \
    && { [ "$auth" = off ] || [ -s "$dir/emulator_credentials" ]; }
}

deadline=$((SECONDS + timeout))
until emulator_ready; do
  kill -0 "$pid" 2>/dev/null || fail_start "aws-emulator exited during startup"
  [ "$SECONDS" -lt "$deadline" ] || fail_start "AWS Emulator was not ready within ${timeout}s"
  sleep 1
done

# Outputs for later steps.
{
  echo "endpoint=https://127.0.0.1:$port"
  echo "port=$port"
  if [ "$auth" = on ]; then
    echo "credentials-file=$dir/emulator_credentials"
  else
    echo "credentials-file="
  fi
  echo "config-file=$dir/config"
  echo "ca-bundle=$dir/ca.pem"
  echo "version=$base"
  echo "log-file=$log"
  echo "pid=$pid"
} >> "$GITHUB_OUTPUT"

# Environment for later steps.
if [ "$export_env_in" = true ] && [ "$auth" = on ]; then
  for name in AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_SESSION_TOKEN; do
    if [ -n "${!name:-}" ]; then
      echo "::notice::$name is set in this job; it is cleared for later steps so the emulator credentials are used"
    fi
  done
fi
if [ -n "${AWS_PROFILE:-}" ]; then
  echo "::warning::AWS_PROFILE is set; SDKs may ignore the emulator settings unless the profile is overridden"
fi

env_lines "$HOME" "$port" "$region" "$auth" | export_env "$GITHUB_ENV" "$export_env_in"

echo "AWS Emulator $base is healthy at https://127.0.0.1:$port (pid $pid)"
