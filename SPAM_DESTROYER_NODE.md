# Spam Destroyer: cutover to the Node app

**What this is:** the ordered procedure (a "runbook") for replacing the Laravel
app at `spam-destroyer.com` with the Hapi/TypeORM/Vue app, on **this** server —
the Podman stack in this repo — with the old PHP app left in place as the
rollback.

**Scope:** the stack config for the Node app lives in this repo (`compose.yaml`,
`nginx/conf.d/`, `scripts/`) on branch `spam-destroyer-node`. The app itself is
uploaded separately to `/home/ryan/www/spam-destroyer.com`. Nothing on
production changes until the steps below are run.

> The `SERVER.md` written by the other LLM assumes a bare-metal server (host
> systemd unit, host nginx, host Node, `127.0.0.1` for the DB and Redis). None of
> that applies here. The mapping is at the bottom: [Why SERVER.md differs](#why-servermd-differs).

---

## 0. How the site will run

| Thing | Value on this server |
|---|---|
| App directory | `/home/ryan/www/spam-destroyer.com` (host) → `/var/www/spam-destroyer.com` (containers) |
| App container | compose service `spam-destroyer`, from the shared `node` image |
| Start command | `node --env-file-if-exists=.env server/server.ts` (package.json's `start`, without npm) |
| Node version | 24 (`node/Containerfile`) — the app runs `.ts` directly and uses `import.meta.main` |
| Listening | `0.0.0.0:3000` **inside** the container, no published ports |
| nginx | repo file `nginx/conf.d/spam-destroyer.conf`, proxy to `spam-destroyer:3000` |
| Database | container `mariadb`, database/user `spamannihilator` (same DB as PHP) |
| Redis | container `valkey`, DB 0 for `analytics:hit:*`, DB 1 for the app's cache |
| Analytics sync | `scripts/spam-destroyer-sync.sh` via `server-spam-sync.timer`, every 15 min |
| TLS | the existing `pressabl` certificate (it already covers the domain) |
| Port 80 | already handled by `conf.d/http-redirect.conf` (catch-all redirect) |
| PHP app | untouched at `/home/ryan/www/spam-destroyer.com.OLD` — rollback |

**Directory layout:** the Node app runs from `~/www/spam-destroyer.com`; the
old PHP app is parked at `~/www/spam-destroyer.com.OLD` (its vhost no longer
points there). If the app is still at the old `~/www/spam-destroyer-node` path:

```bash
cd /home/ryan/www
sudo mv spam-destroyer.com spam-destroyer.com.OLD          # only if PHP is still here
sudo mv spam-destroyer-node spam-destroyer.com
sudo bash ~/server-setup/scripts/fix-perms.sh /home/ryan/www/spam-destroyer.com
```

Then refresh the stack config (step 4) and recreate the app container.

Rules: never run `npm run seed` in production, never enable TypeORM
`synchronize`, never flush Redis DB 0, never print the contents of either
`.env`, and do not delete the PHP app until the Node app has been live for a
while.

---

## 1. Back up first

The host install is a **tarball copy, not a git checkout** (`~/server-setup/.git`
does not exist), so "rollback" means restoring files, not `git checkout`.

```bash
ssh ryan@hellyer.kiwi
cd ~/server-setup

sudo mkdir -p /home/ryan/backups/spam-destroyer-cutover
for f in compose.yaml nginx/conf.d/php-site.conf nginx/nginx.conf.template \
         nginx/snippets/ssl-params.conf.template scripts/lib-containers.sh \
         scripts/laravel-scheduler.sh scripts/install-systemd.sh .env; do
  sudo cp -a "$f" "/home/ryan/backups/spam-destroyer-cutover/$(echo "$f" | tr / _).$(date +%F-%H%M)"
done

# Files + every database (this also covers the spamannihilator DB).
sudo bash scripts/backup.sh --force
```

The nightly backup already covers `~/www` and the databases; the extra run makes
the cutover point explicit. Do not continue if the backup fails.

---

## 2. Put the app on the server

From wherever the app source is (its root must contain `package.json` and
`server/server.ts`):

```bash
rsync -avz \
  --exclude='.git/' --exclude='.env' --exclude='node_modules/' \
  --exclude='dist/' --exclude='data/' \
  --exclude='test-results/' --exclude='playwright-report/' \
  ./ ryan@hellyer.kiwi:/home/ryan/www/spam-destroyer.com/
```

If it arrives as a tarball instead:

```bash
ssh ryan@hellyer.kiwi 'mkdir -p /home/ryan/www/spam-destroyer.com'
tar -C /path/to/app -czf - . | ssh ryan@hellyer.kiwi \
  'tar -C /home/ryan/www/spam-destroyer.com -xzf -'
```

The deployment relies on these scripts, which this app has:

| npm script | Used by |
|---|---|
| `start` | the compose service command |
| `build` (`vite build`) | `scripts/build-assets.sh` |
| `analytics:sync` | `scripts/spam-destroyer-sync.sh` |
| `password:hash` | step 3 |

There is no `engines` field in `package.json`, so nothing pins a Node minor
version beyond what the code itself needs (24.2+). `better-sqlite3` is a native
module installed by `npm ci` but never loaded in production — see step 5 if the
install cannot find a prebuilt binary.

---

## 3. The app's `.env`

Create `/home/ryan/www/spam-destroyer.com/.env` (mode 600). Values come from
the PHP app's `.env` (`~/www/spam-destroyer.com.OLD/.env`) — **open both in an
editor and copy across; never `cat` or paste the secrets into a chat/log.**

The parts that differ from `SERVER.md` are the hosts: containers talk to each
other **by container name**, not `127.0.0.1`.

```ini
NODE_ENV=production
HOST=0.0.0.0
PORT=3000

APP_URL=https://spam-destroyer.com
APP_LOCALE=en

# Copy VERBATIM from the PHP .env, including the "base64:" prefix.
# Existing magic links live in url_mappings.admin_hash and keep working, but new
# ones must be generated with the same key.
APP_KEY=base64:<same as the PHP app>

DB_CONNECTION=mariadb
DB_HOST=mariadb
DB_PORT=3306
DB_DATABASE=spamannihilator
DB_USERNAME=spamannihilator
DB_PASSWORD=<same as the PHP app>

# valkey has no password on this server (valkey-cli ping works without auth).
# If one is ever added, use redis://:<password>@valkey:6379.
REDIS_URL=redis://valkey:6379
REDIS_DB=0
REDIS_CACHE_DB=1

# openssl rand -hex 32 — at least 32 chars. Changing it logs everyone out.
SESSION_SECRET=<...>

ADMIN_EMAIL=<admin email>
# Generate the bcrypt hash with the app's own script (see below). Never put the
# plaintext password in the file; keep this single-quoted, `$` is literal.
ADMIN_PASSWORD_HASH=$2b$...
```

Generate the hash (runs inside the node container, so no host Node needed):

```bash
cd ~/server-setup
sudo podman exec -u 0 -w /var/www/spam-destroyer.com node \
  npm run --silent password:hash -- 'the-password'
```

If that script prompts instead of taking the argument, run it attached:

```bash
sudo podman exec -it -u 0 -w /var/www/spam-destroyer.com node npm run password:hash
```

Paste the printed `$2b$...` into `.env` with an editor, then:

```bash
sudo chown ryan:www-data /home/ryan/www/spam-destroyer.com/.env
sudo chmod 600 /home/ryan/www/spam-destroyer.com/.env
```

`HOST=0.0.0.0` matters: with `127.0.0.1` nginx (a different container) cannot
reach the app. Port 3000 is never published, so this is not exposed.

---

## 4. Deploy the stack changes

The changes are on branch `spam-destroyer-node` in this repo:

| File | Change |
|---|---|
| `node/Containerfile` | `node:22-slim` → `node:24-slim` |
| `compose.yaml` | new `spam-destroyer` service (web + backend, no published ports, idles until the app exists) |
| `nginx/conf.d/spam-destroyer.conf` | **new** vhost: static assets off disk, everything else proxied |
| `nginx/conf.d/php-site.conf` | spam-destroyer removed (root map, log map, `server_name`) |
| `nginx/nginx.conf.template` | spam-destroyer removed from the platform map; its PHP session cookie dropped from the cache-bypass map |
| `scripts/spam-destroyer-sync.sh` | **new** analytics sync, guarded, flock'd |
| `scripts/install-systemd.sh` | installs `server-spam-sync.timer` (every 15 min) |
| `scripts/laravel-scheduler.sh`, `.env.example` | default scheduler list no longer includes spam-destroyer |
| `scripts/lib-containers.sh`, `scripts/update.sh`, `README.md`, `nginx/sites/README.md` | container inventory, base image, docs |

Review it as `git diff master`, then merge to `master` and push — the server
refreshes from GitHub master, so **the merge is what makes it deployable**.

> Merge only when you are ready to finish steps 4–9 in the same session. Once
> the files are on the server, the Node vhost exists on disk and the next nginx
> reload (cutover, TLS renewal, a restart) takes the site over. If the app is
> not running yet, that is a 502 until step 7.

On the server, refresh the files (files only — do *not* choose menu option 1,
which re-imports sites and databases from the snapshot):

```bash
cd ~/server-setup
sudo bash install/setup.sh     # refreshes from master, then shows the menu
# choose 0 to quit
```

Then render the configs, rebuild the node image and recreate the containers:

```bash
sudo bash scripts/render-config.sh
sudo podman compose build node spam-destroyer

# nginx `depends_on: node`, so the node container can only be replaced together
# with its dependents (podman refuses otherwise). Recreate the app too: the
# image tag does not change, so `up -d` alone would leave the old container.
sudo podman rm -f --depend node
sudo podman rm -f spam-destroyer
sudo podman compose up -d node spam-destroyer nginx

sudo podman exec node node -v                       # must be v24.x
sudo podman ps --format '{{.Names}}  {{.Status}}' | grep -E 'node|spam'
```

`--force-recreate` is required: podman-compose compares image *tags*, not image
IDs, so a rebuilt `:latest` is otherwise ignored (this is why `update.sh` uses
the supervisor's forced-recreate path).

Because the app and its `.env` are already in place from steps 2–3, the
`spam-destroyer` container starts here. Check that it stayed up rather than
restart-looping:

```bash
sudo podman logs --tail 20 spam-destroyer
```

---

## 5. Build the assets

Reuse the stack's existing builder — it runs `npm ci && npm run build` inside
the node container with the app bind-mounted, then fixes permissions. Run it
*after* step 4 so the build happens on Node 24:

```bash
cd ~/server-setup
sudo bash scripts/build-assets.sh --force spam-destroyer.com
```

`--force` is required: the script normally only rebuilds when a Vite manifest
looks inconsistent, and this is a first build.

The script ends with `fix-perms.sh`, which opens files up to `664`; put the
secret back:

```bash
sudo chmod 600 /home/ryan/www/spam-destroyer.com/.env
```

Check the output the nginx vhost expects:

```bash
ls /home/ryan/www/spam-destroyer.com/dist/.vite/manifest.json
ls -d /home/ryan/www/spam-destroyer.com/dist/assets
ls /home/ryan/www/spam-destroyer.com/public/style.css
```

If `npm ci` fails building `better-sqlite3`, the node image is missing the
compiler toolchain. `node/Containerfile` ships `python3` + `build-essential`
for exactly this (there is no prebuilt binary for Node 24, and production never
loads the module — it is only used by the app's tests). Rebuild and recreate:

```bash
sudo podman compose build node spam-destroyer
sudo podman rm -f --depend node && sudo podman rm -f spam-destroyer
sudo podman compose up -d node spam-destroyer nginx
```

---

## 6. Database ledger

TypeORM keeps its own migration ledger, `typeorm_migrations`; Laravel's
`migrations` table is untouched. The app's DB user already has `CREATE` on its
own database (`SHOW GRANTS` shows `CREATE, DROP, ALTER, INDEX, ...`), so no
grant changes are needed. The first start creates the ledger; the baseline
migration is a guarded no-op against the existing tables.

Do not alter `url_mappings`, `path_counters` or `users` by hand, and do not run
the PHP migrations after the cutover.

---

## 7. Confirm the app is healthy

```bash
sudo podman restart spam-destroyer
sleep 3
sudo podman logs --tail 30 spam-destroyer

# Health check from inside the container (no curl in the image):
sudo podman exec spam-destroyer node -e \
  "fetch('http://127.0.0.1:3000/up').then(r=>r.text()).then(t=>console.log(r.status,t))"
```

Expect a 200 and `{"ok":true}`. If not:

```bash
sudo podman logs spam-destroyer | tail -50
```

Usual causes: `SESSION_SECRET` under 32 chars, `ADMIN_PASSWORD_HASH` not a
bcrypt hash, wrong `DB_*`/`REDIS_URL` hostnames (they must be `mariadb` and
`valkey`), or an old image (`podman exec node node -v`).

---

## 8. Drain the PHP analytics (before switching traffic)

The PHP app buffers hits under `laravel-database-analytics:` in Redis DB 0 and
only writes them to SQL when its sync runs. Fold them in while it still can:

```bash
sudo podman exec -u www-data -w /var/www/spam-destroyer.com.OLD php-fpm \
  php artisan analytics:sync
```

Do not flush Redis — DB 0 also holds the Node app's keys.

---

## 9. Switch nginx

```bash
sudo podman exec nginx nginx -t          # must say "test is successful"
sudo podman exec nginx nginx -s reload
```

`nginx -t` should print **no** "conflicting server name" warning for
spam-destroyer.com — if it does, `php-site.conf` was not updated (the include
order would let PHP win).

---

## 10. Scheduler

The PHP scheduler entry for spam-destroyer must go, and the Node sync timer must
exist:

```bash
cd ~/server-setup
grep -n '^LARAVEL_SCHEDULER_SITES=' .env
# Edit .env so it is only:  LARAVEL_SCHEDULER_SITES="kartastrophecup.de"

sudo bash scripts/install-systemd.sh
systemctl list-timers 'server-spam-sync.timer' 'server-scheduler.timer'

# One manual sync to check it works end to end:
sudo bash scripts/spam-destroyer-sync.sh
tail -5 /var/log/server-setup/spam-destroyer-sync.log
```

The sync script no-ops if the container or app is missing, takes an `flock` so
runs cannot overlap, and logs to
`/var/log/server-setup/spam-destroyer-sync.log`.

---

## 11. Smoke tests

HTTP (from any machine):

```bash
base=https://spam-destroyer.com
for p in / /up /login /privacy-policy/ /legal-notice/ \
         /fragment/privacy-policy/ /admin/ /style.css /robots.txt /api/links; do
  printf '%-28s %s\n' "$p" "$(curl -sS -o /dev/null -w '%{http_code} %{redirect_url}' "$base$p")"
done
```

Expected: `/` 200 (or the app's own redirect), `/up` `{"ok":true}`, `/admin/`
redirects to `/login`, `/api/links` 401, assets 200.

Real slug and magic link — read them, don't guess:

```bash
set -a; . ~/server-setup/.env; set +a
sudo podman exec -e MYSQL_PWD="$MARIADB_ROOT_PASSWORD" mariadb mariadb -uroot -N \
  -e "SELECT slug, admin_hash FROM spamannihilator.url_mappings ORDER BY id LIMIT 1;"
```

Then:

```bash
curl -sS -o /dev/null -w '%{http_code} %{redirect_url}\n' "$base/check/<slug>"
curl -sS "$base/admin/<admin_hash>" | grep -o 'id="admin-app"'
```

Browser: log in at `/login`, dashboard lists links, create/edit/delete a test
link, `/check/<slug>` redirects, footer fragment navigation works without a
full reload, log out and confirm `/admin/` gates again. Use HTTPS — the session
cookie is `Secure` in production.

Analytics:

```bash
sudo podman exec valkey valkey-cli -n 0 keys 'analytics:hit:*'
sudo podman exec valkey valkey-cli -n 0 keys 'laravel-database-analytics:*'   # should be empty
sudo bash ~/server-setup/scripts/spam-destroyer-sync.sh
```

Then check `url_mappings.hit_count` / `path_counters` moved.

---

## 12. Rollback

The PHP app and its `.env` were never modified, and the database is compatible
(the Node app only writes `hit_count`, `path_counters` and its own ledger
table). Rollback is a traffic switch:

```bash
cd ~/server-setup

# 1. Fold the Node counters into SQL while the app is still up.
sudo bash scripts/spam-destroyer-sync.sh

# 2. Stop the app (leave it stopped; the container is harmless otherwise).
sudo podman stop spam-destroyer

# 3. Swap the directories back: PHP returns to the path its vhost expects and
#    the Node app is parked under the old name.
cd /home/ryan/www
sudo mv spam-destroyer.com spam-destroyer-node
sudo mv spam-destroyer.com.OLD spam-destroyer.com
sudo bash ~/server-setup/scripts/fix-perms.sh /home/ryan/www/spam-destroyer.com

# 4. Put the PHP vhost back and park the Node one.
sudo mv ~/server-setup/nginx/conf.d/spam-destroyer.conf ~/server-setup/nginx/conf.d/spam-destroyer.conf.off
sudo cp -a /home/ryan/backups/spam-destroyer-cutover/nginx_conf.d_php-site.conf.* \
            ~/server-setup/nginx/conf.d/php-site.conf
sudo cp -a /home/ryan/backups/spam-destroyer-cutover/nginx_nginx.conf.template.* \
            ~/server-setup/nginx/nginx.conf.template
sudo bash scripts/render-config.sh
sudo podman exec nginx nginx -t && sudo podman exec nginx nginx -s reload

# 5. Restore the PHP scheduler entry and drop the Node timer.
#    Edit .env:  LARAVEL_SCHEDULER_SITES="spam-destroyer.com kartastrophecup.de"
sudo bash scripts/install-systemd.sh
sudo systemctl disable --now server-spam-sync.timer
```

The PHP site returns immediately. Only restore the database if something other
than counters and `typeorm_migrations` changed — it should not.

The reverse (retrying the cutover) is steps 4–11 again, after swapping the
directories back (`spam-destroyer-node` → `spam-destroyer.com`, `.OLD` →
`spam-destroyer.com.OLD`); the app and its `.env` stay in place.

---

## 13. Later deploys of the app

```bash
rsync -avz --delete --exclude='.env' --exclude='node_modules/' --exclude='dist/' \
  --exclude='.git/' --exclude='data/' \
  ./ ryan@hellyer.kiwi:/home/ryan/www/spam-destroyer.com/

ssh ryan@hellyer.kiwi '
  cd ~/server-setup &&
  sudo bash scripts/build-assets.sh --force spam-destroyer.com &&
  sudo chmod 600 /home/ryan/www/spam-destroyer.com/.env &&
  sudo podman restart spam-destroyer &&
  sleep 2 &&
  sudo podman exec spam-destroyer node -e "fetch(\"http://127.0.0.1:3000/up\").then(r=>console.log(r.status))"
'
```

Restart matters even when only templates or server code change: `NODE_ENV=production`
caches Handlebars templates. Downtime is the build + restart (seconds).

Stack config changes (the repo) go through the normal path: merge to `master`,
then `sudo bash install/setup.sh` (refresh, quit with `0`) and
`sudo bash scripts/update.sh`.

---

## Why SERVER.md differs

| SERVER.md | This server | Why |
|---|---|---|
| `systemctl start spam-destroyer`, `/etc/systemd/system/spam-destroyer.service` | compose service `spam-destroyer`, recreated via podman | Nothing app-level runs under host systemd; the stack is containers |
| `ExecStart=/usr/bin/node ... server/server.ts` | container command, Node 24 image | No Node on the host at all |
| `HOST=127.0.0.1` | `HOST=0.0.0.0` | `127.0.0.1` inside the app container is not nginx's loopback |
| `DB_HOST=127.0.0.1` | `DB_HOST=mariadb` | MariaDB is a sibling container, not the host |
| `REDIS_URL=redis://127.0.0.1:6379` | `redis://valkey:6379` | Same: Redis is the `valkey` container |
| `/etc/nginx/sites-enabled/...`, `nginx -t`, `systemctl reload nginx` | `nginx/conf.d/*.conf` in the repo, `podman exec nginx nginx -t/-s reload` | nginx is a container with the repo bind-mounted |
| `/home/ryan/www/spam-destroyer.com/public` as `root` | same path inside the container is `/var/www/spam-destroyer.com/public` | `~/www` is mounted at `/var/www` |
| host cron + `flock` | `server-spam-sync.timer` + `scripts/spam-destroyer-sync.sh` | The host uses systemd timers; `ryan` has no crontab |
| `tar` backups to `~/backups` | `scripts/backup.sh` (off-site, versioned) | That is the stack's backup path |
| `npm ci` on the host | `scripts/build-assets.sh` (node container) | No host Node |
| `/etc/letsencrypt/live/<site>/...` | `/etc/letsencrypt/live/pressabl/...` | One shared certificate for the domains |
| "the app source is the repository root" | app lives in its own directory, repo holds the stack | This repo is server configuration, not the app |
