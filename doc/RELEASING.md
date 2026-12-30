# Releasing MacVoice via Homebrew

How a tagged release turns into `brew install --cask akshatthakur22/tap/mac-voice`,
what each piece does, and what's still manual.

## How the pieces fit together

```
git tag v1.0.0 && git push origin v1.0.0
        │
        ▼
.github/workflows/release.yml  (runs in THIS repo)
        │
        ├─ job: build-and-release
        │     scripts/release.sh  → builds, signs, zips MacVoice.app
        │     gh release create   → uploads MacVoice.zip to a GitHub Release
        │
        └─ job: bump-homebrew-tap   (needs TAP_DEPLOY_KEY secret - see checklist)
              checks out Akshatthakur22/homebrew-tap
              bumps version + sha256 in Casks/mac-voice.rb
              commits + pushes directly to that repo
                      │
                      ▼
        anyone runs: brew install --cask akshatthakur22/tap/mac-voice
        brew downloads the zip from the GitHub Release named by the cask's `url`
```

Two separate GitHub repos are involved: this one (`MacVoice`, the app), and
a second one you need to create (`homebrew-tap`, just the cask recipe).
Homebrew requires that second repo to be named exactly `homebrew-tap` under
your account for the short `akshatthakur22/tap/mac-voice` install command to
resolve.

## What each file does

- **`scripts/release.sh`** — builds a universal (arm64+x86_64) Release
  binary, assembles `MacVoice.app`, signs it, zips it, and prints/writes the
  SHA-256. Shares its signing logic with the existing `scripts/create_dmg.sh`:
  if a Developer ID certificate is installed it signs properly (hardened
  runtime + entitlements) and notarizes if a `notarytool` profile also
  exists; if not, it **ad-hoc signs** (`codesign --sign -`), same as
  `create_dmg.sh`'s existing fallback. No script change is needed when you
  get a Developer ID later — see "Later" below.

- **`.github/workflows/release.yml`** — runs `release.sh` on a `v*.*.*` tag
  push, uploads the zip to a GitHub Release, then (if set up) bumps your tap.

- **`homebrew-tap-template/Casks/mac-voice.rb`** — the cask recipe, staged
  here because it needs to live in a *different* repo (see
  `homebrew-tap-template/README.md` for exactly how to move it there).

- **`scripts/bump_cask.sh`** — the same version/sha256 bump the CI job does,
  runnable by hand against a local `homebrew-tap` checkout.

## The security tradeoff that's actually in effect

The cask's `postflight_steps` block runs `xattr -cr` on the installed app
right after Homebrew places it in `/Applications` (syntax: `run "/usr/bin/xattr",
args: ["-cr", "{{appdir}}/MacVoice.app"]` — `postflight do` plus
`system_command` is the *old*, deprecated spelling on current Homebrew;
`{{appdir}}` is a literal template token this DSL expands at run time, not
Ruby string interpolation). This was a deliberate choice, made explicitly
after weighing it, not a default: **every install via this tap strips
quarantine automatically, so nobody sees the "Not Opened" Gatekeeper dialog
and nobody needs to touch System Settings.**

What that actually costs, stated plainly:

- Apple's notarization malware scan never runs on this binary — it never
  does either way, ad-hoc signed or not, but stripping quarantine also
  removes the one visible signal to a user that this is unverified software
  from an indie developer, not something Apple has scanned.
- Homebrew still verifies the downloaded zip's sha256 against the one
  published in the cask before extracting it, so a corrupted or
  tampered-in-transit download is still caught — this only removes
  Gatekeeper's separate, additional check at launch time.
- Because ad-hoc signatures are a hash of the binary, they're different on
  every build. macOS ties Microphone/Accessibility TCC grants to the
  signing identity, so **users will likely have to re-grant both
  permissions after every update** until you have a real Developer ID —
  the `postflight_steps` block doesn't change this, it only affects
  Gatekeeper's launch-time block, not TCC's separate permission store.

If you'd rather users see and explicitly accept the unsigned-app warning
instead, delete the `postflight_steps` block and the caveats should mention
the manual "Open Anyway" / `xattr -cr` steps again (git history has the
earlier version of this file with that wording).

## Later: with an Apple Developer account ($99/year)

Once you enroll:

1. **Create a Developer ID Application certificate** in Xcode (Settings →
   Accounts → your team → Manage Certificates → "+" → "Developer ID
   Application") or via the Apple Developer portal. This installs into your
   keychain; `scripts/release.sh` auto-detects it
   (`security find-identity -v -p codesigning`) and switches to proper
   signing — hardened runtime + `Resources/MacVoice.entitlements` — with no
   script edits needed.

2. **Set up notarization credentials**, once, locally:
   ```sh
   xcrun notarytool store-credentials macvoice-notarize \
     --apple-id "you@example.com" \
     --team-id "YOURTEAMID" \
     --password "an-app-specific-password"
   ```
   (App-specific password from appleid.apple.com, not your main password.)
   `release.sh` already checks for a profile named `macvoice-notarize` (or
   whatever `$MACVOICE_NOTARY_PROFILE` is set to) and notarizes + staples
   automatically when found — again, no script change.

3. **On CI**, you can't interactively store a keychain profile, so instead:
   - Import the Developer ID cert + private key as a base64 `.p12` secret,
     and add a step that does `security import` into a temporary keychain.
   - Store `APPLE_ID`, `APPLE_TEAM_ID`, and an app-specific password (or an
     API key via `--key`/`--issuer` for `notarytool`, which avoids needing
     your Apple ID password in CI at all — prefer this) as repo secrets.
   - Call `xcrun notarytool submit ... --wait` the same way `release.sh`
     does locally, using those CI secrets instead of a keychain profile.
   This repo doesn't have this wired up yet (it needs your actual
   credentials, which I can't generate) — flag it back to me when you have
   the account and I'll add the CI-side signing/notarization steps.

4. **Remove the `postflight_steps` quarantine-strip block** from the cask
   once releases are notarized — Gatekeeper will approve a notarized app on
   its own, so there's nothing left to work around, and permissions survive
   updates since the signing identity is now stable.

5. **Submitting to the official `homebrew-cask` repo** (optional, once
   signed+notarized — Homebrew's cask audit rejects unsigned/unnotarized
   apps, which is *why* you're on your own tap right now):
   - Read https://docs.brew.sh/Adding-Software-to-Homebrew#casks and
     https://docs.brew.sh/Cask-Cookbook first — requirements change.
   - Fork `homebrew/homebrew-cask`, add `Casks/mac-voice.rb` there (same
     content, Homebrew's audit may ask for small formatting changes).
   - Run `brew audit --cask --online mac-voice` and `brew style --fix` locally.
   - Open a PR; `brew bump-cask-pr` is the usual tool once the cask already
     exists upstream and you're just releasing a new version.
   - Once merged, your own tap becomes redundant for this cask (but keep it
     — it's useful for pre-release testing before every submission).

## Checklist — what you need to create or do by hand

- [ ] **Create `Akshatthakur22/homebrew-tap`** on GitHub (public repo, name
      must be exactly `homebrew-tap`).
- [ ] **Copy `homebrew-tap-template/Casks/mac-voice.rb`** into that repo's
      `Casks/` folder and push it (even with placeholder version/sha256 —
      the first real tag push will overwrite them if the token below is set
      up; otherwise run `scripts/bump_cask.sh` by hand once).
- [x] **Give the workflow push access to `homebrew-tap`** with a deploy
      key (done 2026-12-30): an SSH key that can write to `homebrew-tap`
      and nothing else, does not expire, and is not tied to a person.
      To redo it:
      ```sh
      ssh-keygen -t ed25519 -N "" -f tapkey
      gh repo deploy-key add tapkey.pub -R Akshatthakur22/homebrew-tap --allow-write \
        --title "MacVoice release workflow (cask bump)"
      gh secret set TAP_DEPLOY_KEY -R Akshatthakur22/MacVoice < tapkey
      rm tapkey tapkey.pub
      ```
      A fine-grained PAT ("Contents: Read and write" on `homebrew-tap`
      only) in a `TAP_REPO_TOKEN` secret also works. With neither, the
      `bump-homebrew-tap` job skips itself (by design, won't fail your run)
      and you bump the cask by hand with `scripts/bump_cask.sh`.
- [ ] **Verify the GitHub Actions runner image** actually has the macOS 26
      SDK before trusting the workflow (see the comment in
      `.github/workflows/release.yml`) — push a test tag and check the
      "Show toolchain" step's output; adjust `runs-on:` if the build fails
      on a missing SDK.
- [ ] **Decide your version number**, then:
      ```sh
      git tag v1.0.0
      git push origin v1.0.0
      ```
      This alone triggers the whole pipeline above.

## A newer Homebrew gate: untrusted-tap

Confirmed live against Homebrew 7.0.17: a third-party (non-homebrew/core)
tap is gated by a separate trust mechanism, per-user, stored in
`~/.homebrew/trust.json` (or `$XDG_CONFIG_HOME/homebrew/trust.json`). This
is unrelated to Gatekeeper/quarantine — it's Homebrew itself deciding
whether to load a tap's cask definition at all.

In practice this turned out to be a non-issue for the normal install path:
`brew install --cask akshatthakur22/tap/mac-voice` on a machine that's never
seen this tap prints `==> Trusted cask akshatthakur22/tap/mac-voice` and
proceeds on its own — no separate `brew trust` step needed. Only `brew info
--cask` (without installing) refused outright until the tap was trusted
first. So the one-line install command is genuinely enough; you don't need
to document a `brew trust` step for normal installs.

## Testing the install on a clean Mac

1. On a Mac that has never run MacVoice (or a fresh user account — TCC and
   quarantine are both per-user):
   ```sh
   brew install --cask akshatthakur22/tap/mac-voice
   ```
2. Confirm it installed to `/Applications/MacVoice.app`.
3. Confirm quarantine is actually gone and launch it directly — with the
   `postflight_steps` block in place, this should need no Finder
   right-click, no System Settings detour, and show no Gatekeeper dialog:
   ```sh
   xattr -l /Applications/MacVoice.app   # should NOT list com.apple.quarantine
   open /Applications/MacVoice.app
   ```
4. Grant Microphone and Accessibility when prompted; confirm dictation works.
5. `brew upgrade --cask mac-voice` after a second tagged release; confirm
   you're prompted to re-grant permissions (expected pre-Developer-ID, since
   ad-hoc signing changes identity every build) and that the app still
   launches cleanly afterward (still no Gatekeeper dialog).
6. `brew uninstall --zap --cask mac-voice` then check the `zap` paths listed
   in the cask are actually gone.
