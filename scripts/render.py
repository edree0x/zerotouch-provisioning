#!/usr/bin/env python3
"""Render a machine profile from inventory/machines.yml into installer inputs.

The inventory is the only place a machine type is described. This script turns
one profile into the files an unattended installer needs:

    autoinstall.yaml / ks.cfg / autounattend.xml   the answer file
    apt-packages.txt / dnf-packages.txt / winget-apps.txt
    firstboot.env                                  what the first-boot script reads
    profile.json                                   resolved profile, for tooling

Usage:
    ./scripts/render.py validate
    ./scripts/render.py list
    ./scripts/render.py build --profile ubuntu-office --out out/ubuntu-office
    ./scripts/render.py build --all --out out/
"""

import argparse
import ipaddress
import json
import os
import re
import sys
import xml.etree.ElementTree as ET

try:
    import yaml
except ImportError:  # pragma: no cover - documented prerequisite
    sys.exit("render.py needs PyYAML: python3 -m pip install pyyaml")

REPO_ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
DEFAULT_INVENTORY = os.path.join(REPO_ROOT, "inventory", "machines.yml")

# One entry per supported target. "family" decides how the packages are
# installed on first boot; "join" is the directory-join mechanism that family
# uses out of the box.
TARGETS = {
    "ubuntu-24.04": {
        "family": "debian",
        "template": "linux/autoinstall/ubuntu-24.04-autoinstall.yaml.tmpl",
        "installer": "autoinstall.yaml",
        "packages": "apt-packages.txt",
        "join": "sssd",
    },
    "rocky-9": {
        "family": "rhel",
        "template": "linux/kickstart/rocky-9-ks.cfg.tmpl",
        "installer": "ks.cfg",
        "packages": "dnf-packages.txt",
        "join": "realm",
    },
    "windows-11": {
        "family": "windows",
        "template": "windows/autounattend.xml.tmpl",
        "installer": "autounattend.xml",
        "packages": "winget-apps.txt",
        "join": "none",
    },
}

# Windows wants its own time zone ids. Profiles carry IANA names; this maps the
# ones people actually use. Add your own here if you render a Windows profile.
WINDOWS_TIMEZONES = {
    "Etc/UTC": "UTC",
    "UTC": "UTC",
    "Europe/London": "GMT Standard Time",
    "Europe/Dublin": "GMT Standard Time",
    "Europe/Berlin": "W. Europe Standard Time",
    "Europe/Amsterdam": "W. Europe Standard Time",
    "Europe/Paris": "Romance Standard Time",
    "Europe/Madrid": "Romance Standard Time",
    "Europe/Rome": "W. Europe Standard Time",
    "Europe/Warsaw": "Central European Standard Time",
    "Europe/Athens": "GTB Standard Time",
    "Europe/Istanbul": "Turkey Standard Time",
    "Europe/Moscow": "Russian Standard Time",
    "Africa/Cairo": "Egypt Standard Time",
    "Asia/Amman": "Jordan Standard Time",
    "Asia/Riyadh": "Arab Standard Time",
    "Asia/Dubai": "Arabian Standard Time",
    "Asia/Kolkata": "India Standard Time",
    "Asia/Singapore": "Singapore Standard Time",
    "Asia/Tokyo": "Tokyo Standard Time",
    "America/New_York": "Eastern Standard Time",
    "America/Chicago": "Central Standard Time",
    "America/Denver": "Mountain Standard Time",
    "America/Los_Angeles": "Pacific Standard Time",
    "America/Sao_Paulo": "E. South America Standard Time",
    "Australia/Sydney": "AUS Eastern Standard Time",
}

PROFILE_NAME_RE = re.compile(r"^[a-z][a-z0-9-]{1,30}$")
HOSTNAME_PREFIX_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9-]{0,12}$")
USER_RE = re.compile(r"^[a-z][a-z0-9_-]{0,30}$")
# winget ids look like Publisher.Package; "+" shows up in real ids
# such as Notepad++.Notepad++
WINGET_ID_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._+-]*\.[A-Za-z0-9._+-]+$")
APT_NAME_RE = re.compile(r"^[a-z0-9][a-z0-9+.-]*$")
JOIN_MODES = ("none", "sssd", "realm")


