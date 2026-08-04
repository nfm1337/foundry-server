# Foundry Server

`foundry-server` turns a clean Ubuntu 24.04 VPS into a multi-instance Foundry VTT host. It uses the maintained [`felddy/foundryvtt-docker`](https://github.com/felddy/foundryvtt-docker) image, so every instance carries its compatible Node.js runtime and can use a different Foundry release.

It installs and configures:

- Docker Engine and Docker Compose, with one container and one persistent data directory per Foundry instance;
- Caddy with automatic HTTPS certificates and one hostname per instance;
- UFW, exposing only SSH/SFTP, HTTP, and HTTPS;
- Fail2ban for SSH; and
- a public-key-only, chrooted `foundry-admin` SFTP account.

Foundry containers publish their application port only on `127.0.0.1`. Docker therefore cannot expose a Foundry web interface directly to the Internet; Caddy is the only public entry point.

## Prerequisites

- A fresh **Ubuntu 24.04** VPS with a sudo user.
- A DNS `A`/`AAAA` record for every instance domain pointing to the VPS before the instance is created. Caddy needs it to obtain TLS certificates.
- A Foundry VTT licence plus either a `secrets.json` file with Foundry credentials or a temporary download URL from your Foundry profile. The supported `secrets.json` fields are documented by the [upstream image](https://github.com/felddy/foundryvtt-docker#using-secrets).
- An SSH public key for the SFTP administrator. The normal SSH configuration and users are not changed.

Example `secrets.json` (keep it private and do not commit it):

```json
{
  "foundry_username": "name@example.com",
  "foundry_password": "your-foundry-password",
  "foundry_admin_key": "a-long-random-admin-key"
}
```

## Quick start

Copy this repository to the VPS, then run the bootstrap script as root. Substitute the path of the public key that may use SFTP.

```bash
sudo bash ./bootstrap.sh --sftp-key /home/admin/.ssh/id_ed25519.pub
```

If the VPS uses a custom SSH port, preserve access by supplying it explicitly:

```bash
sudo bash ./bootstrap.sh --sftp-key /home/admin/.ssh/id_ed25519.pub --ssh-port 2222
```

Register each image tag that will be used. The local name is only a label; the tag is the image version from the upstream project. Pin exact tags for repeatable installations, or use a major tag to follow compatible patch releases.

```bash
sudo foundryctl version install --name v13 --image-tag 13
sudo foundryctl version install --name v14-365 --image-tag 14.365.0
```

Create an instance. The local application port is allocated automatically from `31000–31999`; it is not publicly reachable.

```bash
sudo foundryctl instance create \
  --name friday-game \
  --version v13 \
  --domain friday.example.com \
  --secrets /root/secrets.json
```

Alternatively, use a Foundry **Timed URL**. It is passed to the container as `FOUNDRY_RELEASE_URL`; `--secrets` remains optional and can be used only for an initial admin key or licence key.

```bash
sudo foundryctl instance create \
  --name friday-game \
  --version v13 \
  --domain friday.example.com \
  --release-url 'https://timed-url-from-foundry.example/...'
```

The URL is stored in the root-only instance configuration and is intentionally visible to Docker administrators. After the initial download, the upstream image falls back to its persistent `/data/container_cache` when the timed URL has expired.

The URL is `https://friday.example.com`. Use a distinct `--domain` for every instance. To set a particular local port for troubleshooting, add `--port 31005`.

## Day-to-day commands

```bash
# Show configured release labels and instances
sudo foundryctl version list
sudo foundryctl instance list

# Lifecycle and logs
sudo foundryctl restart friday-game
sudo foundryctl status friday-game
sudo journalctl -u foundry@friday-game -f

# Back up before migration, then change the Foundry release
sudo foundryctl backup friday-game
sudo foundryctl instance set-version friday-game v14-365

# Restore a verified archive; the previous data directory is retained
sudo foundryctl restore friday-game /var/backups/foundry/friday-game-20260802T120000Z.tar.gz
```

`instance set-version` creates a backup first and returns to the prior image configuration if the new container cannot start. `version update NAME` only pulls a newer image for that tag; it deliberately does not restart games.

To rotate the Foundry credentials used by a container:

```bash
sudo foundryctl instance secrets set friday-game /root/new-secrets.json
```

## SFTP

Connect with the key passed during bootstrap:

```bash
sftp -i ~/.ssh/id_ed25519 foundry-admin@YOUR_VPS_IP
```

The account is jailed at `/srv/foundry`. Each instance lives under `/<instance>/data`, for example `/friday-game/data`. It has no terminal, port forwarding, password login, or access outside that directory tree. The SFTP administrator can maintain the data of all instances; use a separate VPS for clients that must not be able to access one another's assets.

Replace the SFTP key without editing SSH configuration:

```bash
sudo foundryctl sftp key set /home/admin/.ssh/new_id_ed25519.pub
```

## S3-compatible storage

Foundry's built-in S3 browser is configured per instance. `foundryctl` stores credentials in the instance data directory with mode `0600`, enables the `aws` option in Foundry's `options.json`, and keeps that credentials file out of local backups.

Create `aws.json` locally. AWS uses this form:

```json
{
  "buckets": ["my-foundry-assets"],
  "region": "eu-central-1",
  "credentials": {
    "accessKeyId": "AKIA...",
    "secretAccessKey": "..."
  }
}
```

For S3-compatible providers, add an `endpoint`; the region is still required:

```json
{
  "buckets": ["my-foundry-assets"],
  "region": "us-east-1",
  "endpoint": "https://nyc3.digitaloceanspaces.com",
  "credentials": {
    "accessKeyId": "...",
    "secretAccessKey": "..."
  }
}
```

Apply it:

```bash
sudo foundryctl s3 configure --instance friday-game --config /root/aws.json
```

The bucket needs an IAM policy granting the minimal list/read/write permissions and a CORS policy suitable for browser uploads. Foundry's [official S3 integration guide](https://foundryvtt.com/article/aws-s3/) covers the expected JSON format, CORS requirements, and AWS as well as compatible providers. Remove the integration with `sudo foundryctl s3 disable friday-game`.

## Data layout and security notes

| Path | Purpose |
| --- | --- |
| `/srv/foundry/<instance>/data` | Persistent Foundry worlds, systems, modules and media; SFTP-visible. |
| `/etc/foundry-server/instances` | Root-owned instance definitions. |
| `/etc/foundry-server/secrets` | Root-only Foundry download/admin credentials. |
| `/etc/caddy/foundry` | Root-owned generated virtual-host definitions. |
| `/var/backups/foundry` | Local backups with SHA-256 sidecar files. |

Backups are consistent because the container is stopped while the archive is made. They intentionally exclude `Config/aws.json`; retain the S3 configuration source securely so it can be reapplied after a disaster recovery.

`bootstrap.sh` saves the previous Caddyfile once as `/etc/caddy/Caddyfile.foundry-server-backup`, then makes Caddy exclusive to this host setup. Run it on a new VPS, not on a server where another application already owns Caddy.
