# VIPTV organization workspace

This repository is the working directory for the VIPTV organization. `./setup.sh`
clones every org repository into this root; `./update.sh` fast-forwards them and
these notes. Each subdirectory is its own git repository: commit and push inside
the repo that owns the change. This repo's own files (AGENTS.md, docs/, scripts/,
setup.sh, update.sh, run.sh) are the shared notes and tooling.

## Repositories

| Repo | Owns |
|---|---|
| `app` | Kotlin Compose Multiplatform client for Android, Android TV, desktop and web |
| `backend` | Rust API, auth, catalog, continuation, image proxy; serves the web app |
| `core` | Shared Rust engine and its generated wire types; vendored into `backend`, a submodule of `app` |
| `design` | Product specs, copy and the design system; read it before changing UX |
| `playback-gateway` | Ingestion, output jobs and viewer leases |
| `tv-web` | Shared TV client: browser/webOS/Tizen hosts and the native Roku host |
| `video` | Playback adapters and session controller consumed by `tv-web` through hash-pinned vendored source |
| `workspace` | This repo: setup, agent tooling, these notes |

`web`, `desktop`, `tauri-video-plugin`, `android` and `roku`
are archived clients: don't change them or keep their docs in sync.

## Build caches in linked worktrees

Run the build from the linked checkout. Share Gradle's user home, Cargo's registry
and Git downloads. Keep Cargo target directories and Gradle project outputs local
to each worktree. The main backend checkout's ignored Cargo config contains an
absolute target directory, so copying it into another checkout would make their
outputs collide. A fresh backend target directory costs about 3 minutes; sccache
and copying another worktree's target don't shorten it, because most of that
time goes to compiling viptv-server itself. Use `cargo +1.98.0` for the backend.

For Android edit loops see the app repository's `AGENTS.md`. Hosted runners
use the caches restored by each repository's workflow. Check the Android
release job summary for exact native cache hits and phase timings.

## Checks

`./run.sh <repo>` wraps these. Under `/work` agents run targeted tests, each PR's
GitHub Actions check runs the full suite, and the batch gate requires that
check green on the exact `edge` commit.

| Repo | Checks |
|---|---|
| `app` | `./gradlew :composeApp:desktopTest :composeApp:compileAndroidMain :composeApp:compileKotlinWasmJs :composeApp:compileKotlinIosSimulatorArm64 :composeApp:compileTestKotlinIosSimulatorArm64` (`--max-workers=1`) |
| `backend` | `cargo test --manifest-path server/Cargo.toml` and `cargo test --manifest-path server/Cargo.toml --features live-runtime`; `python3 scripts/sync-engine.py check` |
| `core` | `cargo test --workspace --all-features`; regenerate bindings with `cargo run -p viptv-typegen` and `cargo run -p viptv-typegen --bin engine` |
| `design` | `python3 scripts/validate.py` |
| `playback-gateway` | `cargo test --locked --workspace` |

Without `libmpv2`/`patchelf`/`mpv` or `libdbus-1-dev`, `docs/platform-deps.md`
has the `PKG_CONFIG_PATH` and `-x` recipe for `app` desktop tests.

Heavy builds go through `scripts/agents/heavy.sh`, which shares three build slots
across every agent on this machine: the gates' release steps first, then first
come, first served. `scripts/agents/heavy.sh --status` shows each slot's holder
and the waiting line without taking a slot. Each repo's own AGENTS.md has its
toolchain and test gotchas.

## Issues and /work

Every change is a GitHub issue in the owning repo: one issue, one branch, one PR.
`docs/agents/issue-tracker.md` is the lifecycle and `docs/agents/triage-labels.md`
the labels. A bug found outside the current task becomes a new `bug` +
`needs-triage` issue, never a fix on the current branch.

`/work` (`.agents/skills/work/SKILL.md`) runs the queue, covering every
maintainer's issues. In `app` and `backend`, PRs merge into `edge` once their
GitHub Actions check is green; the batch gate tests `edge` and promotes green
commits to `main`, so `main` always builds. When only the iOS simulator run is
left and GitHub has no macOS runner for it, the app gate puts out the dev builds
(TV emulator, Android and desktop feeds, web) first, and moves on to a newer green
commit when there is one; `main` and the `good/` tag still wait for iOS. Subagents
read `docs/agents/work-brief.md`.

## Comments and docs

- No comments by default. Names and structure carry the meaning.
- The one exception: a trap a reader can't see and would break, in one line
  (for example "Coil must be configured before the first image load").
- Never explain, justify or narrate code, and never write history: no issue or
  PR numbers, dates, owner quotes, or "used to / instead of / changed from /
  now". That belongs in commit messages and PRs.
- Docs describe current behaviour and how to work with it, in as few words as
  will do. Delete a doc instead of letting it go stale.
- Screenshots and renders go in the PR body, not in the repository.

## Safety

- Never commit secrets: passwords, keys, tokens, private hosts, certificates,
  `.env` contents or provider URLs. Device values live in the ignored root `.env`.
- Deploys go through Dokploy and are owner-approved. Dokploy has reported failed
  deploys as successful, so prove a deploy by the asset hash the production
  origin serves (address in the private deployment notes). Never run
  `docker compose down -v` against production: it deletes the database.
- Local testing uses the private HTTPS environment (`./.local-https/up.sh setup`,
  `start`, `stop`); plain HTTP isn't representative. Ask the owner for access.
- Emulators: read the ignored `.local-device-testing.md` first, pass an explicit
  ADB serial, and never uninstall the app, clear its data or sign out. Physical
  TVs only on explicit request.

## Environment

- The owner's shell is fish: write helper scripts to a file and run them with
  bash. Redirect noisy output to a file and read it back.
- Docker needs `sudo` (passwordless). The dev images and the backend's gateway
  contract test don't use it: they run on rootless podman.
- The KMP dev instance (backend, gateway) runs in the k3s namespace `viptv`,
  driven by `scripts/agents/k8s-dev.sh` and the ignored `.kmp-dev/kmp.sh`.
  `k8s-dev.sh ensure-images` restores evicted images and reports a deployment
  with no ready pod or disk near the kubelet eviction limit; the systemd --user
  timer in `deploy/systemd/viptv-k8s-dev.timer` runs it every two minutes.
  Other namespaces on the cluster belong to other projects: never touch them.
- Scripts here are plain bash; on Windows use Git Bash or WSL2.

## Physical Roku and beta deployment

Read the host-local `../.local-device-testing.md` before device or deployment work.
It points to private Tailconnect SSH, Dokploy target/rollback and physical-device
verification notes. Keep credentials and private endpoints out of tracked files.
