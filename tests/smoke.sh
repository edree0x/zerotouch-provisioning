#!/usr/bin/env bash
# Everything that can be checked without booting a machine.
#
#   ./tests/smoke.sh
#
# Renders every profile in the inventory, checks the generated answer files
# parse, runs the shell scripts through `bash -n`, and runs the Linux hardware
# collector for real.
set -uo pipefail
cd "$(dirname "$0")/.."

fail=0
ok()   { printf 'ok    %s\n' "$*"; }
bad()  { printf 'FAIL  %s\n' "$*"; fail=1; }

command -v python3 >/dev/null || { echo "python3 is required"; exit 1; }
python3 -c 'import yaml' 2>/dev/null || { echo "PyYAML is required: python3 -m pip install pyyaml"; exit 1; }

echo "== inventory validates"
if python3 scripts/render.py validate; then ok "render.py validate"; else bad "render.py validate"; fi

echo "== every profile renders"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
if python3 scripts/render.py build --all --out "$work" >/dev/null; then
    ok "render.py build --all"
else
    bad "render.py build --all"
fi

echo "== rendered answer files parse"
python3 - "$work" <<'PY' || fail=1
import json
import os
import sys
import xml.etree.ElementTree as ET

import yaml

root = sys.argv[1]
problems = []
checked = 0
for name in sorted(os.listdir(root)):
    outdir = os.path.join(root, name)
    if not os.path.isdir(outdir):
        continue
    profile_path = os.path.join(outdir, "profile.json")
    if not os.path.exists(profile_path):
        problems.append("%s: no profile.json" % name)
        continue
    profile = json.load(open(profile_path))
    os_name = profile["os"]
    if os_name == "windows-11":
        installer, packages = "autounattend.xml", "winget-apps.txt"
    elif os_name == "rocky-9":
        installer, packages = "ks.cfg", "dnf-packages.txt"
    else:
        installer, packages = "autoinstall.yaml", "apt-packages.txt"

    for required in (installer, packages, "profile.json"):
        if not os.path.exists(os.path.join(outdir, required)):
            problems.append("%s: missing %s" % (name, required))

    with open(os.path.join(outdir, installer), encoding="utf-8") as fh:
        body = fh.read()
    if "{{" in body:
        problems.append("%s: unresolved template token in %s" % (name, installer))
    if os_name == "windows-11":
        try:
            ET.fromstring(body)
        except ET.ParseError as exc:
            problems.append("%s: autounattend.xml is not valid XML: %s" % (name, exc))
        if profile["resolved_timezone"] not in body:
            problems.append("%s: time zone missing from answer file" % name)
    elif os_name == "rocky-9":
        if "%packages" not in body or "lang " not in body:
            problems.append("%s: ks.cfg looks incomplete" % name)
    else:
        parsed = yaml.safe_load(body)
        if not isinstance(parsed, dict) or "autoinstall" not in parsed:
            problems.append("%s: autoinstall.yaml has no autoinstall section" % name)
        pkg_list = parsed["autoinstall"].get("packages")
        if not isinstance(pkg_list, list) or len(pkg_list) != len(profile["apps"]):
            problems.append("%s: autoinstall packages is not a list of the profile apps" % name)
        hostname = parsed["autoinstall"]["identity"]["hostname"]
        if hostname != profile["resolved_hostname"]:
            problems.append("%s: hostname mismatch (%s)" % (name, hostname))

    with open(os.path.join(outdir, packages), encoding="utf-8") as fh:
        app_lines = [l.strip() for l in fh if l.strip() and not l.startswith("#")]
    if sorted(app_lines) != sorted(profile["apps"]):
        problems.append("%s: package file does not match the inventory" % name)

    env_name = "provision.env" if os_name == "windows-11" else "firstboot.env"
    if not os.path.exists(os.path.join(outdir, env_name)):
        problems.append("%s: missing %s" % (name, env_name))

    checked += 1

if problems:
    for problem in problems:
        print("FAIL  %s" % problem)
    sys.exit(1)
print("ok    %d profiles: answer files, package lists and env files agree" % checked)
PY

echo "== shell scripts parse"
for script in $(find . -name '*.sh' -not -path './.git/*'); do
    if bash -n "$script"; then ok "bash -n $script"; else bad "bash -n $script"; fi
done

echo "== Linux hardware collector produces valid JSON"
if out=$(./inventory/collect/collect-hwinfo.sh 2>/dev/null); then
    if printf '%s' "$out" | python3 -c 'import json,sys; d=json.load(sys.stdin); assert "os" in d and "disks" in d; print("ok    collect-hwinfo.sh: %d disks, %d interfaces" % (len(d["disks"]), len(d["network"])))'; then
        :
    else
        bad "collect-hwinfo.sh output is not the expected JSON"
    fi
else
    bad "collect-hwinfo.sh failed"
fi

echo "== a broken inventory is rejected"
broken=$(mktemp)
cat > "$broken" <<'YAML'
version: 1
profiles:
  - name: Bad_Name
    os: beos
    hostname_prefix: this-prefix-is-too-long-
    apps: []
    network:
      join: kerberos
      dns_servers: [999.1.1.1]
YAML
if python3 scripts/render.py --inventory "$broken" validate >/dev/null 2>&1; then
    bad "validate accepted a broken inventory"
else
    ok "validate rejects a broken inventory"
fi
rm -f "$broken"

echo
if [ "$fail" -eq 0 ]; then
    echo "all checks passed"
else
    echo "some checks failed"
fi
exit "$fail"
