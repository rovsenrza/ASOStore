#!/bin/bash
# Restarts a signing runner whose memory has grown past its limit, but only while it holds no job.
#
# The runner's heap grows by roughly a gigabyte a day (anonymous memory, not file cache) and it has no
# memory limit: by 2026-11-21 signer-prod held 7.3 GB (4.9 GB RAM + 2.3 GB swap) after six days and the
# box's swap was full. A restart is safe (a job whose runner vanishes returns to the queue when its lease
# expires, and its idempotency key prevents a second build), but it would delay a customer's install by
# the lease, so it waits until the runner is idle.
#
# Installed as /root/runner-recycle.sh, run every 10 minutes from /etc/cron.d/runner-recycle.
set -u

# container  runner key_id (pipeline_jobs.lease_owner)  limit in MB (heap + swap)
RUNNERS=(
  "storefront-runner     rk_2o3v5kfvaevutjhmeufa  3072"
  "storefront-runner-ext rk_mdxuab3vcl1uuyf7d4uc  2048"
)

for row in "${RUNNERS[@]}"; do
  read -r container key limit_mb <<<"$row"
  pid=$(docker inspect -f '{{.State.Pid}}' "$container" 2>/dev/null) || continue
  [ -n "$pid" ] && [ "$pid" -gt 0 ] && [ -r "/proc/$pid/smaps_rollup" ] || continue

  anon_kb=$(awk '/^Anonymous:/ {print $2}' "/proc/$pid/smaps_rollup")
  swap_kb=$(awk '/^Swap:/ {print $2}' "/proc/$pid/smaps_rollup")
  used_mb=$(( (anon_kb + swap_kb) / 1024 ))
  [ "$used_mb" -lt "$limit_mb" ] && continue

  busy=$(mysql -NBe "SELECT COUNT(*) FROM storefront.pipeline_jobs WHERE status = 'RUNNING' AND lease_owner = '$key'" 2>/dev/null)
  if [ -z "$busy" ]; then
    echo "$(date -u +%FT%TZ) $container ${used_mb}M: cannot read its jobs, leaving it running"
    continue
  fi
  # Past twice the limit it goes even while busy: a runner that is never idle must not take the whole
  # box with it. Its jobs return to the queue when their leases (10 min) expire.
  if [ "$busy" -gt 0 ] && [ "$used_mb" -lt $(( limit_mb * 2 )) ]; then
    echo "$(date -u +%FT%TZ) $container ${used_mb}M over ${limit_mb}M, $busy job(s) running: next time"
    continue
  fi

  echo "$(date -u +%FT%TZ) $container ${used_mb}M over ${limit_mb}M, $busy job(s) running: restarting"
  docker restart -t 30 "$container" >/dev/null
done
