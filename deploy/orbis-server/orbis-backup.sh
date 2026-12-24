#!/bin/sh
# Writes a backup, copies it to ORBIS_BACKUP_DEST, then prunes that copy to its newest 14 files.
# ORBIS_BACKUP_DEST is an rsync destination the Host chooses: a path on another disk, or user@host:orbis-backups/.
set -eu
: "${ORBIS_BACKUP_DEST:?Set ORBIS_BACKUP_DEST to an rsync destination.}"
BUN="${BUN:-$HOME/.local/share/mise/installs/bun/1.5.0/bin/bun}"
STAGING="${ORBIS_BACKUP_STAGING:-$HOME/orbis-backups}"
# Run from the checkout that holds this script, wherever it lives.
cd "$(dirname "$0")/../.."
KIND=group
: "${ORBIS_GROUP_API_URL:?Set ORBIS_GROUP_API_URL to the Group API address.}"
"$BUN" scripts/data-transfer.ts backup "$ORBIS_GROUP_API_URL" "$STAGING/$KIND"
DEST="${ORBIS_BACKUP_DEST%/}/$KIND/"
rsync -a "$STAGING/$KIND/" "$DEST"
# Count the destination's own files: a lost staging folder must not delete the older backups there.
# The names are UTC timestamps, so they sort by age and hold no spaces or wildcards.
listing=$(rsync --list-only "$DEST")
# Deletes only the names past the newest 14, because --delete leaves excluded files alone.
printf '%s\n' "$listing" | sed -n 's/.* \([0-9][0-9TZ-]*\.sql\)$/\/\1/p' | sort -r | tail -n +15 |
  rsync -a --delete --include-from=- --exclude='*' "$STAGING/$KIND/" "$DEST"
