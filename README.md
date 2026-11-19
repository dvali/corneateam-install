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
| `update.sh` | looks for new versions and offers them on the app's Admin; installs one when the owner presses Update, with a backup first and a rollback if it does not answer; then replaces itself and `caddy/Caddyfile` with the new version's copies (the Caddyfile only if nobody edited it by hand — otherwise it leaves the new one beside it as `Caddyfile.offered`) |

## Restoring a backup

The owner restores from **Admin → Backups → Restore a backup**: pick one, type
RESTORE, and the server does the rest. A copy of the Drive backup can be uploaded there
first, which is the way back onto a new server. By hand, over SSH as `maintainer`:

```bash
sudo /opt/corneateam/update.sh restore                     # list what can be restored
sudo /opt/corneateam/update.sh restore corneateam-backup-20261113-030000.zip
```

Either way the same steps run: the zip is checked (every database must read back
whole) while the app is still up; the data as it is now is saved into the backups
volume's `before-restore/` folder; the app is stopped, the backup's databases and
settings are put in place by a one-off container of the same image
(`python -m app.restore apply`), and the app is started. If it does not answer within
three minutes, the before-restore copy is put back the same way. Photos (on Drive) and
scan images are not part of a backup and are not touched. To restore a file you have
on your own computer, copy it into the backups volume first
(`docker compose cp <file>.zip app:/backups/`, renamed `corneateam-backup-<date>-<time>.zip`),
or upload it on the Admin page. Everything is logged to `/opt/corneateam/update.log`.

This repository is written by the release workflow of the private one; changes made
here are overwritten at the next release.
