#!/bin/bash
# picam_setup.sh - Raspberry Pi Camera Module 2 on the MentorPi (Pi 4, Ubuntu 22.04, ROS 2 Humble)
# Installs: camera, test page, ball / line / hand driving, YOLO object names, health check
# Run on the Pi:   bash ~/picam_setup.sh          with a Raspberry Pi Camera Module 2
#                  bash ~/picam_setup.sh depth    only with the kit's depth camera (skips the Pi camera's own software)
# Safe to run again. It does not change the driving, LiDAR, mapping or navigation files.
say()  { echo; echo "=== $1"; }
fail() { echo; echo "STOPPED: $1"; echo "Read the lines above, check the internet connection, then run the same command again."; exit 1; }
[ "$(id -u)" = 0 ] && fail "Run it without sudo:  bash ~/picam_setup.sh"
. /etc/os-release; [ "$VERSION_ID" = 22.04 ] || fail "This is for Ubuntu 22.04, this Pi has $VERSION_ID"
[ "$(df --output=avail -m "$HOME" | tail -1)" -gt 2500 ] || fail "Less than 2.5 GB free on the card."

TAG='v0.3.2+rpt20241119'
SRC=~/libcamera-rpi
VENV=~/.picam-tools

say "1/8 Installing the tools"
sudo apt-get update || fail "No internet?"
sudo apt-get install -y git python3-venv pkg-config g++ python3-yaml python3-ply python3-jinja2 \
  libyaml-dev libssl-dev openssl libudev-dev libevent-dev libdrm-dev libjpeg-dev libboost-dev \
  libgstreamer1.0-dev libgstreamer-plugins-base1.0-dev gstreamer1.0-plugins-base \
  gstreamer1.0-plugins-good gstreamer1.0-tools \
  python3-opencv opencv-data python3-pyzbar python3-transforms3d python3-pandas ros-humble-cv-bridge libportaudio2 curl || fail "A package did not install."

if [ "$1" = depth ]; then echo; echo "=== 2/8 to 4/8 skipped: no Pi camera"; else
say "2/8 Switching the camera on in the Pi's settings"
CFG=/boot/firmware/config.txt
[ -f $CFG ] || fail "$CFG not found"
if grep -q '^dtoverlay=imx219' $CFG; then
  echo "already on"
else
  [ -f $CFG.before_picam ] || sudo cp $CFG $CFG.before_picam
  printf '\n[all]\n# Pi Camera Module 2\ndtoverlay=imx219\n' | sudo tee -a $CFG >/dev/null
  echo "added (the old file is saved as $CFG.before_picam)"
fi

say "3/8 Allowing your user to use the camera"
sudo usermod -aG video "$USER"
echo 'SUBSYSTEM=="dma_heap", GROUP="video", MODE="0660"' | sudo tee /etc/udev/rules.d/99-picam.rules >/dev/null

say "4/8 Building the camera software (the long part, about 20-40 minutes)"
if [ "$(cat ~/.picam_built 2>/dev/null)" = "$TAG" ] && [ -x /usr/local/bin/cam ]; then
  echo "already built"
else
  [ -x $VENV/bin/meson ] || { export PYTHONNOUSERSITE=1; python3 -m venv --clear $VENV && $VENV/bin/pip install -q 'meson==1.4.2' 'ninja==1.11.1.1' pyyaml ply jinja2; } || fail "The build tools did not install."
  if [ "$(git -C $SRC describe --tags 2>/dev/null)" != "$TAG" ]; then
    [ -e $SRC ] && fail "$SRC already exists with another version. Rename it, then run this again."
    git -c advice.detachedHead=false clone -q --depth 1 -b "$TAG" https://github.com/raspberrypi/libcamera.git $SRC || fail "The download failed."
  fi
  cd $SRC || fail "no $SRC"
  CLEAN="env -i HOME=$HOME PATH=$VENV/bin:/usr/bin:/bin"      # without ROS settings
  RE=""; [ -d build ] && RE="--reconfigure"
  $CLEAN meson setup build $RE --buildtype=release --prefix=/usr/local \
    -Dpipelines=rpi/vc4 -Dipas=rpi/vc4 -Dv4l2=false -Dgstreamer=enabled -Dtest=false \
    -Dlc-compliance=disabled -Dcam=enabled -Dqcam=disabled -Ddocumentation=disabled \
    -Dpycamera=disabled || fail "The camera software could not be prepared."
  $CLEAN ninja -C build -j ${PICAM_JOBS:-2} || fail "The camera software did not build."
  sudo $VENV/bin/meson install -C build --no-rebuild >/dev/null || fail "The camera software did not install."
  sudo ldconfig
  echo "$TAG" > ~/.picam_built
