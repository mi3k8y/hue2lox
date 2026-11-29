#!/bin/bash
# Runs as user loxberry after an upgrade (and after postinstall.sh).
COMMAND=$0
PTEMPDIR=$1
PSHNAME=$2
PDIR=$3
PVERSION=$4

PDATA=$LBPDATA/$PDIR
PBIN=$LBPBIN/$PDIR
BACKUP=/tmp/${PTEMPDIR}_upgrade

echo "<INFO> Restoring bridges, application keys and the device cache"
mkdir -p $PDATA
if [ -d "$BACKUP/data" ]; then
    cp -p -v $BACKUP/data/* $PDATA/ 2>/dev/null || true
fi
chmod 700 $PDATA
[ -f "$PDATA/config.json" ] && chmod 600 $PDATA/config.json
rm -rf $BACKUP

echo "<INFO> Starting the event daemon"
export PERL5LIB=/opt/loxberry/libs/perllib
perl $PBIN/hue_eventd.pl >/dev/null 2>&1 || true

echo "<OK> hue2lox upgraded to $PVERSION."
exit 0
