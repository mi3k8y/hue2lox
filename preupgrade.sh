#!/bin/bash
# Runs as user loxberry before an upgrade replaces the plugin folders.
COMMAND=$0
PTEMPDIR=$1
PSHNAME=$2
PDIR=$3
PVERSION=$4

PDATA=$LBPDATA/$PDIR
BACKUP=/tmp/${PTEMPDIR}_upgrade

echo "<INFO> Stopping the event daemon"
pkill -f hue_eventd.pl 2>/dev/null || true
sleep 1

echo "<INFO> Backing up bridges, application keys and the device cache"
mkdir -p $BACKUP/data
for f in config.json devices_cache.json; do
    if [ -f "$PDATA/$f" ]; then
        cp -p "$PDATA/$f" $BACKUP/data/
        echo "<INFO> Backed up $f"
    fi
done

echo "<OK> Pre-upgrade backup complete."
exit 0
