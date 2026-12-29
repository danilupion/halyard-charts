# Takes one restic snapshot when there is something new to copy, and none otherwise. The arguments go to
# `restic backup`: the exclude patterns, then the folders. See values.yaml for the environment.
set -u
hours() { echo $(($1 / 3600)); }

# The repository. Created only when restic says it doesn't exist (exit 10), never after another error.
problem=$(timeout "$CONNECT_TIMEOUT" restic cat config 2>&1 >/dev/null)
status=$?
case $status in
  0) ;;
  10)
    echo "No repository yet: creating it"
    restic init || exit 1
    ;;
  *)
    # A server that is asleep or off is routine: the next run tries again, and the heartbeat says when it lasts.
    # "signal terminated" is restic stopped by timeout, still waiting for an answer.
    if echo "$problem" | grep -qiE \
      'signal terminated|connection refused|connection reset|no route to host|unreachable|timeout|50[234] '; then
      echo "Skipped: the backup server can't be reached"
      exit 0
    fi
    echo "$problem" >&2
    exit 1
    ;;
esac

# Locks left by a run that was killed; only stale ones are removed. The prune job would wait for them.
restic unlock --quiet || exit 1

# When this job last took a snapshot. It runs in UTC, so a time in another zone is a snapshot taken by hand.
snapshots=$(restic snapshots --host "$BACKUP_HOST" --latest 1 --json) || exit 1
last=$(echo "$snapshots" | jq '[.[].time | select(endswith("Z")) | sub("\\.[0-9]+"; "") | fromdateiso8601] | max // 0') ||
  exit 1

# When the last complete night of dumps ended: the older marker, so that no dump job is left behind.
now=$(date +%s)
dumped=$now
for marker in $DUMP_MARKERS; do
  at=$(stat -c %Y "$COPY_FROM$marker" 2>/dev/null) || { echo "No dumps yet: $marker is missing" >&2; at=0; }
  [ "$at" -lt "$dumped" ] && dumped=$at
done

if [ -n "$DUMP_MARKERS" ] && [ "$dumped" -gt "$last" ]; then
  echo "Backing up: there are new dumps"
elif [ $((now - last)) -ge $((MAX_AGE_HOURS * 3600)) ]; then
  echo "Backing up: there is no snapshot from the last $MAX_AGE_HOURS hours"
else
  echo "Nothing to do: the last snapshot is $(hours $((now - last))) hours old"
  exit 0
fi

# With copyFirst the host's folders are under $COPY_FROM, and a scratch volume is where restic looks for them. It takes
# restic's arguments; an exclude that tar doesn't understand only means that restic leaves the file out later.
copy() {
  for arg in "$@"; do
    shift
    case $arg in
      --exclude=/*) set -- "$@" "--exclude=${arg#--exclude=/}" ;;
      --exclude=*) set -- "$@" "$arg" ;;
      *) [ ! -e "$COPY_FROM$arg" ] || set -- "$@" "${arg#/}" ;;
    esac
  done
  # A file that vanishes meanwhile is routine here too; a copy that can't be written isn't
  { tar -c -C "$COPY_FROM" "$@" || echo "Some files couldn't be copied" >&2; } | tar -x -o -C /
}
# The pod outlives the run, and its scratch volume with it
empty() {
  for arg in "$@"; do
    [ ! -e "$COPY_FROM$arg" ] || find "$arg" -mindepth 1 -delete
  done
}
if [ -n "$COPY_FROM" ]; then
  trap 'empty "$@"' EXIT
  echo "Copying the folders to the scratch volume"
  copy "$@" || { echo "The copy failed" >&2; exit 1; }
fi

# Exit 3: a file couldn't be read, routine when one vanishes meanwhile, and the snapshot is taken.
restic backup --host "$BACKUP_HOST" --no-scan "$@"
status=$?
[ "$status" = 0 ] || [ "$status" = 3 ] || exit "$status"

# Exit 3 is also what a job that can read nothing gets, so what matters most must be in the snapshot.
for file in $DUMP_MARKERS $REQUIRED_FILES; do
  [ "$file" != "$(restic ls --host "$BACKUP_HOST" latest "$file" --json | jq -r 'select(.path != null) | .path')" ] || continue
  echo "The snapshot is missing $file" >&2
  exit 1
done

# The files are safe, but not the databases: no heartbeat, so it goes quiet and alerts.
if [ $((now - dumped)) -ge $((STALE_DUMPS_HOURS * 3600)) ]; then
  echo "The last complete dumps are more than $STALE_DUMPS_HOURS hours old" >&2
  exit 1
fi

# GlitchTip only takes a POST
[ -z "${HEARTBEAT_URL:-}" ] || wget -q -T 30 -O /dev/null --post-data="" "$HEARTBEAT_URL"
