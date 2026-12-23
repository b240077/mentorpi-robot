# MentorPi M1 on a Raspberry Pi 4

Driving, mapping, navigation, camera features and 3D maps for the Hiwonder MentorPi M1, controlled from one web page.

**Needs:** MentorPi M1 (Mecanum wheels, depth camera, YDLIDAR-type LiDAR), Raspberry Pi 4, SD card of 32 GB or more. Other versions of the kit are not supported.

## Install

1. Flash **Ubuntu Server 22.04 LTS (64-bit)** with Raspberry Pi Imager. In its settings, enter **your own WiFi**, hostname `mentorpi`, user name `ubuntu` (exactly this) and a password, and switch SSH on.
2. Start the Pi, wait 5 minutes and log in from the laptop. Find the IP address in your hotspot's or router's device list:

   ```
   ssh ubuntu@THE_IP_ADDRESS
   ```
3. Download the files on the Pi. Replace `YOUR_NAME` with the GitHub name in this page's address:

   ```
   curl -fL https://github.com/YOUR_NAME/mentorpi-robot/archive/refs/heads/main.tar.gz | tar xz
   ```
4. Install everything. It takes 2 to 3 hours, mostly waiting, and downloads several GB:

   ```
   tmux new -A -s setup "bash ~/mentorpi-robot-main/install.sh; bash"
   ```

   If the connection drops, log in and run the same command again.
5. Restart with `sudo reboot`, log in again and run `~/check_setup.sh`.

## Use

```
python3 ~/robot_panel.py
```

Open `http://mentorpi.local:8000` (or the IP address with `:8000`) on a laptop in the same WiFi. For the first test, lift the robot so that its wheels are in the air.

A new card has no maps and no calibration. **Do sections 5 to 10 of the guide once**: checks, calibration and your first map.

The full guide is [index.html](index.html). Download it and open it in a browser.

## Another WiFi

Run `~/add_wifi.sh` while the robot is still on a network that works, then restart it.

## Safety

- The web pages have no password. Everybody in the same WiFi can drive the robot, so use a private network.
- Stay near the power switch. Without WiFi, the STOP button cannot reach the robot.

## Files

| File | What it does |
|---|---|
| `install.sh` | runs the three scripts below in order |
| `scripts/mentorpi_setup.sh` | ROS 2 Humble, Hiwonder's code, LiDAR driver, fixes |
| `scripts/picam_setup.sh` | ball, line, hand, YOLO, camera pages |
| `scripts/depth_setup.sh` | depth camera, 3D maps, control page |
| `index.html` | the full guide |

## Credits

This is not an official Hiwonder project. The scripts download [Hiwonder/MentorPi-ROS](https://github.com/Hiwonder/MentorPi-ROS), [YDLidar-SDK](https://github.com/YDLIDAR/YDLidar-SDK) and [ydlidar_ros2_driver](https://github.com/YDLIDAR/ydlidar_ros2_driver) from their owners. `depth_setup.sh` contains a changed copy of [jcfurey/hp60c_driver](https://github.com/jcfurey/hp60c_driver) (Apache-2.0).
