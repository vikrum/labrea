# Security regression test plan

Use this checklist when changing secret storage, authentication, CLI output, AWS integration, or packaging. These are test specifications. Run `swift test` for cache unit tests. No manual results are recorded here.

## Setup and evidence

- Use a disposable macOS account on a supported Mac with a Secure Enclave. Debug and release builds currently share the login Keychain. Redirecting files alone does not isolate Keychain items.
- Set `LABREA_CONFIG_DIR` to a fresh temporary directory. Set `AWS_CONFIG_FILE` and `AWS_SHARED_CREDENTIALS_FILE` to separate files inside it. Start each case with fresh fixtures.
- Use unique synthetic values for one active key, one inactive key, and two AWS profiles. Give only one profile a session token. Include unrelated settings and comments in both AWS files. No live AWS calls are needed.
- Compare values in memory. Capture stdout and stderr separately. Record the case ID, revision, macOS version, build type, and pass, fail, or skipped status. Report only the failed assertion, never the values or raw command output.
- After each run, remove only the test fixtures and discard the disposable account when finished.

Run `swift test` on changes and keep caching off for manual checks unless a case specifies otherwise. Use storage doubles for failure injection. Run hardware and release checks against the actual release candidate before shipping. Record skipped checks separately from passes.

## 1. Authentication and cancellation

**Release checks** · [TouchID.swift](../Sources/labrea/TouchID.swift) · [CLI.swift](../Sources/labrea/CLI.swift)

1. **AUTH-01 — Fresh approval.** Run `env` with two active keys. Approve once and verify both values. Immediately repeat the command and cancel. Expect a new prompt, exit 1, and empty stdout on the second invocation.
2. **AUTH-02 — Cancel reads.** Cancel `list`, `aws --profile NAME`, and `exec` individually. Expect exit 1 and empty stdout each time. Use a test child that creates a marker file and verify the file remains absent.
3. **AUTH-03 — Cancel writes.** Snapshot the fixture entries, ciphertext, config, and AWS files. Cancel valid requests to add, replace, remove, toggle, import, and remove an AWS profile. After each cancellation, expect exit 1 and an unchanged snapshot.
4. **AUTH-04 — Fallback and denial.** Approve a read with the login password when Touch ID is unavailable. Verify the requested value. Repeat with authentication unavailable or denied and verify exit 1 with no values released.

### GET request caching

**Release checks** · [GetScope.swift](../Sources/labrea/GetScope.swift) · [RequestCache.swift](../Sources/labrea/RequestCache.swift) · [Unit tests](../tests/labreaTests/RequestCacheTests.swift)

