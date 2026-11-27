#!/bin/sh
set -eu

SCRIPT_NAME="$(basename "$0")"
DISK_IFACE="sata"
SRC_PATH=""
DEST_DIR=""
MACVM_TEMPLATE=""
IPSW_PATH=""
USE_SAME_DIR=0

usage() {
  cat <<EOF
Usage: $SCRIPT_NAME [options] <utm_path> [disk_iface]

Convert a UTM VM (.utm bundle or .utm.zip archive) to a Parallels Desktop VM.
Supports Linux/Windows guests (.pvm) and Apple Silicon macOS guests (.macvm).

Arguments:
  utm_path      Path to a .utm bundle directory or .utm.zip archive (required)
  disk_iface    Parallels disk interface for non-macOS VMs: sata, scsi, or ide (default: sata)

Options:
  -s, --same-dir               Create the Parallels VM in the same folder as <utm_path>
  -d, --dst <dir>              Create the Parallels VM in <dir>
  -m, --macvm-template <path>  Existing .macvm bundle to clone for macOS guests (optional)
  -i, --ipsw <path>            macOS .ipsw restore image for creating a .macvm stub (optional)
  -h, --help                   Show this help message and exit

If neither -s nor -d is given, Parallels Desktop's configured default VMs folder is used.
For macOS guests without -m, the script automatically creates a .macvm bundle.

Examples:
  $SCRIPT_NAME ~/Downloads/Parrot.utm.zip
  $SCRIPT_NAME --same-dir ~/VMs/Debian.utm scsi
  $SCRIPT_NAME ~/VMs/macOS.utm
  $SCRIPT_NAME -i ~/Downloads/UniversalMac.ipsw ~/VMs/macOS.utm
EOF
}

die_usage() {
  echo "Error: $1" >&2
  echo >&2
  usage >&2
  exit 2
}

# ---- argument parsing ----
POS_COUNT=0
while [ "$#" -gt 0 ]; do
  case "$1" in
    -h|--help)
      usage
      exit 0
      ;;
    -s|--same-dir)
      USE_SAME_DIR=1
      shift
      ;;
    -d|--dst)
      [ "$#" -ge 2 ] || die_usage "Option $1 requires a directory argument."
      DEST_DIR="$2"
      shift 2
      ;;
    --dst=*)
      DEST_DIR="${1#--dst=}"
      [ -n "$DEST_DIR" ] || die_usage "Option --dst requires a non-empty directory."
      shift
      ;;
    -m|--macvm-template)
      [ "$#" -ge 2 ] || die_usage "Option $1 requires a .macvm path."
      MACVM_TEMPLATE="$2"
      shift 2
      ;;
    --macvm-template=*)
      MACVM_TEMPLATE="${1#--macvm-template=}"
      [ -n "$MACVM_TEMPLATE" ] || die_usage "Option --macvm-template requires a non-empty path."
      shift
      ;;
    -i|--ipsw)
      [ "$#" -ge 2 ] || die_usage "Option $1 requires an .ipsw path."
      IPSW_PATH="$2"
      shift 2
      ;;
    --ipsw=*)
      IPSW_PATH="${1#--ipsw=}"
      [ -n "$IPSW_PATH" ] || die_usage "Option --ipsw requires a non-empty path."
      shift
      ;;
    --)
      shift
      while [ "$#" -gt 0 ]; do
        POS_COUNT=$((POS_COUNT + 1))
        case "$POS_COUNT" in
          1) SRC_PATH="$1" ;;
          2) DISK_IFACE="$1" ;;
          *) die_usage "Too many arguments." ;;
        esac
        shift
      done
      break
      ;;
    -*)
      die_usage "Unknown option: $1"
      ;;
    *)
      POS_COUNT=$((POS_COUNT + 1))
      case "$POS_COUNT" in
        1) SRC_PATH="$1" ;;
        2) DISK_IFACE="$1" ;;
        *) die_usage "Too many arguments." ;;
      esac
      shift
      ;;
  esac
done

if [ -z "$SRC_PATH" ]; then
  die_usage "Missing required <utm_path> argument."
fi

if [ "$USE_SAME_DIR" -eq 1 ] && [ -n "$DEST_DIR" ]; then
  die_usage "Cannot use both --same-dir and --dst."
fi

