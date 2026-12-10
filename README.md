# devsrv-prepare

Setup scripts that turn a new machine into a dev server of a Kempu estate.
Each tag (`server-<n>`) holds the scripts exactly as that release ships them.

You do not run these by hand. The estate's console shows one command for the
machine's system. That command downloads the scripts at one tag, checks each
file's SHA-256 against the value in the command, and only then runs them.

| Script | System |
|---|---|
| `prepare-linux.sh` | Ubuntu 24.04 or Debian 12, amd64 or arm64 |
| `prepare-windows.ps1` | Windows 10 22H2 or 11, through WSL2. It runs `prepare-linux.sh` inside the WSL distro |
| `prepare-macos.sh` | macOS 14 or later, in a Lima Linux VM. It runs `prepare-linux.sh` inside the VM |

The scripts hold no secrets. The command passes a single-use enrolment value
to the script in its environment. That value expires after 30 minutes.

This repository is written by the estate's release process. Changes made here
are overwritten by the next release.
