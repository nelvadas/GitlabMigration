# Migrate GitLab from 18.11.13 to 18.11.15

A step-by-step guide for a **single GitLab server that runs in containers with Compose**.
If your GitLab is installed as a Linux package (`apt` or `dnf`), follow [PACKAGE.md](PACKAGE.md) instead.

| | Before | After |
|---|---|---|
| GitLab CE | `18.11.13-ce.0` | `18.11.15-ce.0` |
| GitLab Runner | `alpine-v18.11.4` | `alpine-v18.11.4` (no change) |

**Why it's a small step:** both versions belong to the 18.11 series, so you can go directly from one to the other. In our lab, the upgrade changed nothing in the database structure: 1385 recorded changes before, 1385 after.

**Downtime:** a few minutes. GitLab is unavailable from step 5 until it is healthy again in step 7.

## How to use this guide

- Run every command from the folder that holds your `compose.yaml` and `backup.sh`.
- Do the steps in order. ✅ shows what you should see. **If it doesn't match, stop** and fix that first.
- On Docker, replace `podman compose` with `docker compose`.
- On GitLab Enterprise Edition, use `gitlab/gitlab-ee` and `18.11.15-ee.0`. Never switch edition during an upgrade.
- The `sed` command in step 6 is for macOS. The Linux version is just below it.

## The steps

| Part | Steps | GitLab available? |
|---|---|---|
| A. Before the migration | 1. Check health, 2. Save a snapshot, 3. Download the new version | Yes |
| B. Migration | 4. Announce and pause, 5. Back up, 6. Change the version, 7. Upgrade | No, from step 5 |
| C. After the migration | 8. Check health, 9. Compare snapshots, 10. Test by hand, 11. Finish | Yes |
| D. If it fails | Go back to 18.11.13 | No |

---

## A. Before the migration

### Step 1. Check that GitLab is healthy

You want to start from a healthy GitLab. Otherwise you can't tell whether a problem comes from the upgrade.

**1.1 Version and containers**

```bash
podman compose exec gitlab head -1 /opt/gitlab/version-manifest.txt
podman compose ps
```

✅ `gitlab-ce 18.11.13`, and the `gitlab` container is `healthy`.

**1.2 Services**

```bash
podman compose exec gitlab gitlab-ctl status
```

✅ Every line starts with `run:`.

**1.3 GitLab's own health check**

```bash
podman compose exec gitlab gitlab-rake gitlab:check SANITIZE=true
```

✅ It ends with `Checking GitLab subtasks ... Finished` and suggests no fixes. `Database contains orphaned GroupMembers? ... no` is a good result.

**1.4 Encrypted data** (CI variables, tokens, two-factor sign-in)

```bash
podman compose exec gitlab gitlab-rake gitlab:doctor:secrets
```

✅ Every line says `failures: 0`.

**1.5 Repositories**

```bash
podman compose exec gitlab gitlab-rake gitlab:git:fsck
```

✅ It ends with `Done` and shows no errors. This can take a long time on a server with many repositories.

**1.6 Background migrations**

These are slow data changes that keep running after an earlier upgrade. They must be finished before a new one.

```bash
podman compose exec gitlab gitlab-psql -P pager=off -c "SELECT id, job_class_name, status FROM batched_background_migrations WHERE status NOT IN (3, 6);"
```

✅ `(0 rows)`. If you see rows, open **Admin > Monitoring > Background migrations**, and wait or retry there.

**1.7 Database changes**

```bash
podman compose exec gitlab gitlab-rake db:migrate:status | grep -w down
```

✅ Nothing is printed. A `down` line is a change that was never applied.

**1.8 Free space**

```bash
podman compose exec gitlab df -h /var/opt/gitlab
df -h .
```

✅ At least 10 GB free in both, plus the size of your backup. The new image takes about 4 GB.

### Step 2. Save a snapshot of your data

You will take the same snapshot after the upgrade and compare the two.

```bash
mkdir -p checks
```

