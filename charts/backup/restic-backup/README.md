# restic-backup

![Version: 0.2.0](https://img.shields.io/badge/Version-0.2.0-informational?style=flat-square)
![Type: application](https://img.shields.io/badge/Type-application-informational?style=flat-square)
![AppVersion: 0.20.0](https://img.shields.io/badge/AppVersion-0.20.0-informational?style=flat-square)

An hourly job that copies host folders to a restic repository when there is something new to copy

## Description

A CronJob mounts folders of the node read-only and copies them to a [restic](https://restic.net) repository, encrypted
before they leave the node. It is made for a backup server that isn't always on, such as a Mac at home (see
[restic-rest-server](../restic-rest-server)):

- **Catch-up instead of a fixed time.** Every hour it looks at the newest snapshot, and takes one when a night's
  database dumps finished after it (`catchUp.dumpMarkers`), or when it is more than 26 hours old. Otherwise it does
  nothing.
- **A server that is off is routine.** The run ends without an error, and the first one after the server returns takes
  the backup. Any other problem, such as a wrong password, fails the job.
- **The repository is created on the first run**, only when restic says it doesn't exist.
- **The dumps must be in the snapshot.** restic counts files it couldn't read as a warning; the job fails if a dump
  marker or the sealing keys aren't in the snapshot it just took.
- **Heartbeat.** After each good snapshot it sends a POST to an optional URL. It doesn't when the dumps are old, so the
  monitor behind it also covers the dump jobs.

The job runs as root to read every owner's files, with `DAC_READ_SEARCH` as its only capability and a read-only root
file system. Run it in a namespace of its own: it can read everything in the folders it is given.

### Sealing keys

With `sealingKeys.enabled`, each snapshot carries sealed-secrets' private keys, exported to memory by an init container,
the only one with a Kubernetes token. Its Role reads the Secrets of sealed-secrets' namespace only. Whoever can open the
repository can then open every SealedSecret in Git, so guard its password accordingly.

### Tailscale

With `tailscale.enabled`, a sidecar joins a tailnet for as long as the job runs, and restic reaches the server through
its HTTP proxy. It needs no privileges (userspace networking). Use a pre-auth key that is reusable, ephemeral and
tagged, and give the tag access to the backup server's port and nothing else.

### Docker Desktop

There, restic can't read the Mac's folders: it asks Linux not to update each file's read time, and Docker Desktop's file
sharing then answers every read with an input/output error. With `copyFirst`, a run that has something to copy first
copies the folders to a scratch volume inside the cluster, and takes the snapshot from there, with the same paths. The
copy is deleted when the run ends.

## Requirements

| Repository          | Name   | Version |
| ------------------- | ------ | ------- |
| file://../../common | common | 0.2.0   |

## Installation

```bash
kubectl create secret generic restic-backup-repository --from-literal=password=<repository password>
kubectl create secret generic restic-backup-rest --from-literal=password=<rest-server password>

helm install restic-backup ./charts/backup/restic-backup \
  --set host=cerebro \
  --set repository.url=rest:http://192.168.0.10:8000/cerebro/ \
  --set repository.passwordSecret.name=restic-backup-repository \
  --set repository.rest.username=cerebro \
  --set repository.rest.passwordSecret.name=restic-backup-rest \
  --set 'paths={/srv/data}'
```

To start a run by hand: `kubectl create job --from=cronjob/restic-backup restic-backup-manual`.

Old snapshots are deleted where the repository is, not by this job: rest-server is append-only, and its chart has the
prune job.

## Values

| Key | Default | Description |
| --- | --- | --- |
| `host` | `""` | The fixed name the snapshots carry (required) |
| `paths` | `[]` | Host folders to copy (required); snapshots keep their paths |
| `excludes` | `[]` | restic exclude patterns |
| `copyFirst` | `false` | Take the snapshot from a copy in a scratch volume, for Docker Desktop |
| `repository.url` | `""` | restic repository URL, without credentials (required) |
| `repository.passwordSecret` | `""`, `password` | Secret and key of the repository's password (required) |
| `repository.rest` | `""` | rest-server user, and the Secret and key of its password |
| `repository.connectTimeout` | `60` | Seconds before a server that doesn't answer counts as off |
| `schedule` | `20 * * * *` | How often to look for something new, in UTC |
| `activeDeadlineSeconds` | `21600` | A run longer than this is stopped; the next one goes on |
| `catchUp.dumpMarkers` | `[]` | Files the dump jobs touch when a night's dumps are complete |
| `catchUp.maxAgeHours` | `26` | Also take a snapshot when the last one is this old |
| `catchUp.staleDumpsHours` | `26` | With older dumps, the job fails after its snapshot |
| `sealingKeys.enabled` | `false` | Put sealed-secrets' private keys in every snapshot |
| `tailscale.enabled` | `false` | Reach the server through a tailnet |
| `tailscale.loginServer` | `""` | Control server, for Headscale |
| `tailscale.authKeySecret` | `""`, `auth-key` | Secret and key of the pre-auth key |
| `heartbeat.existingSecret` | `""` | Secret holding a URL that gets a POST after each good snapshot |