if [ -n "$MACVM_TEMPLATE" ] && [ -n "$IPSW_PATH" ]; then
  die_usage "Cannot use both --macvm-template and --ipsw."
fi

SRC_PATH="${SRC_PATH%/}"
MACVM_TEMPLATE="${MACVM_TEMPLATE%/}"

case "$DISK_IFACE" in
  sata|scsi|ide) ;;
  *) die_usage "Invalid disk_iface '$DISK_IFACE' (expected: sata, scsi, or ide)." ;;
esac

# ---- requirements ----
if [ ! -e "$SRC_PATH" ]; then
  echo "Error: Source not found: $SRC_PATH" >&2
  exit 1
fi

if [ -n "$IPSW_PATH" ] && [ ! -f "$IPSW_PATH" ]; then
  echo "Error: IPSW not found: $IPSW_PATH" >&2
  exit 1
fi

if ! command -v prlctl >/dev/null 2>&1; then
  echo "Error: prlctl not found. Install Parallels Desktop (Pro or Business Edition required for CLI)." >&2
  exit 1
fi

if ! command -v qemu-img >/dev/null 2>&1; then
  echo "Error: qemu-img not found. Install: brew install qemu" >&2
  exit 1
fi

if [ "$USE_SAME_DIR" -eq 1 ]; then
  DEST_DIR="$(cd "$(dirname "$SRC_PATH")" && pwd)"
elif [ -n "$DEST_DIR" ]; then
  DEST_DIR="${DEST_DIR%/}"
fi

PLIST_BUDDY="/usr/libexec/PlistBuddy"
TMP_DIR=""
VM_NAME=""
VM_CREATED=0
CREATED_BUNDLE=""
CONVERSION_DONE=0

