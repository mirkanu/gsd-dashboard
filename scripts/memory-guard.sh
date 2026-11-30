#!/usr/bin/env bash
# memory-guard.sh — checks RAM pressure, kills hung node --test processes,
# reports containers that are outside the deployed apps' compose projects,
# and reports processes of workloads that were deliberately stopped here.
# Logs to /home/claude/.pm2/logs/memory-guard.log

set -euo pipefail

LOG_FILE="/home/claude/.pm2/logs/memory-guard.log"
THRESHOLD_MB=400
MAX_TEST_MINUTES=10

# The compose projects the deployed apps run in. A container created by one of
# these is part of their dependency set; a container created by any other
# project — or by no project at all — is not.
EXPECTED_COMPOSE_PROJECTS="${EXPECTED_COMPOSE_PROJECTS:-hetzner-vps psalter}"

# Containers that are known to sit outside the compose projects and are still
# legitimate. portainer is the host's container-management service: it belongs
# to neither project and is a live service.
CONTAINER_EXCEPTIONS="${CONTAINER_EXCEPTIONS:-portainer}"

# The workloads that were deliberately stopped on this host. Each is matched
# by a distinctive argument of its own, and the match is EXACT: an argument
# equal to the signature, not one that merely starts with it.
#
# Exactness matters. A prefix match fires on `ls <the workload's path>` and
# `du -sh <the workload's path>` — the operator's own commands — and a guard
# that reports the operator's own commands is a guard that gets ignored.
#
# The signatures are NOT in this file. This repository is public, and the
# paths that identify a stopped workload on a given host are that host's
# business. They live in a file on the host, one signature per line, and
# this script reads them from there:
#
#   STOPPED_WORKLOAD_SIGNATURES_FILE   where they are
#                                      (default /home/claude/.gsd-guard-stopped-workloads)
#
# The file is optional. Without it the check has nothing to look for, and
# says so.
STOPPED_WORKLOAD_SIGNATURES_FILE="${STOPPED_WORKLOAD_SIGNATURES_FILE:-/home/claude/.gsd-guard-stopped-workloads}"

log() {
  echo "[$(date -Iseconds)] $*" >> "$LOG_FILE"
}

# Ensure log directory exists
mkdir -p "$(dirname "$LOG_FILE")"

# ── 1. Check available RAM ────────────────────────────────────────────────────
avail_kb=$(grep '^MemAvailable:' /proc/meminfo | awk '{print $2}')
avail_mb=$(( avail_kb / 1024 ))

if (( avail_mb < THRESHOLD_MB )); then
  log "WARNING: Available RAM is ${avail_mb}MB (below ${THRESHOLD_MB}MB threshold). OOM risk."
else
  log "INFO: RAM OK — ${avail_mb}MB available."
fi

# ── 2. Kill hung node --test processes older than MAX_TEST_MINUTES ────────────
hung_pids=$(ps -eo pid,etimes,user,args --no-headers \
  | awk -v max=$(( MAX_TEST_MINUTES * 60 )) \
    '$2 >= max && $4 == "node" && $5 == "--test" {print $1, $3, $4, $5}' \
  || true)

if [[ -z "$hung_pids" ]]; then
  log "INFO: No hung node --test processes found."
else
  log "WARNING: Found hung node --test process(es):"
  while IFS= read -r line; do
    pid=$(echo "$line" | awk '{print $1}')
    owner=$(echo "$line" | awk '{print $2}')
    log "  PID=$pid owner=$owner"
    if kill "$pid" 2>/dev/null; then
      log "  Killed PID $pid (owner=$owner)."
    elif sudo kill "$pid" 2>/dev/null; then
      log "  Killed PID $pid via sudo (owner=$owner)."
    else
      log "  Failed to kill PID $pid (owner=$owner) — escalation failed."
    fi
  done <<< "$hung_pids"
fi

# ── 3. Report containers outside the deployed apps' compose projects ─────────
# A container's compose project is in its own label. A container that no
# compose project created has no such label; a container from a project that is
# not one of the deployed apps' is not part of their dependency set either.
#
# This reports, it does not kill. The guard runs unprivileged and escalating
# to kill an unknown container on a production host is a worse failure mode
# than an unknown container sitting there: a human decides.
if ! container_list=$(docker ps --format '{{.Names}}|{{.Label "com.docker.compose.project"}}' 2>/dev/null); then
  log "WARNING: Could not list running containers (docker ps failed). The container check did not run."