```bash
podman compose exec -T gitlab gitlab-psql -At -c "SELECT 'projects', count(*) FROM projects UNION ALL SELECT 'users', count(*) FROM users UNION ALL SELECT 'issues', count(*) FROM issues UNION ALL SELECT 'merge requests', count(*) FROM merge_requests UNION ALL SELECT 'pipelines', count(*) FROM p_ci_pipelines ORDER BY 1;" > checks/data-before.txt
```

```bash
podman compose exec -T gitlab gitlab-psql -At -c "SELECT version FROM schema_migrations ORDER BY 1;" > checks/schema-before.txt
```

```bash
cat checks/data-before.txt
wc -l checks/schema-before.txt
```

✅ The first file shows your real numbers of projects, users and so on. The second has more than 1000 lines.

### Step 3. Download the new version

GitLab keeps running during the download, so this makes the interruption shorter.

```bash
podman pull docker.io/gitlab/gitlab-ce:18.11.15-ce.0
podman images | grep gitlab-ce
```

✅ `18.11.15-ce.0` is in the list.

---

## B. Migration

### Step 4. Announce it and pause the work

1. Tell your users when it starts and how long it takes.
2. In GitLab, open **Admin > CI/CD > Runners** and pause each runner.
3. Check that no job is still running:

```bash
podman compose exec gitlab gitlab-psql -At -c "SELECT count(*) FROM p_ci_builds WHERE status = 'running';"
```

✅ `0`. If not, wait for the jobs to finish.

### Step 5. Back up

First stop the web app (`puma`) and the background jobs (`sidekiq`), so nobody changes data during the backup. **The downtime starts here.**

```bash
podman compose exec gitlab gitlab-ctl stop puma
podman compose exec gitlab gitlab-ctl stop sidekiq
```

✅ Both lines start with `ok: down:`. The container may become `unhealthy`. That's expected.

Then back up:

```bash
./backup.sh
```

✅ It ends with `==> Done:`, followed by a summary with `GitLab: 18.11.13`.

Check that the files are intact:

```bash
B=$(ls -d backups/*_18.11.13/ | tail -1)
echo "$B"
(cd "$B" && shasum -a 256 -c SHA256SUMS)
```

✅ The folder has today's date, and every file says `OK`.

> ⚠️ **On production, copy this folder to another machine now.** It contains passwords, tokens and keys, so store it somewhere private. Never commit it to Git.

### Step 6. Change the version

Keep a copy of the file first:

```bash
cp compose.yaml "backups/compose.yaml.$(date +%Y%m%d-%H%M%S)"
```

Change the version on macOS:

```bash
sed -i '' 's/18\.11\.13-ce\.0/18.11.15-ce.0/' compose.yaml
```

Or on Linux:

```bash
sed -i 's/18\.11\.13-ce\.0/18.11.15-ce.0/' compose.yaml
```

Check what Compose will really use:

```bash
podman compose config | grep image
```

✅ The GitLab image ends with `18.11.15-ce.0`, and the runner is unchanged. If you still see `18.11.13`, look for `GITLAB_VERSION` in a `.env` file and change it there.

### Step 7. Upgrade

```bash
podman compose up -d gitlab
podman compose logs -f gitlab
```

Compose replaces the container and keeps your data, which lives in the volumes. GitLab then applies any database changes and starts. Wait for `gitlab Reconfigured!`, then press `Ctrl-C` to leave the logs. GitLab keeps running.

```bash
podman compose ps
```

✅ `gitlab` is `healthy`. This can take about 5 minutes. Run the command again until you see it.

> ⚠️ Never run `podman compose down -v` here. The `-v` deletes all your GitLab data.

---

## C. After the migration

### Step 8. Check that GitLab is healthy

These are the same checks as in step 1, so you can compare the results. Wait until GitLab is `healthy` before you run them.

**8.1 Version**

```bash
podman compose exec gitlab head -1 /opt/gitlab/version-manifest.txt
```

✅ `gitlab-ce 18.11.15`

**8.2 Services**

```bash
podman compose exec gitlab gitlab-ctl status
```

✅ Every line starts with `run:`, including `puma` and `sidekiq`. The new container started them again.

**8.3 Connections to the database, Redis and the repositories**