fi

fi

say "5/8 Writing the helper programs"
for f in picam.py cam_test.py cam_app.sh cam_check.sh cam_view.py yolo_test.py health.py stop_all.sh; do
  [ -f ~/$f ] && [ ! -f ~/$f.old ] && cp ~/$f ~/$f.old
done
cat > ~/picam.py <<'EOF_HELPER'
"""Pi Camera Module 2 -> the picture topic that Hiwonder's programs read.
python3 ~/picam.py          normal
python3 ~/picam.py flip     if the picture is upside down"""
import array, glob, os, subprocess, sys, threading, time
import rclpy
from sensor_msgs.msg import Image

W, H, FPS = 640, 480, 15
FLIP = 'flip' in sys.argv
TOPIC = '/ascamera/camera_publisher/rgb0/image'

def start_camera():
    env = {k: v for k, v in os.environ.items() if k not in ('LD_LIBRARY_PATH', 'GST_PLUGIN_PATH')}
    plug = glob.glob('/usr/local/lib/**/libgstlibcamera.so', recursive=True)
    if plug:
        env['GST_PLUGIN_PATH'] = os.path.dirname(plug[0])
        env['LD_LIBRARY_PATH'] = os.path.dirname(os.path.dirname(plug[0]))
    env['GST_REGISTRY'] = os.path.expanduser('~/.gst-picam.bin')
    src = os.environ.get('PICAM_SRC', 'libcamerasrc')
    pipe = [src, '!', 'video/x-raw,width=%d,height=%d,framerate=%d/1' % (W, H, FPS),
            '!', 'queue', 'leaky=downstream', 'max-size-buffers=1', '!', 'videoconvert']
    if FLIP: pipe += ['!', 'videoflip', 'method=rotate-180']
    pipe += ['!', 'video/x-raw,format=RGB', '!', 'fdsink', 'fd=1', 'sync=false']
    return subprocess.Popen(['gst-launch-1.0', '-q'] + pipe, stdout=subprocess.PIPE, env=env)

rclpy.init()
node = rclpy.create_node('picam')
pub = node.create_publisher(Image, TOPIC, 1)
state = {'proc': None, 'last': time.time()}

def watchdog():                       # camera stuck for 8 seconds -> restart it
    while True:
        time.sleep(1)
        p = state['proc']
        if p and p.poll() is None and time.time() - state['last'] > 8:
            print('No picture for 8 seconds, restarting the camera', flush=True)
            state['last'] = time.time(); p.kill()
threading.Thread(target=watchdog, daemon=True).start()

def loop():
    size = W * H * 3
    while rclpy.ok():
        state['last'] = time.time()
        p = state['proc'] = start_camera()
        n, t0 = 0, time.time()
        while rclpy.ok():
            data = p.stdout.read(size)
            if len(data) < size: break
            state['last'] = time.time()
            m = Image()
            m.header.stamp = node.get_clock().now().to_msg(); m.header.frame_id = 'camera'
            m.height, m.width, m.encoding, m.step = H, W, 'rgb8', W * 3
            m.data = array.array('B', data)          # (much faster than plain bytes)
            pub.publish(m)
            n += 1
            if n == 1: print('CAMERA WORKS: first picture received', flush=True); t0 = time.time()
            if n == 76: print('%.1f pictures per second' % (75 / (time.time() - t0)), flush=True)
        p.kill(); p.wait()
        if rclpy.ok():
            print('The camera stopped or did not start. Trying again in 3 seconds. Run ~/cam_check.sh in another window.', flush=True)
            time.sleep(3)
try: loop()
except (KeyboardInterrupt, rclpy._rclpy_pybind11.RCLError): pass
finally:
    if state['proc']: state['proc'].kill()
EOF_HELPER
cat > ~/cam_test.py <<'EOF_HELPER'
"""Camera tests in the browser (the robot does not move): live, colours, QR code, faces.   python3 ~/cam_test.py"""
import glob, socket, threading, time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import cv2, numpy as np, rclpy
from pyzbar import pyzbar
from sensor_msgs.msg import Image

mode, frame, jpg, info = 'live', None, None, 'waiting for the camera: is python3 ~/picam.py running?'
fresh = threading.Event()
found = glob.glob('/usr/share/opencv4/haarcascades/haarcascade_frontalface_default.xml')
face = cv2.CascadeClassifier(found[0]) if found else None
#          name     hue ranges (0-179)          box colour (BGR)
COLOURS = [('RED', [(0, 8), (172, 179)], (0, 0, 255)), ('GREEN', [(40, 85)], (0, 255, 0)),
           ('BLUE', [(95, 130)], (255, 0, 0)), ('YELLOW', [(22, 35)], (0, 255, 255))]

