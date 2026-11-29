#!/usr/bin/env python3
"""Structural linter for a generated keepalived.conf.

Catches the class of bugs where an option that is not a real keepalived
directive (for example the v1 "control_openclash") slips into the generated
configuration and makes keepalived refuse to start.
"""
import re
import sys

TOP = {"global_defs", "vrrp_instance", "vrrp_script", "vrrp_sync_group"}

KEYWORDS = {
    "global_defs": {
        "enable_script_security", "script_user", "max_auto_priority",
        "dynamic_interfaces", "notification_email", "notification_email_from",
        "smtp_server", "smtp_connect_timeout", "router_id", "vrrp_mcast_group4",
        "vrrp_mcast_group6", "default_interface", "instance_names",
    },
    "vrrp_instance": {
        "state", "interface", "virtual_router_id", "priority", "advert_int",
        "version", "native_ipv6", "nopreempt", "preempt_delay", "unicast_src_ip",
        "unicast_peer", "authentication", "virtual_ipaddress", "track_script",
        "notify_master", "notify_backup", "notify_fault", "notify_stop",
        "garp_master_delay", "garp_master_repeat", "garp_master_refresh",
        "accept", "use_vmac", "vmac_xmit_base", "smtp_alert", "track_interface",
        "dont_track_primary", "mcast_src_ip", "virtual_ipaddress_excluded",
        "debug", "dont_release_vrrp", "strict_mode", "no_accept",
    },
    "authentication": {"auth_type", "auth_pass"},
    "vrrp_script": {"script", "interval", "fall", "rise", "timeout", "weight", "user"},
    "vrrp_sync_group": {"group", "notify_master", "notify_backup", "notify_fault"},
    "virtual_ipaddress": set(),
    "unicast_peer": set(),
    "track_script": set(),
}

IPV4 = re.compile(r"^(\d{1,3})\.(\d{1,3})\.(\d{1,3})\.(\d{1,3})$")
IPV6 = re.compile(r"^[0-9A-Fa-f:]+$")


def strip_comment(line):
    out = []
    quote = None
    for ch in line:
        if quote:
            out.append(ch)
            if ch == quote:
                quote = None
            continue
        if ch in "\"'":
            quote = ch
            out.append(ch)
            continue
        if ch in "!#":
            break
        out.append(ch)
    return "".join(out)


def valid_ip(value):
    if IPV4.match(value):
        return all(0 <= int(p) <= 255 for p in value.split("."))
    return bool(IPV6.match(value)) and ":" in value


def main(path):
    errors = []
    stack = []
    instances = []
    current = None
    line_no = 0

    with open(path, encoding="utf-8") as fh:
        for raw in fh:
            line_no += 1
            line = strip_comment(raw).strip()
            if not line:
                continue

            if line == "}":
                if not stack:
                    errors.append("%d: unbalanced closing brace" % line_no)
                else:
                    if stack[-1] == "vrrp_instance":
                        instances.append(current)
                        current = None
                    stack.pop()
                continue

            ctx = stack[-1] if stack else None

            if line.endswith("{"):
                head = line[:-1].strip().split(None, 1)
                name = head[0]
                arg = head[1].strip() if len(head) > 1 else ""
                if ctx is None:
                    if name not in TOP:
                        errors.append("%d: unknown top level block '%s'" % (line_no, name))
                elif name not in KEYWORDS.get(ctx, set()):
                    errors.append("%d: '%s' is not a valid directive inside %s"
                                  % (line_no, name, ctx))
                if ctx == "vrrp_instance" and current is not None and name in (
                        "virtual_ipaddress", "authentication", "unicast_peer", "track_script"):
                    current[name] = arg or True

                stack.append(name)
                if name == "vrrp_instance" and len(stack) == 1:
                    current = {"name": arg, "vips": [], "peers": [], "_line": line_no}
                continue

            parts = line.split(None, 1)
            key = parts[0]
            value = parts[1].strip() if len(parts) > 1 else ""

            if ctx is None:
                errors.append("%d: stray line outside any block: %s" % (line_no, line))
                continue

            if ctx in ("virtual_ipaddress", "unicast_peer", "track_script"):
                continue

            if key not in KEYWORDS.get(ctx, set()):
                errors.append("%d: '%s' is not a valid directive inside %s"
                              % (line_no, key, ctx))
                continue

            if ctx == "vrrp_instance" and current is not None:
                current[key] = value

    if stack:
        errors.append("unterminated blocks: %s" % ", ".join(stack))

    for inst in instances:
        line = inst.get("_line", 0)
        for req in ("state", "interface", "virtual_router_id", "priority",
                    "advert_int", "version", "virtual_ipaddress"):
            if req not in inst:
                errors.append("%d: vrrp_instance missing '%s'" % (line, req))
        if inst.get("state") not in ("MASTER", "BACKUP"):
            errors.append("%d: invalid state %r" % (line, inst.get("state")))
        try:
            vrid = int(inst.get("virtual_router_id", "0"))
            if not 1 <= vrid <= 255:
                errors.append("%d: virtual_router_id %d out of range" % (line, vrid))
        except ValueError:
            errors.append("%d: virtual_router_id is not an integer" % line)
        try:
            prio = int(inst.get("priority", "0"))
            if not 1 <= prio <= 254:
                errors.append("%d: priority %d out of range" % (line, prio))
        except ValueError:
            errors.append("%d: priority is not an integer" % line)
        version = inst.get("version")
        if version not in ("2", "3"):
            errors.append("%d: version must be 2 or 3 (got %r)" % (line, version))
        if "authentication" in inst and version != "2":
            errors.append("%d: authentication is only valid with version 2" % line)
        if "native_ipv6" in inst and version != "3":
            errors.append("%d: native_ipv6 requires version 3" % line)

    if errors:
        print("keepalived configuration lint FAILED:")
        for e in errors:
            print("  - " + e)
        return 1

    print("keepalived configuration lint OK (%d instance(s))" % len(instances))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1]))
