<p align="center">
  <img src="docs/tenyard-icon.svg" width="96" height="96" alt="Tenyard">
</p>

# Tenyard

Tenyard is a small Kubernetes-native runtime for coding agents. Each run of a task is one Job.
A worker comes when a box needs one and goes when it is idle, so nothing runs when no task
runs. It is k3s on Hetzner, built from plain manifests and kept in git.
[Tenbox](https://github.com/enojen/tenbox) is the box; Tenyard is the yard it runs in.

> Early and changing fast. Manifests and layouts may break between commits.

## Why Tenyard

**Pay for the cores the agents use.** An agent waits for the model most of the time. It needs
full cores only while its tests run. So a box asks for half a core and has no CPU limit: the
boxes share a node, and the one that runs its tests takes every idle core.

**One run, one Job, and nothing left over.** The home of a box is an `emptyDir` that goes with
its pod. Git holds the code and Tenport holds the events, so the next run starts from them. A
box that fits on no worker makes the autoscaler add one (about 2 minutes, 20 s on a warm one).
A worker with no box goes after 50 minutes.

**The whole platform in git.** OpenTofu holds the Hetzner side. Flux applies `main` to the
cluster within 2 minutes and puts back a change made by hand. The Secrets are encrypted with
SOPS, and the k3s datastore goes off the host every night. In a rehearsal, a new Hetzner
project was rebuilt from git, the age key and the backups in 13 minutes.

## The system

Four repositories make one system. This one holds the cluster that runs the other parts.

| Repository | What it is | Where it runs |
|---|---|---|
| Tenyard | The cluster: Flux, the run templates, the box image, monitoring | Hetzner Cloud: one control-plane server and the workers |
| [Tenport](https://github.com/enojen/tenport) | The backend: accounts, projects, lanes, agents, runs, events, the tracker, pull requests, reports | namespace `tenport`, on the control-plane server |
| [Tenbox](https://github.com/enojen/tenbox) | The CLI and its Claude Code plugin, around one task | your computer, and each box |
| [Tenface](https://github.com/enojen/tenface) | The web panel | not on the cluster yet |

Tenyard holds the manifests and the Secrets of these parts, not their code. Tenport starts every
run: it fills a template of `run/` and creates it in namespace `tenbox`. A run has one of four
kinds:

| Run kind | What it does | Template |
|---|---|---|
| worker agent | clones the repository and runs the Claude Code session of the task | `run/job.yaml` |
| check run | clones one pushed sha, runs the full checks, and can build the project image | `run/check-run.yaml` |
| project runtime | runs the project at one commit with its backing services, for Try | `run/project-runtime.yaml` |
| try agent | a Claude Code agent that tries the project runtime of its task | `run/try-agent.yaml` |

## How a task runs

```
tenbox start TEN-1 --cluster      on your computer: Tenbox asks Tenport for a worker agent run
 └─ Tenport: a Job from run/job.yaml, the box image, a resource class
     └─ no room on a worker: the autoscaler adds one
         └─ worker agent: clone, Claude Code session, events to Tenport, then tenbox next
             └─ Tenport picks the next run: worker agent, check run or Try
                 └─ check run: clean clone, full checks, image to the registry, tenbox next
                     └─ Try: a project runtime and a try agent of the same task
```

A worker agent, a check run and a try agent each end with `tenbox next`, which asks Tenport for
the next run of the task. Tenport keeps the state of the task, so a box keeps nothing. When the
full checks and Try are green, Tenbox asks Tenport for the pull request (`tenbox pr`). Tenport
opens it through its GitHub App and writes its description from the events. GitHub sends the
CI results and the merge to Tenport through a webhook. A person merges the pull request, and
then Tenport closes the task. An agent that finds a bug in Tenbox or Tenyard sends a report to
Tenport, and a person opens it as an issue or dismisses it.

A box never holds a real GitHub token. It gets a run placeholder, and its requests go out
through the egress proxy. For GitHub, the injector next to the proxy asks Tenport for the real
token and writes it in place of the placeholder. The claude.ai login of the run's agent is the
Secret `agent-<agent id>`, which Tenport writes.

The cluster records what each box does. VictoriaMetrics keeps the metrics of the nodes and pods,
and the CPU and memory of each process group in a box (the `processes` sidecar). Grafana shows
them and sends its alerts to ntfy. VictoriaLogs keeps each request of the egress proxy and the
Tetragon events of each box.

## The box image

`box/Dockerfile` builds `ghcr.io/enojen/tenbox-box`, the image of every run: Ubuntu, Node, bun,
JDK, Rust, Claude Code, `buildctl` and Tenbox at the commit `TENBOX_REF`. The workflow `box` pushes it on
`main` with the sha of the Tenyard commit as its tag. So a Tenbox change reaches the cluster in
two pull requests here:

1. Change `TENBOX_REF` in `.github/workflows/box.yml`. After the merge, the workflow pushes the
   new image.
2. Change `TENPORT_BOX_IMAGE` in `apps/tenport/tenport.yaml` to that tag and its digest. Flux
   applies it, and the next run uses the new image.

A new Tenport is one change too: the image line of `apps/tenport/tenport.yaml`.

## Requirements

To run tasks on it: Tenbox and a Tenport user token. To build your own: a Hetzner Cloud
project, `kubectl`, Docker for the backup and image checks, and the tools that
`tools/install.sh` downloads (OpenTofu, Flux, sops, kustomize and the linters, each pinned by
version and sha256).

## Build a cluster

```sh
tools/install.sh                                       # the tools, into .tools/bin
tofu -chdir=hetzner apply                              # network, firewalls, a server with k3s
kubectl apply -k clusters/tenyard/flux-system          # Flux, its age key, apply again
infrastructure/autoscaler/autoscaler.sh <server> <server ip on tenyard-net>   # the worker pools
tools/check-cluster.sh                                 # a pod on a new worker
```

These are the bones. The full steps, with the state of `hetzner/`, the Secrets, the first
Tenport admin and a restore from the backups, are in
[`docs/operations.md`](docs/operations.md), "Rebuild" and "Tenport".

## Layout

| Path | What |
|---|---|
| `hetzner/` | the Hetzner side in OpenTofu: network, firewalls, the control-plane server |
| `clusters/tenyard/` | what Flux applies: Flux itself and four layers, `cluster` (the namespaces, here), `secrets`, `infrastructure`, `apps` |
| `infrastructure/` | one kustomization per component the nodes and volumes need: CCM, CSI, autoscaler |
| `apps/` | one kustomization per component that runs on them: monitoring, the egress proxy and the injector, Tetragon, Tenport, the registry, BuildKit, backups |
| `run/` | the templates of the four run kinds, their scripts and the resource classes |
| `box/` | the Dockerfile of the box image |
| `secrets/` | the Secrets of the cluster, encrypted with SOPS |
| `tools/` | the checks of every PR, the cluster check, the backup check and the Secrets diff |
| `docs/` | the operations guide, the reference, the measurements and the tokens |

## Documentation

- [`docs/reference.md`](docs/reference.md): the runs, their resource classes, Secrets, egress
  and process metrics, and the tools, as built today.
- [`docs/operations.md`](docs/operations.md): how the cluster is built, run, backed up and rebuilt.
- [`docs/numbers.md`](docs/numbers.md): the measurements behind every number here.
- [`docs/tokens.md`](docs/tokens.md): every token the cluster holds and how to replace it.

## Roadmap

Every open task of Tenyard and Tenbox is on the
[board](https://github.com/users/enojen/projects/2). The
[milestones](https://github.com/enojen/tenyard/milestones) group them by theme: scale to zero,
cost, security and the experiments that measure a change before it is made.

## License

Tenyard is under the [Functional Source License 1.1, Apache 2.0 Future License](LICENSE)
(FSL-1.1-ALv2). You may use, change and share it for any purpose except a product or
service that competes with it. Two years after each release, that release becomes Apache 2.0.
Versions up to the `apache-2.0-final` tag stay under Apache 2.0.