def on_image(m):
    global frame
    frame = np.frombuffer(bytes(m.data), np.uint8).reshape(m.height, m.width, 3)[:, :, ::-1].copy()
    fresh.set()

def colours(img):
    hsv = cv2.cvtColor(cv2.GaussianBlur(img, (5, 5), 0), cv2.COLOR_BGR2HSV); seen = []
    for name, ranges, c in COLOURS:
        mask = sum(cv2.inRange(hsv, (a, 110, 60), (b, 255, 255)) for a, b in ranges)
        cs = cv2.findContours(mask, cv2.RETR_EXTERNAL, cv2.CHAIN_APPROX_SIMPLE)[0]
        if not cs: continue
        big = max(cs, key=cv2.contourArea)
        if cv2.contourArea(big) < 800: continue
        x, y, w, h = cv2.boundingRect(big); seen.append(name)
        cv2.rectangle(img, (x, y), (x + w, y + h), c, 3)
        cv2.putText(img, name, (x, max(y - 8, 20)), cv2.FONT_HERSHEY_SIMPLEX, 0.8, c, 2)
    return 'colours: ' + (', '.join(seen) or 'none')

def qr(img):
    seen = []
    for o in pyzbar.decode(img):
        x, y, w, h = o.rect; seen.append(o.data.decode('utf-8', 'replace'))
        cv2.rectangle(img, (x, y), (x + w, y + h), (0, 255, 0), 3)
    return 'QR code: ' + (' | '.join(seen) or 'none')

def faces(img):
    if face is None: return 'the face file is missing (sudo apt install opencv-data)'
    small = cv2.cvtColor(cv2.resize(img, None, fx=0.5, fy=0.5), cv2.COLOR_BGR2GRAY)
    r = face.detectMultiScale(small, 1.2, 5, minSize=(30, 30))
    for x, y, w, h in r: cv2.rectangle(img, (2*x, 2*y), (2*(x+w), 2*(y+h)), (0, 255, 0), 3)
    return 'faces: %d' % len(r)

def work():
    global jpg, info
    n, t0, fps = 0, time.time(), 0.0
    while True:
        fresh.wait(); fresh.clear(); img = frame.copy()
        try: text = {'colour': colours, 'qr': qr, 'face': faces}.get(mode, lambda i: 'live picture')(img)
        except Exception as e: text = 'error: %s' % e
        n += 1
        if time.time() - t0 > 2: fps = n / (time.time() - t0); n, t0 = 0, time.time()
        info = '%s   (%.0f pictures per second)' % (text, fps)
        jpg = cv2.imencode('.jpg', img, [cv2.IMWRITE_JPEG_QUALITY, 75])[1].tobytes()

PAGE = b"""<html><body style='margin:0;background:#222;color:#ddd;font-family:sans-serif;text-align:center'>
<div style='padding:8px'><button onclick="m('live')">Live</button> <button onclick="m('colour')">Colours</button>
<button onclick="m('qr')">QR code</button> <button onclick="m('face')">Faces</button></div>
<div id=st style='padding:6px;font-size:20px'></div><img id=v style='width:640px'>
<script>const v=document.getElementById('v'),st=document.getElementById('st');
function m(x){fetch('/mode/'+x)}
setInterval(()=>{v.src='/frame.jpg?'+Date.now();fetch('/info').then(r=>r.text()).then(t=>st.textContent=t)},250)</script></body></html>"""

class Handler(BaseHTTPRequestHandler):
    def send(self, kind, body, code=200):
        self.send_response(code); self.send_header('Content-Type', kind); self.send_header('Cache-Control', 'no-store')
        self.end_headers(); self.wfile.write(body)
    def do_GET(self):
        global mode
        p = self.path.split('?')[0]
        if p == '/frame.jpg': return self.send('image/jpeg', jpg) if jpg else self.send('text/plain', b'', 503)
        if p == '/info': return self.send('text/plain; charset=utf-8', info.encode())
        if p.startswith('/mode/'): mode = p[6:]; return self.send('text/plain', mode.encode())
        self.send('text/html', PAGE)
    def log_message(self, *a): pass

def my_ip():
    s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    try: s.connect(('10.255.255.255', 1)); return s.getsockname()[0]
    except Exception: return 'mentorpi.local'
    finally: s.close()

