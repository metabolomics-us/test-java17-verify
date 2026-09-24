# llm_review role

Runs review.metabolomics.us: one Apptainer image (`/opt/llm-review/llm-review.sif`)
that brings up its own Postgres 17 (127.0.0.1:5433), the FastAPI app
(127.0.0.1:8100, behind nginx) and a supervisor for the review workers.
**Root never runs it**: the unit is `User=llm-review`, and the entrypoint
refuses uid 0.

```
llm-review.service   User=llm-review, hardened, no capabilities
  -> apptainer exec --home /var/lib/llm-review  llm-review.sif
       /bin/bash /etc/llm-review/entrypoint.sh     (bound in read-only)
         postgres -D /srv/pgdata                  as llm-review
         run-workers.sh --supervise N             as llm-review
         uvicorn --host 127.0.0.1 --port 8100     as llm-review
```

## Why the entrypoint is replaced

The image's own `/srv/entrypoint.sh` runs every Postgres command through
`su postgres` (only root can do that) and binds uvicorn to `0.0.0.0`.
`/etc/llm-review/entrypoint.sh` is the same sequence without either. It is
kept in step by hand: when the image's entrypoint changes, diff the two.
Follow-up: make the upstream entrypoint non-root aware (skip `su` when not
uid 0, take the bind address from the environment) and drop the wrapper.

## What it manages

| Path | Owner | Why |
|---|---|---|
| `/opt/llm-review/data/{pgdata,store,pi}` | llm-review (recursive) | written by the service; pgdata 0700 |
| `/opt/llm-review/data/secrets/.env` | llm-review, 0600 (dir 0700) | read by apptainer `--env-file` as the account; contents out of band |
| `/var/lib/llm-review` | llm-review, 0700 | the container's `$HOME` (soffice keeps its profile there) |
| `/etc/llm-review/entrypoint.sh` | root | the unprivileged entrypoint |
| `/etc/systemd/system/llm-review.service` | root | the unit |

Not managed: the image, and `data/{backend,frontend,prompts}` (deployed by
hand, left owned by their deployer, bound read-only). `pi/` is bound at
`/srv/pi` and found through `PI_CODING_AGENT_DIR`, because the image's
`/root` is 0700 and the account cannot reach `/root/.pi`.

## Migrating a root-run host

Postgres used to run as the image's uid 100 on pgdata. The role stops the
service before re-owning pgdata (a live postmaster that loses its own data
directory panics), then starts it again as llm-review.
