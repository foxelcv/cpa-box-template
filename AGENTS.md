# AGENTS.md

This repo deploys CLIProxyAPI (CPA) on a Grok Bot box (any Debian/Ubuntu Linux with sudo works too).

- **To set it up, read and follow `skills/cpa-box-setup/SKILL.md`.** It covers the inputs to ask for (secrets only via
  masked secret cards), the `install.sh` run, the Cloudflare authorization link, and the self-check.
- Day-2 operations and troubleshooting: `skills/cpa-box-ops/SKILL.md`.
- Never commit or print secrets: generated keys, auth files, tunnel credentials, Tailscale state, R2 tokens, gpg keys.
  `.gitignore` blocks them; keep it that way.
- Shell scripts must stay idempotent and keep everything under `$HOME` (only `/home/box` survives a box reset).
- Check changes with `bash -n` on every script you touch.
