# Notes for the LLM reviewer

The reviewer ([biwbass/llm-reviewer](https://github.com/biwbass/llm-reviewer))
reads this file from the base branch, along with `CLAUDE.md`, which holds most of
this repo's rules: hold changes to it.

## How this repo works

- Ansible playbooks and roles that set up the homelab's kubeadm cluster and
  its supporting machines. The GitOps side is in `biwbass/homelab-infra`.
- Changes here are applied by hand with `ansible-playbook`, not on merge.
- The Proxmox host is configured by hand and isn't in this repo; a change
  that assumes Ansible manages it is wrong.

## The reviewer's own workflow

- `.github/workflows/llm-review.yml` calls a reusable workflow in
  `biwbass/llm-reviewer`, which isn't in this repo.
- It needs no `secrets:` block: the router key and the review App's
  credential are in the runner's environment.
- It already skips drafts and PRs from forks.
- `main` requires its "LLM review" check, which fails only on a change
  request; admins can override.

## What's worth a comment

- An IP address, subnet, email or personal path: this repo is public.
- A secret in any form, including a new Ansible Vault file.
- A task that isn't idempotent: a second run must report `changed=0`.
- Kubelet settings written to `/var/lib/kubelet/config.yaml` instead of a
  drop-in in `/etc/kubernetes/kubelet.conf.d`.
- A Kubernetes version bump of more than one minor at a time.