```bash
podman compose exec gitlab curl -s "http://localhost:8929/-/readiness?all=1"
```

✅ Every `status` is `ok`. `8929` is the port in our `external_url`, so change it if yours is different.

**8.4 GitLab's own health check**

```bash
podman compose exec gitlab gitlab-rake gitlab:check SANITIZE=true
```

✅ Same result as in step 1.3, with `All migrations up? ... yes`.

**8.5 Encrypted data**

```bash
podman compose exec gitlab gitlab-rake gitlab:doctor:secrets
```

✅ Every line says `failures: 0`.

**8.6 Repositories**

```bash
podman compose exec gitlab gitlab-rake gitlab:git:fsck
```

✅ It ends with `Done` and shows no errors.

**8.7 Database changes and background migrations**

```bash
podman compose exec gitlab gitlab-rake db:migrate:status | grep -w down
podman compose exec gitlab gitlab-psql -P pager=off -c "SELECT id, job_class_name, status FROM batched_background_migrations WHERE status NOT IN (3, 6);"
```

✅ The first prints nothing, and the second shows `(0 rows)`. If a row has status `1`, it is still working. Check again later.

**8.8 Runner**

```bash
podman compose exec gitlab-runner gitlab-runner verify
```

✅ Each runner `is valid`.

### Step 9. Compare the snapshots

Take the second snapshot:

```bash
podman compose exec -T gitlab gitlab-psql -At -c "SELECT 'projects', count(*) FROM projects UNION ALL SELECT 'users', count(*) FROM users UNION ALL SELECT 'issues', count(*) FROM issues UNION ALL SELECT 'merge requests', count(*) FROM merge_requests UNION ALL SELECT 'pipelines', count(*) FROM p_ci_pipelines ORDER BY 1;" > checks/data-after.txt
```

```bash
podman compose exec -T gitlab gitlab-psql -At -c "SELECT version FROM schema_migrations ORDER BY 1;" > checks/schema-after.txt
```

Compare your data:

```bash
diff checks/data-before.txt checks/data-after.txt && echo "Same data"
```

✅ `Same data`. A slightly higher number is fine if people worked between step 2 and step 5. **A lower number is not: stop and investigate.**

Compare the database structure:

```bash
diff checks/schema-before.txt checks/schema-after.txt && echo "Same structure"
```

✅ `Same structure`, as in our lab. Lines that start with `>` are changes the upgrade added, which is also fine.

### Step 10. Test by hand

Unpause the runners first, in **Admin > CI/CD > Runners**. Then:

- [ ] Sign in with a normal account.
- [ ] Open a project. Check its files, issues and merge requests.
- [ ] Clone a project, commit a small change and push it.
- [ ] Run a pipeline from **Build > Pipelines > New pipeline**, and check that it passes.
- [ ] If you use GitLab Pages, open one of your sites.

### Step 11. Finish

1. Make a first backup of the new version:

   ```bash
   ./backup.sh
   ```

   ✅ The summary shows `GitLab: 18.11.15`.

2. Tell your users that GitLab is back.
3. Keep the 18.11.13 backup for a few days. `backup.sh` keeps only the 5 newest backups, so copy that one elsewhere if you back up often.

---

## D. If it fails: go back to 18.11.13

> ⚠️ **This returns GitLab to the moment of the backup.** Everything done since then is lost. Look at the logs first (`podman compose logs --tail 100 gitlab`), because many problems can be fixed without going back.
>
> We haven't rehearsed this part in the lab. It follows GitLab's documentation. Try it on a test instance before you rely on it for production.

Putting the old version number back is not enough. The database may have changed, so you must also restore the backup. A backup only restores on **exactly** the version that made it.

**D.1 Put the old version back**

On macOS:

```bash
sed -i '' 's/18\.11\.15-ce\.0/18.11.13-ce.0/' compose.yaml
```

Or on Linux:

```bash
sed -i 's/18\.11\.15-ce\.0/18.11.13-ce.0/' compose.yaml
```

```bash
podman compose up -d gitlab
podman compose exec gitlab head -1 /opt/gitlab/version-manifest.txt
```

