#!/bin/sh
# Launches the lab2 Dia in the background: own home, own tweak domain, labguard loaded first.
L=$HOME/DiaLab2
# Dia makes a new window at each lab2 launch, and Chromium restores the old window with size 0. No Dia window owns
# that window, and every tabGroups call of the extension then hangs. With no saved session, Chromium restores nothing.
rm -rf "$L/home/Library/Application Support/Dia/User Data/User Data"/*/Sessions
exec open -g -n \
  --env HOME="$L/home" --env CFFIXED_USER_HOME="$L/home" --env DIATWEAKS_DOMAIN=com.diapatches.lab2 --env DIAPATCH_FORCE_INIT=1 \
  --env DYLD_INSERT_LIBRARIES="$L/bin/labguard.dylib" \
  "$L/Dia.app" --args --user-data-dir="$L/home/Library/Application Support/Dia/User Data" --use-mock-keychain --enable-applescript-javascript