cleanup() {
  [ -n "$TMP_DIR" ] && rm -rf "$TMP_DIR"
  if [ "$CONVERSION_DONE" -eq 0 ]; then
    if [ "$VM_CREATED" -eq 1 ] && [ -n "$VM_NAME" ]; then
      echo "[!] Cleaning up incomplete VM: $VM_NAME" >&2
      prlctl delete "$VM_NAME" >/dev/null 2>&1 || true
    fi
    if [ -n "$CREATED_BUNDLE" ] && [ -d "$CREATED_BUNDLE" ]; then
      rm -rf "$CREATED_BUNDLE"
    fi
  fi
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

TMP_DIR="$(mktemp -d)"

pb_exists() {
  [ -x "$PLIST_BUDDY" ] && [ -f "$PLIST" ] || return 1
  "$PLIST_BUDDY" -c "Print :$1" "$PLIST" >/dev/null 2>&1
}

pb_get() {
  [ -x "$PLIST_BUDDY" ] && [ -f "$PLIST" ] || return 0
  "$PLIST_BUDDY" -c "Print :$1" "$PLIST" 2>/dev/null || true
}

get_parallels_home() {
  if command -v prlsrvctl >/dev/null 2>&1; then
    prl_home="$(prlsrvctl info 2>/dev/null | sed -n 's/^[[:space:]]*VM home:[[:space:]]*//p' | head -n 1)"
    prl_home="${prl_home%/}"
    if [ -n "${prl_home:-}" ]; then
      echo "$prl_home"
      return 0
    fi
  fi
  echo "$HOME/Parallels"
}

# ---- locate or unzip .utm bundle ----
if [ -d "$SRC_PATH" ] && [ "${SRC_PATH%.utm}" != "$SRC_PATH" ]; then
  UTM_DIR="$SRC_PATH"
elif [ -f "$SRC_PATH" ]; then
  echo "[*] Unzipping -> $TMP_DIR"
  ditto -x -k "$SRC_PATH" "$TMP_DIR"

  UTM_DIR="$(find "$TMP_DIR" -maxdepth 4 -type d -name "*.utm" -print -quit)"
  if [ -z "${UTM_DIR:-}" ]; then
    echo "Error: No .utm bundle found inside archive." >&2
    exit 1
  fi
else
  die_usage "Source must be a .utm directory or a zip archive: $SRC_PATH"
fi
echo "[*] Found UTM: $UTM_DIR"

PLIST="$UTM_DIR/config.plist"
DATA_DIR="$UTM_DIR"
[ -d "$UTM_DIR/Data" ] && DATA_DIR="$UTM_DIR/Data"

# ---- detect backend, architecture, and guest OS ----
BACKEND="$(pb_get "Backend")"
[ -z "${BACKEND:-}" ] && BACKEND="QEMU"

ARCH="$(pb_get "System:Architecture")"
[ -z "${ARCH:-}" ] && ARCH="$(uname -m)"

BOOT_OS="$(pb_get "System:Boot:OperatingSystem")"
IS_MACOS=0
IS_MACOS=0
if [ "$BOOT_OS" = "macOS" ] \
  || pb_exists "System:Boot:MacHardwareModel" \
  || pb_exists "System:MacPlatform:HardwareModel" \
  || pb_exists "System:Boot:MacPlatform:HardwareModel" \
  || pb_exists "MacPlatform:HardwareModel"; then
  IS_MACOS=1
fi

echo "[*] UTM Backend: $BACKEND (Arch: $ARCH, macOS guest: $IS_MACOS)"

MEM_MB="$(pb_get "System:MemorySize")"
CPU_COUNT="$(pb_get "System:CPUCount")"
BASE_NAME="$(basename "$UTM_DIR" .utm)"
STAMP="$(date +%Y%m%d_%H%M%S)"
VM_NAME="${BASE_NAME}-${STAMP}"

# ==============================================================================
# macOS Guest Migration (.macvm)
# ==============================================================================
if [ "$IS_MACOS" -eq 1 ]; then
  # 1. Locate primary UTM disk image
  UTM_DISK=""
  if pb_exists "Drive:0:ImageName"; then
    IMG_NAME="$(pb_get "Drive:0:ImageName")"
    if [ -f "$DATA_DIR/$IMG_NAME" ]; then
      UTM_DISK="$DATA_DIR/$IMG_NAME"
    elif [ -f "$IMG_NAME" ]; then
      UTM_DISK="$IMG_NAME"
    fi
  fi
  if [ -z "$UTM_DISK" ]; then
    UTM_DISK="$(
      find "$DATA_DIR" -type f \( -iname "*.img" -o -iname "*.raw" -o -iname "*.qcow2" \) \
        -exec stat -f '%z %N' {} + 2>/dev/null \
      | sort -rn | head -n 1 | cut -d' ' -f2-
    )"
  fi
  if [ -z "$UTM_DISK" ] || [ ! -f "$UTM_DISK" ]; then
    echo "Error: Could not find macOS disk image inside $DATA_DIR." >&2
    exit 1
  fi

  VIRT_BYTES="$(qemu-img info "$UTM_DISK" | awk -F'[()]' '/virtual size:/ {gsub(/[^0-9]/,"",$2); print $2; exit}')"
  SIZE_MB=$(( (VIRT_BYTES + 1048576 - 1) / 1048576 ))

  # 2. Obtain a valid .ipsw (use --ipsw, cached copy, or auto-download latest VirtualMac2,1 IPSW)
  if [ -z "$IPSW_PATH" ]; then
    CACHE_DIR="$HOME/Library/Caches/utm2parallels"
    mkdir -p "$CACHE_DIR"

    IPSW_URL="$(
      curl -fsSL "https://api.ipsw.me/v4/device/VirtualMac2,1?type=ipsw" \
        | grep -Eo 'https://[^"]+\.ipsw' \
        | head -n 1
    )"
    if [ -z "${IPSW_URL:-}" ]; then
      echo "Error: Could not fetch latest macOS IPSW URL. Pass --ipsw <UniversalMac.ipsw>." >&2
      exit 1
    fi

    IPSW_PATH="$CACHE_DIR/$(basename "$IPSW_URL")"
    if [ ! -f "$IPSW_PATH" ]; then
      echo "[*] Downloading macOS restore image (cached for future runs)..."
      echo "    $IPSW_URL"
      curl -fL --progress-bar -o "${IPSW_PATH}.part" "$IPSW_URL"
      mv "${IPSW_PATH}.part" "$IPSW_PATH"
    else
      echo "[*] Using cached IPSW: $IPSW_PATH"
    fi
  fi

  # 3. Let Parallels create a genuine .macvm shell
  echo "[*] Creating Parallels macOS VM shell: $VM_NAME"
  if [ -n "$DEST_DIR" ]; then
    mkdir -p "$DEST_DIR"
    prlctl create "$VM_NAME" -o macos --no-hdd --restore-image "$IPSW_PATH" --dst "$DEST_DIR"
  else
    prlctl create "$VM_NAME" -o macos --no-hdd --restore-image "$IPSW_PATH"
  fi
  VM_CREATED=1

  echo "[*] Adding plain HDD (${SIZE_MB}MB)..."
  prlctl set "$VM_NAME" --device-add hdd --type plain --size "$SIZE_MB" >/dev/null

  MACVM_PATH="$(prlctl list "$VM_NAME" -i 2>/dev/null | sed -n 's/^Home:[[:space:]]*//p' | head -n 1)"
  MACVM_PATH="${MACVM_PATH%/}"
  [ -f "$MACVM_PATH" ] && MACVM_PATH="$(dirname "$MACVM_PATH")"

  if [ -z "${MACVM_PATH:-}" ] || [ ! -d "$MACVM_PATH" ]; then
    echo "Error: Could not locate created .macvm bundle for VM: $VM_NAME" >&2
    exit 1
  fi
  echo "[*] VM bundle: $MACVM_PATH"

  # 4. Clear <RestoreImage> in config.pvs so Parallels does NOT reinstall macOS on first boot
  for pvs in "$MACVM_PATH/config.pvs" "$MACVM_PATH/config.pvs.backup"; do
    if [ -f "$pvs" ]; then
      sed -i '' 's|<RestoreImage>.*</RestoreImage>|<RestoreImage></RestoreImage>|g' "$pvs"
    fi
  done

  # 5. Swap in UTM's disk image (APFS copy-on-write clone when on the same volume)
  TARGET_DISK="$(find "$MACVM_PATH" -type f \( -name "*.hds" -o -name "disk0.img" \) -print -quit 2>/dev/null || true)"
  if [ -z "$TARGET_DISK" ]; then
    echo "Error: Could not locate disk image inside $MACVM_PATH" >&2
    exit 1
  fi

  echo "[*] Cloning UTM disk into $TARGET_DISK"
  ext="$(echo "${UTM_DISK##*.}" | tr '[:upper:]' '[:lower:]')"
  if [ "$ext" = "img" ] || [ "$ext" = "raw" ]; then
    rm -f "$TARGET_DISK"
    cp -c "$UTM_DISK" "$TARGET_DISK" 2>/dev/null || cp "$UTM_DISK" "$TARGET_DISK"
  else
    qemu-img convert -p -O raw "$UTM_DISK" "$TARGET_DISK"
  fi

  # 6. Inject UTM's AuxiliaryStorage, HardwareModel, and MachineIdentifier
  if [ -f "$DATA_DIR/AuxiliaryStorage" ]; then
    echo "[*] Writing aux.bin"
    cp -f "$DATA_DIR/AuxiliaryStorage" "$MACVM_PATH/aux.bin"
  fi

  HW_EXTRACTED=0
  if command -v plutil >/dev/null 2>&1; then
    for pair in \
      "System.MacPlatform.HardwareModel:System.MacPlatform.MachineIdentifier" \
      "System.Boot.MacPlatform.HardwareModel:System.Boot.MacPlatform.MachineIdentifier" \
      "MacPlatform.HardwareModel:MacPlatform.MachineIdentifier" \
      "System.Boot.MacHardwareModel:System.Boot.MacMachineIdentifier"
    do
      hw_key="${pair%%:*}"
      id_key="${pair##*:}"
      if plutil -extract "$hw_key" raw -o - "$PLIST" >/dev/null 2>&1; then
        echo "[*] Writing machw.bin (from $hw_key)"
        plutil -extract "$hw_key" raw -o - "$PLIST" | base64 -d > "$MACVM_PATH/machw.bin"
        if plutil -extract "$id_key" raw -o - "$PLIST" >/dev/null 2>&1; then
          echo "[*] Writing macid.bin (from $id_key)"
          plutil -extract "$id_key" raw -o - "$PLIST" | base64 -d > "$MACVM_PATH/macid.bin"
        fi
        HW_EXTRACTED=1
        break
      fi
    done
  fi

  if [ "$HW_EXTRACTED" -eq 0 ] || [ ! -s "$MACVM_PATH/machw.bin" ]; then
    echo "Error: Could not extract MacHardwareModel from $PLIST." >&2
    exit 1
  fi

  # 7. Apply CPU & RAM
  if [ -n "${MEM_MB:-}" ] && [ "$MEM_MB" -gt 0 ] 2>/dev/null; then
    prlctl set "$VM_NAME" --memsize "$MEM_MB" >/dev/null 2>&1 || true
  fi
  if [ -n "${CPU_COUNT:-}" ] && [ "$CPU_COUNT" -gt 0 ] 2>/dev/null; then
    prlctl set "$VM_NAME" --cpus "$CPU_COUNT" >/dev/null 2>&1 || true
  fi

  CONVERSION_DONE=1
  echo
  echo "[+] DONE (macOS .macvm)"
  echo "    VM Name : $VM_NAME"
  echo "    VM Path : $MACVM_PATH"
  echo
  echo "Start it:"
  echo "    prlctl start \"$VM_NAME\""
  exit 0
fi
fi

# ==============================================================================
# Non-macOS Guest Migration (.pvm)
# ==============================================================================
echo "[*] Creating VM: $VM_NAME"
if [ -n "$DEST_DIR" ]; then
  mkdir -p "$DEST_DIR"
  if ! prlctl create "$VM_NAME" -o linux --no-hdd --dst "$DEST_DIR"; then
    echo "Error: prlctl create failed for destination: $DEST_DIR" >&2
    exit 1
  fi
else
  if ! prlctl create "$VM_NAME" -o linux --no-hdd; then
    echo "Error: prlctl create failed. Note: Parallels Pro or Business Edition is required for prlctl." >&2
    exit 1
  fi
fi
VM_CREATED=1

PVM_PATH="$(prlctl list "$VM_NAME" -i 2>/dev/null | sed -n 's/^Home:[[:space:]]*//p' | head -n 1)"
PVM_PATH="${PVM_PATH%/}"
[ -f "$PVM_PATH" ] && PVM_PATH="$(dirname "$PVM_PATH")"

if [ -z "${PVM_PATH:-}" ] || [ ! -d "$PVM_PATH" ]; then
  if [ -n "$DEST_DIR" ] && [ -d "$DEST_DIR/$VM_NAME.pvm" ]; then
    PVM_PATH="$DEST_DIR/$VM_NAME.pvm"
  else
    PRL_HOME="$(get_parallels_home)"
    [ -d "$PRL_HOME/$VM_NAME.pvm" ] && PVM_PATH="$PRL_HOME/$VM_NAME.pvm"
  fi
fi

if [ -z "${PVM_PATH:-}" ] || [ ! -d "$PVM_PATH" ]; then
  echo "Error: Could not locate created .pvm bundle for VM: $VM_NAME" >&2
  exit 1
fi
echo "[*] VM bundle: $PVM_PATH"

# ---- CPU & RAM ----
if [ -n "${MEM_MB:-}" ] && [ "$MEM_MB" -gt 0 ] 2>/dev/null; then
  echo "[*] Setting RAM: ${MEM_MB}MB"
  prlctl set "$VM_NAME" --memsize "$MEM_MB" >/dev/null 2>&1 \
    || echo "[!] Warning: Could not set RAM to ${MEM_MB}MB (may exceed host/Parallels limit)." >&2
fi

if [ -n "${CPU_COUNT:-}" ] && [ "$CPU_COUNT" -gt 0 ] 2>/dev/null; then
  echo "[*] Setting CPUs: $CPU_COUNT"
  prlctl set "$VM_NAME" --cpus "$CPU_COUNT" >/dev/null 2>&1 \
    || echo "[!] Warning: Could not set CPUs to $CPU_COUNT (may exceed host/Parallels limit)." >&2
fi

# ---- UEFI ----
if [ "$BACKEND" = "Apple" ]; then
  prlctl set "$VM_NAME" --efi-boot on >/dev/null 2>&1 || true
else
  UEFI_BOOT="$(pb_get "QEMU:UEFIBoot")"
  if [ "$UEFI_BOOT" = "true" ]; then
    prlctl set "$VM_NAME" --efi-boot on >/dev/null 2>&1 || true
  elif [ "$UEFI_BOOT" = "false" ]; then
    prlctl set "$VM_NAME" --efi-boot off >/dev/null 2>&1 || true
  fi
fi

# ---- Network interfaces ----
prlctl set "$VM_NAME" --device-del net0 >/dev/null 2>&1 || true

NET_IDX=0
while pb_exists "Network:$NET_IDX"; do
  NET_MODE="$(pb_get "Network:$NET_IDX:Mode")"
  NET_MAC="$(pb_get "Network:$NET_IDX:MacAddress")"

  case "$(echo "${NET_MODE:-shared}" | tr '[:upper:]' '[:lower:]')" in
    bridged) PRL_NET="bridged" ;;
    host)    PRL_NET="host" ;;
    *)       PRL_NET="shared" ;;
  esac

  echo "[*] Adding net${NET_IDX} (type=${PRL_NET})"
  prlctl set "$VM_NAME" --device-add net --type "$PRL_NET" >/dev/null 2>&1 || true

  if [ -n "${NET_MAC:-}" ]; then
    PRL_MAC="$(echo "$NET_MAC" | tr -d ':' | tr '[:lower:]' '[:upper:]')"
    echo "    MAC: $PRL_MAC"
    prlctl set "$VM_NAME" --device-set "net${NET_IDX}" --mac "$PRL_MAC" >/dev/null 2>&1 || true
  fi

  NET_IDX=$((NET_IDX + 1))
