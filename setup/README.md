# Set up AWS Emulator in GitHub Actions

This composite action installs, verifies and starts [AWS Emulator](../README.md) on a Linux runner. It is written in bash, so it needs no Node runtime.

```yaml
steps:
  - uses: aws/aws-emulator/setup@main
    id: emulator
    with:
      version: 1.0.1036
  - run: aws sts get-caller-identity
```

The ref (`@main`) and the emulator version are separate. See [Action ref and emulator version](#action-ref-and-emulator-version).

After the step runs, the emulator is listening on `https://127.0.0.1:9297`. By default the step also exports the `AWS_*` variables that point the AWS CLI and SDKs at it, so later steps need no extra setup.

## Inputs

| Input | Default | Description |
| --- | --- | --- |
| `version` | `latest` | Version to install: `latest`, or a release such as `1.0.1036` or `1.0.1036.1`. `latest` is read from the LTS catalog on each run. |
| `port` | `9297` | Port the emulator listens on. Integer from 1 to 65535. |
| `telemetry` | `off` | Usage telemetry for the emulator process, `on` or `off`. |
| `auth` | `on` | Require SigV4 signatures. When `on`, the emulator writes credentials to its credentials file. |
| `region` | `us-east-1` | Region for the exported `AWS_REGION` and `AWS_DEFAULT_REGION` variables. |
| `export-env` | `true` | Export the `AWS_*` variables to later steps through `GITHUB_ENV`. Set to `false` to scope them to individual steps. |
| `startup-timeout` | `60` | Seconds to wait for the emulator to be ready: healthy, with its config file and, when `auth` is on, its credentials file written. |

## Outputs

| Output | Description |
| --- | --- |
| `endpoint` | Emulator endpoint URL, for example `https://127.0.0.1:9297`. |
| `port` | Port the emulator listens on. |
| `credentials-file` | Path to `emulator_credentials`. Empty when `auth` is `off`. |
| `config-file` | Path to the AWS config file that points at the emulator. |
| `ca-bundle` | Path to the emulator CA certificate (`ca.pem`). |
| `version` | Installed emulator version, for example `1.0.1036`. |
| `log-file` | Path to the emulator log. |
| `pid` | Process ID of the running emulator. |

The emulator deletes its files in `~/.aws/emulator/<port>/` on clean shutdown, so `config-file`, `ca-bundle` and `credentials-file` exist only while it runs.

With `export-env: true`, the step writes these variables to `GITHUB_ENV`: `AWS_ENDPOINT_URL`, `AWS_CONFIG_FILE`, `AWS_CA_BUNDLE`, `AWS_EC2_METADATA_DISABLED`, `AWS_REGION`, `AWS_DEFAULT_REGION`, and with `auth: on`, `AWS_SHARED_CREDENTIALS_FILE`. With `auth: on`, any `AWS_ACCESS_KEY_ID`, `AWS_SECRET_ACCESS_KEY` or `AWS_SESSION_TOKEN` already set for the job is cleared so the emulator credentials are used. If `AWS_PROFILE` is set, the step prints a warning.

## Verification

The action does not trust the download on its own. It downloads the `.deb`, its detached `.sig`, and the AWS signing key, then:

1. Imports the key into a fresh `GNUPGHOME` that is used only for this check.
2. Runs `gpg --status-fd 1 --verify` and requires a `VALIDSIG` line whose last field is the pinned primary key fingerprint `98BCF336A3BE53B734E967C52E5BF49BD940F624`.
3. Fails if gpg reports `BADSIG`, `ERRSIG`, `EXPKEYSIG` or `REVKEYSIG`.

gpg's output is quiet when verification passes. When it fails, the output is printed in a `gpg output` log group.

A plain `gpg --verify` only says that some key in the keyring made the signature. Checking the signer fingerprint is what ties the package to AWS. The fingerprint is a constant in `setup.sh` and cannot be overridden through an input.

After installing, the action checks that `aws-emulator -v` reports the requested version.

## Supported runners

- GitHub-hosted `ubuntu-24.04` and `ubuntu-24.04-arm` runners. These are tested in CI.
- Self-hosted Debian-based Linux runners that have `apt-get`, `dpkg`, `curl`, `gpg`, and `sudo` when the job is not running as root.
- Not yet supported: RPM-based distributions, macOS and Windows.

## Action ref and emulator version

These are two separate settings:

- The ref after `@` selects the version of the action code: `setup/action.yml` and its scripts.
- The `version` input selects the AWS Emulator package to install.

`version` defaults to `latest`, so the ref alone does not pin the emulator. To pin the emulator, set `with: version`.

The examples use `@main`. For a reproducible workflow, replace it with a commit SHA, or with a future release tag that contains the `setup/` folder. The `v1.0.1036` tag predates this folder, so `@v1.0.1036` does not work.

## Examples

### Pin the emulator version

```yaml
- uses: aws/aws-emulator/setup@main
  with:
    version: 1.0.1036
```

### Use the latest LTS release

`latest` is the default. It is written out here for clarity.

```yaml
- uses: aws/aws-emulator/setup@main
  with:
    version: latest
```

### Scope the variables to individual steps

Set `export-env: "false"` when some steps must not see the emulator's variables. Here the controller gets only the emulator CA, and the test steps get the full set.

```yaml
- id: emulator
  uses: aws/aws-emulator/setup@main
  with:
    version: 1.0.1036
    export-env: "false"

- name: Start controller
  env:
    SSL_CERT_FILE: ${{ steps.emulator.outputs.ca-bundle }}
  run: ./bin/controller

- name: Run tests
  env:
    AWS_ENDPOINT_URL: ${{ steps.emulator.outputs.endpoint }}
    AWS_CONFIG_FILE: ${{ steps.emulator.outputs.config-file }}
    AWS_CA_BUNDLE: ${{ steps.emulator.outputs.ca-bundle }}
    AWS_SHARED_CREDENTIALS_FILE: ${{ steps.emulator.outputs.credentials-file }}
    AWS_EC2_METADATA_DISABLED: "true"
    AWS_REGION: us-east-1
    AWS_DEFAULT_REGION: us-east-1
  run: go test ./...
```

### Keep the log when a job fails

```yaml
- id: emulator
  uses: aws/aws-emulator/setup@main
  with:
    version: 1.0.1036

- name: Run tests
  run: ./run-tests.sh

- name: Upload emulator log
  if: failure()
  uses: actions/upload-artifact@cf430e030ddbb5b0abf93d22962f4752f3646cd9 # v7.0.2
  with:
    name: aws-emulator-log
    path: ${{ steps.emulator.outputs.log-file }}
```

### Stop the emulator at the end of the job

The emulator also stops when the job ends. Stop it explicitly if a later step needs a clean shutdown, which also removes its files.

```yaml
- name: Stop AWS Emulator
  if: always()
  env:
    PID: ${{ steps.emulator.outputs.pid }}
  run: |
    if kill -0 "$PID" 2>/dev/null; then
      kill "$PID"
      for _ in $(seq 1 10); do
        kill -0 "$PID" 2>/dev/null || break
        sleep 1
      done
    fi
```

## Location

This action lives in the `setup/` folder of the `aws/aws-emulator` repository. It could move as-is to a separate `aws-actions/setup-aws-emulator` repository without changes.
