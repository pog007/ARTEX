# Windows installer for ARTEX (drop-in)

`install.ps1` gives an upstream [BaaRai/ARTEX](https://github.com/BaaRai/ARTEX) checkout the same
two-option installer that `install.sh` provides on Linux/macOS, on Windows with Docker Desktop.

It is **additive**: copy the `windows-installer/` directory into a clean checkout and run it. Nothing
in the upstream tree is patched, so updating is `git pull` with no conflicts.

```powershell
git clone https://github.com/BaaRai/ARTEX.git
cd ARTEX
copy windows-installer .     # or: git checkout <this fork> -- windows-installer
powershell -ExecutionPolicy Bypass -File .\windows-installer\install.ps1
```

The script locates the checkout by looking for `docker-compose.yml` next to itself and one level up.
If it lives somewhere else, pass `-RepoRoot C:\path\to\ARTEX`.

## Requirements

- **Docker Desktop** installed and running, with Compose v2 and the **buildx** plugin (the checkout
  build is BuildKit-only; Desktop ships it).
- Option ② (local build) additionally needs **Go >= 1.26.11** and **Node >= 20.9**.

## What each option does

**① all-Docker** — writes `.env` (Postgres password, optional `ANTHROPIC_API_KEY`), generates the
`ARTEX_RUNNER_TOKEN` the panel and the runner authenticate with, stamps `ARTEX_VERSION` /
`ARTEX_REVISION` from `git describe`, builds the four images from this checkout and starts the stack
on <http://localhost:8787>.

Two details that a naive `docker compose up -d` gets wrong on Windows:

- `artex-worker` and `artex-egress-proxy` sit in the `build-only` profile and are never built by
  `up -d`; the first task then dies with `No such image: artex-egress-proxy:local` (#900).
- On Docker Desktop the base file's host bind mounts (`./data`, `./keys`, `./skills`) make the
  agent-isolation self-test refuse to start and the panel crash-loops. The script layers
  `docker-compose.desktop.yml`, which swaps those mounts for named volumes, so isolation stays
  **enabled** (no `-dev-insecure-no-isolation`).

**② local build & run** — either connects to an existing PostgreSQL (published on
`127.0.0.1:5432` only, or asks for connection details) or starts a reusable `artex-pg` container and
forces the chosen password into it. Then it builds the static frontend with
`npm ci --ignore-scripts` and compiles the embedded binary with `-ldflags` version stamping.
`config.json` is generated with its ACL restricted to the current user.

## Migrating an existing bind-mount install

The overlay moves `./data` and `./keys` into Docker volumes. If the database already holds sealed
secrets, seed the volumes **before the first `up`** — the script warns and aborts when it finds a
populated `./keys` or `./data` without `ARTEX_SECRET_KEY` in `.env`:

```powershell
docker compose -f docker-compose.yml -f docker-compose.desktop.yml create artex
docker compose -f docker-compose.yml -f docker-compose.desktop.yml cp ./keys/. artex:/app/keys
docker compose -f docker-compose.yml -f docker-compose.desktop.yml cp ./data/. artex:/app/data
```

## Uninstall

Delete `windows-installer/`. The installer writes only `.env` and (option ②) `config.json` at the
checkout root, plus Docker volumes `data`, `keys`, `skills` and `pgdata`.

## patches/

`patches/` holds improvements to upstream files that this installer does not need but that were
written alongside it, kept as a plain `git diff` so they can be offered upstream instead of being
carried in a fork:

- `0001-install-sh-reuse-postgres-and-node-guard.patch` — reuse an existing `artex-pg` container,
  force the chosen password into it, and fail early when Node is older than 20.9.
