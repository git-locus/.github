# Locus `.github`: build, run and deploy

This repository is the **life cycle hub** of [Locus](https://locus.now). It holds:

- the **fullstack Dockerfile** that packages Django and Next.js in a single image,
- the **nginx configuration**, with automatic HTTPS through Let's Encrypt,
- the **`docker-compose.yml`** for local development,
- the **GitHub Actions workflows** that build the image and hand it to the Azure deploy,
- the organization-wide community files (`CONTRIBUTING.md`, `SECURITY.md`, `CODE_OF_CONDUCT.md`, the pull request template and the issue forms), which GitHub applies as defaults to every repository of the organization that has none of its own.

If you want to contribute, start from [CONTRIBUTING.md](CONTRIBUTING.md).

---

## Layout

```
.github/
├── Dockerfile              # Multi-stage build of the fullstack image
├── supervisord.conf        # Supervisord: runs the API, the digest, first-idea and scheduled ideas schedulers, the client, oauth2-proxy, nginx and certbot renewal
├── app.env.example         # Template of the production environment variables
├── docker-compose.yml      # Local development environment
├── nginx/
│   ├── nginx.conf              # nginx config for the local docker compose
│   ├── nginx.fullstack.conf    # nginx template for the production container
│   ├── security-headers.conf   # Shared security headers, included by both the HTTPS
│   │                           # server block and `location /static/` of nginx.fullstack.conf
│   ├── security-csp.conf       # Baseline Content-Security-Policy for what nginx and Django answer
│   └── nginx-acme.conf         # Temporary nginx config for the ACME challenge
├── scripts/
│   ├── init-https.sh       # Entrypoint: generates nginx.conf, gets the TLS certificate, starts supervisord
│   ├── send-digest-loop.sh # Daily digest scheduler (supervisord program `digest`)
│   ├── test-send-digest-loop.sh  # Tests of the scheduler, run by the Scripts workflow
│   ├── first-idea-dm-loop.sh # First-idea message scheduler (supervisord program `first-idea-dm`)
│   ├── test-first-idea-dm-loop.sh  # Tests of that scheduler, run by the Scripts workflow
│   ├── scheduled-publish-loop.sh # Scheduled ideas publisher (supervisord program `scheduled-publish`)
│   ├── activity-loop.sh    # Nightly work on the activity records (supervisord program `activity`)
│   ├── test-activity-loop.sh  # Tests of that scheduler, run by the Scripts workflow
│   ├── heartbeat-loop.sh   # Self-check and ping of an external monitor (supervisord program `heartbeat`)
│   ├── test-heartbeat-loop.sh  # Tests of that loop, run by the Scripts workflow
│   ├── test-scheduled-publish-loop.sh  # Tests of that publisher, run by the Scripts workflow
│   ├── test-nginx-embedder-policy.sh   # Checks the landing exemption from the embedder policy (also at /it), through nginx itself when a container runtime is there
│   ├── test-nginx-bare-redirects.sh    # Checks that every gated path answers its bare form with an absolute redirect
│   └── test-nginx-blob-whitelist.sh    # Checks the whitelist of blob URLs nginx may fetch for avatars
├── CONTRIBUTING.md         # How to contribute (organization default)
├── SECURITY.md             # How to report a vulnerability (organization default)
├── CODE_OF_CONDUCT.md      # Code of conduct (organization default)
├── LICENSE                 # GNU Affero General Public License v3
├── NOTICE                  # Copyright, attribution and origin terms (AGPL section 7)
├── TRADEMARKS.md           # Name and logo policy
├── agents/
│   └── locus-platform-guardian.agent.md   # Development and review agent for the whole workspace
├── profile/
│   └── README.md           # Public page of the GitHub organization
└── .github/
    ├── CODEOWNERS
    ├── dependabot.yml      # Automatic dependency updates
    ├── PULL_REQUEST_TEMPLATE.md   # Pull request template (organization default)
    ├── ISSUE_TEMPLATE/     # Issue forms (organization default)
    └── workflows/
        ├── deploy.yml      # Build and sync towards the Azure infrastructure
        ├── security.yml    # Security checks on this repository
        ├── scripts.yml     # Tests and lints the shell scripts of the image
        ├── dast-zap.yml    # Weekly DAST scan (ZAP) of production, with the compose stack as fallback
        ├── scorecard.yml   # OpenSSF Scorecard of the repository (runs once it is public)
        └── site-health.yml # Manual check of the site and its certificate in production
```

---

## Docker image

The `Dockerfile` is a **multi-stage** build:

| Stage | Base | Purpose |
|---|---|---|
| `client-deps` | `node:26-alpine3.24` | Installs the npm dependencies with `npm ci`, from the lockfile of the client |
| `client-builder` | `node:26-alpine3.24` | Builds Next.js in `standalone` mode |
| `api-builder` | `python:3.12-alpine3.24` | Installs the Python dependencies with `uv` |
| `final` | `python:3.12-alpine3.24` | Runtime image with nginx and supervisord, plus the Node binary of `node:26-alpine3.24` |

Every stage runs the same Alpine release (`ALPINE_VERSION` in the Dockerfile), and the final one takes Node from the official `node` image (`NODE_VERSION`), so production runs the Node the client's tests run on. The build fails if that Node cannot write dates in the language of the page. The tags follow the latest patch of each version at every build; a new version of Python, Node or Alpine is a change to the Dockerfile.

The final image runs eleven programs under supervisord:

- `gunicorn`: the Django API on `127.0.0.1:8000` (loopback only, nginx talks to it that way),
- `digest`: the daily digest and weekly discovery scheduler (see below),
- `first-idea-dm`: the first-idea message scheduler (see below),
- `scheduled-publish`: the scheduled ideas publisher (see below),
- `activity`: the nightly work on the sign-in and activity records (see below),
- `translate`: the translation of ideas and comments (see below),
- `node server.js`: standalone Next.js on `127.0.0.1:3000`,
- `oauth2-proxy`: the single sign-on gate in front of `/admin/`, on `127.0.0.1:4180`,
- `nginx`: the public reverse proxy, exposing `:8080` (HTTP to HTTPS redirect) and `:8081` (HTTPS),
- `certbot-renew`: a loop that renews the TLS certificate,
- `heartbeat`: the self-check that pings an external monitor (see below).

### Daily digest and weekly discovery

The digest e-mail needs no external scheduler: the `digest` program runs `scripts/send-digest-loop.sh`, which sleeps until `DIGEST_RUN_AT_UTC` (default `06:30`, that is 07:30 in winter and 08:30 in summer in Europe/Rome) and then runs `python manage.py send_digest` as the `django` user. The command sends at most one digest per person per calendar day, so a second run is harmless. A failed run is logged and the loop carries on with the next day.

Right after the digest the same program runs `python manage.py send_weekly` (the weekly discovery e-mail, overridable with `DIGEST_WEEKLY_COMMAND`). That command sends at most one e-mail per person per calendar week in Europe/Rome, so the first run of a week sends it and the other days do nothing; a failing digest does not stop it. Both are switched on by the same `DIGEST_ENABLED=1`.

It is **off unless `DIGEST_ENABLED=1`** is in the container environment (`app-env-base`, see below): without it the program only sleeps and sends nothing. The time is plain UTC arithmetic, so the image needs no time zone database. A container that restarts across the run time skips that day, and the next digest covers it (the window reaches back to the previous digest, 48 hours at most). Output goes to the container logs.

To check the scheduler without waiting for the time of day, run `sh scripts/test-send-digest-loop.sh`. To try the real commands on one account, `python manage.py send_digest --dry-run --username <name>` and `python manage.py send_weekly --dry-run --username <name>` inside the container count what they would send and send nothing.

### First-idea message

The `first-idea-dm` program runs `scripts/first-idea-dm-loop.sh`, which every `FIRST_IDEA_DM_INTERVAL` seconds (default `300`) runs `python manage.py send_first_idea_dms` as the `django` user. The command sends the Locus Team private message to each author whose first idea is at least ten minutes old, once per person, so an extra run is harmless. A failed run is logged and the loop carries on. It is **off unless `FIRST_IDEA_DM_ENABLED=1`** is in the container environment (`app-env-base`); it also needs `LOCUS_TEAM_USERNAME`, the account that writes the message. Without them the program only sleeps. `sh scripts/test-first-idea-dm-loop.sh` checks the scheduler; `python manage.py send_first_idea_dms --dry-run --username <name>` inside the container counts what it would send.

### Scheduled ideas

The `scheduled-publish` program runs `scripts/scheduled-publish-loop.sh`, which every `SCHEDULED_PUBLISH_INTERVAL` seconds (default `60`) runs `python manage.py publish_scheduled` as the `django` user. The command publishes the queued ideas whose time has come, through the normal publishing path, and tells their authors. A run starts only when the previous one has ended, so runs of the loop never overlap (and the command is safe to run twice at once anyway); a run that takes longer than `SCHEDULED_PUBLISH_TIMEOUT` seconds (default `300`) is cut. A failed run is logged and the loop carries on. It is **off unless `SCHEDULED_PUBLISH_ENABLED=1`** is in the container environment (`app-env-base`): without it the program only sleeps, so a deploy never starts it by itself, and ideas people queue wait until it is switched on. `sh scripts/test-scheduled-publish-loop.sh` checks the loop.

### Sign-in and activity records

The `activity` program runs `scripts/activity-loop.sh`, which once a day at `ACTIVITY_RUN_AT_UTC` (default `03:10`) runs `python manage.py nightly_activity` as the `django` user (override the command with `ACTIVITY_COMMAND`). The command writes the totals of the missing days and weeks, which hold no account, merges the small groups of the periods older than 90 days, and then deletes the sign-in and activity records older than 90 days and the reads by the team older than 12 months, as the Data Retention Policy promises. Last it copies the figures of Cloudflare, Google Search Console, Bing Webmaster Tools, Azure and the database for the admin's Edge, Search and Platform pages (`import_external_metrics`); a service without its key in `app.env` (`CLOUDFLARE_API_TOKEN`, `GOOGLE_SEARCH_KEY`, `BING_WEBMASTER_KEY`) is skipped, and a failing one never fails the run. Because the deletion is a promise, the loop is **always on** and has no switch. The command is safe to run twice and catches up on days it missed, so a container that restarts across the run time only delays the work by a day. A failed run is logged and the loop carries on. `sh scripts/test-activity-loop.sh` checks the loop.

### Translation of ideas and comments

The `translate` program runs `python manage.py translate_pending --loop` as the `django` user: one pass every 20 seconds over the queue of ideas and comments waiting for a translation, within the daily budget of characters (the app's own settings, see the api's `docs/translation.md`). It runs only when `TRANSLATOR_KEY` is in the container environment (`app-env-base`, together with `TRANSLATOR_REGION` and, if it ever changes, `TRANSLATOR_ENDPOINT`): without it the program only sleeps, nothing is queued and ideas show as written. The key belongs to an Azure AI Translator resource in a European region, in the free tier.

### Heartbeat to an external monitor

The `heartbeat` program runs `scripts/heartbeat-loop.sh` as the `nginx` user. Every `HEARTBEAT_INTERVAL` seconds (default `300`) it checks, from inside the container, that the API answers on `127.0.0.1:8000/healthz/`, that nginx answers 200 for `/` and `/api/categories/` over HTTPS (the public name is resolved to the loopback listener, so the certificate is verified as a browser would) and that the certificate nginx serves is valid for at least `HEARTBEAT_MIN_CERT_DAYS` more days (default `14`). When every check passes it calls `HEARTBEAT_URL`. After `HEARTBEAT_FAILURES_BEFORE_ALERT` failing rounds in a row (default `2`, so a restart during a deploy does not alert) it calls the same URL plus `/fail`, with the reasons as the body. The first round waits `HEARTBEAT_START_DELAY` seconds (default `90`).

`HEARTBEAT_URL` is the ping URL of a heartbeat monitor in the style of Healthchecks.io: the monitor alerts when the pings stop (the VM or the container is down) and when a `/fail` arrives. The URL is a credential: it is never logged, and it goes only into the `app-env-base` secret of the Key Vault (see below), never into a file. Without it the program only sleeps. The checks use the loopback address, so they do not pass through a CDN and do not depend on how it treats automated clients; a problem that exists only between the visitor and the CDN is not seen by them.

To try the loop without a monitor, run `sh scripts/test-heartbeat-loop.sh`.

### Exposed ports

| Container port | Protocol | Destination |
|---|---|---|
| `8080` | HTTP | 301 redirect to HTTPS (and the ACME challenge) |
| `8081` | HTTPS | Application traffic (Next.js, and `/api/*` to Django) |

---

## TLS and HTTPS

On first start, the entrypoint `scripts/init-https.sh`:

1. generates `nginx.conf` from the template, substituting `${DOMAIN}`,
2. hands `/etc/letsencrypt`, the certbot work and log directories, the ACME webroot and nginx's own directories to the `nginx` user (this also fixes a volume that a root-run container filled earlier),
3. starts nginx in HTTP-only mode to answer the Let's Encrypt **ACME challenge**,
4. runs `certbot certonly --webroot` to get the certificate,
5. if certbot fails (for example the domain is unreachable), generates a **self-signed certificate** as a fallback,
6. starts `supervisord` with all the programs.

The script itself runs as root; steps 3 to 5 run as the `nginx` user (`su-exec`), so the private key is written by the same unprivileged user that nginx and the renewal loop run as.

Automatic renewal is handled by a supervisord program (`certbot-renew`) that runs `certbot renew` every 12 hours and, after a renewal, reloads nginx without downtime (the deploy hook sends `HUP` to the nginx master, which is what `nginx -s reload` does). The certbot output goes to the container logs (journald on the VM). Certbot renews only when less than 30 days remain before expiry.

To check the renewal path without touching the certificate in use, run `su-exec nginx certbot renew --dry-run` inside the container (as the `nginx` user, which owns the certificate; it uses the Let's Encrypt staging environment).

**Required variables:**

```
DOMAIN=locus.now
LETS_ENCRYPT_EMAIL=ops@locus.now
```

---

## Local development

### Prerequisites

- Docker, or Podman with `podman-compose`
- A `.env` file at the root of this repository, created from `app.env.example` (the fake defaults are enough for development)

### Start

```bash
# from the .github folder
docker compose up
# or with podman:
podman compose up
```

The `api/` and `client/` repositories must be checked out next to this one, because the compose file mounts them. The compose starts four services (there is no Postgres: locally Django uses `settings_dev`, which defaults to SQLite):

| Service | Image | Purpose |
|---|---|---|
| `azurite` | `mcr.microsoft.com/azure-storage/azurite` | Azure Blob Storage emulator |
| `api` | `ghcr.io/astral-sh/uv:python3.12-alpine` | Django with hot reload (`runserver`) |
| `client` | `node:26-alpine` | Next.js with hot reload (`npm run dev`) |
| `nginx` | `nginx:alpine` | Reverse proxy on `http://localhost:8080` |

The sources of `api/` and `client/` are mounted as volumes, so code changes show up without a rebuild.

The `client` service uses `node:26-alpine`, the Node version of the client's `test.yml` workflow and of the production image.

### Checking changes locally

The compose stack is the recommended way to verify things end to end. No populated `.env` is needed:

```bash
cd .github
podman compose up --build -d      # or docker compose
podman compose logs -f            # follow the logs
curl -i http://localhost:8080/api/categories/   # smoke test

# API tests with Azurite (the whole suite passes inside the compose)
podman compose exec api uv run pytest

podman compose down -v            # cleanup
```

To check changes to the production image (Dockerfile, supervisord, `nginx.fullstack.conf`, `init-https.sh`), build it directly:

```bash
podman build -t locus-fullstack .github
podman run --rm -p 8080:8080 -p 8081:8081 --env-file .github/.env locus-fullstack

# Users, redirect, ACME path, SSO gate, reload hook, logs (about 30 s, no network needed)
sh .github/scripts/test-nginx-non-root.sh locus-fullstack
```

---

## Deploy to Azure

Branches, pull requests and the promotion of `dev` to `main` are described once, in [CONTRIBUTING.md](CONTRIBUTING.md). Two things matter for this repository. A merge to `main` of `api` or `client` deploys to production, so it is promoted only deliberately and always through a pull request with a plain merge commit. And `main` of this repository is protected: changes go through a pull request here too. Update the READMEs and other Markdown documents a change makes stale in the same pull request.

### Flow overview

```
push to main (api / client / .github)
        │
        ▼
  deploy.yml workflow
  ├─ Checkout of api, client, .github
  ├─ docker build → fullstack image
  ├─ docker push → GHCR (ghcr.io/git-locus/locus:<sha>)
  └─ git push sync/<run-id>-<sha> → docker2azure4student
                                          │
                                          ▼
                                    Workflow B (infrastructure repo)
                                    └─ Deploys the container to the Azure VM
                                       (docker pull with retries, then restart)
```

`docker2azure4student` (the infrastructure repository) holds no code of its own: its two workflows call the public template [morph-eos/docker2azure4student](https://github.com/morph-eos/docker2azure4student) at a **fixed release** (the `@vX.Y.Z` tag after the repository name in `.github/workflows/deploy-from-sync.yml` and `rollback.yml`). The Terraform that runs on a deploy is that release's; to take a newer one, read its release notes and change the version in both files (one pull request). A rollback of the infrastructure takes a tag of the template as `git_ref`.

The workflow always rebuilds the image from `main` of **both** `api` and `client`: you cannot release only one of them. `deploy.yml` has a `concurrency` (`group: deploy-production`, `cancel-in-progress: false`), so two close dispatches queue instead of overlapping.

### Triggers

`deploy.yml` runs on:

- a `push` to `main` of this repository (`.github`), only when relevant files change (`Dockerfile`, `nginx/**`, `supervisord.conf`, `scripts/**`, `app.env.example`, `docker-compose.yml`, `deploy.yml`),
- a `repository_dispatch` of type `deploy` sent by `api` or `client` (their `notify-deploy.yml` has a similar `paths-ignore`, so documentation-only changes do not deploy),
- a manual `workflow_dispatch` from the GitHub UI.

### Required secrets and variables

The secrets and variables are configured in the **environment `production`** of this repository (Settings, Environments), not at repository level: the environment is limited to the `main` branch, so a workflow on any other branch (a pull request, a test branch) cannot read them. The jobs of `deploy.yml` and `dast-zap.yml` declare `environment: production`.

| Name | Type | Description |
|---|---|---|
| `APP_CLIENT_ID` | Environment variable | Client ID of the "locus-deploy-bot" GitHub App (installed on `api`, `client` and `docker2azure4student` with Contents: Read and write; the workflow caps the token to that permission) |
| `APP_PRIVATE_KEY` | Environment secret | Private key (.pem) of the "locus-deploy-bot" GitHub App. To rotate it: generate a new key in the App's settings, set the secret, delete the old key |
| `REGISTRY_LOGIN_SERVER` | Environment variable | For example `ghcr.io` |
| `IMAGE_REGISTRY` | Environment variable | For example `ghcr.io/git-locus` |
| `IMAGE_NAME` | Environment variable | For example `locus` |
| `DOMAIN` | Repository variable | The production domain probed by the ZAP scan |

The image is pushed to the registry with the workflow's own `GITHUB_TOKEN` (`packages: write`), so no registry credential is stored: the package `locus` must grant this repository write access (package settings, Manage Actions access).

Set a secret with `gh secret set --env production --repo git-locus/.github NAME` (it asks for the value) and a variable with `gh variable set --env production --repo git-locus/.github NAME --body VALUE`. Values that are not sensitive are variables: they show unmasked in the logs and are readable by anyone who can write to the repository.

### Protection of `main` and of the deploy

- `main` has a ruleset: a pull request, the five jobs of the Security workflow passing, no force push, no deletion, **no bypass** (administrators included). Merge commits are the team's style and stay allowed.
- Third-party actions must be pinned to a full commit SHA (a repository setting), workflows get a read-only token by default, and the deploy takes `source_repo` and `source_sha` of a dispatch only if they have the expected shape.
- The ZAP scan does not run on pull requests: its fallback mints the App token, which a pull request must never reach.
- `api` and `client` call this repository with a short-lived token of a second GitHub App, installed only on this repository with *Contents* permission. Its client id and key are kept in each of the two repositories, in the `dispatch` environment that only `main` can use.

`APP_ENV_VARS_B64` is not a secret of this repository: it lives in `docker2azure4student` and is used only to initialise `app-env-base` in Key Vault the very first time an environment is deployed (see below).

### Updating the production environment variables

`app.env.example` in this repository stays the reference for **which** variables exist. Once an environment has been created, the current values no longer live in a GitHub secret: they live in the `app-env-base` secret of the Azure Key Vault of the environment, which the deploy workflow reads and reassembles on every run. Only two identities can read that Key Vault's secrets (access policy, not RBAC): the `locus-deploy` service principal (used by the pipeline through OIDC) and the VM's managed identity (read only, used by the VM). No human account has access by default.

To add or change a variable:

1. Whoever needs to do it gives themselves temporary access (this requires the Owner or Contributor role on the subscription):

   ```bash
   az keyvault set-policy --name <key-vault-name> --upn <your-email> \
     --secret-permissions get list set
   ```

2. Read, edit and rewrite `app-env-base`:

   ```bash
   az keyvault secret show --vault-name <key-vault-name> --name app-env-base \
     --query value -o tsv | base64 -d > .env
   # edit .env with an editor
   base64 -w0 .env > .env.b64
   az keyvault secret set --vault-name <key-vault-name> --name app-env-base --file .env.b64
   shred -u .env .env.b64
   ```

3. Revoke the access as soon as you are done:

   ```bash
   az keyvault delete-policy --name <key-vault-name> --upn <your-email>
   ```

4. The change takes effect on the next deploy (the workflow rereads `app-env-base` on every run).

### Web push keys (VAPID)

Web push stays off while `VAPID_PUBLIC_KEY` and `VAPID_PRIVATE_KEY` are unset: nothing is sent, devices cannot register and the client hides every push control. A maintainer generates the pair once and adds it to `app-env-base` with the procedure above. Never paste the private key in a repository, an issue or a chat.

| Variable | Description |
|---|---|
| `VAPID_PUBLIC_KEY` | Public key, base64url text of the 65-byte point. The API gives it to browsers. |
| `VAPID_PRIVATE_KEY` | Private key, base64url text of the raw 32-byte key. A secret. |
| `VAPID_SUBJECT` | Contact the push services may use, `mailto:` or https. Defaults to `mailto:ops@locus.now`. |

To generate a pair, run this once in the `api` container (it prints both values; copy them straight into the secret and close the terminal):

```python
import base64
from py_vapid import Vapid
from cryptography.hazmat.primitives import serialization as ser

key = Vapid()
key.generate_keys()
b64 = lambda raw: base64.urlsafe_b64encode(raw).rstrip(b"=").decode()
print("VAPID_PRIVATE_KEY=" + b64(key.private_key.private_numbers().private_value.to_bytes(32, "big")))
print("VAPID_PUBLIC_KEY=" + b64(key.public_key.public_bytes(ser.Encoding.X962, ser.PublicFormat.UncompressedPoint)))
```

Keep the same pair for good: changing it makes every existing browser subscription stop working until people turn push on again.

### Reserved usernames key

`USERNAME_RESERVATION_KEY` is required: the API refuses to start without it. It is the key of the HMAC that keeps the username of a deleted account reserved without storing the name. Generate it once with `openssl rand -base64 48` and add it to `app-env-base` with the procedure above. Never paste it in a repository, an issue or a chat. Keep the same value for good: changing or losing it releases every reserved name, which is the only consequence (nobody is locked out).

### Logs and memory in production

On every deploy, `docker2azure4student` prepares the VM (2 GiB of swap with `vm.swappiness=10`, persistent journald capped at 300 MB) and starts the container with the `journald` log driver, so the nginx, Next.js and Django logs survive the `docker rm` of the next deploy. Gunicorn recycles its workers (`--max-requests` with jitter, see `api/entrypoint.sh`). An Azure Monitor alert e-mails the subscription Owners when the VM's available memory falls below a threshold. Details are in the Observability section of the `docker2azure4student` README.

The site is watched by the heartbeat the container sends to an external monitor (the `heartbeat` program, see above). The `site-health.yml` workflow is a check you run by hand: it asks for the home page and reads the certificate from GitHub's network. It is not scheduled, because a bot filter in front of the site can answer requests from GitHub's runners with a 403.

Where to look first when something is slow:

1. Log Analytics, table `AppRequests`: duration and failures of the Django requests.
2. The VM metrics in the portal (available memory), and `free -m` on the VM for swap.
3. The host logs: `journalctl CONTAINER_NAME=app-service --since "2 days ago"` for nginx timings, 4xx/5xx responses and Next.js errors.

---

## License

Locus is free software under the [GNU Affero General Public License v3](LICENSE) (`AGPL-3.0-only`), with the terms of the [NOTICE](NOTICE) and the [name and logo policy](TRADEMARKS.md). `api` and `client` carry the same license files.

---

## Related repositories

The repositories of the project, and what each one does, are listed in [CONTRIBUTING.md](CONTRIBUTING.md). This one orchestrates the build and the deploy, and hands the image to `docker2azure4student`, which deploys it on Azure.

---

## Security

To report a vulnerability, follow [SECURITY.md](SECURITY.md).

### Active hardening

- **Unprivileged processes**: the API (gunicorn) runs as `django`, Next.js as `nextjs`, oauth2-proxy as `oauth2proxy` and both nginx (master and workers) and the certbot renewal loop as `nginx`, each started by supervisord with its own `user=` (see `Dockerfile` and `supervisord.conf`). The listening ports (8080 and 8081) need no privilege. Only supervisord and `init-https.sh` stay root, to start each program as its user and to hand the certificate and nginx directories to `nginx`. `scripts/test-nginx-non-root.sh` runs a built image without network and checks the processes' users, the redirect, the ACME path, the SSO gate, the reload and the logs. It needs a container engine, so the `Scripts` workflow does not run it. nginx cannot reopen `/dev/stdout` unless it owns the pipe supervisord gave it, which is why its program starts through a wrapper that hands the pipes over before dropping privileges.
- **Next.js and gunicorn on loopback**: `node server.js` binds to `HOSTNAME=127.0.0.1` and gunicorn (`api/entrypoint.sh`) to `127.0.0.1:8000`, neither to `0.0.0.0`, since nginx talks to both over loopback anyway. So even if a future `docker run` published port 3000 or 8000 by mistake, the process would still refuse outside connections instead of relying only on that port not being published today.
- **`/admin` behind GitHub-organization SSO**: `nginx.fullstack.conf` asks oauth2-proxy (a separate process on `127.0.0.1:4180`, GitHub provider only, members of the `git-locus` organization) through `auth_request` before forwarding any request to `/admin/`. Without a valid session the user is redirected straight to the GitHub login (`--skip-provider-button`) and Django is never reached. Django's own staff login stays on top as an independent second layer, so a compromised oauth2-proxy session alone is not enough. The same gate covers `/staff/` (self-service TOTP enrollment). Each gated prefix also has an exact-match location for its bare form (`/admin`, `/staff`) that redirects to the slashed path with the scheme and host spelled out: without it nginx completes the redirect with the container's own listen port (8081), which is not reachable from outside. `scripts/test-nginx-bare-redirects.sh` checks that every gated prefix has one (it runs in the `Scripts` workflow). Configuration: `OAUTH2_PROXY_CLIENT_ID`, `_CLIENT_SECRET` and `_COOKIE_SECRET` in the `app-env-base` secret of Key Vault (see above), and an OAuth App created on GitHub under the organization's Settings, Developer settings, OAuth Apps, with callback `https://<domain>/oauth2/callback`.
- **TLS**: TLSv1.2 and 1.3 only, Mozilla Intermediate ciphers, OCSP stapling, `ssl_session_tickets off`.
- **Headers**: HSTS for one year with preload, a restrictive CSP, `X-Frame-Options DENY`, `Referrer-Policy strict-origin-when-cross-origin`, a `Permissions-Policy` that blocks camera, microphone, payment and USB and lets only Locus's own pages ask for the position (`geolocation=(self)`, for the button that moves the place picker to where the person is; the browser still asks the person), and COOP, CORP and COEP. COEP is `require-corp` on every response except the landing document (`/`, and its address in another language such as `/it`), where `$embedder_policy` (a `map` in the http block of the nginx files) makes it `unsafe-none`: that page embeds Instagram's player, a cross-origin document that sends no embedder policy, and nothing in Locus uses cross-origin isolation. The client's CSP allows `frame-src https://www.instagram.com` for the same reason. They are shared between the HTTPS server block, `location /static/` and the frontend location through `include nginx/security-headers.conf` (nginx's `add_header` does not inherit between blocks, so declaring them only partly would silently lose the rest). Every response carries a single copy of each: the headers Django also sets (HSTS, `X-Content-Type-Options`, `X-Frame-Options`, `Referrer-Policy`, COOP) are dropped with `proxy_hide_header` and replaced by nginx's. The CSP baseline lives in `nginx/security-csp.conf` and is added to everything except the frontend routes: the client overlays its own stricter nonce-based policy there (`client/src/middleware.js`, see the [client security notes](https://github.com/git-locus/client/blob/main/docs/security.md)), so those responses carry only that one. The baseline keeps `'unsafe-inline'` and must still be safe on its own for everything nginx serves directly (for example `/static/`), where no Next.js middleware ever runs.
- **security.txt**: `/.well-known/security.txt` is the one dot path let through the hidden-files block (an exact `location =` match). nginx proxies it to the frontend, which serves the file from `client/public/.well-known/`.
- **Real client address behind Cloudflare.** `nginx/cloudflare-real-ip.conf` lists Cloudflare's published ranges (`set_real_ip_from`) and sets `real_ip_header CF-Connecting-IP`. A connection from one of those ranges is the proxy and nginx takes the person's address from the header; a connection from anywhere else is taken as it is and its header is ignored, so the per-address limits below and the logs cannot be fooled by a forged header. The file does nothing while no proxy is in front. `scripts/refresh-cloudflare-ranges.sh` rewrites the list from the two lists Cloudflare publishes (review the diff, then commit); `scripts/test-nginx-real-ip.sh` checks the file and, through nginx, that a header from outside the ranges is ignored and one from a trusted address is honoured.
- **nginx rate limits**, per zone: `auth_zone` 5r/m on the login, signup and password reset endpoints, `upload_zone` 2r/s on uploads and support tickets (request bodies capped at 12 MB for a post image, an avatar or a chat message and 32 MB for a ticket, against 100 MB elsewhere), `media_zone` 100r/s (burst 200) on `/api/media/` and `api_zone` 20r/s in general. `crawl_zone` (30r/m per address, burst 5) applies to the pages served by Next.js, but only to a crawler (a user agent containing `bot`, `crawl` or `spider`) asking for a category narrowed by `?subcategories=`: every combination of subcategories is another address, so a crawler that follows the filter links never finishes, and each page is rendered and read from the API. Everyone else has an empty key, which is not limited. `deep_filter_zone` (30r/m for the whole server, burst 10) applies to a category narrowed by two or more subcategories that is asked for as a whole document, not by the app moving between pages (which sends the `RSC` header): such requests, which can come from any number of addresses and carry every header a person's browser carries, share one counter, so a flood of them cannot take the pages from everyone else. A page narrowed by subcategories is also answered with `X-Robots-Tag: noindex, nofollow`. `scripts/test-nginx-crawler-limit.sh` runs the rule through nginx. The pictures have a budget of their own because a page loads dozens of them at once and people behind one address (a class, an office) share it. `limit_req` and `limit_conn` both answer 429, never 503, so a rejection is not mistaken for an outage. `limit_conn` allows 250 concurrent requests per address and counts HTTP/2 streams, not connections.
- **nginx capacity and picture cache**: `worker_connections 8192`, sized for HTTP/2 (each proxied request holds two connections and one visitor can have about a hundred in flight), and a server-wide cap of 3000 requests in flight (`limit_conn total_conn_zone`) that answers 429 before the connection budget runs out, because past that point nginx can only answer 500 and a cache for `/api/media/` in `/var/lib/nginx/media-cache` (200 MB, entries expire after a day without a hit). Only responses Django marks `Cache-Control: public` are stored, which are the landing pictures and the pictures of published ideas. Avatars and a picture not yet attached to an idea are `private`, so nginx never stores them and every request reaches Django and its permission check. The response header `X-Cache-Status` (`HIT`, `MISS`) tells whether a picture came from the cache. The cache is per container, so it starts empty after a deploy. A picture of a deleted idea can still be served from it for up to a day, the same time browsers keep it.
- **Guest reads cache**: what a person without an account reads (feed, ideas, comments, categories, profiles, search) is the same for every guest, and Django marks it `Cache-Control: public, max-age=60` with `Vary: Cookie`. `/api/` has a cache for it in `/var/lib/nginx/api-cache` (50 MB, entries expire after 10 minutes without a hit); only responses marked public are stored. A request that sends a session cookie has a different `Vary` key and Django never marks a logged-in answer public, so a person logged in is never served a guest's copy, and a guest never gets one made for a member. Errors (401, 404, 429) are not stored. `X-Cache-Status` shows `HIT` or `MISS`. The per-address limits (`api_zone`, `conn_zone`) count a cached answer too.
- **Avatars through nginx**: Django checks on every request that the avatar is in use (it is open to guests, like the profiles and ideas that show it), but it no longer downloads the picture. It answers with an `X-Accel-Redirect` to the internal location `/_blob/` and a signed, one minute URL of the blob in `X-Blob-Url`; nginx fetches the bytes from Azure Blob Storage over TLS (certificate verified) and keeps them in `/var/lib/nginx/blob-cache` (100 MB, a day). Only a URL that matches the whitelist in `nginx.fullstack.conf` is fetched: `https` on `*.blob.core.windows.net`, container `locus-media`, `avatars/<name>`, with a query; anything else is a 404 and nothing leaves the server. The visitor's headers (cookies included) are not passed to storage, `x-ms-*` headers are dropped, and `/_blob/` is `internal`, so it cannot be requested directly. `scripts/test-nginx-blob-whitelist.sh` tests the whitelist (it runs in the `Scripts` workflow). The API turns this on with `MEDIA_ACCEL_REDIRECT` (always on in production, off in development, where the API streams the bytes itself).
- **Filtered deploy trigger**: see the Triggers section above.

### Security CI workflows

| Workflow | Trigger | What it does |
|---|---|---|
| `security.yml` | PR to `main`, weekly cron, `workflow_dispatch` | hadolint, trivy-config (CRITICAL, HIGH, MEDIUM), shellcheck, actionlint, zizmor, gitleaks (full history with an allowlist) |
| `scripts.yml` | PR touching `scripts/**`, the nginx files it checks, `workflow_dispatch` | shellcheck and the tests of the real client address (`scripts/test-nginx-real-ip.sh`), of the digest, first-idea, scheduled ideas and activity schedulers and of the heartbeat (`scripts/test-send-digest-loop.sh`, `scripts/test-first-idea-dm-loop.sh`, `scripts/test-scheduled-publish-loop.sh`, `scripts/test-activity-loop.sh`, `scripts/test-heartbeat-loop.sh`), plus the nginx checks (`scripts/test-nginx-blob-whitelist.sh`, `scripts/test-nginx-bare-redirects.sh`, `scripts/test-nginx-crawler-limit.sh`, `scripts/test-nginx-permissions-policy.sh`, `scripts/test-nginx-embedder-policy.sh`) |
| `dast-zap.yml` | weekly cron (Monday), `workflow_dispatch` | Runs a ZAP baseline scan against production (`https://$DOMAIN`). If production does not answer, it starts the ephemeral docker compose stack of `api` and `client` (branch `dev`) and scans `http://localhost:8080` instead, and the run is flagged with an error. The JSON, HTML and Markdown reports are uploaded as the `zap_scan` artifact. The scan never fails the run on findings |
| `site-health.yml` | `workflow_dispatch` (by hand) | Checks that `https://$DOMAIN/` answers 200 and that the TLS certificate it presents has at least 14 days of validity (behind Cloudflare, that is Cloudflare's certificate for visitors, not the one on the VM). If it fails, GitHub notifies about the failed workflow. It takes a few seconds and the repository is public, so it uses no paid minutes. |

The `api` and `client` repositories have similar `security.yml` workflows (bandit, semgrep, pip-audit or npm audit, CodeQL, trivy-fs, gitleaks). Every action used is pinned to a full commit SHA.