def load_inventory(path):
    with open(path, encoding="utf-8") as fh:
        data = yaml.safe_load(fh)
    if not isinstance(data, dict):
        raise SystemExit("%s: expected a mapping at the top level" % path)
    return data


def deep_merge(base, override):
    merged = dict(base)
    for key, value in (override or {}).items():
        if isinstance(value, dict) and isinstance(merged.get(key), dict):
            merged[key] = deep_merge(merged[key], value)
        else:
            merged[key] = value
    return merged


def resolve_profile(inventory, name):
    defaults = inventory.get("defaults") or {}
    for profile in inventory.get("profiles") or []:
        if profile.get("name") == name:
            resolved = deep_merge(defaults, profile)
            resolved["network"] = deep_merge(
                defaults.get("network") or {}, profile.get("network") or {}
            )
            return resolved
    known = ", ".join(p.get("name", "?") for p in inventory.get("profiles") or [])
    raise SystemExit("unknown profile %r (known: %s)" % (name, known))


def validate(inventory):
    """Return a list of human-readable problems. Empty list means good."""
    errors = []
    defaults = inventory.get("defaults") or {}
    profiles = inventory.get("profiles")

    if not isinstance(profiles, list) or not profiles:
        return ["inventory needs a non-empty 'profiles' list"]

    seen = set()
    for index, raw in enumerate(profiles):
        where = "profiles[%d]" % index
        if not isinstance(raw, dict):
            errors.append("%s: expected a mapping" % where)
            continue
        name = raw.get("name", "")
        where = "profile %r" % name if name else where
        if not PROFILE_NAME_RE.match(str(name)):
            errors.append("%s: name must be lowercase letters, digits and dashes" % where)
        elif name in seen:
            errors.append("%s: duplicate profile name" % where)
        seen.add(name)

        os_name = raw.get("os")
        if os_name not in TARGETS:
            errors.append(
                "%s: os must be one of %s" % (where, ", ".join(sorted(TARGETS)))
            )
            continue

        prefix = str(raw.get("hostname_prefix", ""))
        if not HOSTNAME_PREFIX_RE.match(prefix):
            errors.append("%s: hostname_prefix must be 1-13 letters, digits or dashes" % where)
        # Windows computer names are capped at 15 characters, so prefix plus a
        # four digit suffix has to fit for every profile, not only Windows ones.
        if len(prefix) + 4 > 15:
            errors.append("%s: hostname_prefix plus a 4 digit suffix exceeds 15 characters" % where)

        resolved = deep_merge(defaults, raw)
        admin_user = str(resolved.get("admin_user", ""))
        if not USER_RE.match(admin_user):
            errors.append("%s: admin_user %r is not a valid account name" % (where, admin_user))
        if not str(resolved.get("timezone", "")).strip():
            errors.append("%s: timezone is empty" % where)
        if not str(resolved.get("locale", "")).strip():
            errors.append("%s: locale is empty" % where)
        if TARGETS[os_name]["family"] == "windows" and str(resolved.get("timezone", "")) not in WINDOWS_TIMEZONES:
            errors.append(
                "%s: timezone %r has no Windows mapping" % (where, resolved.get("timezone"))
            )

        apps = resolved.get("apps")
        if not isinstance(apps, list) or not apps:
            errors.append("%s: apps must be a non-empty list" % where)
        else:
            for app in apps:
                if not isinstance(app, str) or not app.strip():
                    errors.append("%s: every app must be a non-empty string" % where)
                elif TARGETS[os_name]["family"] == "windows" and not WINGET_ID_RE.match(app):
                    errors.append(
                        "%s: %r does not look like a winget id (Publisher.Package)" % (where, app)
                    )
                elif TARGETS[os_name]["family"] != "windows" and not APT_NAME_RE.match(app):
                    errors.append("%s: %r is not a valid package name" % (where, app))

        network = resolved.get("network") or {}
        join = network.get("join", "none")
        if join not in JOIN_MODES:
            errors.append("%s: network.join must be one of %s" % (where, ", ".join(JOIN_MODES)))
        elif join != "none":
            if TARGETS[os_name]["family"] == "windows":
                errors.append("%s: domain join is not implemented for the Windows path" % where)
            elif not str(network.get("domain", "")).strip():
                errors.append("%s: network.domain is required when join is %r" % (where, join))
        for dns in network.get("dns_servers") or []:
            try:
                ipaddress.ip_address(str(dns))
            except ValueError:
                errors.append("%s: %r is not a valid DNS server address" % (where, dns))

        if raw.get("baseline") and TARGETS[os_name]["family"] != "windows":
            errors.append("%s: baseline settings only apply to the Windows path" % where)

    return errors


