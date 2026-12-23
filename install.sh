#!/bin/bash
# Installs everything on a freshly flashed card (Raspberry Pi 4, Ubuntu Server 22.04 64-bit, user name "ubuntu").
#   bash install.sh           with the depth camera from the kit
#   bash install.sh picam     also installs the software for a Raspberry Pi Camera Module 2
# Safe to run again: finished parts are skipped or go quickly.
HERE=$(cd "$(dirname "$0")" && pwd)
[ "$(id -u)" = 0 ] && { echo "Run it without sudo:  bash install.sh"; exit 1; }
CAMERA=depth; [ "$1" = picam ] && CAMERA=""
echo "The next question is for the Pi password (nothing shows while you type)."
sudo -v || { echo "Wrong password."; exit 1; }
( while kill -0 $$ 2>/dev/null; do sudo -n true; sleep 50; done ) >/dev/null 2>&1 &

part() {  # text, script, option
  echo; echo "################  $1  ################"
  cp "$HERE/scripts/$2" ~/ && bash ~/"$2" $3 && return
  echo; echo "NOT FINISHED: $1"
  echo "Read the lines above, check the internet, then run again:   bash $HERE/install.sh $4"; exit 1
}
part "PART 1 of 3: robot software" mentorpi_setup.sh "" "$1"
part "PART 2 of 3: camera features" picam_setup.sh "$CAMERA" "$1"
part "PART 3 of 3: depth camera and 3D maps" depth_setup.sh "" "$1"
echo; echo "################  EVERYTHING IS INSTALLED  ################"
echo "1. Restart:                 sudo reboot"
echo "2. Log in again and check:  ~/check_setup.sh"
echo "3. Open the control page:   python3 ~/robot_panel.py"