Run the hardened menu bar app and its matching CLI. Use a synthetic, unchecked
`GH_TOKEN` and the [README wrapper](../README.md#reusing-an-approval-with-gh)
in zsh. Put a local stub named `gh` first on `PATH`. Have it check its environment
and record only whether it ran and the token matched. Disable shell tracing.

1. **CACHE-01 — Defaults and cancellation.** With fresh preferences, verify **Cache requests** is off and **15 minutes** is selected. Run the wrapper twice and expect two prompts. Enable caching and cancel the next request. The stub must not run. Retry and verify the prompt names the secret, duration, requesting shell executable and shell PID.
2. **CACHE-02 — Same shell.** Approve `gh pr list`, then run `gh issue list`. Expect the stub to receive the token both times with one prompt total. Verify `GH_TOKEN` remains unset in the parent shell. Run `labrea get GH_TOKEN >/dev/null` in that shell and expect success without another prompt.
3. **CACHE-03 — Isolation.** With a valid approval, repeat the wrapper in a new shell and request another key in the original shell. Both must prompt. Verify `env`, `exec` and `aws --profile NAME` still prompt individually.
4. **CACHE-04 — Invalidation.** Start each check with a cached GET. Replace the secret, change the duration, toggle caching off and on, or restart the app. Each action must cause the next GET to prompt. Verify preferences survive restart. With the app quit, two successive GETs must each prompt.
5. **CACHE-05 — Fixed expiry.** Select **15 minutes** and approve a GET. Repeat after 14 minutes and expect no prompt. Repeat after 16 minutes from the original approval and expect a new prompt. The unit tests check the exact boundary for all three durations.

## 2. Encryption and integrity

**Hardware integration checks** · [Enclave.swift](../Sources/labrea/Enclave.swift) · [Vault.swift](../Sources/labrea/Vault.swift)

1. **ENC-01 — Round trip.** Seal the same nonempty Unicode value twice under the same name. Expect different ciphertexts. Open each with an approved context and compare the original UTF-8 bytes.
2. **ENC-02 — Name binding.** Open a valid sealed value under a different key name. Expect an error and no plaintext.
3. **ENC-03 — Damaged records.** Independently alter the format marker, ephemeral public key, nonce, ciphertext, and tag in memory. Also test truncated and empty records. Every case must return an error without crashing or returning plaintext.
4. **ENC-04 — Storage separation.** Save an environment key. Verify the Keychain record contains the sealed bytes, the vault config contains only metadata, and the config file mode is 0600.

## 3. Release packaging and debug controls

**Release checks** · [Makefile](../Makefile) · [TouchID.swift](../Sources/labrea/TouchID.swift)

1. **REL-01 — Authentication enforced.** Set `LABREA_DEBUG_SKIP_AUTH=1` for the release executable and run `env`. Cancel the required prompt. Expect exit 1 and empty stdout.
2. **REL-02 — Debug command excluded.** Run `debug-raw NAME` against an existing fixture using the release executable. Expect unknown command, exit 2, and empty stdout.
3. **REL-03 — Bundle verification.** Run `codesign --verify --strict build/labrea.app` and `codesign -dv --verbose=2 build/labrea.app`. Require successful verification, identifier `dev.labrea.app`, the expected signing identity for this build, and the `runtime` flag.

## 4. AWS import and recovery

**Automated integration checks** · [AWS.swift](../Sources/labrea/AWS.swift) · [Keychain.swift](../Sources/labrea/Keychain.swift)

1. **AWS-01 — Successful migration.** Import both profiles. Verify each credential response matches its own fixture, including token presence. Confirm each profile uses labrea, migrated plaintext keys are gone, and unrelated settings and comments survive.
2. **AWS-02 — Preflight failure.** Leave the second profile incomplete. Request both imports together. Expect failure before authentication and no changes to either profile, the vault, or either AWS file.
3. **AWS-03 — Storage failure.** Independently simulate a failed Keychain write, a read-back mismatch, and a vault config save failure. Expect an error and intact source credentials for the affected profile. Restore storage, retry, and verify the complete credential set.
4. **AWS-04 — File write failure.** Fail each AWS file save separately. Expect a reported error. Verify a complete credential set remains recoverable from the source or vault, unrelated profiles survive, and recovery produces a working profile. Record any partial changes.
5. **AWS-05 — Manual configuration.** Import a fresh profile with `--no-write`. Verify the vault contains the requested values and both AWS files remain byte-for-byte unchanged.
6. **AWS-06 — Token removal.** Replace a token-bearing profile through the normal save path with a tokenless fixture. Verify the old token is absent from storage and subsequent credential responses.

## 5. Output and secret handling

**Automated CLI checks and manual UI check** · [CLI.swift](../Sources/labrea/CLI.swift) · [App.swift](../Sources/labrea/App.swift)

1. **OUT-01 — Diagnostics.** Check success, cancellation, invalid input, and simulated storage errors. Search stderr, app logs, and error dialogs for every synthetic secret. Expect zero matches. Also check stdout for commands that only list metadata or change state.
2. **OUT-02 — Export scope.** Run `env` and `exec` with an inactive fixture already present in the parent environment. Verify only active environment fixtures are supplied, inactive fixtures are unset, and AWS values are absent. For `env --no-unset`, verify no unset directives are emitted.
3. **OUT-03 — Shell round trip.** Use synthetic values containing spaces, quotes, backslashes, dollar signs, newlines, and Unicode. Load the generated output in clean Bash, Zsh, and fish sessions using the matching shell mode. Compare each resulting value byte-for-byte.
4. **OUT-04 — AWS output.** Request one profile. Require a single parseable credential JSON object on stdout with only the requested profile's credentials. Verify stderr contains no credentials.
5. **OUT-05 — UI masking.** Open the environment and AWS tabs, edit an existing entry, and cancel. Verify stored secret values never appear in clear text and cancellation preserves the original entry.

## Proposed safeguards

These cases depend on design changes and are outside the current regression baseline.

- **GUI-01 — Authenticate changes.** Once GUI authorization is introduced, repeat AUTH-03 for menu bar actions, including AWS configuration changes. Verify cancellation leaves all stores unchanged.
- **ISO-01 — Separate development storage.** Once debug storage is isolated, save identical names with distinct values in both builds. Verify edits and deletions in either build leave the other build's records and settings unchanged.