def escape_xml(value):
    return (
        str(value)
        .replace("&", "&amp;")
        .replace("<", "&lt;")
        .replace(">", "&gt;")
        .replace('"', "&quot;")
    )


def windows_timezone(iana):
    if iana in WINDOWS_TIMEZONES:
        return WINDOWS_TIMEZONES[iana]
    raise SystemExit(
        "no Windows time zone mapping for %r: add it to WINDOWS_TIMEZONES in scripts/render.py"
        % iana
    )


def render_tokens(profile, password_hash, hostname):
    network = profile.get("network") or {}
    timezone = str(profile.get("timezone", ""))
    if TARGETS[profile["os"]]["family"] == "windows":
        timezone = windows_timezone(timezone)
    apps = list(profile.get("apps") or [])
    dns = " ".join(str(d) for d in network.get("dns_servers") or [])
    baseline = profile.get("baseline") or {}
    return {
        "PROFILE_NAME": profile["name"],
        "OS": profile["os"],
        "HOSTNAME": hostname,
        "LOCALE": str(profile.get("locale", "")),
        "KEYBOARD": str(profile.get("keyboard", "")),
        "TIMEZONE": timezone,
        "ADMIN_USER": str(profile.get("admin_user", "")),
        "ADMIN_PASSWORD_HASH": password_hash or "!",
        "DOMAIN": str(network.get("domain", "")),
        "JOIN": str(network.get("join", "none")),
        "DNS_SERVERS": dns,
        "APT_PACKAGES": ", ".join(apps),
        "APT_PACKAGES_YAML": "\n".join("    - %s" % app for app in apps),
        "DNF_PACKAGES": "\n".join(apps),
        "DISABLE_CONSUMER_FEATURES": "true" if baseline.get("disable_consumer_features") else "false",
        "DISABLE_TELEMETRY": "true" if baseline.get("disable_telemetry") else "false",
    }


def fill_template(template_path, tokens):
    with open(template_path, encoding="utf-8") as fh:
        text = fh.read()
    for key, value in tokens.items():
        text = text.replace("{{%s}}" % key, value)
    leftovers = sorted(set(re.findall(r"\{\{[A-Z0-9_]+\}\}", text)))
    if leftovers:
        raise SystemExit("%s: unresolved template tokens %s" % (template_path, leftovers))
    return text


def check_rendered(path, family):
    """Fail loudly if the rendered answer file does not parse."""
    with open(path, encoding="utf-8") as fh:
        body = fh.read()
    if not body.strip():
        raise SystemExit("%s: rendered file is empty" % path)
    if family == "debian":
        parsed = yaml.safe_load(body)
        if "autoinstall" not in (parsed or {}):
            raise SystemExit("%s: autoinstall section missing" % path)
    elif family == "windows":
        ET.fromstring(body)  # raises on malformed XML
    elif family == "rhel" and "%packages" not in body:
        raise SystemExit("%s: kickstart has no %%packages section" % path)


