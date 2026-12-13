# VitalAIze

VitalAIze is a wall screen for teams that build with AI coding agents. This
file holds only what is true of this repository. How to write and how work
runs come from Robert's own instructions and the Masthead plugin.

## What it is built with

- Elixir, a Phoenix LiveView app named `wallboard`: `lib/wallboard` and
  `lib/wallboard_web`, tests in `test/`. CI uses Erlang/OTP 29 and Elixir 1.20.
- The Mac app is Swift, in `macos/`. `macos/build.sh` builds the installer
  and needs the Developer ID to sign it, so it builds only on Robert's Mac,
  never in a cloud session.
- `settings.exs` holds a person's own token and phone number and is never
  committed. `settings.example.exs` is the shared starting point.

## Checks

These are the checks CI runs (`.github/workflows/ci.yml`), each with
`MIX_ENV=test`:

    mix format --check-formatted
    mix compile --warnings-as-errors --force
    mix test --warnings-as-errors

CI also runs Sobelow (the `SOBELOW` flags in `ci.yml`) and `mix hex.audit`.

Two things to know in a cloud session:

- Agents run as root there, and 11 tests that check a file the board may not
  read fail as root. Run the tests without root's file powers:
  `setpriv --bounding-set=-dac_override,-dac_read_search -- mix test --warnings-as-errors`.
  `.claude/push-check.cmd` does this when it runs as root.
- The formatter of Elixir 1.21 disagrees with 1.20 on at least one file, so
  check the format with Elixir 1.20, as CI does.

## Where things are

- Issues live on GitHub, in `kyroco/vitalaize`. The decisions are in the
  issues and their comments; there is no `docs/adr` folder.
- How to use the board is in the wiki, its own repository
  (`kyroco/vitalaize.wiki`). `docs/test-guide.md` and `docs/mac-app-checks.md`
  are walks through on real machines.

## Landing

Work lands through Landfall on the `landing` branch (`PROJECT_LANDFALL` in
`.claude/settings.json`), and Robert moves `landing` to `main`. The checks
Landfall runs are listed in `landfall.toml`. A cloud session installs
`landfall` at start (`.claude/hooks/install-landfall.sh`). Push only your own
work branch, and nothing to `main`.
