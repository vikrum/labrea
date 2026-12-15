# labrea

Keep secrets off disk.

A menu bar app for keeping environment secrets in the macOS keychain, plus a CLI
that exports whichever ones are marked active into your shell.

## Install

    make install      # builds, copies to ~/Applications/labrea.app, links ~/.local/bin/labrea, launches it

Override `APPDIR`, `BINDIR` or `SIGN_ID` as make variables if needed.

## Use

Click the key icon in the menu bar to open the labrea window; click it again (or
press Esc) to close it. Right-click the icon for Open and Quit. The window has two tabs:

- **Environment**: plain keys. Add, replace, delete, and check the ones `labrea env` should export.
- **AWS**: one card per profile, with its keys, region, and whether `~/.aws/config` routes it
  through labrea. You can add a profile, replace its keys, delete it, fix a profile that
  `~/.aws/credentials` overrides, and move profiles still in that file into labrea.

Values are write-only in the UI; only names are shown.

In a shell:

    eval "$(labrea env)"            # export active keys, unset inactive ones
    labrea env --shell fish | source
    labrea exec -- npm run deploy   # run one command with the active keys
    labrea list                     # ✓ = active
    labrea on KEY / labrea off KEY
    pbpaste | labrea add KEY        # or `labrea add KEY` for a hidden prompt
    labrea rm KEY

Re-running `eval "$(labrea env)"` picks up whatever is checked now. Keys you
unchecked are unset, unless you pass `--no-unset`.

Every CLI command except `help` and `app` asks for Touch ID each time it runs.
There is no grace period. The system's "Use Password" fallback covers the case
where Touch ID is unavailable, such as when the lid is closed. The menu bar app
is not gated, because it never shows values.

A shell function makes this a one-word reload:

    lb() { eval "$(command labrea env)"; }

## AWS credentials

labrea can act as an AWS `credential_process`, so access keys don't have to
sit in `~/.aws/credentials`:

    labrea aws import s3 umber      # one Touch ID prompt for the whole import

For each profile, this:

1. stores the keys in the Keychain as `S3_AWS_ACCESS_KEY_ID`, `S3_AWS_SECRET_ACCESS_KEY`
   and, if present, `S3_AWS_SESSION_TOKEN`. They start unchecked, so `labrea env` won't export them.
2. reads them back to verify them,
3. adds `credential_process = ~/.local/bin/labrea aws --profile s3` (as an absolute path)
   to `[profile s3]` in `~/.aws/config`,
4. deletes the key lines (and the section, if it is then empty) from `~/.aws/credentials`.
   This step is required: the AWS CLI prefers the credentials file over `credential_process`.

`labrea aws rm PROFILE` deletes a profile's keys and its `credential_process` line
(region and other settings stay). `--no-write` on import stores the keys but leaves both files alone and prints the config lines to add.
`AWS_CONFIG_FILE` and `AWS_SHARED_CREDENTIALS_FILE` are honored. No backup is written,
because a backup would put the keys back on disk.

Each `aws` command (and each process of any SDK-based tool) runs `labrea aws`, which
asks for Touch ID every time.

## How it stores things

- Values: login keychain, generic-password items with service `labrea`, account = key name.
- Names + active flags: `~/Library/Application Support/labrea/config.json` (0600).

The app and the CLI are **the same binary** (the CLI is a symlink into the app bundle).
The keychain's access list trusts the binary that created an item, so the CLI reads
values without prompting. The binary is ad-hoc signed, so the signature changes when
you rebuild, and the first read after a rebuild prompts once per key. Choose "Always
Allow". Signing with a stable identity (`make install SIGN_ID="Apple Development: …"`)
avoids this.
