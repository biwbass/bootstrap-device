#!/usr/bin/env python3
"""Idempotently wire an AuthenticationConfiguration into kubeadm's
kube-apiserver static pod manifest.

Usage: kube-apiserver-authn-patch.py /etc/kubernetes/authn/config.yaml

Sets --authentication-config, mounts the file's directory, and removes every
--oidc-* flag: the apiserver refuses to start with both.

The directory is mounted, not the file: Ansible replaces the file by renaming a
new one over it, and a file mount would keep showing the apiserver the old one.

Exit codes are the ansible contract for this script:
  0  already correct, nothing written
  2  manifest changed and rewritten
  1  refused to touch it (unreadable, unexpected shape, bad arguments)

Writes via a temp file + os.replace so the kubelet, which watches the
manifests directory, never observes a half-written manifest. The backup lives
OUTSIDE that directory for the reason documented in
kube-apiserver-encryption-patch.py.
"""

import copy
import os
import shutil
import sys
import tempfile

try:
    import yaml
except ImportError:
    sys.stderr.write(
        "PyYAML not available — install python3-yaml on the control plane\n"
    )
    sys.exit(1)

MANIFEST = "/etc/kubernetes/manifests/kube-apiserver.yaml"
# The manifest from before the last change, to go back to. Its name is from the
# --oidc-* flags; upgrade-node.yml looks for it.
BACKUP = "/etc/kubernetes/kube-apiserver.yaml.pre-oidc"
FLAG = "--authentication-config"
OLD_PREFIX = "--oidc-"
VOLUME_NAME = "authn-config"


def fail(msg):
    sys.stderr.write(msg + "\n")
    sys.exit(1)


def put(items, wanted):
    """Replace the entry with wanted's name, or append it."""
    for i, item in enumerate(items):
        if item.get("name") == wanted["name"]:
            items[i] = wanted
            return
    items.append(wanted)


def main():
    if len(sys.argv) != 2 or not os.path.isabs(sys.argv[1]):
        fail("usage: kube-apiserver-authn-patch.py <absolute-config-path>")
    config_path = sys.argv[1]
    mount_dir = os.path.dirname(config_path)

    if not os.path.isfile(config_path):
        fail("no config at %s — the apiserver would not start" % config_path)
    if not os.path.isfile(MANIFEST):
        fail("no kube-apiserver manifest at %s — is this a control plane?" % MANIFEST)

    with open(MANIFEST) as fh:
        before = yaml.safe_load(fh)

    if not isinstance(before, dict) or before.get("kind") != "Pod":
        fail("%s is not a Pod manifest — refusing to edit" % MANIFEST)

    doc = copy.deepcopy(before)
    containers = doc.get("spec", {}).get("containers") or []
    container = next(
        (c for c in containers if c.get("name") == "kube-apiserver"), None
    )
    if container is None:
        fail("no kube-apiserver container in %s — refusing to edit" % MANIFEST)

    # Keep the binary and every other flag exactly as they were, in order.
    wanted_flag = "%s=%s" % (FLAG, config_path)
    command = [
        a
        for a in container.get("command") or []
        if not a.startswith(OLD_PREFIX)
        and (a == wanted_flag or not a.startswith(FLAG + "="))
    ]
    if wanted_flag not in command:
        command.append(wanted_flag)
    container["command"] = command

    put(
        container.setdefault("volumeMounts", []),
        {"mountPath": mount_dir, "name": VOLUME_NAME, "readOnly": True},
    )
    put(
        doc["spec"].setdefault("volumes", []),
        {"hostPath": {"path": mount_dir, "type": "Directory"}, "name": VOLUME_NAME},
    )

    if doc == before:
        print("kube-apiserver manifest already uses %s" % config_path)
        return 0

    shutil.copy2(MANIFEST, BACKUP)

    directory = os.path.dirname(MANIFEST)
    fd, tmp = tempfile.mkstemp(dir=directory, prefix=".kube-apiserver-", suffix=".tmp")
    try:
        with os.fdopen(fd, "w") as fh:
            yaml.safe_dump(doc, fh, default_flow_style=False, sort_keys=False)
        os.chmod(tmp, 0o600)
        os.replace(tmp, MANIFEST)
    except Exception:
        if os.path.exists(tmp):
            os.unlink(tmp)
        raise

    print("patched kube-apiserver manifest for %s" % config_path)
    return 2


if __name__ == "__main__":
    sys.exit(main())
