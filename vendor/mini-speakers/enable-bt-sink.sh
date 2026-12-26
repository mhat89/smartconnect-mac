#!/bin/zsh
set -euo pipefail

echo "Disabling macOS bluetoothd built-in A2DP Source (and AVRCP) via com.apple.MobileBluetooth.debug..."
sudo defaults write /Library/Preferences/com.apple.MobileBluetooth.debug a2dp -dict ServiceSettings -bool false
sudo defaults write /Library/Preferences/com.apple.MobileBluetooth.debug avrcp -dict ServiceSettings -bool false
sudo defaults write com.apple.MobileBluetooth.debug a2dp -dict ServiceSettings -bool false
sudo defaults write com.apple.MobileBluetooth.debug avrcp -dict ServiceSettings -bool false
sudo chmod 644 /Library/Preferences/com.apple.MobileBluetooth.debug.plist

echo "Restarting bluetoothd..."
sudo killall bluetoothd
sleep 2

echo "Checking bluetoothd startup logs for our override..."
/usr/bin/log show --last 15s --predicate 'process == "bluetoothd" AND (composedMessage CONTAINS "override" OR composedMessage CONTAINS "Supporting service")' --info 2>/dev/null | tail -n 20 || true
echo ""
echo "Ready! Start the A2DP Sink speaker daemon with:"
echo "  ./bt_a2dp_sink"