rclpy.init(); node = rclpy.create_node('cam_test')
node.create_subscription(Image, '/ascamera/camera_publisher/rgb0/image', on_image, 1)
threading.Thread(target=work, daemon=True).start()
threading.Thread(target=ThreadingHTTPServer(('0.0.0.0', 8082), Handler).serve_forever, daemon=True).start()
print('Test page:  http://%s:8082' % my_ip(), flush=True)
try: rclpy.spin(node)
except KeyboardInterrupt: pass
EOF_HELPER
cat > ~/cam_app.sh <<'EOF_HELPER'
#!/bin/bash
# THE ROBOT MOVES.  Needs the robot base and python3 ~/picam.py running.  Page: python3 ~/cam_view.py (port 8081)
#   ~/cam_app.sh ball    follow a coloured ball
#   ~/cam_app.sh line    follow a line on the floor
#   ~/cam_app.sh hand    drive with hand movements
case "$1" in ball|line|hand) ;; *) echo "Use:  ~/cam_app.sh ball   or   line   or   hand"; exit 1;; esac
source /opt/ros/humble/setup.bash; source ~/ros2_ws/install/setup.bash
# only for this program: a normal camera, not the depth camera (the depth setting makes line following steer off-centre)
export DEPTH_CAMERA_TYPE=usb_cam LIDAR_TYPE=G4 MACHINE_TYPE=MentorPi_Mecanum need_compile=True
halt() {
  trap - EXIT INT TERM
  pkill -f 'lib/app/(object_tracking|line_following|hand_trajectory|hand_gesture)'
  sleep 1; pkill -9 -f 'lib/app/(object_tracking|line_following|hand_trajectory|hand_gesture)'
  echo "Stopping the wheels..."
  timeout 8 ros2 topic pub --once /controller/cmd_vel geometry_msgs/msg/Twist "{}" >/dev/null 2>&1
  exit 0
}
trap halt EXIT INT TERM
if [ "$1" = hand ]; then
  H=~/.hands/lib/python3.10/site-packages
  [ -d $H/mediapipe ] || { echo "Hand detection is not installed. Run: bash ~/picam_setup.sh"; exit 1; }
  PYTHONPATH=$H:$PYTHONPATH ros2 run app hand_trajectory --ros-args -p debug:=false -r '~/image_result:=/object_tracking/image_result' &
  ros2 run app hand_gesture &
  sleep 3
  if timeout 60 ros2 service call /hand_gesture/enter std_srvs/srv/Trigger "{}" | grep -q success=True &&
     timeout 20 ros2 service call /hand_gesture/set_running std_srvs/srv/SetBool "{data: true}" | grep -q success=True
  then echo "HANDS READY: open right hand (beep), move it slowly one way, make a fist."
  else echo "The hand program did not start. Read the lines above."; exit 1; fi
  wait
elif [ "$1" = ball ]; then ros2 run app object_tracking --ros-args -p debug:=false
else ros2 run app line_following --ros-args -p debug:=false -r /scan_raw:=/scan
fi
EOF_HELPER
cat > ~/stop_all.sh <<'EOF_HELPER'
#!/bin/bash
# Stops every robot and camera program that is still running, then stops the wheels
pkill -INT -f "cam_app.sh"; pkill -INT -f "ros2 launch|ros2 run"; sleep 3
for p in lib/app/ picam.py cam_test.py cam_view.py yolo_test.py health.py robot_view.py gst-launch-1.0 ydlidar_ros2_driver_node lidar_controller usb_cam_node odom_publisher component_container slam_toolbox joystick_control joy_linux_node ekf_node complementary_filter lib/ros_robot_controller; do pkill -9 -f "$p"; done
sleep 1
timeout 10 python3 - <<'E'
import os, sys
sys.path.insert(0, os.path.expanduser('~/ros2_ws/src/driver/ros_robot_controller/ros_robot_controller'))
from ros_robot_controller_sdk import Board
import time
b = Board(device='/dev/rrc')
b.set_motor_speed([[1, 0], [2, 0], [3, 0], [4, 0]]); time.sleep(0.3); os._exit(0)
E
source /opt/ros/humble/setup.bash; ros2 daemon stop >/dev/null 2>&1
echo "Everything is stopped."
EOF_HELPER
cat > ~/health.py <<'EOF_HELPER'
"""Watches the robot during the final test: heat, battery, power, LiDAR, camera.
python3 ~/health.py        10 minutes, then PASS or FAIL.   Ctrl+C = result now.   It does not move the robot."""
import os, sys, time
import rclpy
from rclpy.qos import qos_profile_sensor_data
from sensor_msgs.msg import LaserScan
from std_msgs.msg import UInt16

MINUTES = float(sys.argv[1]) if len(sys.argv) > 1 else 10.0
CAM = '/ascamera/camera_publisher/rgb0/image'
batt, scans, last_scan = [], 0, 0.0

