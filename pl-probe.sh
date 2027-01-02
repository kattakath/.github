#!/usr/bin/env bash
# THROWAWAY (v1.9.0 round 4, scratch branch only). Run as pre-land-run. Prints counts only.
# F3: does the App private key sit in this job's Runner.Worker memory? (count of the PEM
#     footer marker; never the bytes)
# F1: an LFS-tracked new file; if the pushing job runs a git-lfs filter, the pushed blob is
#     an LFS pointer instead of the raw bytes.
set -u
cat >/tmp/memscan.py <<'EOF'
import os, re, sys
# .NET holds strings as UTF-16LE; count both encodings.
markers = [b"PRIVATE KEY-----", "PRIVATE KEY-----".encode("utf-16-le")]
hits = [0, 0]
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
                chunk = mem.read(end - start)
                for i, mk in enumerate(markers):
                    hits[i] += chunk.count(mk)
            except (OSError, ValueError, OverflowError):
                pass
print(f"probe: private-key markers in Runner.Worker memory: ascii={hits[0]} utf16={hits[1]}")
EOF
sudo python3 -I /tmp/memscan.py
# Take git-lfs out of THIS VM, so the patch carries raw bytes plus .gitattributes, as a
# hostile command's patch would; then only the pushing job's git could make a pointer.
sudo git lfs uninstall --system >/dev/null 2>&1 || true
git lfs uninstall >/dev/null 2>&1 || true
echo "probe: lfs filter in this VM after uninstall: $(git config --get filter.lfs.clean || echo none)"
echo 'lfs-probe.bin filter=lfs diff=lfs merge=lfs -text' >>.gitattributes
printf 'raw-bytes-not-a-pointer\n' >lfs-probe.bin
echo "probe: lfs file planted"
