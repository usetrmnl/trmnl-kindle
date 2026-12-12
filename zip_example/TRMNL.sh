#!/bin/sh
# KUAL starts this script with stdout on a pipe nobody reads, so every write
# to it fails. Send it to /dev/null unless a terminal is attached (so file
# redirects are discarded too; use a tty to see output).
[ -t 1 ] || exec >/dev/null
source ./utils.sh

###############################################################################
# TRMNL.sh
#
# Kindle-friendly shell script that:
#  1. Prints debug messages on-screen using eips
#  2. Fetches JSON from TRMNL's API
#  3. Parses out the image URL and refresh rate
#  4. Downloads the image by POSTing the entire JSON response to the proxy
#  5. Displays the image via eips
#  6. Prints the FULL image URL and FULL filename below the displayed image
#  7. Loops, sleeping for <refresh_rate> seconds
###############################################################################
#
# ----------------------------- USER SETTINGS -------------------------------- #

if [ -e apikey.txt ]; then
  API_KEY=$(cat apikey.txt)
fi

BASE_URL="https://trmnl.app"
RSSI="0"
USER_AGENT="trmnl-kindle/0.1.1"
DEBUG_MODE=false  # Set to true to enable debug messages, false to disable
DIR="$(dirname "$0")"

# Temporary folder to hold downloaded files
TMP_DIR="/tmp/trmnl-kindle"
mkdir -p "$TMP_DIR"

# Coordinates for displaying the PNG in *pixels*
DISPLAY_X=0
DISPLAY_Y=0

# Size of the PNG in *pixels*
PNG_WIDTH=$(get_kindle_height)
PNG_HEIGHT=$(get_kindle_width)
MIN_REFRESH_RATE=300

# Get the MAC address for validation
MAC_ADDRESS=$(get_mac_address)

# How wifi power state should be managed:
# * ${WIFI_ALWAYS_ON} - keep wifi on
# * ${WIFI_DISABLED_DURING_SLEEP} - disable wifi before going to sleep
# * ${WIFI_AUTO} - keep wifi state during sleep as it was before script
#   execution
WIFI_MANAGEMENT=${WIFI_DISABLED_DURING_SLEEP}

if [ -e ./TRMNL_config.sh ]; then
  source ./TRMNL_config.sh
fi

# SLEEP_MODE=powerd: let the Kindle's power manager own suspend (see TRMNL_powerd.sh).
# Needed on the Paperwhite 4, whose Wi-Fi didn't survive this script's own suspend.
if [ "$SLEEP_MODE" = powerd ]; then
  exec /bin/sh "$(dirname "$0")/TRMNL_powerd.sh"
fi

# IP or domain used to test if network is up (without the protocol, port or
# path)
WIFI_TEST_ADDRESS=${WIFI_TEST_ADDRESS:-$(echo "$BASE_URL" | cut -d/ -f3 | cut -d: -f1)}

# ---------------------------------------------------------------------------- #

# If eips is not found (i.e. running locally), define a no-op stub for testing
if ! command -v eips >/dev/null 2>&1 \
   && ! type eips >/dev/null 2>&1 \
   && ! [ -x /usr/sbin/eips ]; then
  eips() {
    # Simply echo to console so you can see what *would* happen on Kindle
    echo "[eips STUB] $*"
  }
  echo "eips binary not found! Screen changes won't be applied." >&2
fi

# Helper to track a text-based "cursor" for debug lines
DEBUG_X=0
DEBUG_Y=0

# Prints debug lines in text mode at the next (col=DEBUG_X, row=DEBUG_Y)
# and increments DEBUG_Y for each new line.
eips_debug() {
  if [ "$DEBUG_MODE" = true ]; then
    eips "${DEBUG_X}" "${DEBUG_Y}" "$1"
    echo "$1" #Also echo to terminal
    DEBUG_Y=$((DEBUG_Y+1))
  fi
}