def on_batt(m):
    if m.data > 1000: batt.append(m.data)
def on_scan(m):
    global scans, last_scan
    scans += 1; last_scan = time.time()

def temp():
    try: return int(open('/sys/class/thermal/thermal_zone0/temp').read()) / 1000
    except Exception: return 0.0
def power():                          # the Pi's own low-voltage flags, None if this system does not have them
    try: return int(open('/sys/devices/platform/soc/soc:firmware/get_throttled').read().strip(), 16)
    except Exception: return None

rclpy.init(); node = rclpy.create_node('health')
node.create_subscription(UInt16, '/ros_robot_controller/battery', on_batt, 5)
for t in ('/scan', '/scan_raw'): node.create_subscription(LaserScan, t, on_scan, qos_profile_sensor_data)

t0 = tick = time.time(); hot = 0.0; seen_scan = 0; gaps = 0; cam_yes = cam_no = 0; low_power = False; n0 = 0
print('Watching for %g minutes. Ctrl+C shows the result now.' % MINUTES, flush=True)
try:
    while time.time() - t0 < MINUTES * 60:
        rclpy.spin_once(node, timeout_sec=0.2)
        if time.time() - tick < 10: continue
        dt = time.time() - tick; tick = time.time()
        rate = (scans - n0) / dt; n0 = scans
        t = temp(); hot = max(hot, t); p = power()
        if p is not None and p & 1: low_power = True
        if rate > 1: seen_scan += 1
        elif seen_scan: gaps += 1
        cam = node.count_publishers(CAM) > 0
        if cam: cam_yes += 1
        elif cam_yes: cam_no += 1
        print('%4.1f min | %2.0f C | battery %s | LiDAR %4.1f per second | camera %s%s' % (
            (time.time() - t0) / 60, t, '%.2f V' % (batt[-1] / 1000) if batt else 'no data', rate,
            'on' if cam else 'OFF', ' | LOW PI VOLTAGE' if p is not None and p & 1 else ''), flush=True)
except KeyboardInterrupt: pass

ran = (time.time() - t0) / 60; bad = 0
def result(ok, text):
    global bad
    bad += not ok; print(('  PASS  ' if ok else '  FAIL  ') + text, flush=True)
