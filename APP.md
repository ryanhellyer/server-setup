# APP.md — fix the app's deployment so it works on the real server

**Audience:** the LLM (or person) that wrote the Node app, `SERVER.md` and
`deploy.sh`.

**What this is:** a correction sheet. The app itself is fine; `SERVER.md` and
`deploy.sh` were written for a bare-metal server that does not exist, which is
why `deploy.sh` stops with *"Missing systemd unit 'spam-destroyer'"* and why the
site is currently down.

Read this before changing anything else.

---

## 1. The one sentence version

The app runs in a **Podman container** on a host with **no Node, no app-level
systemd unit and no host nginx**. `deploy.sh` must upload to
`/home/ryan/www/spam-destroyer-node`, build **inside** a container, and restart
the **`spam-destroyer` container**. The systemd check must be deleted, not
satisfied.

---

## 2. Where the bad assumptions came from

`SERVER.md` describes a machine that is not this one:

| `SERVER.md` says | Reality |
|---|---|
| `systemctl start spam-destroyer`, `/etc/systemd/system/spam-destroyer.service` | App is a compose service named `spam-destroyer`; nothing app-level runs under host systemd |
| `ExecStart=/usr/bin/node server/server.ts` | There is no `node` on the host at all (`node: command not found`) |
| `HOST=127.0.0.1`, `PORT=3000` published/loopback | The app must listen on `0.0.0.0:3000` **inside its container**; nothing is published to the host |
| `DB_HOST=127.0.0.1` | MariaDB is the container `mariadb` |
| `REDIS_URL=redis://127.0.0.1:6379` | Redis is the container `valkey` (no password on this box) |
| `nginx -t` / `systemctl reload nginx` on the host | nginx is a container; its config lives in the **server-setup** repo |
| host cron + `flock` | systemd timer `server-spam-sync.timer` in the server-setup repo |
| `npm ci` on the host | Build runs inside the `node` container |
| `/etc/letsencrypt/live/<site>/…` | One shared cert: `/etc/letsencrypt/live/pressabl/` |
| app at the repository root | App lives at `~/www/spam-destroyer-node` on the host (`/var/www/spam-destroyer-node` in containers) |

**Delete `SERVER.md`** (or replace it with a one-line pointer to
`SPAM_DESTROYER_NODE.md` in the `server-setup` repo). If it stays, the next
person will repeat this.

---

## 3. What went wrong in production

- The app was written into `/home/ryan/www/spam-destroyer.com` — the **PHP app's
  directory** — and that directory was left holding only a `.env`.
  nginx serves `/var/www/spam-destroyer.com/public`, which no longer existed, so
  every URL returns **404**.
- The PHP app was moved to `/home/ryan/www/spam-destroyer.com.OLD` (intact; it is
  the rollback).
- Nothing from the app repo ever reached the server: no app directory, no
  container, no Node 24 image.

Two rules follow from that:

1. The Node app belongs in **`~/www/spam-destroyer-node`**. Never touch
   `~/www/spam-destroyer.com` (PHP, rollback) or `spam-destroyer.com.OLD`.
2. The app repo owns **the app**. It must never contain or install nginx configs,
   systemd units, or cron entries. Those live in the `server-setup` repo.

---

## 4. Required changes in the app repo

### 4.1 Replace `deploy.sh`

Keep whatever flags/UX you like, but the deployment steps must be these, in this
order:

| Step | Command (on the server) | Why |
|---|---|---|
| 0. Preflight | `podman container exists spam-destroyer`, `test -f ~/server-setup/nginx/conf.d/spam-destroyer.conf` | Proves the stack side is deployed; fail with a pointer, not a systemd message |
| 0b. Preflight | `podman exec node node -v` ≥ 24 | Build and runtime both need 24.2+ |
| 1. Secrets | assert `~/www/spam-destroyer-node/.env` exists and `^HOST=0.0.0.0` | deploy.sh never writes secrets |
| 2. Upload | `rsync --delete` into `~/www/spam-destroyer-node` (exclude `.env`, `node_modules`, `dist`, `data`, `.git`, test output) | |
| 3. Build | `podman exec -u 0 -w /var/www/spam-destroyer-node node sh -lc 'npm ci && npm run build'` | No host Node; uses the idle Node 24 container |
| 4. Restart | `podman restart spam-destroyer` | `NODE_ENV=production` caches Handlebars templates |
| 5. Health | `podman exec spam-destroyer node -e "fetch('http://127.0.0.1:3000/up')…"` must be 200 | Fail loudly, print `podman logs` |
| 6. Nothing else | **do not** touch nginx, systemd, Redis or the PHP app | App redeploys need none of it |

There is deliberately **no** `systemctl` step, no `nginx -t`, no `artisan`, no
port publishing, and no `sudo apt-get` on the host.

### 4.2 Reference implementation

Drop-in replacement for the current `deploy.sh` (adapt names/flags as needed):

```bash
#!/usr/bin/env bash
# Deploy the Spam Destroyer Node app to the hellyer.kiwi Podman stack.
#
# The server has no Node and no app systemd unit: the app is the `spam-destroyer`
# compose service, built and run in a Node 24 container. See APP.md.
set -euo pipefail

SERVER="${DEPLOY_SERVER:-ryan@hellyer.kiwi}"
REMOTE_DIR="/home/ryan/www/spam-destroyer-node"   # container: /var/www/spam-destroyer-node
CONTAINER="spam-destroyer"
BUILDER="node"                                    # idle Node base container (Node 24)
STACK_DIR="/home/ryan/server-setup"

say(){ printf '\033[1;36m==>\033[0m %s\n' "$*"; }
die(){ printf '\033[1;31m[xx]\033[0m %s\n' "$*" >&2; exit 1; }
remote(){ ssh -o BatchMode=yes "$SERVER" "$@"; }

# ---- 0. the stack side must already be deployed ----------------------------
say "Checking the stack on $SERVER ..."
remote "sudo podman container exists '$CONTAINER'" || die "Container '$CONTAINER' is missing — the stack side is not deployed.
  1. merge the server-setup branch 'spam-destroyer-node' into master
  2. on the server: cd $STACK_DIR && sudo bash install/setup.sh   (then choose 0)
  3. sudo bash scripts/render-config.sh
     sudo podman compose build node spam-destroyer
     sudo podman compose up -d --force-recreate node spam-destroyer
  See SPAM_DESTROYER_NODE.md in the server-setup repo.
  There is NO systemd unit and NO host Node — do not create one."

remote "test -f $STACK_DIR/nginx/conf.d/spam-destroyer.conf" \
  || die "The nginx vhost is missing on the server; the stack side is not deployed (see above)."

NODE_VER="$(remote "sudo podman exec $BUILDER node -v" | tr -d 'v')"
say "Builder Node: $NODE_VER"
[ "${NODE_VER%%.*}" -ge 24 ] || die "Builder runs Node $NODE_VER; need >= 24.2. Rebuild the node image on the server."

# ---- 1. secrets stay on the server ----------------------------------------
remote "test -f $REMOTE_DIR/.env" \
  || die "No $REMOTE_DIR/.env on the server. Create it first (see the .env contract in APP.md); deploy.sh must not write secrets."

remote "grep -q '^HOST=0.0.0.0' $REMOTE_DIR/.env" \
  || die "HOST is not 0.0.0.0 in the server .env — nginx is a different container and cannot reach 127.0.0.1."

# ---- 2. upload -------------------------------------------------------------
say "Uploading app ..."
rsync -avz --delete \
  --exclude='.git/' --exclude='.env' --exclude='node_modules/' --exclude='dist/' \
  --exclude='data/' --exclude='test-results/' --exclude='playwright-report/' \
  ./ "$SERVER:$REMOTE_DIR/"

# ---- 3. build inside the container ----------------------------------------
say "Installing dependencies and building ..."
remote "sudo podman exec -u 0 -w /var/www/spam-destroyer-node $BUILDER sh -lc '
  if [ -f package-lock.json ]; then npm ci --no-audit --no-fund || npm install --no-audit --no-fund;
  else npm install --no-audit --no-fund; fi && npm run build'"

remote "sudo chmod 600 $REMOTE_DIR/.env"

# ---- 4. restart + health ---------------------------------------------------
say "Restarting $CONTAINER ..."
remote "sudo podman restart $CONTAINER" >/dev/null
sleep 3

if ! remote "sudo podman exec $CONTAINER node -e \"fetch('http://127.0.0.1:3000/up').then(r=>{console.log('health',r.status);process.exit(r.ok?0:1)}).catch(e=>{console.error(e.message);process.exit(1)})\""; then
  say "Health check failed — last 40 log lines:"
  remote "sudo podman logs --tail 40 $CONTAINER" || true
  die "Deploy FAILED. The app is not serving on port 3000."
fi

say "Deployed. https://spam-destroyer.com/up should return 200."
```