done
[ "$NET_IDX" -eq 0 ] && echo "[*] No network interfaces in UTM config (default net0 removed)."

# ---- Display ----
RETINA="false"
if [ "$BACKEND" = "Apple" ]; then
  PPI="$(pb_get "Display:0:PixelsPerInch")"
  if [ -n "${PPI:-}" ] && [ "$PPI" -ge 144 ] 2>/dev/null; then
    RETINA="true"
  fi
else
  RETINA="$(pb_get "Display:0:Retina")"
fi

if [ "$RETINA" = "true" ]; then
  echo "[*] Enabling HiDPI / Retina display"
  prlctl set "$VM_NAME" --high-resolution on >/dev/null 2>&1 || true
else
  prlctl set "$VM_NAME" --high-resolution off >/dev/null 2>&1 || true
fi

# ---- Audio ----
HAS_AUDIO="false"
if [ "$BACKEND" = "Apple" ]; then
  HAS_AUDIO="$(pb_get "Virtualization:HasAudio")"
else
  pb_exists "Sound:0" && HAS_AUDIO="true"
fi

if [ "$HAS_AUDIO" = "true" ]; then
  echo "[*] Enabling audio"
  prlctl set "$VM_NAME" --device-set sound0 --enable >/dev/null 2>&1 \
    || prlctl set "$VM_NAME" --device-add sound >/dev/null 2>&1 || true
