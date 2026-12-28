# Migrate a Linux package install from 18.11.13 to 18.11.15

For a **single server** where GitLab was installed with `apt` or `dnf`. For containers, use the [main guide](README.md).

> ⚠️ These steps follow GitLab's documentation. We checked that the 18.11.15 packages exist for Ubuntu 24.04 and Red Hat 9, but we haven't tested the steps. Try them on a test server first.

Run the commands on the GitLab server. On Enterprise Edition, replace `gitlab-ce` with `gitlab-ee`, and `ce.0` with `ee.0`.

## A. Before the migration

**1. Check that GitLab is healthy**

```bash
sudo head -1 /opt/gitlab/version-manifest.txt
sudo gitlab-ctl status
sudo gitlab-rake gitlab:check SANITIZE=true
sudo gitlab-rake gitlab:doctor:secrets
sudo gitlab-rake gitlab:git:fsck
```

✅ The version is `18.11.13`, every service shows `run:`, and there are no failures.

```bash
sudo gitlab-psql -P pager=off -c "SELECT id, job_class_name, status FROM batched_background_migrations WHERE status NOT IN (3, 6);"
sudo gitlab-rake db:migrate:status | grep -w down
df -h /var/opt/gitlab /opt
```

✅ `(0 rows)`, no `down` line, and enough space for a full backup plus about 10 GB.

**2. Save a snapshot of your data**

```bash
mkdir -p ~/checks
```

```bash
sudo gitlab-psql -At -c "SELECT 'projects', count(*) FROM projects UNION ALL SELECT 'users', count(*) FROM users UNION ALL SELECT 'issues', count(*) FROM issues UNION ALL SELECT 'merge requests', count(*) FROM merge_requests UNION ALL SELECT 'pipelines', count(*) FROM p_ci_pipelines ORDER BY 1;" > ~/checks/data-before.txt
```

```bash
sudo gitlab-psql -At -c "SELECT version FROM schema_migrations ORDER BY 1;" > ~/checks/schema-before.txt
```

**3. Check that the new version is available**

Ubuntu or Debian:

```bash
sudo apt update
apt-cache madison gitlab-ce | grep 18.11.15
```

Red Hat, Rocky, AlmaLinux or Oracle Linux:

```bash
sudo dnf --showduplicates list gitlab-ce | grep 18.11.15
```

✅ You see `18.11.15-ce.0`. On Red Hat systems it also has an ending such as `.el9`. Use exactly what you see in step 6.

## B. Migration

**4. Announce it and pause the runners** in **Admin > CI/CD > Runners**. Wait for running jobs to finish.

**5. Back up.** The downtime starts here.

```bash
sudo gitlab-ctl stop puma
sudo gitlab-ctl stop sidekiq
sudo gitlab-backup create
sudo gitlab-ctl backup-etc
```

```bash
sudo ls -lt /var/opt/gitlab/backups | head -3
sudo ls -lt /etc/gitlab/config_backup | head -3
```

✅ Each folder has a new file with today's date. You need both: the second holds the encryption keys. **Copy both files to another machine**, and keep them private.

**6. Upgrade**

Ubuntu or Debian:

```bash
sudo apt install gitlab-ce=18.11.15-ce.0
```

Red Hat family, version 9 (use `el8` or `el10` if that is your version):

```bash
sudo dnf install gitlab-ce-18.11.15-ce.0.el9
```

The package also backs up the database, applies any database changes and reconfigures GitLab. Then make sure that everything is started:

```bash
sudo gitlab-ctl restart
```

## C. After the migration

**7. Check that GitLab is healthy.** Wait a few minutes, then run all of step 1 again.

✅ The version is `18.11.15`, and everything else gives the same results as before.

**8. Compare the snapshots**

```bash
sudo gitlab-psql -At -c "SELECT 'projects', count(*) FROM projects UNION ALL SELECT 'users', count(*) FROM users UNION ALL SELECT 'issues', count(*) FROM issues UNION ALL SELECT 'merge requests', count(*) FROM merge_requests UNION ALL SELECT 'pipelines', count(*) FROM p_ci_pipelines ORDER BY 1;" > ~/checks/data-after.txt
```

```bash
sudo gitlab-psql -At -c "SELECT version FROM schema_migrations ORDER BY 1;" > ~/checks/schema-after.txt
```

```bash
diff ~/checks/data-before.txt ~/checks/data-after.txt && echo "Same data"
diff ~/checks/schema-before.txt ~/checks/schema-after.txt && echo "Same structure"
```

✅ `Same data` and `Same structure`. Lines that start with `>` in the second comparison are changes the upgrade added, which is fine. If a number in your data went down, stop and investigate.

**9. Test by hand.** Unpause the runners, then follow [step 10 of the main guide](README.md#step-10-test-by-hand).

**10. Finish.** Make a new backup with the last two commands of the first block in step 5, without stopping anything. Then tell your users that GitLab is back.

## D. If it fails

Don't just install the old package again, because the database may have changed. You need to reinstall 18.11.13 **and** restore the backup from step 5. Follow GitLab's guides to [roll back](https://docs.gitlab.com/update/package/downgrade/) and [restore](https://docs.gitlab.com/administration/backup_restore/restore_gitlab/).

## Official documentation

- [Upgrade a Linux package install](https://docs.gitlab.com/update/package/)
