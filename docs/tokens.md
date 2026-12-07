# Tokens

Every secret the cluster holds: what it can do, where it is made, where it lives. On a leak,
make a new one where it is made, put it where it lives, and revoke the old one. A token that
was in `secrets/` stays readable in git history to anyone with the age key, so a leaked age key
means a new token for every row marked "git".

| Secret (namespace/name) | What it can do | Made in | Lives in |
|---|---|---|---|
| `kube-system/hcloud` `token` | Hetzner project, read and write: servers, volumes, networks. The CSI driver, the CCM and the autoscaler use it | Hetzner console, project, Security, API tokens | git |
| `kube-system/hcloud` `network` | not a secret: the name of the private network | | git, with the token |
| `tenbox-server/hcloud` `token` | Hetzner project, read only: the server reads each worker's type and price | Hetzner console | git |
| `flux-system/github-status` `githubAppPrivateKey` | the private key of the GitHub App `tenyard-flux`, installed on `enojen/tenyard` only, with "Commit statuses: Read and write" only: mints a one-hour token with which Flux's notification controller marks each commit with each layer it applied or failed. With it, anyone can mark a commit of this repository as applied or failed. `githubAppID` and `githubAppInstallationOwner` are not secrets | GitHub, Settings, Developer settings, GitHub Apps, tenyard-flux, Private keys; revoke the old key there. Then `flux create secret githubapp github-status -n flux-system --app-id=<id> --app-installation-owner=enojen --app-private-key=<file> --export`, encrypted with sops | git |
| `tenbox/ghcr`, `tenbox-server/ghcr` | pull the private images from GHCR (`read:packages` of a classic token) | GitHub, Settings, Developer settings, Personal access tokens (classic) | git |
| `tenbox-server/github-app` `key.pem` | the private key of the GitHub App `tenbox-enojen` (id 5669876): mints a one-hour token with contents, pull requests and issues write for any repository the App is installed on. The server gives each Job one for its project's repository only (`task-<name>-<run>-github`) | GitHub, Settings, Developer settings, GitHub Apps, tenbox-enojen, Private keys; revoke the old key there; a new key goes into `tenport/github-app` too | git |
| `tenbox/task-<name>-<run>-placeholder` `placeholder` | nothing by itself: the run placeholder. Through the injector, while its Job is open, `gh` and `git push` of that run, in one repository | the tenbox server for its Jobs, Tenport for its own | the cluster only; goes with its Job |
| `tenbox-server/run-credentials` `key` | makes the run placeholder of any Job from its uid. Changing it breaks the runs open at that time | `openssl rand -base64 32` | git |
| `tenbox-server/run-credentials` `injector-token` | nothing since the injector asks Tenport: no injector has it. It goes with the tenbox server | `openssl rand -base64 32` | git |
| `tenport/run-credentials` `key` | makes the run placeholder of any of Tenport's Jobs from its uid. Changing it breaks Tenport's runs open at that time. Not the key of `tenbox-server/run-credentials`, so neither server can use the other's placeholders | `openssl rand -base64 32` | git |
| `tenport/run-credentials` `injector-token`, `egress/injector` `token` | the same value: asks Tenport for the run token of any open Tenport Job's placeholder (`POST /run-credentials`); opens no other route | `openssl rand -base64 32` | git |
| `tenport/github-app` `key.pem` | the same key as `tenbox-server/github-app`: Tenport gives each of its Jobs a one-hour token for its project's repository only | GitHub, as `tenbox-server/github-app`; a new key goes into both Secrets | git |
| `tenport/github-webhook` `secret` | the webhook secret of the GitHub App `tenbox-enojen`: signs each webhook GitHub sends to Tenport's `/github/webhook`. With it, anyone can send Tenport a webhook that it takes as GitHub's; Tenport then reads the pull request from GitHub, so a forged one costs GitHub requests but writes only what GitHub says | `openssl rand -hex 32`; the same value goes into the App's settings, General, Webhook secret (docs/operations.md, "Tenport") | git |
| `egress/injector` `ca.key` | the key of the injector's CA: a certificate that the boxes trust, for the four credential hosts only (name constraints). A new key needs a new `apps/egress/injector-ca.crt` in the same commit; runs open at that time keep the old CA and lose GitHub until they end | `docs/operations.md`, "The injector" | git |
| `tenbox-server/ntfy` `url` | sends a notice to the ntfy topic | the topic name itself | git |
| `tenbox-server/backup-bucket` `access_key`, `secret_key` | read and write every bucket of the Hetzner project's Object Storage: the daily copy off the host (docs/operations.md, "Backups"), and on the agent's computer, as `TENBOX_BUCKET_KEY` and `TENBOX_BUCKET_SECRET`, the presigned URLs of the task archives (docs/reference.md, "One run") | Hetzner console, project, Security, S3 credentials | git |
| `tenport/task-archive-bucket` `access_key`, `secret_key` | the same keys as `tenbox-server/backup-bucket`, so read and write every bucket of the project: Tenport signs with them the GET and PUT URLs of the task archive of each Job it starts, `tasks/<project id>/<task>.tar.zst` in `tenbox-enojen`, good for 24 hours; the key never reaches the Job | Hetzner console, project, Security, S3 credentials; a new key goes into both Secrets | git |
| `registry/users` `htpasswd`, `registry/node` `password`, `registry/buildkit` `password` | the logins of the registry of the project images: `buildkit` may read, push and overwrite a tag; `node` may only read (containerd of each node pulls with it); no anonymous access. `users` holds the bcrypt hashes of the two passwords, `node` and `buildkit` the plain ones. A new `node` password reaches the nodes through `infrastructure/autoscaler/autoscaler.sh` (new workers) and `apps/registry/server-registries.sh` (the server) | `openssl rand -hex 24`; the hash with `htpasswd -niB <user>` | git |
| `buildkit/tls` `ca.pem`, `cert.pem`, `key.pem`; `tenbox/buildkit-client` `ca.pem`, `cert.pem`, `key.pem` | the mutual TLS of buildkitd: the server certificate in its pod, the client certificate in each Job of `tenbox` that builds an image; both from one CA (10 years, its key is not kept) | `openssl` (docs/operations.md, "BuildKit") | git |
| `buildkit/registry-login` `authorization.conf` | the nginx line with the `buildkit` login of the registry, read by the proxy next to buildkitd; the Job has no registry password | made from `registry/buildkit` (docs/operations.md, "BuildKit") | git |
| `monitoring/ntfy` `url` | sends the alert of Grafana to the ntfy topic (webhook with `?template=grafana`); the same topic URL as `tenbox-server/ntfy` | the topic name itself | git |
| `monitoring/grafana-admin` `password` | the Grafana admin login | `openssl rand` | git |
| `tenbox/agent-<agent id>` | the claude.ai login of one agent of a user; the runs of that agent read it | `/login` on the computer | Tenport writes it when the login sync sends the login with `tenbox agent login` (tenbox `machines/login/`); Tenport keeps no copy; never git |
| `tenbox/project-<project id>` | a project's tracker key and ntfy URL | the project's `tenbox.yaml` and local layers | `tenbox machine run` writes it before each Job; never git |
| `kube-system/tenyard-autoscaler` | the k3s join token (joins workers only) and the worker cloud-init | `k3s token create` on the server | `infrastructure/autoscaler/autoscaler.sh` writes it; it was left out of #68 |
| `monitoring/tailscale-auth` | a Tailscale auth key, used once | Tailscale admin console | by hand; can be deleted after the first start |
| `monitoring/tailscale-grafana` | the Tailscale node key, written by the node itself | | the cluster only |
| `tenport/tailscale-auth` | a Tailscale auth key, used once, by `tenport` and later by `tenport-webhook` | Tailscale admin console | by hand; can be deleted after the first start of each node |
| `tenport/tailscale-tenport` | the Tailscale node key of `tenport`, written by the node itself | | the cluster only |
| `tenport/tailscale-tenport-webhook` | the Tailscale node key of `tenport-webhook`, written by the node itself; the node is on Funnel, reached from the internet at `/github/webhook` only | | the cluster only |

Outside the cluster:

| Secret | What it can do | Lives in |
|---|---|---|
| the age key of Tenyard (`~/.config/tenyard/age.key`) | decrypts everything in `secrets/` | the computer and a password manager; never git |
| the kubeconfig (`~/.kube/tenyard.yaml`) | admin of the cluster | the computer |
| a Tenport user token (`tbx_...`) | everything its user may do in Tenport: as an organization admin, add projects and send events | printed once by `tenport user add`; Tenport keeps only its hash | the user's password manager, and `TENPORT_TOKEN` on the computer |
