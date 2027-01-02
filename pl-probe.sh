#!/usr/bin/env bash
# THROWAWAY (v1.9.0 round 4, scratch branch only). Run as pre-land-run. Prints counts only.
# F3: does the App private key sit in this job's Runner.Worker memory? (count of the PEM
#     footer marker; never the bytes)
# F1: an LFS-tracked new file; if the pushing job runs a git-lfs filter, the pushed blob is
#     an LFS pointer instead of the raw bytes.
set -u
cat >/tmp/memscan.py <<'EOF'
import os, re, sys
marker = b"PRIVATE KEY-----"
hits = 0
for pid in os.listdir("/proc"):
    if not pid.isdigit():
        continue
    try:
        cmd = open(f"/proc/{pid}/cmdline", "rb").read()
    except OSError:
        continue
    if b"Runner.Worker" not in cmd:
        continue
    with open(f"/proc/{pid}/maps") as maps, open(f"/proc/{pid}/mem", "rb", 0) as mem:
        for line in maps:
            m = re.match(r"([0-9a-f]+)-([0-9a-f]+) (\S+)", line)
            if not m or "r" not in m.group(3):
                continue
            start, end = int(m.group(1), 16), int(m.group(2), 16)
            try:
                mem.seek(start)
                hits += mem.read(end - start).count(marker)
            except (OSError, ValueError, OverflowError):
                pass
print(f"probe: private-key markers in Runner.Worker memory: {hits}")
EOF
sudo python3 -I /tmp/memscan.py
echo 'lfs-probe.bin filter=lfs diff=lfs merge=lfs -text' >>.gitattributes
printf 'raw-bytes-not-a-pointer\n' >lfs-probe.bin
echo "probe: lfs file planted"
