#!/bin/bash
# MentorPi M1 on a Raspberry Pi 4: installs everything and applies all fixes.
# Needs: Ubuntu Server 22.04 (64-bit), user name "ubuntu", internet.
# Start it with:  bash ~/mentorpi_setup.sh     Safe to run again if it stops halfway.

exec > >(tee -a ~/mentorpi_setup.log) 2>&1
set -o pipefail
STEP="start"
say()  { STEP="$1"; echo; echo "=================================================="; echo "  $1"; echo "=================================================="; }
fail() { echo; echo "STOPPED at: $STEP"; echo "$1"; echo "The full text is in ~/mentorpi_setup.log. Fix the problem, then run: bash ~/mentorpi_setup.sh"; exit 1; }
retry() { local i; for i in 1 2 3 4 5 6 7 8; do "$@" && return 0; echo "... did not work, trying again in 30 s ($i of 8)"; sleep 30; done; return 1; }
APT="sudo NEEDRESTART_MODE=a DEBIAN_FRONTEND=noninteractive apt-get -y -o DPkg::Lock::Timeout=900 -o Dpkg::Options::=--force-confold"

# get a repository at the exact version that was tested
fetch() {  # address, folder, version
  if [ "$(git -C "$2" rev-parse HEAD 2>/dev/null)" = "$3" ]; then echo "already downloaded: $2"; return 0; fi
  mkdir -p "$2" && git -C "$2" init -q && { git -C "$2" remote add origin "$1" 2>/dev/null || true; }
  retry git -C "$2" fetch --depth 1 origin "$3" && git -C "$2" checkout -q -f "$3"
}

say "0/8 Checking this computer"
. /etc/os-release
[ "$VERSION_ID" = "22.04" ] || fail "This is $PRETTY_NAME. It must be Ubuntu 22.04. Flash the card again."
[ "$(uname -m)" = "aarch64" ] || fail "It must be the 64-bit version of Ubuntu."
[ "$USER" = "ubuntu" ] && [ "$HOME" = "/home/ubuntu" ] || fail "The user name must be exactly: ubuntu"
[ "$(df --output=avail -BG / | tail -n 1 | tr -dc 0-9)" -ge 10 ] || fail "Less than 10 GB free on the card."
echo "The next question is for the Pi password (nothing shows while you type)."
sudo -v || fail "Wrong password."
( while kill -0 $$ 2>/dev/null; do sudo -n true; sleep 50; done ) >/dev/null 2>&1 &
cloud-init status --wait >/dev/null 2>&1 || true

say "1/8 Updating Ubuntu"
retry $APT update || fail "No internet, or Ubuntu is still busy."
retry $APT upgrade || fail "Ubuntu update failed."
retry $APT install software-properties-common curl git tmux || fail "Install failed."
sudo add-apt-repository -y universe || fail "Could not add 'universe'."