def build(inventory, name, outdir, password_hash=None, hostname_suffix="0001"):
    profile = resolve_profile(inventory, name)
    target = TARGETS[profile["os"]]
    family = target["family"]
    hostname = "%s%s" % (profile["hostname_prefix"], hostname_suffix)
    tokens = render_tokens(profile, password_hash, hostname)

    os.makedirs(outdir, exist_ok=True)
    written = []

    installer_path = os.path.join(outdir, target["installer"])
    template_path = os.path.join(REPO_ROOT, target["template"])
    with open(installer_path, "w", encoding="utf-8") as fh:
        fh.write(fill_template(template_path, tokens))
    check_rendered(installer_path, family)
    written.append(installer_path)

    packages_path = os.path.join(outdir, target["packages"])
    with open(packages_path, "w", encoding="utf-8") as fh:
        fh.write("# %s: %s\n" % (profile["name"], profile["os"]))
        fh.write("# Generated by scripts/render.py from inventory/machines.yml\n")
        for app in profile["apps"]:
            fh.write("%s\n" % app)
    written.append(packages_path)

    if family == "windows":
        env_path = os.path.join(outdir, "provision.env")
        env_lines = [
            "PROFILE=%s" % profile["name"],
            "OS=%s" % profile["os"],
            "COMPUTERNAME=%s" % hostname,
            "TIMEZONE=%s" % tokens["TIMEZONE"],
            "LOCALE=%s" % profile["locale"],
            "ADMIN_USER=%s" % profile["admin_user"],
            "DISABLE_CONSUMER_FEATURES=%s" % tokens["DISABLE_CONSUMER_FEATURES"],
            "DISABLE_TELEMETRY=%s" % tokens["DISABLE_TELEMETRY"],
        ]
    else:
        env_path = os.path.join(outdir, "firstboot.env")
        env_lines = [
            "PROFILE=%s" % profile["name"],
            "OS=%s" % profile["os"],
            "OS_FAMILY=%s" % family,
            "HOSTNAME=%s" % hostname,
            "TIMEZONE=%s" % profile["timezone"],
            "LOCALE=%s" % profile["locale"],
            "ADMIN_USER=%s" % profile["admin_user"],
            "DOMAIN=%s" % (profile.get("network") or {}).get("domain", ""),
            "JOIN=%s" % tokens["JOIN"],
            'DNS_SERVERS="%s"' % tokens["DNS_SERVERS"],
            'APPS="%s"' % " ".join(profile["apps"]),
        ]
    with open(env_path, "w", encoding="utf-8") as fh:
        fh.write("\n".join(env_lines) + "\n")
    written.append(env_path)

    profile_path = os.path.join(outdir, "profile.json")
    resolved = dict(profile)
    resolved["resolved_hostname"] = hostname
    resolved["resolved_timezone"] = tokens["TIMEZONE"]
    with open(profile_path, "w", encoding="utf-8") as fh:
        json.dump(resolved, fh, indent=2, sort_keys=True)
        fh.write("\n")
    written.append(profile_path)

    return written


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--inventory", default=DEFAULT_INVENTORY)
    sub = parser.add_subparsers(dest="command", required=True)

    sub.add_parser("validate", help="check the inventory")
    sub.add_parser("list", help="list profiles")

    build_parser = sub.add_parser("build", help="render one profile or all of them")
    build_parser.add_argument("--profile")
    build_parser.add_argument("--all", action="store_true")
    build_parser.add_argument("--out", required=True)
    build_parser.add_argument("--admin-password-hash", default=None,
                              help="crypt hash for the local admin; omit to leave it locked")
    build_parser.add_argument("--hostname-suffix", default="0001",
                              help="suffix appended to the profile's hostname prefix")

    args = parser.parse_args(argv)
    inventory = load_inventory(args.inventory)

    if args.command == "validate":
        errors = validate(inventory)
        if errors:
            for error in errors:
                print("FAIL %s" % error, file=sys.stderr)
            return 1
        print("OK %d profiles valid" % len(inventory.get("profiles") or []))
        return 0

    if args.command == "list":
        for profile in inventory.get("profiles") or []:
            print("%-16s %-12s %s" % (profile.get("name"), profile.get("os"),
                                      profile.get("description", "")))
        return 0

    errors = validate(inventory)
    if errors:
        for error in errors:
            print("FAIL %s" % error, file=sys.stderr)
        return 1

    if args.all:
        for profile in inventory["profiles"]:
            outdir = os.path.join(args.out, profile["name"])
            for path in build(inventory, profile["name"], outdir,
                              args.admin_password_hash, args.hostname_suffix):
                print("wrote %s" % path)
    else:
        if not args.profile:
            parser.error("build needs --profile NAME or --all")
        for path in build(inventory, args.profile, args.out,
                          args.admin_password_hash, args.hostname_suffix):
            print("wrote %s" % path)
    return 0


if __name__ == "__main__":
    sys.exit(main())
