# Migrate UTM to Parallels Desktop

This repo contains a script to convert VMs from UTM (.utm) to Parallels Desktop (.macvm / .pvm).

It is not heavily tested.  It is known to work for Mac VMs (utilising Apple's Virtualization Framework, in both UTM & Parallels Desktop) on Apple Silicon.  YMMV beyond that.  Pull requests are welcome.

It is based on [earlier work](https://github.com/MRX7999/UTM_to_Parralels_importer) by [MRX7999](https://github.com/MRX7999).

## Usage

```
Usage: Migrate UTM to Parallels Desktop.sh [options] <utm_path> [disk_iface]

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
  ./Migrate\ UTM\ to\ Parallels\ Desktop.sh ~/Downloads/Parrot.utm.zip
  ./Migrate\ UTM\ to\ Parallels\ Desktop.sh --same-dir ~/VMs/Debian.utm
  ./Migrate\ UTM\ to\ Parallels\ Desktop.sh ~/VMs/macOS.utm
  ./Migrate\ UTM\ to\ Parallels\ Desktop.sh -i ~/Downloads/macOS27.ipsw ~/VMs/macOS.utm
```