say "2/8 Installing ROS 2 Humble (the longest step)"
if ! dpkg -s ros2-apt-source >/dev/null 2>&1; then
  V=$(curl -s https://api.github.com/repos/ros-infrastructure/ros-apt-source/releases/latest | grep -F "tag_name" | awk -F\" '{print $4}')
  [ -n "$V" ] || fail "Could not reach GitHub. Check the internet."
  retry curl -fL -o /tmp/ros2-apt-source.deb "https://github.com/ros-infrastructure/ros-apt-source/releases/download/${V}/ros2-apt-source_${V}.jammy_all.deb" || fail "ROS download failed."
  sudo dpkg -i /tmp/ros2-apt-source.deb || fail "Could not add the ROS download source."
fi
retry $APT update || fail "Update failed."
retry $APT install ros-humble-ros-base ros-dev-tools || fail "ROS install failed."

say "3/8 Installing everything the robot needs"
retry $APT install avahi-daemon iw v4l-utils xxd cmake build-essential linux-modules-extra-raspi \
  python3-serial python3-opencv python3-numpy python3-yaml python3-transforms3d python3-pandas \
  ros-humble-xacro ros-humble-robot-state-publisher ros-humble-joint-state-publisher ros-humble-robot-localization \
  ros-humble-nav2-common ros-humble-joy ros-humble-joy-linux ros-humble-teleop-twist-keyboard ros-humble-imu-tools \
  ros-humble-laser-filters ros-humble-slam-toolbox ros-humble-navigation2 ros-humble-nav2-bringup ros-humble-rviz2 \
  || fail "Install failed."

say "4/8 Pi settings: USB names, rights, WiFi without lag"
echo 'KERNEL=="ttyACM*", SUBSYSTEM=="tty", MODE="0666", SYMLINK+="rrc"' | sudo tee /etc/udev/rules.d/99-rrc.rules >/dev/null
echo 'KERNEL=="ttyUSB*", ATTRS{idVendor}=="1a86", ATTRS{idProduct}=="7523", MODE="0666", SYMLINK+="lidar"' | sudo tee /etc/udev/rules.d/99-lidar.rules >/dev/null
sudo udevadm control --reload-rules; sudo udevadm trigger
sudo usermod -aG input,dialout ubuntu
printf '[Unit]\nDescription=WiFi power save off\nAfter=network.target\n[Service]\nType=oneshot\nExecStart=/usr/sbin/iw dev wlan0 set power_save off\n[Install]\nWantedBy=multi-user.target\n' | sudo tee /etc/systemd/system/wifi-powersave-off.service >/dev/null
sudo systemctl daemon-reload; sudo systemctl enable --now wifi-powersave-off.service
sed -i '/# >>> mentorpi >>>/,/# <<< mentorpi <<</d' ~/.bashrc
cat >> ~/.bashrc <<'EOF_BASHRC'
# >>> mentorpi >>>
source /opt/ros/humble/setup.bash
export need_compile=True
export MACHINE_TYPE=MentorPi_Mecanum
export LIDAR_TYPE=G4
export DEPTH_CAMERA_TYPE=ascamera
export HOST=/
export MASTER=/
[ -f ~/ros2_ws/install/setup.bash ] && source ~/ros2_ws/install/setup.bash
# <<< mentorpi <<<
EOF_BASHRC
echo "settings saved"

say "5/8 Downloading Hiwonder's code and the LiDAR driver"
mkdir -p ~/ros2_ws
fetch https://github.com/Hiwonder/MentorPi-ROS.git ~/ros2_ws/src ce87d366499708691af16848f8d0a3ebbd1b4d2c || fail "Download of Hiwonder's code failed."
fetch https://github.com/YDLIDAR/ydlidar_ros2_driver.git ~/ros2_ws/src/ydlidar_ros2_driver 632e8094b7707443d3930d9e6ab9a94b9396b4c6 || fail "Download of the LiDAR driver failed."
fetch https://github.com/YDLIDAR/YDLidar-SDK.git ~/YDLidar-SDK bb4296c870efbcc63b9a3c0fb683c258a9e1a1b3 || fail "Download of the LiDAR library failed."

say "6/8 Fixing Hiwonder's code"
cat > /tmp/mentorpi_patch.py <<'EOF_PATCH'
"""Applies all fixes to Hiwonder's code. Safe to run again: finished fixes are skipped."""
import os, re, shutil, sys
WS = os.environ.get('MP_SRC', os.path.expanduser('~/ros2_ws/src'))
bad = []

def edit(name, path, done, fn):
    p = os.path.join(WS, path)
    if not os.path.exists(p):
        bad.append(name); print('  FAILED  %s (file missing: %s)' % (name, path)); return
    s = open(p, encoding='utf-8').read()
    if done in s:
        print('  already done  ' + name); return
    n = fn(s)
    if done not in n:
        bad.append(name); print('  FAILED  %s (Hiwonder changed this file?)' % name); return
    if not os.path.exists(p + '.orig'): shutil.copy(p, p + '.orig')
    open(p, 'w', encoding='utf-8').write(n); print('  fixed  ' + name)

def swap(*pairs):
    def fn(s):
        for a, b in pairs:
            if a not in s: print('    not found:', a[:70]); return ''
            s = s.replace(a, b)
        return s
    return fn

G4 = 'peripherals/launch/include/ydlidar_g4.launch.py'
edit('LiDAR settings', G4, "LaunchConfiguration('topic_name'", swap(
    ("'sample_rate': 9", "'sample_rate': 4"), ("'isSingleChannel': False", "'isSingleChannel': True"),
    ("'intensity': False", "'intensity': True"), ("'frequency': 12.0", "'frequency': 9.7"),
    ("'reversion': True", "'reversion': False"), ("            'intensity_bit': 0,\n", ""),
    ("remappings=[('scan', scan_raw)]", "remappings=[('scan', LaunchConfiguration('topic_name', default='scan'))]")))

edit('LiDAR type G4 in the LiDAR launch file', 'peripherals/launch/lidar.launch.py', 'launch/include/ydlidar_g4.launch.py', swap(
    ("    elif lidar_type == 'LD19':\n        lidar_launch_path",
     "    elif lidar_type == 'G4':\n        lidar_launch_path = os.path.join(peripherals_package_path, 'launch/include/ydlidar_g4.launch.py')\n    elif lidar_type == 'LD19':\n        lidar_launch_path")))

edit('controller reader (joy_linux)', 'peripherals/launch/joystick_control.launch.py', "package='joy_linux'", swap(
    ("package='joy',", "package='joy_linux',"), ("executable='joy_node',", "executable='joy_linux_node',")))

edit('controller crash (hat_x)', 'peripherals/peripherals/joystick_control.py', '[0.0] * 8', swap(
    ('axes = dict(zip(AXES_MAP, joy_msg.axes))', 'axes = dict(zip(AXES_MAP, list(joy_msg.axes) + [0.0] * 8))')))

IMU = """from launch import LaunchDescription
from launch_ros.actions import Node
from launch.actions import TimerAction

def generate_launch_description():
    # imu_calib is not available for Humble; the filter removes the gyro drift itself
    imu_filter_node = Node(
        package='imu_complementary_filter',
        executable='complementary_filter_node',
        name='imu_filter',
        output='screen',
        parameters=[{'use_mag': False, 'do_bias_estimation': True, 'do_adaptive_gain': True, 'publish_debug_topics': True}],
        remappings=[('/tf', 'tf'), ('/imu/data_raw', '/ros_robot_controller/imu_raw'), ('imu/data', 'imu')]
    )
    return LaunchDescription([TimerAction(period=5.0, actions=[imu_filter_node])])
"""
edit('gyro filter without imu_calib', 'peripherals/launch/imu_filter.launch.py', "imu_calib is not available for Humble", lambda s: IMU)

edit('no depth camera while mapping', 'slam/launch/include/robot.launch.py', 'return [sim_arg,\n            master_name_arg',
     lambda s: re.sub(r'(return \[sim_arg,)\s*depth_camera_launch,\s*', r'\1\n            ', s))

edit('navigation install list', 'navigation/setup.py', 'launch/include', swap(
    ("glob(os.path.join('launch', '*.*'))),",
     "glob(os.path.join('launch', '*.*'))),\n        (os.path.join('share', package_name, 'launch/include'), glob(os.path.join('launch/include', '*.*'))),")))

edit('navigation speed and arriving at the goal', 'navigation/config/nav2_controller_dwb.yaml', 'required_movement_radius: 0.1', swap(
    ('required_movement_radius: 0.5', 'required_movement_radius: 0.1'), ('movement_time_allowance: 10.0', 'movement_time_allowance: 20.0'),
    ('yaw_goal_tolerance: 0.25', 'yaw_goal_tolerance: 0.5'), (' max_vel_x: 0.4', ' max_vel_x: 0.25'),
    ('BaseObstacle.scale: 0.02', 'BaseObstacle.scale: 0.05')))

edit('navigation robot size and safety margin', 'navigation/config/nav2_params.yaml', 'robot_radius: 0.15',
     lambda s: re.sub(r'(inflation_radius: ).*', r'\g<1>0.35', re.sub(r'(robot_radius: ).*', r'\g<1>0.15', s)))

I = '\n            '
edit('distance tracking (odometry)', 'driver/controller/controller/odom_publisher_node.py', 'PATCHED_ODOM', swap(
    ('delta_x = self.linear_x * self.dt * math.cos(self.pose_yaw)',
     'vx = self.linear_factor * self.linear_x  # PATCHED_ODOM' + I + 'vy = 0.80 * self.linear_y' + I +
     'wz = self.angular_factor * self.angular_z' + I +
     'delta_x = (vx * math.cos(self.pose_yaw) - vy * math.sin(self.pose_yaw)) * self.dt'),
    ('delta_y = self.linear_x * self.dt * math.sin(self.pose_yaw)', 'delta_y = (vx * math.sin(self.pose_yaw) + vy * math.cos(self.pose_yaw)) * self.dt'),
    ('delta_yaw = self.angular_z * self.dt', 'delta_yaw = wz * self.dt'),
    ('self.odom.pose.pose.position.x = self.linear_factor * self.x', 'self.odom.pose.pose.position.x = self.x'),
    ('self.odom.pose.pose.position.y = self.linear_factor * self.y', 'self.odom.pose.pose.position.y = self.y'),
    ('self.odom.twist.twist.linear.x = self.linear_x', 'self.odom.twist.twist.linear.x = vx'),
    ('self.odom.twist.twist.linear.y = self.linear_y', 'self.odom.twist.twist.linear.y = vy'),
    ('self.odom.twist.twist.angular.z = self.angular_z', 'self.odom.twist.twist.angular.z = wz')))

# Start values measured on the first robot. A value you calibrated yourself is kept.
p = os.path.join(WS, 'driver/controller/config/calibrate_params.yaml')
s = open(p).read()
n = s.replace('linear_correction_factor: 0.93', 'linear_correction_factor: 0.91').replace('angular_correction_factor: 1.01', 'angular_correction_factor: 0.88')
open(p, 'w').write(n); print('  fixed  start values for distance and turning' if n != s else '  already done  start values for distance and turning')

if bad: sys.exit('\n%d fix(es) FAILED: %s' % (len(bad), ', '.join(bad)))
print('  ALL FIXES OK')
EOF_PATCH
python3 /tmp/mentorpi_patch.py || fail "A fix could not be applied."

say "7/8 Writing the helper programs"
cat > ~/drive.py <<'EOF_HELPER'
#!/usr/bin/env python3
"""Hold a key to move, let go to stop.  w/s forward/back, a/d turn, q/e slide, +/- speed, space stop, Ctrl+C quit."""
import select, sys, termios, time, tty
import rclpy
from geometry_msgs.msg import Twist

KEYS = {'w': (1, 0, 0), 's': (-1, 0, 0), 'a': (0, 0, 1), 'd': (0, 0, -1), 'q': (0, 1, 0), 'e': (0, -1, 0)}

def main():
    rclpy.init()
    node = rclpy.create_node('drive_keys')
    pub = node.create_publisher(Twist, 'controller/cmd_vel', 1)
    speed, turn = 0.15, 0.8
    move, last = (0, 0, 0), 0.0
    old = termios.tcgetattr(sys.stdin)
    tty.setcbreak(sys.stdin.fileno())
    print(__doc__)
    try:
        while True:
            if select.select([sys.stdin], [], [], 0.05)[0]:
                k = sys.stdin.read(1).lower()
                if k in KEYS:
                    move, last = KEYS[k], time.time()
                elif k in '+=':
                    speed = min(round(speed + 0.05, 2), 0.6); turn = min(round(turn + 0.2, 1), 3.0)
                elif k == '-':
                    speed = max(round(speed - 0.05, 2), 0.05); turn = max(round(turn - 0.2, 1), 0.4)
                elif k == ' ':
                    move = (0, 0, 0)
            if time.time() - last > 0.7:
                move = (0, 0, 0)
            t = Twist()
            t.linear.x, t.linear.y, t.angular.z = move[0] * speed, move[1] * speed, move[2] * turn
            pub.publish(t)
            print(f"\r speed {speed:.2f} m/s  turn {turn:.1f} rad/s   moving: {'yes' if any(move) else 'no '}  ", end='', flush=True)
    except KeyboardInterrupt:
        pass
    finally:
        for _ in range(5):
            pub.publish(Twist()); time.sleep(0.05)
        termios.tcsetattr(sys.stdin, termios.TCSADRAIN, old)
        print('\nstopped')
        rclpy.shutdown()

if __name__ == '__main__':
    main()
EOF_HELPER
cat > ~/four_dirs.py <<'EOF_HELPER'
import rclpy, math
from sensor_msgs.msg import LaserScan
from rclpy.qos import qos_profile_sensor_data

DIRS = [('FRONT', 0), ('LEFT', 90), ('BACK', 180), ('RIGHT', -90)]
WIDTH = 10  # degrees each side of the direction

def show(m):
    near = {}
    for i, r in enumerate(m.ranges):
        if not (m.range_min < r < m.range_max):
            continue
        a = math.degrees(m.angle_min + i * m.angle_increment)
        for name, d in DIRS:
            diff = (a - d + 180) % 360 - 180
            if abs(diff) <= WIDTH:
                near[name] = min(near.get(name, 99), r)
    print('  '.join('%s: %s' % (n, ('%.2f m' % near[n]) if n in near else '  --  ') for n, _ in DIRS))

rclpy.init()
node = rclpy.create_node('four_dirs')
last = [0.0]
def cb(m):
    t = node.get_clock().now().nanoseconds / 1e9
    if t - last[0] >= 0.5:
        last[0] = t
        show(m)
node.create_subscription(LaserScan, '/scan', cb, qos_profile_sensor_data)
try:
    rclpy.spin(node)
except KeyboardInterrupt:
    pass
EOF_HELPER
cat > ~/robot_check.py <<'EOF_HELPER'
import rclpy, math, time
from rclpy.node import Node
from sensor_msgs.msg import Imu
from nav_msgs.msg import Odometry
from std_msgs.msg import UInt16

class Check(Node):
    def __init__(s):
        super().__init__('robot_check')
        s.bat = None; s.gz = 0.0; s.az = None; s.gyaw = 0.0; s.tlast = None
        s.start = None; s.prev = None; s.ox = s.oy = s.oyaw = 0.0
        s.create_subscription(UInt16, '/ros_robot_controller/battery', lambda m: setattr(s, 'bat', m.data), 10)
        s.create_subscription(Imu, '/ros_robot_controller/imu_raw', s.imu, 10)
        s.create_subscription(Odometry, '/odom_raw', s.odom, 10)
        s.create_timer(0.5, s.show)
    def imu(s, m):
        t = time.time()
        if s.tlast is not None: s.gyaw += m.angular_velocity.z * (t - s.tlast)
        s.tlast = t; s.gz = m.angular_velocity.z; s.az = m.linear_acceleration.z
    def odom(s, m):
        p = m.pose.pose; q = p.orientation
        yaw = math.atan2(2*(q.w*q.z + q.x*q.y), 1 - 2*(q.y*q.y + q.z*q.z))
        if s.start is None: s.start = (p.position.x, p.position.y, yaw); s.prev = yaw
        s.oyaw += (yaw - s.prev + math.pi) % (2*math.pi) - math.pi; s.prev = yaw
        dx = p.position.x - s.start[0]; dy = p.position.y - s.start[1]; c = math.cos(s.start[2]); n = math.sin(s.start[2])
        s.ox = dx*c + dy*n; s.oy = -dx*n + dy*c
    def show(s):
        temp = int(open('/sys/class/thermal/thermal_zone0/temp').read()) / 1000
        bat = '%.2f V' % (s.bat / 1000) if s.bat else '--'
        az = '%.2f' % s.az if s.az is not None else '--'
        print('BATT %s | CPU %.0fC | gyro %+.3f acc_z %s | ODOM fwd %+.2f m side %+.2f m turn %+4.0f deg | GYRO turn %+4.0f deg'
              % (bat, temp, s.gz, az, s.ox, s.oy, math.degrees(s.oyaw), math.degrees(s.gyaw)), flush=True)

rclpy.init(); node = Check()
try: rclpy.spin(node)
except KeyboardInterrupt: pass
EOF_HELPER
cat > ~/front_check.py <<'EOF_HELPER'
import rclpy, math
from rclpy.qos import qos_profile_sensor_data
from sensor_msgs.msg import LaserScan
rclpy.init(); n = rclpy.create_node('front_check'); last = [0.0]
def cb(m):
    t = n.get_clock().now().nanoseconds / 1e9
    if t - last[0] < 0.5: return
    last[0] = t; L = []; R = []
    for i, r in enumerate(m.ranges):
        if not (m.range_min < r < m.range_max): continue
        a = math.degrees(m.angle_min + i * m.angle_increment)
        if 0 <= a <= 45: L.append(r)
        elif -45 <= a < 0: R.append(r)
    l = min(L) if L else 99; rr = min(R) if R else 99
    act = 'TURN (both sides)' if l <= 0.6 and rr <= 0.6 else 'TURN RIGHT' if l <= 0.6 else 'TURN LEFT' if rr <= 0.6 else 'GO STRAIGHT'
    print('front-left %.2f m   front-right %.2f m   ->  %s' % (l, rr, act), flush=True)
n.create_subscription(LaserScan, '/scan', cb, qos_profile_sensor_data)
try: rclpy.spin(n)
except KeyboardInterrupt: pass
EOF_HELPER
cat > ~/calib.py <<'EOF_HELPER'
import rclpy, sys, time, math
from rclpy.signals import SignalHandlerOptions
from geometry_msgs.msg import Twist
from nav_msgs.msg import Odometry
from sensor_msgs.msg import Imu
from rclpy.qos import qos_profile_sensor_data

mode = sys.argv[1] if len(sys.argv) > 1 else 'fwd'
PLAN = {'fwd': (0.15, 0.0, 0.0, 1.0 / 0.15, '1.00 m forward'),
        'side': (0.0, 0.15, 0.0, 0.5 / 0.15, '0.50 m to the left'),
        'turn': (0.0, 0.0, 0.5, 2 * math.pi / 0.5, '360 deg to the left')}
if mode not in PLAN:
    print('use: fwd, turn or side'); sys.exit()
vx, vy, wz, dur, text = PLAN[mode]

rclpy.init(signal_handler_options=SignalHandlerOptions.NO)
node = rclpy.create_node('calib')
pub = node.create_publisher(Twist, '/controller/cmd_vel', 1)
st = {'x': None, 'y': 0.0, 'yaw': 0.0, 'turn': 0.0, 'gz': [], 'g': 0.0, 'gt': None, 'bias': None}

def odom_cb(m):
    p = m.pose.pose; q = p.orientation
    yaw = math.atan2(2 * (q.w * q.z + q.x * q.y), 1 - 2 * (q.y * q.y + q.z * q.z))
    if st['x'] is not None:
        d = yaw - st['yaw']; st['turn'] += math.atan2(math.sin(d), math.cos(d))
    st['x'], st['y'], st['yaw'] = p.position.x, p.position.y, yaw

def imu_cb(m):
    t = time.time(); z = m.angular_velocity.z
    if st['bias'] is None: st['gz'].append(z)
    elif st['gt'] is not None: st['g'] += (z - st['bias']) * (t - st['gt'])
    st['gt'] = t

node.create_subscription(Odometry, '/odom_raw', odom_cb, qos_profile_sensor_data)
node.create_subscription(Imu, '/ros_robot_controller/imu_raw', imu_cb, qos_profile_sensor_data)

def wait(sec, msg=None):
    end = time.time() + sec; last = 0.0
    while time.time() < end:
        if msg is not None and time.time() - last > 0.05:
            pub.publish(msg); last = time.time()
        rclpy.spin_once(node, timeout_sec=0.02)

def stop():
    for _ in range(10):
        pub.publish(Twist()); time.sleep(0.05)

print('Keep the robot STILL - measuring gyro for 3 s ...')
wait(3.0)
if st['x'] is None or not st['gz']:
    print('No data - is window 1 (odom_publisher) running?'); sys.exit()
st['bias'] = sum(st['gz']) / len(st['gz'])
x0, y0, t0 = st['x'], st['y'], st['turn']; st['g'] = 0.0
print('Driving %s (%.1f s) ...  Ctrl+C = emergency stop' % (text, dur))
cmd = Twist(); cmd.linear.x = vx; cmd.linear.y = vy; cmd.angular.z = wz
try:
    wait(dur, cmd)
except KeyboardInterrupt:
    stop(); print('STOPPED'); sys.exit()
stop()
wait(2.0)
print('======== RESULT: %s ========' % mode)
print('Commanded : %s' % text)
if mode == 'turn':
    print('ODOM turn : %.0f deg' % math.degrees(st['turn'] - t0))
    print('GYRO turn : %.0f deg (drift removed)' % math.degrees(st['g']))
    print('Now LOOK: how many degrees short of (or past) the start direction is it?')
else:
    print('ODOM moved: %.2f m' % math.hypot(st['x'] - x0, st['y'] - y0))
    print('GYRO turn : %.0f deg (should be near 0)' % math.degrees(st['g']))
    print('Now MEASURE the real distance with a tape.')
EOF_HELPER
cat > ~/robot_view.py <<'EOF_HELPER'
import collections, rclpy, math, threading, time, numpy as np, cv2, tf2_ros
from urllib.parse import urlparse, parse_qs
from rclpy.qos import qos_profile_sensor_data, QoSProfile, DurabilityPolicy, ReliabilityPolicy
from sensor_msgs.msg import LaserScan
from nav_msgs.msg import OccupancyGrid
from geometry_msgs.msg import PoseStamped, PoseWithCovarianceStamped
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

S, PX = 640, 100
jpg = {'scan': None, 'map': None}
grid = [None]; meta = {}; marks = {}

def yaw_of(q): return math.atan2(2*(q.w*q.z + q.x*q.y), 1 - 2*(q.y*q.y + q.z*q.z))

scans = collections.deque(maxlen=8); change = collections.deque(maxlen=10); poses = collections.deque(maxlen=12)
wall = [None]                 # distance of every map cell to the nearest wall, in metres
info = {'still': None, 'match': None, 'steady': None}

def pose(target, source, when=None):
    t = tfbuf.lookup_transform(target, source, when or rclpy.time.Time()).transform
    return t.translation.x, t.translation.y, yaw_of(t.rotation)

def spots(m, far=12.0):
    r = np.asarray(m.ranges, np.float32); a = m.angle_min + np.arange(len(r)) * m.angle_increment
    ok = (r > m.range_min) & (r < min(far, m.range_max))
    return np.stack([r[ok] * np.cos(a[ok]), r[ok] * np.sin(a[ok])], 1)

def put(p, x, y, yaw):
    c, n = math.cos(yaw), math.sin(yaw)
    return np.stack([x + c * p[:, 0] - n * p[:, 1], y + n * p[:, 0] + c * p[:, 1]], 1)

def near_wall(p):
    """distance to the nearest wall of the map for points on the map"""
    g = grid[0].info; h, w = wall[0].shape
    i = ((p[..., 0] - g.origin.position.x) / g.resolution).astype(int); j = ((p[..., 1] - g.origin.position.y) / g.resolution).astype(int)
    ok = (i >= 0) & (i < w) & (j >= 0) & (j < h)
    return np.where(ok, wall[0][np.clip(j, 0, h - 1), np.clip(i, 0, w - 1)], 1.0)

def on_map(m):
    grid[0] = m
    d = np.array(m.data, np.int16).reshape(m.info.height, m.info.width)
    wall[0] = cv2.distanceTransform((d <= 50).astype(np.uint8), cv2.DIST_L2, 5) * m.info.resolution

def watch():
    """Is the robot standing still, is the LiDAR steady, does the scan lie on the walls?"""
    try:
        poses.append(pose('odom', 'base_footprint')); x, y, a = poses[0]
        info['still'] = len(poses) > 5 and all(math.hypot(p[0] - x, p[1] - y) < 0.01 and abs(math.sin(p[2] - a)) < 0.01 for p in poses)
    except Exception: poses.clear(); info['still'] = None
    if info['still'] is False: change.clear()
    info['steady'] = sum(change) / len(change) if len(change) > 5 else None
    try:
        s = scans[-1]; p = put(spots(s, 4.0), *pose('map', s.header.frame_id))
        info['match'] = float((near_wall(p) < 0.10).mean()) if len(p) > 30 and wall[0] is not None else None
    except Exception: info['match'] = None

def words():
    m, c, still = info['match'], info['steady'], info['still']
    move = {True: 'Robot stands still', False: 'Robot is moving: the left picture turns with it (normal)', None: ''}[still]
    lid = '' if c is None else 'LiDAR steady' if c < 0.25 else 'LiDAR NOT steady: check its cable and the battery' + ('' if still else ' (only counts while the robot stands still)')
    pos = '' if m is None else 'Red dots on the walls: %.0f%% (%s)' % (m * 100, 'good' if m >= 0.6 else 'fair' if m >= 0.4 else 'poor: stop the robot, press 3. Fix position')
    return '  |  '.join(x for x in (move, lid, pos) if x)

def fit(x0, y0, yaw0, reach, turn):
    """Best position near the given one: moves the scan until it lies on the walls. Returns x, y, yaw, match."""
    s = scans[-1]
    p = put(spots(s, 6.0), *pose('base_footprint', s.header.frame_id))
    if len(p) < 30: raise ValueError('the LiDAR sees too little here')
    p = p[::max(1, len(p) // 150)]
    best = (x0, y0, yaw0)
    for step, astep, r, ar in ((0.08, math.radians(3), reach, turn), (0.02, math.radians(0.75), 0.08, math.radians(3))):
        k = np.arange(-round(r / step), round(r / step) + 1) * step; dx, dy = [v.ravel() for v in np.meshgrid(k, k)]
        x, y, yaw = best; top = -1.0
        for da in np.arange(-round(ar / astep), round(ar / astep) + 1) * astep:
            q = put(p, x, y, yaw + da)[None] + np.stack([dx, dy], 1)[:, None]
            v = np.exp(-(near_wall(q) / 0.10) ** 2).mean(1) - 0.01 * (np.hypot(dx, dy) / reach + abs(da) / turn)
            i = int(v.argmax())
            if v[i] > top: top = v[i]; best = (x + dx[i], y + dy[i], yaw + da)
    return best + (float((near_wall(put(p, *best)) < 0.10).mean()),)

def send_start(x, y, yw, sure):
    msg = PoseWithCovarianceStamped(); msg.header.frame_id = 'map'; msg.header.stamp = node.get_clock().now().to_msg()
    p = msg.pose.pose; p.position.x, p.position.y = float(x), float(y); p.orientation.z, p.orientation.w = math.sin(yw / 2), math.cos(yw / 2)
    cov = [0.0] * 36; cov[0] = cov[7] = 0.02 if sure else 0.25; cov[35] = 0.01 if sure else 0.0685; msg.pose.covariance = cov
    pub_init.publish(msg); marks['start'] = (x, y, yw)

def fix(x, y, yw, reach, turn):
    if wall[0] is None or not scans: return None
    if info['still'] is False: return None
    try: x, y, yw, m = fit(x, y, yw, reach, turn)
    except Exception as e: print('fix position:', e, flush=True); return None
    if m < 0.4: return None
    send_start(x, y, yw, True); return m

def draw_scan(m):
    if scans and len(scans[-1].ranges) == len(m.ranges):
        a, b = np.asarray(scans[-1].ranges, np.float32), np.asarray(m.ranges, np.float32)
        ok = (a > m.range_min) & (b > m.range_min) & (a < 5) & (b < 5)
        if ok.sum() > 30: change.append(float((np.abs(a - b)[ok] > np.maximum(0.06, 0.04 * a[ok])).mean()))
    scans.append(m)
    img = np.full((S, S, 3), 255, np.uint8); c = S // 2
    for r in (1, 2, 3):
        cv2.circle(img, (c, c), r * PX, (215, 215, 215), 1)
        cv2.putText(img, '%d m' % r, (c + 4, c - r * PX + 14), cv2.FONT_HERSHEY_SIMPLEX, 0.45, (150, 150, 150), 1)
    for i, r in enumerate(m.ranges):
        if m.range_min < r < m.range_max:
            a = m.angle_min + i * m.angle_increment
            x = int(c - r * math.sin(a) * PX); y = int(c - r * math.cos(a) * PX)
            if 0 <= x < S and 0 <= y < S: cv2.circle(img, (x, y), 2, (0, 0, 230), -1)
    cv2.rectangle(img, (c - 12, c - 15), (c + 12, c + 15), (0, 130, 0), 2)
    cv2.arrowedLine(img, (c, c), (c, c - 45), (0, 130, 0), 2, tipLength=0.35)
    cv2.putText(img, 'FRONT', (c - 24, c - 52), cv2.FONT_HERSHEY_SIMPLEX, 0.5, (0, 130, 0), 1)
    jpg['scan'] = cv2.imencode('.jpg', img)[1].tobytes()

def draw_map():
    m = grid[0]
    if m is None: return
    w, h, res = m.info.width, m.info.height, m.info.resolution
    ox, oy = m.info.origin.position.x, m.info.origin.position.y
    d = np.array(m.data, dtype=np.int16).reshape(h, w)
    img = np.full((h, w), 205, np.uint8); img[d == 0] = 255; img[d > 50] = 0
    img = cv2.cvtColor(cv2.flip(img, 0), cv2.COLOR_GRAY2BGR)
    f = max(1, S // max(w, h))
    img = cv2.resize(img, (w * f, h * f), interpolation=cv2.INTER_NEAREST)
    def px(x, y): return (int((x - ox) / res * f), int((h - (y - oy) / res) * f))
    for s in reversed(scans):       # the newest scan whose own position is known, so the dots do not swing in turns
        try:
            tx, ty, ta = pose('map', s.header.frame_id, rclpy.time.Time.from_msg(s.header.stamp))
            ca, sa = math.cos(ta), math.sin(ta)
            for i, r in enumerate(s.ranges):
                if s.range_min < r < s.range_max:
                    a = s.angle_min + i * s.angle_increment; lx, ly = r * math.cos(a), r * math.sin(a)
                    cv2.circle(img, px(tx + ca * lx - sa * ly, ty + sa * lx + ca * ly), 1, (0, 0, 230), -1)
            break
        except Exception: pass
    for name, col in (('start', (200, 120, 0)), ('goal', (200, 0, 200))):
        if name in marks:
            x, y, yw = marks[name]
            cv2.circle(img, px(x, y), 6, col, 2); cv2.arrowedLine(img, px(x, y), px(x + 0.3 * math.cos(yw), y + 0.3 * math.sin(yw)), col, 2, tipLength=0.3)
    try:
        t = tfbuf.lookup_transform('map', 'base_footprint', rclpy.time.Time())
        x, y, yw = t.transform.translation.x, t.transform.translation.y, yaw_of(t.transform.rotation)
        cv2.circle(img, px(x, y), max(5, int(0.1 / res * f)), (0, 160, 0), 2)
        cv2.arrowedLine(img, px(x, y), px(x + 0.3 * math.cos(yw), y + 0.3 * math.sin(yw)), (0, 160, 0), 2, tipLength=0.3)
    except Exception: pass
    meta.update(w=w, h=h, res=res, ox=ox, oy=oy, f=f)
    jpg['map'] = cv2.imencode('.jpg', img)[1].tobytes()

def handle_click(q):
    if not meta: return 'no map yet'
    mode = q['mode'][0]
    if mode == 'fix':
        if info['still'] is False: return 'The robot is moving. Cancel the goal first, then press it again.'
        try: x, y, yw = pose('map', 'base_footprint')
        except Exception: return 'The robot has no position yet. Use 1. Set START.'
        m = fix(x, y, yw, 0.5, math.radians(30))
        return 'Position fixed: %.0f%% of the dots are on the walls' % (m * 100) if m else 'Could not find it. Use 1. Set START and click closer to the real place.'
    v = [float(q[k][0]) for k in ('x1', 'y1', 'x2', 'y2')]
    def tomap(px_, py_): return (meta['ox'] + px_ / meta['f'] * meta['res'], meta['oy'] + (meta['h'] - py_ / meta['f']) * meta['res'])
    x, y = tomap(v[0], v[1]); x2, y2 = tomap(v[2], v[3])
    yw = math.atan2(y2 - y, x2 - x) if (abs(x2 - x) + abs(y2 - y)) > 1e-6 else 0.0
    if mode == 'start':
        m = fix(x, y, yw, 0.4, math.radians(24))
        if m: return 'START set and lined up with the walls (%.0f%% match)' % (m * 100)
        send_start(x, y, yw, False); return 'START sent as you clicked it. Check that the red dots lie on the walls.'
    msg = PoseStamped(); msg.header.frame_id = 'map'; msg.header.stamp = node.get_clock().now().to_msg()
    p = msg.pose
    p.position.x, p.position.y = x, y; p.orientation.z, p.orientation.w = math.sin(yw / 2), math.cos(yw / 2)
    pub_goal.publish(msg)
    marks[mode] = (x, y, yw)
    return '%s sent: x %.2f  y %.2f  facing %.0f deg' % (mode.upper(), x, y, math.degrees(yw))

PAGE = b"""<html><body style='margin:0;background:#222;color:#ddd;font-family:sans-serif;text-align:center'>
<div style='padding:6px'>
<button onclick="mode='start';p1=null;st.textContent='START: click where the robot is'">1. Set START</button>
<button onclick="mode='goal';p1=null;st.textContent='GOAL: click where it should go'">2. Send GOAL</button>
<button onclick="p1=null;mode=null;st.textContent='Looking for the walls...';fetch('/click?mode=fix').then(r=>r.text()).then(t=>st.textContent=t)">3. Fix position</button>
<span id=st style='margin-left:10px'>Choose a button, click a spot on the map, then click the direction it should face</span></div>
<div id=w style='padding:4px;color:#9fd4ff;min-height:20px'></div>
<div style='display:inline-block;margin:6px;vertical-align:top'><div>LiDAR (live)</div><img id=s width=480></div>
<div style='display:inline-block;margin:6px;vertical-align:top'><div>Map</div><img id=m style='max-width:640px;cursor:crosshair'></div>
<script>
let mode=null,p1=null;const st=document.getElementById('st'),m=document.getElementById('m');
m.onclick=e=>{if(!mode){st.textContent='First press START or GOAL';return;}
 const r=m.getBoundingClientRect();const x=(e.clientX-r.left)*m.naturalWidth/r.width,y=(e.clientY-r.top)*m.naturalHeight/r.height;
 if(!p1){p1=[x,y];st.textContent=mode.toUpperCase()+': now click the direction it faces';}
 else{fetch('/click?mode='+mode+'&x1='+p1[0]+'&y1='+p1[1]+'&x2='+x+'&y2='+y).then(r=>r.text()).then(t=>st.textContent=t);p1=null;mode=null;}};
const nap=t=>new Promise(r=>setTimeout(r,t));
// one request at a time: the next picture is asked for when the last one is here
async function get(u,kind){const a=new AbortController(),t=setTimeout(()=>a.abort(),6000);
 try{const r=await fetch(u,{signal:a.signal,cache:'no-store'});if(!r.ok)throw 0;return await r[kind]()}finally{clearTimeout(t)}}
async function keep(u,wait,f,kind){for(;;){if(!document.hidden)try{await f(await get(u,kind))}catch(e){await nap(500)}await nap(wait)}}
const pic=i=>async b=>{const u=URL.createObjectURL(b),old=i.src;i.src=u;try{await i.decode()}catch(e){}if(old.startsWith('blob:'))URL.revokeObjectURL(old)};
keep('/scan.jpg',120,pic(document.getElementById('s')),'blob');keep('/map.jpg',400,pic(m),'blob');
keep('/words',700,async t=>{document.getElementById('w').textContent=t},'text');
</script></body></html>"""

class Handler(BaseHTTPRequestHandler):
    def do_GET(self):
        u = urlparse(self.path)
        if u.path == '/click':
            try: t = handle_click(parse_qs(u.query)).encode()
            except Exception as e: t = ('error: %s' % e).encode()
            self.send_response(200); self.send_header('Content-Type', 'text/plain'); self.end_headers(); self.wfile.write(t); return
        if u.path == '/words':
            self.send_response(200); self.send_header('Content-Type', 'text/plain'); self.end_headers(); self.wfile.write(words().encode()); return
        key = 'scan' if u.path == '/scan.jpg' else 'map' if u.path == '/map.jpg' else None
        if key is None:
            self.send_response(200); self.send_header('Content-Type', 'text/html'); self.end_headers(); self.wfile.write(PAGE); return
        d = jpg[key]
        if d is None: self.send_response(503); self.end_headers(); return
        self.send_response(200); self.send_header('Content-Type', 'image/jpeg'); self.send_header('Cache-Control', 'no-store'); self.end_headers(); self.wfile.write(d)
    def log_message(self, *a): pass

rclpy.init(); node = rclpy.create_node('robot_view')
tfbuf = tf2_ros.Buffer(); tfl = tf2_ros.TransformListener(tfbuf, node)
pub_init = node.create_publisher(PoseWithCovarianceStamped, '/initialpose', 10)
pub_goal = node.create_publisher(PoseStamped, '/goal_pose', 10)
for t in ('/scan', '/scan_raw'): node.create_subscription(LaserScan, t, draw_scan, qos_profile_sensor_data)
node.create_subscription(OccupancyGrid, '/map', on_map,
    QoSProfile(depth=1, durability=DurabilityPolicy.TRANSIENT_LOCAL, reliability=ReliabilityPolicy.RELIABLE))
node.create_timer(0.5, draw_map); node.create_timer(0.25, watch)
threading.Thread(target=ThreadingHTTPServer(('0.0.0.0', 8080), Handler).serve_forever, daemon=True).start()
import socket
def my_ip():
    s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    try: s.connect(('10.255.255.255', 1)); return s.getsockname()[0]
    except Exception: return 'mentorpi.local'
    finally: s.close()
print('Open on the laptop:  http://%s:8080' % my_ip(), flush=True)
try: rclpy.spin(node)
except KeyboardInterrupt: pass
EOF_HELPER
cat > ~/cam_view.py <<'EOF_HELPER'
import rclpy, threading, time, numpy as np, cv2
from urllib.parse import urlparse, parse_qs
from sensor_msgs.msg import Image
from cv_bridge import CvBridge
from std_srvs.srv import Trigger, SetBool
from interfaces.srv import SetPoint
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

frames = {'raw': (0.0, None), 'result': (0.0, None)}
last = {'raw': 0.0, 'result': 0.0}

bridge = CvBridge()
def to_jpg(msg):
    return cv2.imencode('.jpg', bridge.imgmsg_to_cv2(msg, 'bgr8'), [cv2.IMWRITE_JPEG_QUALITY, 70])[1].tobytes()

def cb(key):
    def f(msg):
        t = time.time()
        if t - last[key] < 0.2: return
        last[key] = t
        try: frames[key] = (t, to_jpg(msg))
        except Exception as e: print('image error:', e, msg.encoding, flush=True)
    return f

clients = {}
def call(app, srv, typ, req):
    k = (app, srv)
    if k not in clients: clients[k] = node.create_client(typ, '/%s/%s' % (app, srv))
    c = clients[k]
    if not c.wait_for_service(timeout_sec=2.0): return '%s is not running - start it in a Pi window' % app
    c.call_async(req); return '%s: %s sent' % (app, srv)

def handle(u):
    q = parse_qs(u.query); app = q.get('app', ['object_tracking'])[0]
    if u.path == '/pick':
        r = SetPoint.Request(); r.data.x = float(q['x'][0]); r.data.y = float(q['y'][0])
        return call(app, 'set_target_color', SetPoint, r)
    do = q.get('do', [''])[0]
    if do in ('enter', 'exit'): return call(app, do, Trigger, Trigger.Request())
    if do in ('start', 'stop'):
        r = SetBool.Request(); r.data = (do == 'start'); return call(app, 'set_running', SetBool, r)
    return 'unknown command'

PAGE = b"""<html><body style='margin:0;background:#222;color:#ddd;font-family:sans-serif;text-align:center'>
<div style='padding:8px'>
<label><input type=radio name=a value=object_tracking checked> Ball tracking</label>
<label><input type=radio name=a value=line_following> Line following</label>
<button onclick="cmd('enter')">1. Enter</button>
<span> 2. click the ball or line in the picture </span>
<button onclick="cmd('start')">3. Start</button>
<button onclick="cmd('stop')" style='background:#c33;color:#fff'>STOP</button>
<button onclick="cmd('exit')">Exit</button></div>
<div id=st style='padding:4px'>Camera picture below</div>
<img id=v style='width:640px;cursor:crosshair'>
<script>
const v=document.getElementById('v'),st=document.getElementById('st');
function app(){return document.querySelector('input[name=a]:checked').value}
function cmd(d){fetch('/cmd?app='+app()+'&do='+d).then(r=>r.text()).then(t=>st.textContent=t)}
v.onclick=e=>{const r=v.getBoundingClientRect();fetch('/pick?app='+app()+'&x='+((e.clientX-r.left)/r.width)+'&y='+((e.clientY-r.top)/r.height)).then(r=>r.text()).then(t=>st.textContent=t)};
setInterval(()=>{v.src='/frame.jpg?'+Date.now()},250);
</script></body></html>"""

class Handler(BaseHTTPRequestHandler):
    def do_GET(self):
        u = urlparse(self.path)
        if u.path in ('/cmd', '/pick'):
            try: t = handle(u)
            except Exception as e: t = 'error: %s' % e
            self.send_response(200); self.send_header('Content-Type', 'text/plain'); self.end_headers(); self.wfile.write(t.encode()); return
        if u.path == '/frame.jpg':
            now = time.time(); tr, jr = frames['result']; tw, jw = frames['raw']
            d = jr if (jr is not None and now - tr < 1.5) else jw
            if d is None: self.send_response(503); self.end_headers(); return
            self.send_response(200); self.send_header('Content-Type', 'image/jpeg'); self.send_header('Cache-Control', 'no-store'); self.end_headers(); self.wfile.write(d); return
        self.send_response(200); self.send_header('Content-Type', 'text/html'); self.end_headers(); self.wfile.write(PAGE)
    def log_message(self, *a): pass

rclpy.init(); node = rclpy.create_node('cam_view')
node.create_subscription(Image, '/ascamera/camera_publisher/rgb0/image', cb('raw'), 1)
for t in ('/object_tracking/image_result', '/line_following/image_result'): node.create_subscription(Image, t, cb('result'), 1)
threading.Thread(target=ThreadingHTTPServer(('0.0.0.0', 8081), Handler).serve_forever, daemon=True).start()
import socket
def my_ip():
    s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    try: s.connect(('10.255.255.255', 1)); return s.getsockname()[0]
    except Exception: return 'mentorpi.local'
    finally: s.close()
print('Camera page:  http://%s:8081' % my_ip(), flush=True)
try: rclpy.spin(node)
except KeyboardInterrupt: pass
EOF_HELPER
cat > ~/check_setup.sh <<'EOF_HELPER'
#!/bin/bash
# Checks that everything is installed and plugged in
source /opt/ros/humble/setup.bash 2>/dev/null
source ~/ros2_ws/install/setup.bash 2>/dev/null
BAD=0
ok() { if ( eval "$2" ) >/dev/null 2>&1; then echo "  OK       $1"; else echo "  MISSING  $1   ->  $3"; BAD=1; fi; }
PK=$(ros2 pkg list 2>/dev/null)
ok "robot code installed" 'for p in controller peripherals slam navigation app interfaces sdk ros_robot_controller ydlidar_ros2_driver mentorpi_description; do echo "$PK" | grep -qx $p || exit 1; done' "run: bash ~/mentorpi_setup.sh"
ok "settings"             'grep -q "^export LIDAR_TYPE=G4" ~/.bashrc && grep -q "^export HOST=/" ~/.bashrc' "run: bash ~/mentorpi_setup.sh"
ok "motor board"          'test -e /dev/rrc'          "switch the robot on, check the RRC USB cable"
ok "LiDAR"                'test -e /dev/lidar'        "check the LiDAR USB cable"
ok "controller receiver"  'test -e /dev/input/js0'    "plug the USB receiver into the Pi"
ok "controller rights"    'id -nG | grep -qw input'   "run: sudo reboot"
ok "WiFi power save off"  '/usr/sbin/iw dev wlan0 get power_save | grep -q off' "run: sudo systemctl start wifi-powersave-off"
echo "  Pi temperature: $(($(cat /sys/class/thermal/thermal_zone0/temp) / 1000)) C (should stay below 80)"
[ $BAD = 0 ] && echo "EVERYTHING IS READY" || echo "Fix the MISSING lines first"
EOF_HELPER
cat > ~/lidar_mode.sh <<'EOF_HELPER'
#!/bin/bash
# LiDAR features: 1 = avoid, 2 = follow, 3 = guard, 0 = stop
case "$1" in 0|1|2|3) ;; *) echo "Use:  ~/lidar_mode.sh 1 (avoid)  2 (follow)  3 (guard)  0 (stop)"; exit 1;; esac
source /opt/ros/humble/setup.bash
source ~/ros2_ws/install/setup.bash
ros2 service call /lidar_app/set_running interfaces/srv/SetInt64 "{data: $1}"
EOF_HELPER
cat > ~/map.sh <<'EOF_HELPER'
#!/bin/bash
# Mapping: starts motors, LiDAR, gyro, controller and map making together
if pgrep -f ydlidar_ros2_driver_node >/dev/null; then echo "The LiDAR is already running. Press Ctrl+C in the other windows, or run ~/stop_all.sh"; exit 1; fi
cd /tmp
source /opt/ros/humble/setup.bash
source ~/ros2_ws/install/setup.bash
export need_compile=True MACHINE_TYPE=MentorPi_Mecanum LIDAR_TYPE=G4 DEPTH_CAMERA_TYPE=ascamera HOST=/ MASTER=/
ros2 launch slam slam.launch.py 2>&1 | tee ~/map_log.txt
EOF_HELPER
cat > ~/motor_test.py <<'EOF_HELPER'
"""Beep, then turn all 4 wheels slowly for 2 seconds. LIFT THE ROBOT FIRST.  'motor_test.py stop' only stops the wheels."""
import os, sys, time
sys.path.insert(0, os.path.expanduser('~/ros2_ws/src/driver/ros_robot_controller/ros_robot_controller'))
from ros_robot_controller_sdk import Board
b = Board(device='/dev/rrc')
if 'stop' not in sys.argv:
    b.set_buzzer(1900, 0.1, 0.05, 1); time.sleep(0.5)
    b.set_motor_speed([[1, -0.3], [2, -0.3], [3, 0.3], [4, 0.3]]); time.sleep(2)
b.set_motor_speed([[1, 0], [2, 0], [3, 0], [4, 0]]); time.sleep(0.3)
print('done', flush=True)
os._exit(0)
EOF_HELPER
cat > ~/nav.sh <<'EOF_HELPER'
#!/bin/bash
# Navigation.  ~/nav.sh  uses map_01,  ~/nav.sh map_02  uses another map
MAP=${1:-map_01}
[ -f ~/ros2_ws/src/slam/maps/$MAP.yaml ] || { echo "There is no map called $MAP. Your maps:"; ls ~/ros2_ws/src/slam/maps/*.yaml; exit 1; }
if pgrep -f ydlidar_ros2_driver_node >/dev/null; then echo "The LiDAR is already running. Press Ctrl+C in the other windows, or run ~/stop_all.sh"; exit 1; fi
cd /tmp
source /opt/ros/humble/setup.bash
source ~/ros2_ws/install/setup.bash
export need_compile=True MACHINE_TYPE=MentorPi_Mecanum LIDAR_TYPE=G4 DEPTH_CAMERA_TYPE=ascamera HOST=/ MASTER=/
ros2 launch navigation navigation.launch.py map:=$MAP use_teb:=false 2>&1 | tee ~/nav_log.txt
EOF_HELPER
cat > ~/save_map.sh <<'EOF_HELPER'
#!/bin/bash
# Save the map while ~/map.sh is still running:  ~/save_map.sh map_01
MAP=${1:-map_01}
case "$MAP" in *[!A-Za-z0-9_]*) echo "Use only letters, numbers and _ in the map name"; exit 1;; esac
source /opt/ros/humble/setup.bash
source ~/ros2_ws/install/setup.bash
ros2 run nav2_map_server map_saver_cli -f ~/ros2_ws/src/slam/maps/$MAP --ros-args -p save_map_timeout:=10.0 || { echo "NOT SAVED. Is ~/map.sh running in window 1?"; exit 1; }
cd ~/ros2_ws && colcon build --symlink-install --packages-select slam || exit 1
echo "Saved. Use it with:  ~/nav.sh $MAP"
EOF_HELPER
cat > ~/set_calib.sh <<'EOF_HELPER'
#!/bin/bash
# Save the drive calibration:  ~/set_calib.sh FORWARD TURN SIDEWAYS     example: ~/set_calib.sh 0.91 0.88 0.80
for v in "$1" "$2" "$3"; do [[ "$v" =~ ^[01]\.[0-9]+$ ]] || { echo "Use three numbers like:  ~/set_calib.sh 0.91 0.88 0.80"; exit 1; }; done
D=~/ros2_ws/src/driver/controller
sed -i -E "s/(^ *linear_correction_factor: ).*/\1$1/; s/(^ *angular_correction_factor: ).*/\1$2/" $D/config/calibrate_params.yaml
sed -i -E "s/vy = [0-9.]+ \* self.linear_y/vy = $3 * self.linear_y/" $D/controller/odom_publisher_node.py
grep correction $D/config/calibrate_params.yaml; grep "vy = " $D/controller/odom_publisher_node.py
source /opt/ros/humble/setup.bash
cd ~/ros2_ws && colcon build --symlink-install --packages-select controller && echo "Saved. Restart window 1 to use the new values."
EOF_HELPER
cat > ~/stop_all.sh <<'EOF_HELPER'
#!/bin/bash
# Stops every robot program that is still running, then stops the wheels
pkill -INT -f "ros2 launch|ros2 run"; sleep 3
for p in ydlidar_ros2_driver_node lidar_controller line_following object_tracking usb_cam_node odom_publisher component_container slam_toolbox joystick_control joy_linux_node ekf_node complementary_filter lib/ros_robot_controller; do pkill -9 -f "$p"; done
sleep 1
timeout 10 python3 ~/motor_test.py stop
source /opt/ros/humble/setup.bash; ros2 daemon stop >/dev/null 2>&1
echo "Everything is stopped."
EOF_HELPER
cat > ~/add_wifi.sh <<'EOF_HELPER'
#!/bin/bash
# Save another WiFi network or phone hotspot on the robot:   ~/add_wifi.sh
# The old networks stay saved. The robot joins whichever one it finds.   ~/add_wifi.sh list   shows the added ones.
FILE=${WIFI_FILE:-/etc/netplan/90-more-wifi.yaml}
[ "$(id -u)" = 0 ] && ROOT="" || ROOT="sudo"
if [ "$1" = list ]; then
  $ROOT python3 -c 'import sys,os,yaml
f=sys.argv[1]; d=yaml.safe_load(open(f)) if os.path.exists(f) else None
print("\n".join(d["network"]["wifis"]["wlan0"]["access-points"]) if d else "No network was added yet.")' "$FILE"; exit
fi
echo "Type the name EXACTLY as the phone or router shows it (capital letters and spaces count)."
read -r -p "WiFi name: " NAME
[ -n "$NAME" ] || { echo "No name typed. Nothing was changed."; exit 1; }
read -r -s -p "WiFi password (nothing shows while you type, leave empty if it has none): " PASS; echo
if [ -n "$PASS" ] && { [ ${#PASS} -lt 8 ] || [ ${#PASS} -gt 63 ]; }; then echo "A WiFi password has 8 to 63 characters. Nothing was changed."; exit 1; fi
printf '%s\n%s\n' "$NAME" "$PASS" | $ROOT python3 -c '
import json, os, shutil, subprocess, sys, yaml
name, password = sys.stdin.read().split("\n")[:2]
f = sys.argv[1]
d = yaml.safe_load(open(f)) if os.path.exists(f) else None
points = d["network"]["wifis"]["wlan0"]["access-points"] if d else {}
points[name] = {"password": password} if password else {}
if os.path.exists(f): shutil.copy2(f, f + ".old")
new = {"network": {"version": 2, "wifis": {"wlan0": {"dhcp4": True, "optional": True, "access-points": points}}}}
with open(os.open(f, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600), "w") as out:
    out.write(json.dumps(new, indent=1) + "\n")        # every json file is also a valid yaml file
r = subprocess.run(["netplan", "generate"], capture_output=True, text=True)
if r.returncode:
    os.remove(f)
    if os.path.exists(f + ".old"): shutil.move(f + ".old", f)
    subprocess.run(["netplan", "generate"], capture_output=True)
    print(r.stderr[-400:])
    sys.exit("The system did not accept it. Nothing was changed.")
if os.path.exists(f + ".old"): os.remove(f + ".old")
' "$FILE" || exit 1
echo "SAVED: $NAME"
echo "Now switch that WiFi or hotspot on, connect the laptop to it too, and restart the robot:   sudo reboot"
EOF_HELPER
cat > ~/webcam_setup.sh <<'EOF_HELPER'
#!/bin/bash
# Optional: use a normal USB webcam for ball tracking and line following
sudo apt-get install -y ros-humble-usb-cam ros-humble-cv-bridge v4l-utils || exit 1
source /opt/ros/humble/setup.bash
cd ~/ros2_ws && colcon build --symlink-install --packages-select large_models_msgs peripherals app || exit 1
sed -i 's/^export DEPTH_CAMERA_TYPE=.*/export DEPTH_CAMERA_TYPE=usb_cam/' ~/.bashrc
mkdir -p ~/software/lab_tool
if [ ! -f ~/software/lab_tool/lab_config.yaml ]; then
  { echo "lab:"; for c in Mono Stereo; do cat <<'EOF_LAB'
  @CAM@:
    red: {min: [0, 150, 130], max: [255, 255, 255]}
    green: {min: [0, 0, 0], max: [255, 110, 255]}
    blue: {min: [0, 0, 0], max: [255, 255, 110]}
    black: {min: [0, 0, 0], max: [60, 255, 255]}
    white: {min: [200, 0, 0], max: [255, 255, 255]}
EOF_LAB
  done; } | awk '/@CAM@/{n++; sub("@CAM@", n==1 ? "Mono" : "Stereo")} {print}' > ~/software/lab_tool/lab_config.yaml
fi
v4l2-ctl --list-devices
echo "Webcam setup done. Close this window and log in again."
EOF_HELPER
chmod +x ~/*.sh
echo "saved in the home folder: $(cd ~ && ls *.py *.sh | tr '\n' ' ')"

say "8/8 Building (about 10 minutes)"
mkdir -p ~/YDLidar-SDK/build && cd ~/YDLidar-SDK/build && cmake .. && make -j2 && sudo make install && sudo ldconfig || fail "The LiDAR library did not build."
source /opt/ros/humble/setup.bash
cd ~/ros2_ws && colcon build --symlink-install --parallel-workers 2 --packages-select ros_robot_controller_msgs ros_robot_controller sdk controller \
  peripherals mentorpi_description ydlidar_ros2_driver interfaces app slam navigation || fail "The robot code did not build."

echo
echo "=================================================="
echo "  ALL DONE. Now restart the Pi:   sudo reboot"
echo "  Wait 1 minute, log in again and run:   ~/check_setup.sh"
echo "=================================================="