Notes:

- `ssh` runs as `ryan`, who has passwordless sudo on that host.
- `--delete` is safe with those excludes: the server `.env` and `node_modules/`
  are excluded from deletion too.
- Never add `--delete-excluded`, and never rsync `.env` from a laptop.
- The build runs in the **idle `node` container**, not the app container, so a
  failing app cannot block its own build.

### 4.3 The server `.env` contract

`deploy.sh` must not create or overwrite it. It must exist at
`/home/ryan/www/spam-destroyer-node/.env`, mode `600`, with:

| Variable | Value on this server | Why |
|---|---|---|
| `NODE_ENV` | `production` | Handlebars template caching |
| `HOST` | `0.0.0.0` | nginx is another container |
| `PORT` | `3000` | matches the nginx upstream |
| `APP_URL` | `https://spam-destroyer.com` | |
| `APP_KEY` | **copy verbatim** from `~/www/spam-destroyer.com.OLD/.env` | `url_mappings.admin_hash` was generated with it; existing magic links must keep resolving |
| `DB_CONNECTION` | `mariadb` | |
| `DB_HOST` / `DB_PORT` | `mariadb` / `3306` | container name |
| `DB_DATABASE` / `DB_USERNAME` | `spamannihilator` | user already has `CREATE` (needed for `typeorm_migrations`) |
| `DB_PASSWORD` | same as the PHP app | |
| `REDIS_URL` | `redis://valkey:6379` | no password on this box |
| `REDIS_DB` | `0` | shares DB 0 with the old PHP analytics keys — **never flush** |
| `REDIS_CACHE_DB` | `1` | app cache |
| `SESSION_SECRET` | ≥ 32 chars | `openssl rand -hex 32` |
| `ADMIN_EMAIL` | admin address | |
| `ADMIN_PASSWORD_HASH` | bcrypt (`$2b$…`) | generated by `npm run password:hash`; literal `$` |

Two failure modes seen in practice: `HOST=127.0.0.1` (nginx gets connection
refused) and a plaintext password in `ADMIN_PASSWORD_HASH` (app refuses to
boot). The app must not read `.env` with shell expansion: Node's
`--env-file-if-exists` does not expand `$`, which is exactly what the bcrypt
hash needs.

### 4.4 App-code checks that deployment depends on

These are cheap to verify and expensive to discover at cutover:

- **Listen address:** bind `process.env.HOST` (0.0.0.0) and `process.env.PORT`.
- **Proxy awareness:** the app is always behind nginx. Trust `X-Forwarded-Proto`
  (otherwise `Secure` session cookies are dropped) and use `X-Forwarded-For`
  for throttling (otherwise every visitor looks like nginx's IP).
- **`/up`:** unauthenticated, no DB/Redis requirement, returns 200 quickly. It is
  the deploy gate.
- **Static files:** nginx serves `/style.css`, `/images/`, `/fonts/`,
  `/assets/` and `/admin/assets/` from disk. Everything else goes to Hapi. If the
  app needs other root-level static files (favicon, etc.), list them — the nginx
  vhost lives in the server-setup repo and is not the app's to change.
- **Vite:** `build.outDir` must be `dist`, hashed assets under `dist/assets`.
  `base` may be `/` or `/admin/`; both asset paths are served.
- **Native TypeScript:** Node 24 strips types but does not transform `enum`,
  `namespace`, parameter properties or **decorators**. If you use TypeORM
  decorators, either avoid them or run with `--experimental-transform-types`
  (and say so in the service command). This is the usual reason a TypeScript app
  that works under `ts-node`/Vite fails to start under plain `node`.
- **TypeORM:** `synchronize: false`. The baseline migration must be
  `hasTable`-guarded and a no-op against the existing `url_mappings`,
  `path_counters`, `users`.
- **`better-sqlite3`:** installs via `npm ci` but production must use
  `mysql2`. Never load it at runtime.

---

## 5. Do not

- Do not create `spam-destroyer.service`, or any app-level systemd unit.
- Do not install Node, nginx, PHP or cron entries on the host.
- Do not publish port 3000.
- Do not write into `~/www/spam-destroyer.com` or `…com.OLD`.
- Do not run `npm run seed`, `migration:generate`, or any `synchronize`.
- Do not `FLUSHDB`/`FLUSHALL` — Redis DB 0 holds other data.
- Do not print, `cat`, or commit either `.env`.
- Do not put nginx/systemd/compose files in the app repo.
- Do not "fix" a failed deploy by reinstalling the stack (menu option 1
  re-imports sites and databases from a snapshot).

---

## 6. Verification

After `deploy.sh` succeeds:

```bash
curl -sS https://spam-destroyer.com/up                      # {"ok":true}
curl -sS -o /dev/null -w '%{http_code} %{redirect_url}\n' https://spam-destroyer.com/
curl -sS -o /dev/null -w '%{http_code} %{redirect_url}\n' https://spam-destroyer.com/admin/
curl -sS -o /dev/null -w '%{http_code}\n' https://spam-destroyer.com/style.css
```

Then in a browser: `/login` (cookie is `Secure`, so use HTTPS), dashboard lists
links, create/edit/delete, `/check/<slug>` redirects, footer fragments navigate
without a full reload, logout re-gates `/admin/`.

Server-side:

```bash
sudo podman logs --tail 50 spam-destroyer
sudo podman exec valkey valkey-cli -n 0 keys 'analytics:hit:*'
```

---

## 7. Current incident: restoring service

The stack side owns this (see `SPAM_DESTROYER_NODE.md`), but for the record the
fastest safe restore, since the PHP app is intact:

```bash
cd /home/ryan/www
sudo mv spam-destroyer.com spam-destroyer-partial-$(date +%H%M)   # keeps the stray .env
sudo mv spam-destroyer.com.OLD spam-destroyer.com
sudo bash ~/server-setup/scripts/fix-perms.sh /home/ryan/www/spam-destroyer.com
```

No nginx reload is needed. Do **not** rebuild the PHP app from scratch — it was
never deleted.

The Node cutover is then: merge `spam-destroyer-node` → `master` in
**server-setup**, refresh on the server, rebuild the node image, upload the app
with the corrected `deploy.sh`, reload nginx once. Full sequence:
`SPAM_DESTROYER_NODE.md`.

---

## 8. Division of ownership

| Concern | Owner |
|---|---|
| App code, `package.json`, Vite config, `.ts` runtime needs | this app repo |
| `deploy.sh` (upload → build → restart → health) | this app repo |
| The app's server `.env` (values, secrets) | operator — deploy.sh only checks it |
| compose service, Node image, nginx vhost, timers, backups | `server-setup` repo |
| Cutover and rollback of the domain | `server-setup` repo + operator |

Everything in the last two rows already exists on the `spam-destroyer-node`
branch of `server-setup`; nothing about it needs to be reinvented here.