else
  echo "[*] Disabling audio (not configured in UTM)"
  prlctl set "$VM_NAME" --device-del sound0 >/dev/null 2>&1 || true
fi

# ---- Serial ports ----
SER_IDX=0
while pb_exists "Serial:$SER_IDX"; do
  SOCK_PATH="$PVM_PATH/serial${SER_IDX}.sock"
  echo "[*] Adding serial${SER_IDX} -> $SOCK_PATH"
  prlctl set "$VM_NAME" --device-add serial --socket "$SOCK_PATH" >/dev/null 2>&1 || true
  SER_IDX=$((SER_IDX + 1))
done

# ---- USB ----
if [ "$BACKEND" = "QEMU" ]; then
  USB_BUS="$(pb_get "Input:UsbBusSupport")"
  if [ "$(echo "${USB_BUS:-}" | tr '[:upper:]' '[:lower:]')" = "disabled" ]; then
    echo "[*] Disabling USB controller"
    prlctl set "$VM_NAME" --device-del usb >/dev/null 2>&1 || true
  else
    echo "[*] Enabling USB controller"
    prlctl set "$VM_NAME" --device-set usb --enable >/dev/null 2>&1 || true
  fi
fi

# ---- Drives ----
convert_and_attach_hdd() {
  src_file="$1"
  pos="$2"

  virt_bytes="$(qemu-img info "$src_file" | awk -F'[()]' '/virtual size:/ {gsub(/[^0-9]/,"",$2); print $2; exit}')"
  if [ -z "${virt_bytes:-}" ]; then
    echo "[!] Warning: Could not read virtual size for $src_file; skipping." >&2
    return 0
  fi

  size_mb=$(( (virt_bytes + 1048576 - 1) / 1048576 ))
  target_bytes=$(( size_mb * 1048576 ))

  find "$PVM_PATH" -type f -name "*.hds" 2>/dev/null | sort > "$TMP_DIR/hds_before"

  echo "[*] Adding HDD #${pos} (${size_mb}MB, iface=${DISK_IFACE}) from $(basename "$src_file")..."
  prlctl set "$VM_NAME" --device-add hdd --type plain --size "$size_mb" --iface "$DISK_IFACE" --position "$pos" >/dev/null

  find "$PVM_PATH" -type f -name "*.hds" 2>/dev/null | sort > "$TMP_DIR/hds_after"
  hds_target="$(comm -13 "$TMP_DIR/hds_before" "$TMP_DIR/hds_after" | head -n 1)"

  if [ -z "${hds_target:-}" ] || [ ! -f "$hds_target" ]; then
    echo "Error: Could not locate newly created .hds file for HDD #${pos}." >&2
    exit 1
  fi

  qemu-img convert -p -O raw "$src_file" "$hds_target"

  if [ "$virt_bytes" -lt "$target_bytes" ]; then
    qemu-img resize -f raw "$hds_target" "${size_mb}M" >/dev/null
  fi
}

