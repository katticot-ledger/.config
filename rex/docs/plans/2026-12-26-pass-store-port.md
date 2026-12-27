# Pass store port to a second Mac — findings and runbook

**Date:** 2026-12-26
**Done on:** Intel MacBook Pro, macOS 26.7.3 (`x86_64`), user `keitaatticot`
**Goal:** `~/.config/rex` behaves the same on a machine that is not the Mac mini, and a
missing capability is *absent*, not broken.

## What made the config non-portable, and what fixed it

| cause | fix (in this repo) |
|---|---|
| `rename_with_jev` read its API key from the mini's `pass` yet advertised the binding everywhere, so the popup died after its 4 s sleep | `init.lua` gates both the action and `ctrl+b shift+j` on `jev_key_available()` — env var, pass entry, or 1Password account list. File checks only: `io.popen` is unavailable in Rex and init.lua loads before the server accepts connections, so the gate must not exec |
| `pass show` was the only key source | `rename_with_jev.py` tries env → `pass` → `op read` |
| the shell-prompt heuristic matched `keita@` | matches `getpass.getuser()` instead |
| the agent launcher built `PATH` for an Apple-silicon brew prefix | `supervisor.lua` carries `/usr/local/bin` too |
| nothing said what a machine could actually run | `bin/rex-doctor`: per-machine table, read-only, never prompts, exit 1 when a core row is missing |

## Installing gpg and pass on macOS without admin, brew source builds, or GPG Suite

Each of these cost real time to discover; none is obvious from the error messages.

1. **brew cannot deliver gpg on Intel macOS 26.** Intel is a Tier 3 platform now:
   `brew install gnupg` prints its own `[y/n]` prompt, then refuses with
   `This is a Tier 3 configuration` and exits 1. Answered either way. Bottled formulae
   still install fine (`gnu-getopt`, `tree` did), so the refusal is about *source builds*.
2. **gpg without admin:** static micromamba, then conda-forge.
   `curl -Ls https://micro.mamba.pm/api/micromamba/osx-64/latest | tar -xj bin/micromamba`,
   `micromamba create -y -p ~/.local/share/gnupg-env -c conda-forge gnupg`, and symlink
   `gpg gpg2 gpgconf gpg-agent gpg-connect-agent gpg-error` into `~/.local/bin` so agents
   and non-login shells find them. Then re-run `rex-doctor`: its `jev key` row should flip.
3. **`pass` on macOS needs GNU getopt.** With the BSD one every command dies as
   `Error: q::c:: is not in the password store`, which reads like a store problem and is not.
   `brew install gnu-getopt` (bottled), then link `/usr/local/opt/gnu-getopt/bin/getopt`
   into `~/.local/bin`. This shadows BSD getopt user-wide — expected.
4. **`pass` needs no package manager.** It is one bash script:
   `git clone --depth 1 https://git.zx2c4.com/password-store ~/src/password-store` and
   symlink `src/password-store.sh` to `~/.local/bin/pass`. `tree` is only for `pass ls`.
5. **The store key must travel mini → laptop.** The tailnet exposes only the mini's `Apple`
   account (`tailnet policy does not permit you to SSH as user "keita"`), while the store key
   lives in `keita`'s `~/.gnupg`. So the export runs on the mini:
   `gpg --export-secret-keys <fpr> | ssh <laptop-user>@<laptop> gpg --batch --import`
6. **gpg 2.5 imports the cv25519 encryption subkey as a stub.** `--list-secret-keys` looks
   perfect, `--with-colons` shows `ssb#`, and decryption fails with
   `no secret key` / `Pas de clef secrète`. Re-importing does not help: copy the subkey's
   key material directly —
   `scp ~/.gnupg/private-keys-v1.d/<subkey-keygrip>.key <laptop>:.gnupg/private-keys-v1.d/`,
   `chmod 600`, `gpgconf --kill gpg-agent`. Only then does `pass show` return the entry.

## Verification that counts

- `rex-doctor`: `core ok`, and the `jev key` row naming its source.
- `pass show typesafe/api-key | wc -c` → same byte count as the mini (the value is never
  printed or copied into a shell variable).
- `rex api call server.config_reload` → `diagnostics: []`, and
  `client.keymap` contains `rename_with_jev`, i.e. the gate opened by itself once the
  store entry existed. No config edit, no per-machine keymap.
- The API key itself: one `jev-latest` call through `uv run --with typesafe-sdk` returned a
  sane label, which is the only proof the key is *valid* rather than merely present.

## Residual, by design

- The store used to list a second recipient whose secret key existed on no machine. Trimmed
  to the live key on 2026-12-26 with `pass init`, after tagging the store
  `pre-reencrypt-20261226` so the old ciphertext (and any future recovery with that key)
  stays reachable in history. All 41 entries re-decrypted on both machines afterwards.
- The laptop holds a copy of the store key. A laptop-owned key added to `.gpg-id` is the
  tidier long-term shape, at the cost of one re-encrypt.
- `~/.local/bin/getopt` now shadows BSD getopt for that user, for pass's sake.
