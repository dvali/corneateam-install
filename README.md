# CorneaTeam installer

The installer for a clinic's own CorneaTeam server. Only the installer is public: the
app is private, and the server downloads it with a token the clinic is sent
privately. Neither the token nor any clinic's data is in this repository.

On a fresh **Ubuntu 24.04** server, with a DNS record pointing the app's address at it
and ports 80 and 443 open:

```bash
curl -fsSL https://raw.githubusercontent.com/dvali/corneateam-install/main/install.sh | sudo bash -s -- --domain app.example.ro
```

It installs Docker, a firewall and automatic security updates, adds a `maintainer`
user for support, and prints a link. That link opens the install page: paste the
download token and the owner's Google account there, and the same page then sets up
the clinic.

| | |
|---|---|
| `install.sh` | what the line runs |
| `bootstrap.py` | the install page, until the app is installed |
| `compose.yml`, `Caddyfile.*` | the server's layout: the app, and Caddy for HTTPS |
| `update.sh` | looks for new versions and offers them on the app's Admin; installs one when the owner presses Update, with a backup first and a rollback if it does not answer |

This repository is written by the release workflow of the private one; changes made
here are overwritten at the next release.