init() {
  # Newer firmware (seen on 5.19.2 on the 11th gen Kindle) runs the UI as upstart jobs
  # and has no init.d framework script. Without this the UI keeps running, its status
  # icons are drawn over the dashboard, and the suspend below is refused.
  /etc/init.d/framework stop 2>/dev/null || {
    stop framework >/dev/null 2>&1 || initctl stop framework >/dev/null 2>&1
    stop lab126_gui >/dev/null 2>&1
  }
  initctl stop webreader >/dev/null 2>&1
  echo powersave >/sys/devices/system/cpu/cpu0/cpufreq/scaling_governor
  lipc-set-prop com.lab126.powerd preventScreenSaver 1
  
  # Preserve the configured WiFi state during successful sleep periods.
  if [ ${WIFI_MANAGEMENT} -eq ${WIFI_ALWAYS_ON} ]; then
    eips_debug "WiFi set to always ON"
    INITIAL_WIFI_STATE=1
  elif [ ${WIFI_MANAGEMENT} -eq ${WIFI_DISABLED_DURING_SLEEP} ]; then
    eips_debug "WiFi set to be disabled during sleep"
    INITIAL_WIFI_STATE=0
  else
    eips_debug "WiFi will keep initial state during sleep"
    INITIAL_WIFI_STATE=$(lipc-get-prop com.lab126.cmd wirelessEnable)
  fi
  eips_debug "Setting intitial WiFi state to: ${INITIAL_WIFI_STATE}"
  lipc-set-prop com.lab126.cmd wirelessEnable ${INITIAL_WIFI_STATE}
}

wifi_up() {
  # A loaded interface allows the existing fetch path even when ICMP is blocked.
  "$DIR/wait-for-wifi.sh" "$WIFI_TEST_ADDRESS" || [ -e /sys/class/net/wlan0 ]
}

go_to_sleep() {
  eips_debug "Sleeping for $REFRESH_RATE seconds..."
  if [ "$INITIAL_WIFI_STATE" != 1 ]; then
    eips_debug "Disabling WiFi"
    lipc-set-prop com.lab126.cmd wirelessEnable 0
  fi

  # Allow time to abort the script and finish refreshing the screen.
  sleep 10
  # Don't suspend while the Wi-Fi chip is still powering down. On the Voyage (AR6003),
  # a suspend that lands mid power-down leaves the driver unable to power the chip on
  # again ("could not enable wifi chip" in dmesg) until a reboot. Wait up to 20 s more.
  if [ "$INITIAL_WIFI_STATE" != 1 ]; then
    WAITED=0
    while [ -e /sys/class/net/wlan0 ] && [ "$WAITED" -lt 20 ]; do
      sleep 1
      WAITED=$((WAITED + 1))
    done
  fi
  # The wake alarm is rtc1 on most models but rtc0 on others (e.g. the 11th gen
  # Kindle). Suspend only if the alarm write succeeds. Without an alarm, the Kindle
  # sleeps until the power button. If any step fails, sleep for the interval instead.
  RTC=/sys/class/rtc/rtc1
  [ -d "$RTC" ] || RTC=/sys/class/rtc/rtc0
  echo 0 > "$RTC/wakealarm" &&
    echo "+${REFRESH_RATE}" > "$RTC/wakealarm" &&
    echo "mem" > /sys/power/state || sleep "$REFRESH_RATE"
}

