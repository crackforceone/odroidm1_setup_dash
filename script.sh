#!/bin/bash

# Check if running as root
if [ "$(id -u)" -ne 0 ]; then
    echo "This script must be run as root. Please use sudo."
    exit 1
fi

# Update package lists
echo "Updating package lists..."
apt-get update

# Install required packages
echo "Installing required packages..."
apt-get install -y git nano linux-firmware network-manager libdrm-dev iw can-utils i3 xinit
echo "Packages installed successfully."

# Create a backup of the original file
cp /etc/systemd/logind.conf /etc/systemd/logind.conf.backup
echo "Created backup at /etc/systemd/logind.conf.backup"

# Use sed to make the required changes
# Uncomment NAutoVTs=6
sed -i 's/^#NAutoVTs=6/NAutoVTs=6/' /etc/systemd/logind.conf

# Uncomment ReserveVT=6
sed -i 's/^#ReserveVT=6/ReserveVT=6/' /etc/systemd/logind.conf

# Uncomment HandlePowerKey and change its value to suspend
sed -i 's/^#HandlePowerKey=poweroff/HandlePowerKey=suspend/' /etc/systemd/logind.conf

echo "Changes applied successfully to /etc/systemd/logind.conf"

# Create directory for getty service override
mkdir -p /etc/systemd/system/getty@tty1.service.d/
echo "Created directory: /etc/systemd/system/getty@tty1.service.d/"

# Create override.conf file with autologin configuration
cat > /etc/systemd/system/getty@tty1.service.d/override.conf << 'EOF'
[Service]
ExecStart=
ExecStart=-/sbin/agetty --noissue --autologin odroid %I $TERM
Type=idle
EOF

echo "Created override.conf with autologin configuration for user 'odroid'"

# Change hostname from server to dash
# First make a backup
cp /etc/hostname /etc/hostname.backup
echo "Created backup at /etc/hostname.backup"

# Change the hostname
echo "dash" > /etc/hostname
echo "Changed hostname from 'server' to 'dash'"

# Update hosts file - create backup first
cp /etc/hosts /etc/hosts.backup
echo "Created backup at /etc/hosts.backup"

# Replace server with dash in the hosts file
sed -i 's/server/dash/g' /etc/hosts
echo "Updated /etc/hosts file: replaced 'server' with 'dash'"

# Create udev rules for USB devices
mkdir -p /etc/udev/rules.d/
cat > /etc/udev/rules.d/52-usb.rules << 'EOF'
# UGREEN Camera - first node
SUBSYSTEM=="video4linux", ATTR{index}=="0", ATTR{name}=="UGREEN Camera: UGREEN Camera", SYMLINK+="video6", MODE="0660", GROUP="video"
 
# MacroSilicon Camera - first node
SUBSYSTEM=="video4linux", ATTR{index}=="0", ATTR{name}=="AFN_CAP: AFN_CAP", SYMLINK+="video9", MODE="0660", GROUP="video"

EOF

echo "Created udev rules at /etc/udev/rules.d/52-usb.rules"

echo "All configuration steps have been completed!"
echo "To apply the changes:"
echo "1. Restart the systemd-logind service: sudo systemctl restart systemd-logind.service"
echo "2. Reload systemd daemon: sudo systemctl daemon-reload"
echo "3. Apply the udev rules: sudo udevadm control --reload-rules && sudo udevadm trigger"
echo "4. Restart NetworkManager: sudo systemctl restart NetworkManager"
echo "5. Activate the CAN network: sudo systemctl restart systemd-networkd"
echo "6. A system reboot is recommended to apply all changes properly: sudo reboot"

