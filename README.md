# labrea

Keep secrets off disk/plaintext.

labrea stores API keys, tokens and AWS credentials in the macOS Keychain,
encrypted to a key in the Mac's Secure Enclave. A menu bar app manages them;
a CLI exports them into a shell or serves them to AWS tools after Touch ID.

<img width="712" height="760" alt="Screenshot 2026-12-15 at 13 59 32" src="https://github.com/user-attachments/assets/dc22b1f9-7cfc-446d-b600-513ed0ecdd57" />

## Requirements

- macOS 14+ on Apple silicon or an Intel Mac with a T2 chip
- Swift 6 toolchain (Xcode or command-line tools)

## Install

```sh
make install
```

Builds a release binary, installs `~/Applications/labrea.app`, symlinks
`~/.local/bin/labrea` (must be on `PATH`) and launches the app.

| Variable | Default | Purpose |
|---|---|---|
| `APPDIR` | `~/Applications` | app location |
| `BINDIR` | `~/.local/bin` | CLI symlink location |
| `SIGN_ID` | `-` (ad-hoc) | code-signing identity; see [Rebuilds](#rebuilds) |

Other targets: `app`, `run`, `clean`, `uninstall`. Uninstalling leaves Keychain
items and config in place.

## The app

Click the menu bar icon to open or close the window (Esc also closes it).
Right-click for **Open** and **Quit**. The app shows key names, not values.

**Environment tab.** One row per key. The checkmark controls whether
`labrea env` exports it; new keys start checked. The pencil replaces a value; the
trash deletes the key. Names use letters, digits and `_`, and can't start with a digit.

**AWS tab.** One card per profile, with its region, masked keys and a status line:

| Status | Meaning | Action |
|---|---|---|
| credential_process → labrea | set up | none |
| `~/.aws/config` doesn't send this profile to labrea | missing `credential_process` line | **Fix** |
| `~/.aws/credentials` still has keys for this profile | AWS reads that file first | **Remove from file** |

**Add profile** stores keys and sets `credential_process` for the profile. The
pencil replaces a profile's keys; an empty session token removes the stored one.
The trash deletes the keys and the `credential_process` line. Profiles still in
`~/.aws/credentials` are listed with **Move into labrea**.

**Settings tab.** **Cache requests** is off by default. Enable it to reuse an
approved `labrea get NAME` for **15 minutes** (default), **1 hour**, or **12 hours**
while the menu bar app runs. Hits never extend the timer. Changing the setting
or duration, or quitting the app, clears all cached keys. See the
[GitHub CLI example](#reusing-an-approval-with-gh) for how this works in zsh.

**Footer.** Copy the load command, toggle **Open at login**, **Quit**.

## The CLI

Every command except `help` and `app` requires Touch ID or the login password.
Only matching `get` requests can reuse an approval when caching is enabled.

| Command | Action |
|---|---|
| `labrea env [--shell sh\|fish] [--no-unset]` | print `export` lines for checked keys, `unset` lines for unchecked |
| `labrea exec [--] CMD [ARGS...]` | run `CMD` with checked keys in its environment |
| `labrea get NAME` | print one value, checked or not |
| `labrea list` | list keys (`✓` = checked) and AWS profiles |
| `labrea add NAME` | store or replace a value (hidden prompt, or stdin) |
| `labrea rm NAME...` | delete keys |
| `labrea on NAME...` / `off NAME...` | check / uncheck keys |
| `labrea aws --profile NAME` | print credentials for AWS `credential_process` |
| `labrea aws import PROFILE... [--no-write]` | move profiles from `~/.aws/credentials` into labrea |
| `labrea aws rm PROFILE...` | delete a profile's keys and `credential_process` line |
| `labrea app` | open the app |

Exit status: 0 success, 1 error or cancelled authentication, 2 usage error,
127 `exec` couldn't run `CMD`.

```sh
eval "$(labrea env)"               # bash, zsh
labrea env --shell fish | source   # fish
labrea exec -- npm run deploy      # one command only
pbpaste | labrea add OPENAI_API_KEY
```

`labrea get` prints the raw value followed by a newline. On failure it prints
nothing to stdout and exits nonzero.

`labrea env` reflects the current checkmarks each time it runs. Values are
single-quoted, so special characters pass through unchanged. When reading stdin,
`add` strips one trailing newline.

### Reusing an approval with gh

Uncheck `GH_TOKEN` in **Environment** so `labrea env` leaves it out of future
exports. If you already exported it, run `unset GH_TOKEN` in the current shell.
Add this function to `~/.zshrc` or source it from your existing `gh.sh` file.

```sh
gh() {
  local token
  token=$(labrea get GH_TOKEN) || return
  GH_TOKEN=$token command gh "$@"
}
```

Enable **Settings → Cache requests** and select **15 minutes**. With the menu
bar app running, try these commands in the same zsh session.

```sh
gh pr list     # Approve access to GH_TOKEN
gh pr view 42  # Reuses the approval within 15 minutes of the first call
gh issue list  # Still uses the original deadline
```

The wrapper passes the token to each `gh` invocation without exporting it to
the rest of your shell. Cancelling the prompt stops the function before it
runs `gh`.

**The approval applies to this shell.** zsh runs `labrea get GH_TOKEN` before
it starts `gh`. A direct `labrea get GH_TOKEN` or another function making the
same request in that shell can also read the token without a prompt. A new
shell or a different secret needs fresh approval. Leave caching off if you
don't trust everything that can run in the shell.

## AWS

labrea acts as a `credential_process` for AWS tools:

```ini
[profile s3]
credential_process = /Users/you/.local/bin/labrea aws --profile s3
```

Each time an AWS tool needs credentials for the profile, it runs labrea, which
requires Touch ID and prints the credentials as JSON.

`labrea aws import PROFILE...` copies each profile's keys from
`~/.aws/credentials` into labrea, confirms the Keychain stored them, adds the
`credential_process` line, then deletes the keys from `~/.aws/credentials`.
Nothing is changed unless every profile can be read. Other lines in both files
are left as they were, and no backup is made. `--no-write` stores the keys
and prints the lines to add by hand.

Keys are stored as `<PROFILE>_AWS_ACCESS_KEY_ID`, `<PROFILE>_AWS_SECRET_ACCESS_KEY`
and `<PROFILE>_AWS_SESSION_TOKEN` (uppercased; other characters become `_`; no
prefix for `default`). `labrea env` doesn't export them.

Notes:
- Each `labrea aws --profile NAME` invocation prompts, even with **Cache requests** enabled.
- Keys in `~/.aws/credentials` take precedence over `credential_process`.
- Stored session tokens are served as is; replace them when they expire.

## Security

**Design**
- Values are encrypted with ECIES (P-256, HKDF-SHA256, AES-256-GCM) to a Secure
  Enclave key. The key can't be exported, and each use requires Touch ID or the
  login password; the Secure Enclave enforces this.
- Ciphertext can't be decrypted on another Mac.
- labrea doesn't write values to disk unencrypted.
- Without a password prompt, only the labrea binary can read its Keychain items.
- Release builds use the hardened runtime, which blocks `DYLD_INSERT_LIBRARIES` injection.

**GET cache scope**

- The app keeps the individual value's AES key in memory. The CLI still reads
  and authenticates the current ciphertext on every hit. A replacement needs
  fresh approval. The cache never holds the Secure Enclave key or an LAContext.
- The SHA-256 lookup includes the user, config path, variable name, ciphertext,
  requesting executable and shell paths and file identities, and shell PID and
  start time down to microseconds. The command may restart under the same shell.
- Both ends of the local socket check the peer's audit token, user, login
  session, hardened runtime and matching code signature hash. If the app is
  unavailable or the caller cannot be identified, GET prompts normally.

**Limits**
- Approving a prompt releases the values that command asked for, including when
  another process started it.
- For a direct shell invocation, the shell is the requester. For a program
  invoking `labrea get`, labrea checks the program and its immediate shell
  parent. Scripts using the same interpreter under that shell can share an
  approval. Arguments and script contents are outside the cache identity.
- Only `get` consults or populates the cache. Commands such as `env`, `exec`
  and `aws` still require fresh authentication.
- Exported values are ordinary environment variables.
- Anyone at the unlocked Mac can change settings or edit and delete keys
  through the app. The UI never displays stored values. Anyone with access
  to a shell with a matching approval can read the value through the CLI.
- Values are tied to this Mac's Secure Enclave. They're lost if you move to
  another Mac, erase this one, or delete the `labrea-enclave` Keychain item.

labrea is provided as is, without warranty, and hasn't been independently audited.

## Storage

| What | Where |
|---|---|
| Encrypted values | login Keychain, service `labrea`, account = key name |
| Secure Enclave key handle | login Keychain, service `labrea-enclave`, account `key-v1` |
| Names, checkmarks, profile tags | `~/Library/Application Support/labrea/config.json` (0600) |
| Cache preference and duration | macOS user defaults for the app |
| Cached per-value decryption keys | menu bar app memory only |
| AWS wiring | `credential_process` lines in `~/.aws/config` |

Each stored value is a 4-byte format marker, a one-time P-256 public key, and
the AES-GCM nonce, ciphertext and tag. The key name is used as associated data.

The CLI is a symlink to the app's executable. Keychain items trust the binary
that created them, so the CLI reads them without a Keychain prompt.

### Rebuilds

Ad-hoc signatures change on every build, so after a rebuild macOS asks for the
login password once per Keychain item. Choose **Always Allow**. A stable identity
avoids this: `make install SIGN_ID="Apple Development: …"`.

## Shell history

`shell/` keeps secrets typed at the prompt out of `~/.zsh_history`.

- `zsh-history-filter.zsh`: source it from `~/.zshrc`. A command that looks
  like it holds a secret (`export X_TOKEN=…`, `--password=…`,
  `Authorization: Bearer …`, `sk-…`, `ghp_…`, `AKIA…`) stays in the session's
  up-arrow history but is not written to the file. A leading space keeps any
  command out of history.
- `scrub-zsh-history [-n] [file]`: removes matching entries already in the
  file, using the same rules. `-n` lists only line numbers, dates and matching
  rules. Before replacing the file, the scrubber takes both zsh's default
  `.LOCK` and the file lock used by `HIST_FCNTL_LOCK`. It carries over entries
  appended since the scan and aborts if the file no longer starts with the
  snapshot. An incremental history write can be deferred while the lock is
  busy. Keep other sessions open until the scrub finishes so they can retry.

Matching is by pattern, so a secret with no recognizable name or prefix gets
through.

## Development

```
Sources/labrea/
  main.swift       entry point: app without arguments, CLI with them
  App.swift        status item, window, tabs
  CLI.swift        commands, env/exec, quoting
  AWS.swift        credential_process, import, profile overview
  Ini.swift        line-preserving editor for ~/.aws files
  Vault.swift      key list and checkmarks
  Enclave.swift    Secure Enclave key, encryption
  Keychain.swift   Keychain storage
  TouchID.swift    authentication
  GetScope.swift   GET caller and shell identity
  RequestCache.swift  in-memory GET keys and local socket
```

- `swift build` produces an unhardened debug binary. Cache access requires
  the hardened app build.
- `swift test` checks GET cache lifetime, invalidation, and caller identity.
- `zsh -f tests/zsh-history.zsh` checks the filter and scrubber using temporary
  history files and isolated zsh sessions.
- `LABREA_CONFIG_DIR`, `AWS_CONFIG_FILE` and `AWS_SHARED_CREDENTIALS_FILE`
  redirect config files.
- Debug builds only: `LABREA_DEBUG_SKIP_AUTH=1` skips Touch ID and uses a
  separate Secure Enclave key (`key-v1-debug`) without the user-presence
  requirement; `labrea debug-raw NAME` prints a stored item's size and first bytes.
- Debug builds share the login Keychain. Use throwaway names and delete them
  afterwards, along with `key-v1-debug`.

## Not supported

- **gcloud.** It has no command hook for normal user logins.
- **Viewing values** in the app.
- **Sync or backup.** Values decrypt only on the Mac that stored them.