✅ `gitlab-ce 18.11.13`. Wait until the logs show `gitlab Reconfigured!`.

**D.2 Choose the backup and copy it into the container**

```bash
B=$(ls -d backups/*_18.11.13/ | tail -1)
ID=$(basename "$B"/*_gitlab_backup.tar _gitlab_backup.tar)
echo "$B $ID"
```

✅ You see the folder from step 5, and an ID that ends with `18.11.13`. Use the same terminal for the next commands, because they need `B` and `ID`.

```bash
podman compose cp "$B/${ID}_gitlab_backup.tar" gitlab:/var/opt/gitlab/backups/
podman compose exec gitlab chown git:git "/var/opt/gitlab/backups/${ID}_gitlab_backup.tar"
```

**D.3 Restore**

```bash
podman compose exec gitlab gitlab-ctl stop puma
podman compose exec gitlab gitlab-ctl stop sidekiq
podman compose exec gitlab gitlab-backup restore BACKUP="$ID"
```

Answer `yes` when it asks. The encryption keys (`gitlab-secrets.json`) are still in the `gitlab-config` volume, so you don't need to restore them here. A copy is in `etc-gitlab/` in the backup folder.

**D.4 Restart and check**

```bash
podman compose restart gitlab
```

When GitLab is `healthy`, do steps 8, 9 and 10 again. The version must now be `18.11.13`.

---

## About `backup.sh`

It makes one folder per backup, `backups/<date>_<version>/`, with:

| File or folder | What it is |
|---|---|
| `*_gitlab_backup.tar` | Repositories, database, uploads, CI files, packages and Pages sites |
| `etc-gitlab/` | GitLab's configuration and encryption keys. Without these keys, CI variables and tokens can't be read |
| `gitlab-pages/`, `runner-config/` | Pages and runner configuration |
| `compose.yaml`, `.env` | How the containers are defined (`.env` only if you have one) |
| `MANIFEST.txt`, `SHA256SUMS` | Summary and checksums |

```bash
./backup.sh                           # normal backup, GitLab keeps running
VOLUMES=1 ./backup.sh                 # also exports the volumes, about 5 minutes of downtime
KEEP=10 ./backup.sh                   # keep the 10 newest backups instead of 5
COMPOSE="docker compose" ./backup.sh  # on Docker
```

Before you use it on another server, check that the services are called `gitlab` and `gitlab-runner`. For `VOLUMES=1`, also compare `podman volume ls` with `GITLAB_VOLUMES` in the script.

It does not include data you keep in external object storage (S3).

## What was tested

| Part | Status |
|---|---|
| The upgrade itself (steps 5 to 7) | Done on our lab on 28 December 2026 (GitLab CE, Podman, Mac), with the same version change |
| Health checks and snapshot queries (steps 1, 2, 8 and 9) | Run on the lab after the upgrade, on 18.11.15. All passed |
| `backup.sh`, normal mode | Tested on the lab on 18.11.15 |
| `backup.sh` with `VOLUMES=1` or with Docker | Not tested in this version of the script |
| Going back (part D) | Not tested |
| [PACKAGE.md](PACKAGE.md) | Not tested. Based on GitLab's documentation |

## Security note about the runner

The 18.11.14 release stopped trusting eight compromised certificate authorities. Upgrading GitLab doesn't update the runner. GitLab's release notes give that fix for runner 19.5.1, and no 18.11 runner newer than 18.11.4 was published on Docker Hub on 28 December 2026. Plan the runner update as a separate step.

## Official documentation

- [Upgrade GitLab in Docker](https://docs.gitlab.com/update/docker/)
- [Check background migrations](https://docs.gitlab.com/update/background_migrations/)
- [Back up](https://docs.gitlab.com/administration/backup_restore/backup_gitlab/) and [restore](https://docs.gitlab.com/administration/backup_restore/restore_gitlab/)
- [Release notes for 18.11.14](https://docs.gitlab.com/releases/patches/patch-release-gitlab-19-5-3-released/) and [18.11.15](https://docs.gitlab.com/releases/patches/patch-release-gitlab-19-6-2-released/)
