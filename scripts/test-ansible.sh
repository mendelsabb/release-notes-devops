#!/usr/bin/env bash
# Test the node_baseline Ansible role for real, without a VM:
#   1. ansible-lint (production profile)
#   2. apply the role to a fresh Rocky Linux 9 container
#   3. apply it again and require zero changes (idempotence)
#   4. assertions: effective sshd config, sudoers, users, packages, file modes
source "$(dirname "$0")/lib.sh"
require_cmd docker
require_cmd ansible-playbook
require_cmd ansible-lint

ROCKY_IMAGE=rockylinux/rockylinux:9@sha256:bb5755f96bec05ff26165e779ec843d7167544be9e50770508f307019a6d05c4
name=baseline-test
trap 'docker rm -f "$name" >/dev/null 2>&1' EXIT
mkdir -p "$ROOT/.local"
cd "$ROOT/ansible"

ansible-galaxy collection install -r requirements.yml >/dev/null
ansible-lint --profile production site.yml roles/node_baseline tests/container.yml
ok "ansible-lint (production profile)"

docker rm -f "$name" >/dev/null 2>&1 || true
docker run -d --name "$name" "$ROCKY_IMAGE" sleep infinity >/dev/null
# The image is minimal: give Ansible a Python and sshd/sudo a place to land.
docker exec "$name" dnf -y -q install python3 openssh-server sudo >/dev/null
docker exec "$name" ssh-keygen -A >/dev/null

# Put the container in the group the test play targets.
cat >"$ROOT/.local/ansible-inventory.yml" <<EOF
all:
  children:
    baseline_test:
      hosts:
        $name:
          ansible_connection: community.docker.docker
EOF

log "First run (applies the baseline)"
ansible-playbook -i "$ROOT/.local/ansible-inventory.yml" tests/container.yml >"$ROOT/.local/ansible-run1.log" ||
  die "first run failed (see .local/ansible-run1.log)"
tail -3 "$ROOT/.local/ansible-run1.log"
ok "baseline applied and all assertions passed"
log "Second run (must change nothing)"
ansible-playbook -i "$ROOT/.local/ansible-inventory.yml" tests/container.yml | tee "$ROOT/.local/ansible-run2.log" | tail -4
grep -Eq "changed=0 +unreachable=0 +failed=0" "$ROOT/.local/ansible-run2.log" ||
  die "second run was not idempotent (see .local/ansible-run2.log)"
ok "idempotent: second run changed=0, failed=0"
