#!/bin/zsh
set -euo pipefail

echo "Restoring macOS bluetoothd default A2DP Source and AVRCP services..."
sudo defaults delete /Library/Preferences/com.apple.MobileBluetooth.debug a2dp 2>/dev/null || true
sudo defaults delete /Library/Preferences/com.apple.MobileBluetooth.debug avrcp 2>/dev/null || true
sudo defaults delete com.apple.MobileBluetooth.debug a2dp 2>/dev/null || true
sudo defaults delete com.apple.MobileBluetooth.debug avrcp 2>/dev/null || true
sudo killall bluetoothd
sleep 2
echo "Restored! macOS built-in Bluetooth audio output is back to normal."