else
  unexpected_count=0
  while IFS='|' read -r cname cproject; do
    if [[ -z "$cname" ]]; then
      continue
    fi

    is_exception=0
    for ex in $CONTAINER_EXCEPTIONS; do
      if [[ "$cname" == "$ex" ]]; then
        is_exception=1
        break
      fi
    done
    if (( is_exception == 1 )); then
      continue
    fi

    is_expected=0
    if [[ -n "$cproject" ]]; then
      for p in $EXPECTED_COMPOSE_PROJECTS; do
        if [[ "$cproject" == "$p" ]]; then
          is_expected=1
          break
        fi
      done
    fi
    if (( is_expected == 1 )); then
      continue
    fi

    unexpected_count=$(( unexpected_count + 1 ))
    if [[ -z "$cproject" ]]; then
      log "WARNING: Container '$cname' is running outside the compose projects — it has no compose project label, so it is not part of the deployed apps' dependency set."
    else
      log "WARNING: Container '$cname' is running outside the compose projects — its compose project is '$cproject', which is not one of the deployed apps' projects (${EXPECTED_COMPOSE_PROJECTS})."
    fi
  done <<< "$container_list"

  if (( unexpected_count == 0 )); then
    log "INFO: No containers outside the compose projects found."
  else
    log "WARNING: Found ${unexpected_count} container(s) outside the deployed apps' compose projects."
  fi
fi

# ── 4. Report processes of workloads that were stopped ──────────────────────
# A workload this host deliberately stopped must not come back. Each one is
# matched by an argument of its own, and the match is EXACT: an argument
# equal to the signature.
#
# A whole-command-line match would fire on any shell command that merely
# mentions the path — a search, a log tail, a script with the path in a
# comment. A prefix match on an argument fires on `ls /path/to/the/workload`
# and `du -sh /path/to/the/workload`. Both are the operator's own commands,
# and a check that fires on those is a check that gets ignored.
#
# This reports, it does not kill — the same reasoning as the container check.
stopped_count=0
if [[ ! -r "$STOPPED_WORKLOAD_SIGNATURES_FILE" ]]; then
  log "WARNING: No stopped-workload signatures file at ${STOPPED_WORKLOAD_SIGNATURES_FILE} — the stopped-workload check did not run."
  STOPPED_WORKLOAD_SIGNATURES=""
  signatures_read=0
else
  STOPPED_WORKLOAD_SIGNATURES="$(grep -v '^[[:space:]]*#' "$STOPPED_WORKLOAD_SIGNATURES_FILE" | grep -v '^[[:space:]]*$' | tr '\n' ' ')"
  signatures_read=1
fi

for sig in $STOPPED_WORKLOAD_SIGNATURES; do
  [[ -z "$sig" ]] && continue
  for cmdline_file in /proc/[0-9]*/cmdline; do
    pid="${cmdline_file#/proc/}"
    pid="${pid%/cmdline}"
    [[ "$pid" == "$$" || "$pid" == "$PPID" ]] && continue
    # A process can exit between the glob and the read; that is not an error.
    [[ -r "$cmdline_file" ]] || continue
    # The argument vector is NUL-separated. An argument EQUAL to the
    # signature is the workload's own.
    hit=$(tr '\0' '\n' < "$cmdline_file" 2>/dev/null \
      | while IFS= read -r arg; do
          if [[ "$arg" == "$sig" ]]; then
            printf '%s\n' "$arg"
            break
          fi
        done) || hit=""
    [[ -z "$hit" ]] && continue
    stopped_count=$(( stopped_count + 1 ))
    log "WARNING: A stopped workload is running again — pid $pid matches '$sig': $(tr '\0' ' ' < "$cmdline_file" | cut -c1-160)"
  done
done

if (( signatures_read == 1 )); then
  if (( stopped_count == 0 )); then
    log "INFO: No stopped workload is running."
  else
    log "WARNING: Found ${stopped_count} process(es) belonging to a workload that was supposed to stay stopped."
  fi
fi