HDD_POS=0
DRIVE_IDX=0
DRIVES_ADDED=0

if pb_exists "Drive:0"; then
  while pb_exists "Drive:$DRIVE_IDX"; do
    IMG_NAME="$(pb_get "Drive:$DRIVE_IDX:ImageName")"
    IMG_TYPE="$(pb_get "Drive:$DRIVE_IDX:ImageType")"

    if [ -n "${IMG_NAME:-}" ]; then
      case "$IMG_TYPE" in
        BIOS|LinuxKernel|LinuxInitrd|LinuxDTB|None)
          DRIVE_IDX=$((DRIVE_IDX + 1))
          continue
          ;;
      esac

      if [ -f "$DATA_DIR/$IMG_NAME" ]; then
        IMG_PATH="$DATA_DIR/$IMG_NAME"
      elif [ -f "$IMG_NAME" ]; then
        IMG_PATH="$IMG_NAME"
      else
        echo "[!] Warning: Drive image not found: $IMG_NAME (skipping)" >&2
        DRIVE_IDX=$((DRIVE_IDX + 1))
        continue
      fi

      ext="$(echo "${IMG_NAME##*.}" | tr '[:upper:]' '[:lower:]')"
      if [ "$IMG_TYPE" = "CD" ] || [ "$ext" = "iso" ]; then
        ISO_DEST="$PVM_PATH/$(basename "$IMG_PATH")"
        echo "[*] Attaching CD/DVD ISO: $(basename "$IMG_PATH")"
        cp -f "$IMG_PATH" "$ISO_DEST"
        prlctl set "$VM_NAME" --device-add cdrom --image "$ISO_DEST" --connect >/dev/null 2>&1 || true
      else
        convert_and_attach_hdd "$IMG_PATH" "$HDD_POS"
        HDD_POS=$((HDD_POS + 1))
      fi
      DRIVES_ADDED=$((DRIVES_ADDED + 1))
    fi

    DRIVE_IDX=$((DRIVE_IDX + 1))
  done
fi

if [ "$DRIVES_ADDED" -eq 0 ]; then
  FALLBACK_DISK="$(
    find "$DATA_DIR" -type f \( -iname "*.qcow2" -o -iname "*.raw" -o -iname "*.img" -o -iname "*.bin" \) \
      -exec stat -f '%z %N' {} + 2>/dev/null \
    | sort -rn | head -n 1 | cut -d' ' -f2-
  )"
  if [ -z "${FALLBACK_DISK:-}" ] || [ ! -f "$FALLBACK_DISK" ]; then
    echo "Error: No disk images found in $DATA_DIR." >&2
    exit 1
  fi
  convert_and_attach_hdd "$FALLBACK_DISK" 0
fi

CONVERSION_DONE=1

echo
echo "[+] DONE"
echo "    VM Name : $VM_NAME"
echo "    VM Path : $PVM_PATH"
echo
echo "Start it:"
echo "    prlctl start \"$VM_NAME\""