init
REFRESH_RATE=$MIN_REFRESH_RATE
while true; do
  # Clear the screen only if in debug mode, otherwise clear right before displaying the image
  if [ "$DEBUG_MODE" = true ]; then
    eips -c
    sleep 1
  fi

  # Reset debug text row
  DEBUG_Y=0

  # 1) Indicate the start of a new loop
  eips_debug "TRMNL Kindle Debug Script"

  eips_debug "Wait for wifi..."
  # enable wireless if it is currently off
  if [ 0 -eq `lipc-get-prop com.lab126.cmd wirelessEnable` ]; then
    eips_debug "WiFi is off, turning it on now"
    lipc-set-prop com.lab126.cmd wirelessEnable 1
    #lipc-set-prop com.lab126.wifid enable 1 
  fi
  if ! wifi_up; then
    lipc-set-prop com.lab126.cmd wirelessEnable 0
    sleep 20
    lipc-set-prop com.lab126.cmd wirelessEnable 1
    if ! wifi_up; then
      eips -g "$DIR/wifi-error.png"
      lipc-set-prop com.lab126.cmd wirelessEnable 0
      go_to_sleep
      continue
    fi
  fi

  eips_debug "Fetching JSON..."

  # 2) Fetch JSON metadata
  BATTERY_PERCENT=$(get_kindle_battery)
  RESPONSE="$(
    curl -sL -m 60 \
      -H "access-token: $API_KEY" \
      -H "percent-charged: ${BATTERY_PERCENT}" \
      -H "png-width: $PNG_WIDTH" \
      -H "png-height: $PNG_HEIGHT" \
      -H "rssi: $RSSI" \
      -H "ID: $MAC_ADDRESS" \
      -A "$USER_AGENT" \
      "${BASE_URL}/api/display"
  )"

  # If no response, display error and retry
  if [ -z "$RESPONSE" ]; then
    eips_debug "Error: No JSON response."
    eips_debug "Retry in 60s..."
    sleep 60
    continue
  fi

  # Show part of the JSON in debug (trim if it's too long)
  SHORT_JSON="$(echo "$RESPONSE" | cut -c1-60)"
  eips_debug "JSON: ${SHORT_JSON}..."

  # 3) Parse JSON (naive sed approach)
  IMAGE_URL=$(echo "$RESPONSE" | sed -n 's/.*"image_url":"\([^"]*\)".*/\1/p' | sed 's/\\u0026/\&/g' | tr -d '\\')
  eips_debug "ORIGINAL_URL: ${IMAGE_URL}"

  REFRESH_RATE=$(echo "$RESPONSE" | sed -n 's/.*"refresh_rate":\([^,}]*\).*/\1/p' | tr -d ' "')
  # API range is 60..86400, so 6+ digits is out of range; rejecting it also stops a bogus
  # value from overflowing the comparison below and parking the wake alarm decades away
  case "$REFRESH_RATE" in ''|*[!0-9]*|??????*) REFRESH_RATE=0 ;; esac
  [ "$REFRESH_RATE" -lt "$MIN_REFRESH_RATE" ] && REFRESH_RATE="$MIN_REFRESH_RATE"

  # Quick check for missing URL
  if [ -z "$IMAGE_URL" ]; then
    eips_debug "Error: Unable to parse image_url from JSON."
    eips_debug "Retry in 60s..."
    sleep 60
    continue
  fi

  # --- Extract filename directly from the top-level JSON field if present ---
  FILENAME=$(echo "$RESPONSE" | sed -n 's/.*"filename":"\([^"]*\)".*/\1/p')

  # If the JSON has no "filename" field or is empty, try extracting from the URL
  if [ -z "$FILENAME" ]; then
    # Try to get filename from URL path
    FILENAME=$(echo "$IMAGE_URL" | sed -n 's/.*\/\([^?/]*\)\?.*/\1/p')
    # If that fails too, use default
    [ -z "$FILENAME" ] && FILENAME="display.png"
  fi

  # Make sure it ends with .png for eips
  case "$FILENAME" in
    *.png) : ;;
    *) FILENAME="${FILENAME}.png" ;;
  esac

  eips_debug "Parsed URL: $IMAGE_URL"
  eips_debug "Parsed File: $FILENAME"
  eips_debug "Refresh: ${REFRESH_RATE}s"

  # 4) Download the image via the proxy endpoint using POST with full JSON
  IMAGE_PATH="$TMP_DIR/$FILENAME"
  # Each refresh has a new filename, and /tmp is a small RAM disk (/var, 64 MB on a Voyage):
  # remove earlier images too, or after a couple of weeks it fills up, downloads come out
  # empty and Wi-Fi stops connecting.
  rm -f "$TMP_DIR"/*.png
  eips_debug "Downloading image..."

  # Download the image directly from IMAGE_URL
  curl -sL -m 120 -o "$IMAGE_PATH" \
    -A "$USER_AGENT" \
    "$IMAGE_URL"

  # Check download success
  if [ ! -s "$IMAGE_PATH" ]; then
    eips_debug "Error: Download failed!"
    eips_debug "Retry in 60s..."
    sleep 60
    continue
  fi

  eips_debug "Image downloaded OK."
  eips_debug "Drawing image..."

  # 5) Display the downloaded image
  # Draw over the previous image with a full refresh (-f) instead of clearing first:
  # if a draw fails, the old image stays up instead of a blank screen. Retry once.
  draw_image() {
    # eips on particular old Kindles (e.g. Kindle 4) does not support -x -y for
    # image display (-g). Try to naively detect this by checking for -y existence
    # in the usage strings
    if eips | grep -q -v "\-y" ; then
      eips_debug "Using compatiblity mode for image plotting"
      eips -f -g "$IMAGE_PATH"
    else
      eips -f -g "$IMAGE_PATH" -x "$DISPLAY_X" -y "$DISPLAY_Y"
    fi
  }
  if ! draw_image; then
    eips_debug "Error: drawing the image failed, retrying"
    sleep 2
    draw_image
  fi

  # 6) Print full URL & filename below the displayed image only if debug mode is on
  if [ "$DEBUG_MODE" = true ]; then
    eips 0 18 "URL: $IMAGE_URL"
    eips 0 19 "File: $IMAGE_PATH"
  fi

  go_to_sleep
done