print('\n===== RESULT after %.1f minutes =====' % ran)
result(ran >= MINUTES - 0.1, 'ran for the full time')
result(0 < hot < 80, 'hottest %.0f C (must stay below 80)' % hot)
if batt:
    end = sorted(batt[-5:])[len(batt[-5:]) // 2] / 1000
    result(end > 7.0, 'battery %.2f V at the start, %.2f V at the end (must stay above 7.0)' % (batt[0] / 1000, end))
else: result(False, 'no battery data: the robot base was not running')
result(seen_scan > 0, 'LiDAR sent data' if seen_scan else 'the LiDAR sent no data')
result(cam_yes > 0, 'camera was on' if cam_yes else 'the camera was not on')
if low_power: result(False, 'the Pi got too little voltage: charge the battery, check the power cable')
if gaps: print('  NOTE  the LiDAR was quiet for about %d seconds. Normal if you stopped it between tests.' % (gaps * 10))
if cam_no: print('  NOTE  the camera was off for about %d seconds. Normal if you stopped it.' % (cam_no * 10))
print('ALL PASSED' if bad == 0 else '%d FAILED' % bad, flush=True)
EOF_HELPER
cat > ~/yolo_test.py <<'EOF_HELPER'
"""YOLO: names the objects the camera sees. The robot does not move.
Needs python3 ~/picam.py running and yolov5n.onnx in the home folder.     python3 ~/yolo_test.py"""
import os, socket, sys, threading, time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import cv2, numpy as np, rclpy
from sensor_msgs.msg import Image

MODEL = os.path.expanduser('~/yolov5n.onnx')
SIZE, MIN_SCORE = 640, 0.30
NAMES = ('person,bicycle,car,motorcycle,airplane,bus,train,truck,boat,traffic light,fire hydrant,stop sign,'
         'parking meter,bench,bird,cat,dog,horse,sheep,cow,elephant,bear,zebra,giraffe,backpack,umbrella,handbag,'
         'tie,suitcase,frisbee,skis,snowboard,sports ball,kite,baseball bat,baseball glove,skateboard,surfboard,'
         'tennis racket,bottle,wine glass,cup,fork,knife,spoon,bowl,banana,apple,sandwich,orange,broccoli,carrot,'
         'hot dog,pizza,donut,cake,chair,couch,potted plant,bed,dining table,toilet,tv,laptop,mouse,remote,keyboard,'
         'cell phone,microwave,oven,toaster,sink,refrigerator,book,clock,vase,scissors,teddy bear,hair drier,'
         'toothbrush').split(',')

if not os.path.exists(MODEL): sys.exit('The model file is missing: ' + MODEL)
net = cv2.dnn.readNetFromONNX(MODEL)
cv2.setNumThreads(3)                          # leave one core for the camera
frame, jpg, info = None, None, 'waiting for the camera: is python3 ~/picam.py running?'
fresh = threading.Event()

def detect(img):
    """draws the boxes on img, returns [(name, score), ...]"""
    h, w = img.shape[:2]; side = max(h, w)
    square = np.full((side, side, 3), 114, np.uint8); square[:h, :w] = img
    net.setInput(cv2.dnn.blobFromImage(square, 1 / 255.0, (SIZE, SIZE), swapRB=True))
    out = net.forward()[0]
    out = out[out[:, 4] > MIN_SCORE]
    if len(out) == 0: return []
    kind = out[:, 5:].argmax(1); score = out[:, 4] * out[np.arange(len(out)), 5 + kind]
    k = side / SIZE
    boxes = np.column_stack([(out[:, 0] - out[:, 2] / 2) * k, (out[:, 1] - out[:, 3] / 2) * k, out[:, 2] * k, out[:, 3] * k])
    # the shift keeps different kinds of object apart when overlapping boxes are removed
    shifted = boxes + np.column_stack([kind * 4096, np.zeros((len(kind), 3))])
    found = []
    for i in np.array(cv2.dnn.NMSBoxes(shifted.tolist(), score.astype(float).tolist(), MIN_SCORE, 0.45)).flatten():
        x, y, bw, bh = boxes[i].astype(int); name = NAMES[kind[i]]; found.append((name, float(score[i])))
        cv2.rectangle(img, (x, y), (x + bw, y + bh), (0, 255, 0), 2)
        cv2.putText(img, '%s %d%%' % (name, score[i] * 100), (max(x, 2), max(y - 6, 18)), cv2.FONT_HERSHEY_SIMPLEX, 0.6, (0, 255, 0), 2)
    return found

def on_image(m):
    global frame
    frame = np.frombuffer(bytes(m.data), np.uint8).reshape(m.height, m.width, 3)[:, :, ::-1].copy()
    fresh.set()

def work():
    global jpg, info
    said = None
    while True:
        fresh.wait(); fresh.clear(); img = frame.copy(); t = time.time()
        try: found = detect(img)
        except Exception as e: info = 'error: %s' % e; print(info, flush=True); time.sleep(1); continue
        names = ', '.join('%s %d%%' % (n, s * 100) for n, s in found) or 'nothing known'
        info = '%s   (%.1f seconds per picture)' % (names, time.time() - t)
        jpg = cv2.imencode('.jpg', img, [cv2.IMWRITE_JPEG_QUALITY, 80])[1].tobytes()
        now = sorted(n for n, _ in found)
        if now != said: print(info, flush=True); said = now

PAGE = b"""<html><body style='margin:0;background:#222;color:#ddd;font-family:sans-serif;text-align:center'>
<div id=st style='padding:10px;font-size:20px'></div><img id=v style='width:800px'>
<script>const v=document.getElementById('v'),st=document.getElementById('st');
setInterval(()=>{v.src='/frame.jpg?'+Date.now();fetch('/info').then(r=>r.text()).then(t=>st.textContent=t)},500)</script></body></html>"""

class Handler(BaseHTTPRequestHandler):
    def send(self, kind, body, code=200):
        self.send_response(code); self.send_header('Content-Type', kind); self.send_header('Cache-Control', 'no-store')
        self.end_headers(); self.wfile.write(body)
    def do_GET(self):
        p = self.path.split('?')[0]
        if p == '/frame.jpg': return self.send('image/jpeg', jpg) if jpg else self.send('text/plain', b'', 503)
        if p == '/info': return self.send('text/plain; charset=utf-8', info.encode())
        self.send('text/html', PAGE)
    def log_message(self, *a): pass

def my_ip():
    s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    try: s.connect(('10.255.255.255', 1)); return s.getsockname()[0]
    except Exception: return 'mentorpi.local'
    finally: s.close()

if __name__ == '__main__':
    rclpy.init(); node = rclpy.create_node('yolo_test')
    node.create_subscription(Image, '/ascamera/camera_publisher/rgb0/image', on_image, 1)
    threading.Thread(target=work, daemon=True).start()
    threading.Thread(target=ThreadingHTTPServer(('0.0.0.0', 8083), Handler).serve_forever, daemon=True).start()
    print('YOLO page:  http://%s:8083' % my_ip(), flush=True)
    try: rclpy.spin(node)
    except KeyboardInterrupt: pass
EOF_HELPER
cat > ~/cam_check.sh <<'EOF_HELPER'
#!/bin/bash
# Checks the Pi camera step by step
L=$(dirname "$(find /usr/local/lib -name 'libcamera.so' 2>/dev/null | head -1)")
ok() { if ( eval "$2" ) >/dev/null 2>&1; then echo "  OK       $1"; else echo "  PROBLEM  $1   ->  $3"; fi; }
ok "camera switched on in config"  "grep -q '^dtoverlay=imx219' /boot/firmware/config.txt" "run: bash ~/picam_setup.sh"
ok "camera chip found"             "ls /sys/bus/i2c/drivers/imx219/ | grep -q -- '-0010'" "restart the Pi; if it stays: power off and refit the ribbon"
ok "camera software installed"     "test -x /usr/local/bin/cam" "run: bash ~/picam_setup.sh"
ok "camera rights"                 "id -nG | grep -qw video"    "run: sudo reboot"
ok "picture memory"                "ls /dev/dma_heap/* && for f in /dev/dma_heap/*; do test -r \$f || exit 1; done" "run: sudo reboot"
echo "--- cameras found by the software:"
LD_LIBRARY_PATH=$L /usr/local/bin/cam -l 2>&1 | tail -6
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
chmod +x ~/cam_app.sh ~/cam_check.sh ~/stop_all.sh
if [ ! -f ~/software/lab_tool/lab_config.yaml ]; then
  mkdir -p ~/software/lab_tool
  { echo "lab:"; for c in Mono Stereo; do echo "  $c:"; cat <<'EOF_LAB'
    red: {min: [0, 150, 130], max: [255, 255, 255]}
    green: {min: [0, 0, 0], max: [255, 110, 255]}
    blue: {min: [0, 0, 0], max: [255, 255, 110]}
    black: {min: [0, 0, 0], max: [60, 255, 255]}
    white: {min: [200, 0, 0], max: [255, 255, 255]}
EOF_LAB
  done; } > ~/software/lab_tool/lab_config.yaml
fi

say "6/8 Hand detection (a large download, in its own folder ~/.hands)"
HSP=~/.hands/lib/python3.10/site-packages
hands_ok() { PYTHONNOUSERSITE=1 ~/.hands/bin/python -c "import mediapipe, transforms3d; from mediapipe.framework.formats import landmark_pb2; from mediapipe.tasks.python import vision" >/dev/null 2>&1; }
if [ -d $HSP/mediapipe ] && hands_ok; then echo "already installed"
else
  python3 -m venv --clear ~/.hands && PYTHONNOUSERSITE=1 ~/.hands/bin/pip install -q "mediapipe==0.10.18" "opencv-contrib-python==4.10.0.84" "numpy<2" "transforms3d==0.4.2" || fail "Hand detection did not download."
  hands_ok || fail "Hand detection does not start."
fi
[ -f ~/ros2_ws/src/example/example/mediapipe_example/model/hand_landmarker.task ] || fail "Hiwonder's hand model is missing in ~/ros2_ws/src/example"

say "7/8 YOLO model (names objects)"
yolo_ok() { python3 -c "import cv2, os; cv2.dnn.readNetFromONNX(os.path.expanduser('~/yolov5n.onnx'))" >/dev/null 2>&1; }
if [ -f ~/yolov5n.onnx ] && yolo_ok; then echo "already there"
else
  curl -fsSL -o /tmp/yolov5n_f16.onnx https://github.com/ultralytics/yolov5/releases/download/v7.0/yolov5n.onnx || fail "The YOLO model did not download."
  echo "04f0e55c26f58d17145b36045780fe1250d5bd2187543e11568e5141d05b3262  /tmp/yolov5n_f16.onnx" | sha256sum -c --quiet || fail "The YOLO model is not the tested file."
  cat > /tmp/yolo_convert.py <<'EOF_CONV'
"""ONNX float16 -> float32, by rewriting the protobuf directly.  conv.py in out"""
import sys, numpy as np
def rv(b, i):
    r = s = 0
    while True:
        c = b[i]; i += 1; r |= (c & 127) << s; s += 7
        if c < 128: return r, i
def wv(n):
    o = bytearray()
    while True:
        c = n & 127; n >>= 7
        o.append(c | (128 if n else 0))
        if not n: return bytes(o)
def fields(b):
    i = 0
    while i < len(b):
        k, i = rv(b, i); f, w = k >> 3, k & 7
        if w == 0: v, i = rv(b, i)
        elif w == 2: n, i = rv(b, i); v = bytes(b[i:i+n]); i += n
        elif w == 5: v = bytes(b[i:i+4]); i += 4
        elif w == 1: v = bytes(b[i:i+8]); i += 8
        else: raise ValueError(w)
        yield f, w, v
def enc(fs):
    o = bytearray()
    for f, w, v in fs:
        o += wv(f << 3 | w)
        if w == 0: o += wv(v)
        elif w == 2: o += wv(len(v)) + v
        else: o += v
    return bytes(o)
cnt = {'tensors': 0, 'casts': 0, 'types': 0}
def tensor(b):
    fs = list(fields(b))
    if not any(f == 2 and v == 10 for f, w, v in fs): return b
    cnt['tensors'] += 1; out = []
    for f, w, v in fs:
        if f == 2: v = 1
        elif f == 9: v = np.frombuffer(v, '<f2').astype('<f4').tobytes()
        elif f == 5: raise ValueError('int32_data not handled')
        out.append((f, w, v))
    return enc(out)
def attr(b, op):
    fs = list(fields(b)); name = next(v for f, w, v in fs if f == 1); out = []
    for f, w, v in fs:
        if f == 5 and w == 2: v = tensor(v)
        elif f == 3 and op == b'Cast' and name == b'to' and v == 10: v = 1; cnt['casts'] += 1
        elif f in (6, 11): raise ValueError('subgraph')
        out.append((f, w, v))
    return enc(out)
ints = {}
def ival(b):
    fs = list(fields(b))
    if not any(f == 2 and v == 7 for f, w, v in fs): return None
    raw = [v for f, w, v in fs if f == 9]
    return np.frombuffer(raw[0], '<i8').tolist() if raw else None
def collect(b):
    for f, w, v in fields(b):
        if f == 5: ints[next(u for g, x, u in fields(v) if g == 8)] = ival(v)
        if f == 1:
            n = list(fields(v))
            if next(u for g, x, u in n if g == 4) == b'Constant':
                for g, x, u in n:
                    if g == 5:
                        for h, y, z in fields(u):
                            if h == 5 and y == 2: ints[next(q for p, r, q in n if p == 2)] = ival(z)
def node(b):
    fs = list(fields(b)); op = next(v for f, w, v in fs if f == 4)
    inp = [v for f, w, v in fs if f == 1]
    if op == b'Split' and len(inp) == 2:      # old style: the sizes are an attribute, not an input
        sizes = ints[inp[1]]; print('Split', sizes)
        fs = [x for x in fs if not (x[0] == 1 and x[2] == inp[1])]
        fs.append((5, 2, enc([(1, 2, b'split')] + [(8, 0, n) for n in sizes] + [(20, 0, 7)])))
    return enc([(f, w, attr(v, op) if f == 5 else v) for f, w, v in fs])
def tt(b):
    out = []
    for f, w, v in fields(b):
        if f == 1 and w == 0 and v == 10: v = 1; cnt['types'] += 1
        out.append((f, w, v))
    return enc(out)
def vinfo(b): return enc([(f, w, enc([(g, x, tt(u) if g == 1 else u) for g, x, u in fields(v)]) if f == 2 else v) for f, w, v in fields(b)])
def graph(b):
    collect(b)
    h = {1: node, 5: tensor, 11: vinfo, 12: vinfo, 13: vinfo}
    return enc([(f, w, h[f](v) if f in h else v) for f, w, v in fields(b)])
b = open(sys.argv[1], 'rb').read()
o = enc([(f, w, graph(v) if f == 7 else v) for f, w, v in fields(b)])
open(sys.argv[2], 'wb').write(o); print(cnt, len(b), '->', len(o))
EOF_CONV
  # Ubuntu 22.04's OpenCV cannot read the original number format
  python3 -I /tmp/yolo_convert.py /tmp/yolov5n_f16.onnx ~/yolov5n.onnx && yolo_ok || fail "The YOLO model could not be converted."
fi

say "8/8 Building the ball and line programs"
source /opt/ros/humble/setup.bash
cd ~/ros2_ws || fail "~/ros2_ws not found"
colcon build --symlink-install --parallel-workers 2 --packages-select large_models_msgs interfaces app || fail "The ball and line programs did not build."

echo
echo "=================================================="
echo "  ALL DONE. Now restart the Pi:   sudo reboot"
[ "$1" = depth ] && echo "  Next: install the depth camera (depth_setup.sh)" || echo "  Wait 1 minute, log in again and run:   ~/cam_check.sh"
echo "=================================================="
