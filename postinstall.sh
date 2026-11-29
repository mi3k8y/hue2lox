#!/bin/bash
# Runs as user loxberry after the plugin files are in place.
COMMAND=$0
PTEMPDIR=$1
PSHNAME=$2
PDIR=$3
PVERSION=$4
PTEMPPATH=$6

PHTMLAUTH=$LBHOMEDIR/webfrontend/htmlauth/plugins/$PDIR
PHTML=$LBHOMEDIR/webfrontend/html/plugins/$PDIR
PBIN=$LBPBIN/$PDIR
PDATA=$LBPDATA/$PDIR
PCRON=$LBHOMEDIR/system/cron

echo "<INFO> Setting permissions"
chmod 755 $PBIN/hue_eventd.pl $PBIN/hue_grabber.pl
chmod 644 $PBIN/Hue2Lox.pm
chmod 755 $PHTMLAUTH/index.cgi
chmod 755 $PHTML/ctrl.cgi
chmod 755 $PCRON/cron.01min/hue2lox 2>/dev/null || true

echo "<INFO> Preparing data directory"
mkdir -p $PDATA
chmod 700 $PDATA
if [ ! -f "$PDATA/config.json" ]; then
    echo '{"bridges":[]}' > $PDATA/config.json
fi
chmod 600 $PDATA/config.json

echo "<OK> hue2lox $PVERSION installed."
echo "<INFO> Open the plugin, add your Hue Bridge(s) and run the device discovery."
exit 0
