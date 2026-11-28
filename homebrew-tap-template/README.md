# homebrew-tap-template

This folder is **not** your tap repo — it's staged here so the file is
version-controlled alongside the app it describes. To actually use it:

1. Create a new GitHub repo named exactly `homebrew-tap` under your account
   (`Akshatthakur22/homebrew-tap`). The name is not arbitrary - Homebrew
   resolves `brew install --cask akshatthakur22/tap/mac-voice` to a repo
   literally named `homebrew-tap` under that user/org.
2. Copy `Casks/mac-voice.rb` from here into that repo's `Casks/` directory.
3. Fill in a real `version` and `sha256` (run `scripts/release.sh` once in
   this repo to get both - see doc/RELEASING.md).
4. Commit and push.

After that, `.github/workflows/release.yml` in *this* repo can keep it
updated automatically on every tagged release - see doc/RELEASING.md for the
one-time secret you need to set up for that.
