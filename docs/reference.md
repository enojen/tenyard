# Reference

What Tenyard is made of today and how it behaves, as built. `docs/operations.md` says how the
cluster is built, run and rebuilt; `docs/numbers.md` holds the measurements.

## One run: `run/`

A worker agent run is one Job: the box image, one tenbox command, the home on `/home/tenbox` (an
`emptyDir` of at most 8 GiB on the node's disk), the secrets as env. There is no task archive:
git holds the code and Tenport holds the events. `run/worker-agent.sh` (the ConfigMap
`worker-agent-script` of namespace `tenbox`) is the box's command. It trusts the injector CA,
writes the claude login (mode 600) and `~/.claude.json`, installs the Tenbox plugin of the image
(`/opt/tenbox`) for the user, sets the git name and email and the run placeholder (`GITHUB_TOKEN`)
as the token for github.com, clones the repository at the base to `~/wt/<project>/main` (it stops
with a log line when `tenbox.yaml` is not tracked there), and runs `TENBOX_CMD` there with the
project's variables (`TENBOX_ENV`) and the env a box needs. Then it waits while a claude session
of this run works (idle for 5 minutes ends the wait; the log line names the last status), and then until the Tenbox outbox
(`~/.tenbox/<project id>/outbox`) is empty, at most 10 minutes: past that it logs the events that
are left. Then it runs `tenbox next` in the clone, removes the logins and exits with the
command's exit code. The run token is `TENPORT_TOKEN`, read from the Secret
`task-<name>-<run>-token`. After `POST /runs`, Tenport fills the `__X__` fields of `run/job.yaml`
and creates the Job.
`tools/check-worker-agent.sh` runs the script against stubs.

```
tenbox start TEN-451 --cluster
```

The Job is `task-<name>-<run>` with the labels `app`, `task`, `project`, `project-id` and
`command`. The Job runs at most 8 hours, never retries, gets 60 seconds to stop, and is
deleted 10 minutes after it ends. Its CPU and RAM come from a resource class (below). No box
runs on the server: a Job that fits on no worker makes the autoscaler add one, and the box
starts there in about 2 minutes instead of 20 s (`docs/numbers.md`); a worker with no box
goes after 50 minutes, counted from its last box, not from its billed hour (#33 changes that;
`docs/operations.md`, "Workers").

The box runs as `tenbox` (uid 1000), not root, with no privilege escalation, no capabilities
and the runtime's default seccomp profile; the pod's `fsGroup` gives a new volume to its group.
A box reaches DNS, the egress proxy, buildkitd, port 8080 of Tenport and the internet only: the
NetworkPolicy `box-egress` (`clusters/tenyard/cluster/networkpolicy.yaml`) drops its traffic to the
other private ranges, the link-local range with the cloud metadata endpoint, and so to the cluster
API, the nodes and other pods.
Ingress is open, so the procs sidecar is still scraped. A pod gets at most 2048 PIDs (the
workers' kubelet, `infrastructure/autoscaler/worker-cloud-init.yaml`), and the box at most 24Gi of the
node's disk, its home included (`ephemeral-storage`, request 1Gi; the home alone at most 20Gi):
past it the kubelet evicts the pod (`docs/numbers.md`, "PIDs and local disk of a box").

The box goes out through the egress proxy, Squid in namespace `egress` (`apps/egress`): the
Job sets `HTTPS_PROXY`, `HTTP_PROXY`, `NO_PROXY` (localhost, for the services of a test),
`NODE_USE_ENV_PROXY` (Node's own `fetch` reads no proxy without it), `DISABLE_TELEMETRY` and
`DISABLE_ERROR_REPORTING` (no claude telemetry out of the box;
`CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC` would also turn off Remote Control), and `worker-agent.sh` passes
them to the run. The proxy lets every request out today, except to the private ranges
and to ports other than 80 and 443, and writes one JSON line per request to VictoriaLogs
(`stream:egress`): time, the box's pod IP, method, host, port, status, Squid's result, bytes each
way and duration. An HTTPS request shows its host and port only; the proxy never opens TLS. Only
pods of `tenbox` reach it. A box still has DNS and a direct way out; #90 closes both and keeps
only the hosts the log shows.

Squid sends the CONNECT of four credential hosts, `github.com`, `api.github.com`, `api.linear.app`
and `api.clickup.com`, to the injector (a sidecar in Squid's pod, `apps/egress/proxy.yaml`; code
in enojen/tenport, `crates/tenport-injector`) on `127.0.0.1:3129` and never straight out, so without the injector these hosts fail. The injector ends the box's TLS
with a leaf of its own CA and writes the run's GitHub token in place of the run placeholder
(`tbxph_...`) in `Authorization`; it asks Tenport for that token (`POST /run-credentials`
with its own token), so only a placeholder of Tenport's Jobs gets one. Any other `Authorization` passes as it is, and it never reads a body. The box
trusts the CA through the ConfigMap `injector-ca` of namespace `tenbox`, mounted at
`/etc/tenyard/injector/ca.crt` and named by `TENBOX_INJECTOR_CA`: `worker-agent.sh` adds it to the system
roots for git, gh, curl, node and bun. The CA's name constraints allow only these four names (and
names under them), so its key cannot stand in for another site. The injector starts before Squid
and its readiness is the pod's: a pod whose injector is down leaves the Service, so Squid never
marks it dead (a Squid that starts without it, or that fails 10 connections to it, fails the
first request after it is back). The pod reaches port 8080 of Tenport for the lookup.

### Resource classes

`run/classes.yaml` names two classes. The `class` of `POST /runs` picks one per run. The pod of
a worker agent, a check run or a try agent carries it as the label `class`. Tenbox asks for
`build` for a worker agent. When the request names no class, a check run gets `heavy`, and a
project runtime and a try agent get `build`:

| class | CPU request | RAM, request = limit | for |
|---|---|---|---|
| `build` | 500m | 6Gi | every run but a check run: the claude session, the fast checks and the tests that the worker agent runs. A Gradle build with its tests held 3.4 GiB in a 4Gi pod on 2026-12-24, and 18 worker agents that ran it were OOM killed in two days |
| `heavy` | 500m | 6Gi | a check run: the full checks |

The CPU request is low and there is no CPU limit: an agent waits for the model most of the time
and needs full cores only while tests run, so boxes share the cores by their requests and the
one that runs tests takes every idle core. A limit would throttle it while the node has cores to
spare. RAM is different: memory that is in use cannot be taken back, so a node whose boxes ask
for less than they hold kills one of them. Two boxes with a 2Gi request and a 4 GB test sweep
each ran the server out of memory on 2026-10-26. So the RAM request is the limit, and both follow
the measured peak.

boot.sh, the box's script before `run/worker-agent.sh`, logged that peak as its last line,
`tenbox-boot: memory peak <MiB> MiB, cpu <s> s` (the cgroup's `memory.peak`, file cache
included, so the need is at most that). `worker-agent.sh` does not log it; the Grafana row "Box
runs" shows the memory peak of each run (`docs/operations.md`, "Grafana"). Measured on
2026-10-26, tenbox's own task TEN-476:

| run | memory peak | CPU time | time |
|---|---|---|---|
| `start` (first boot: clone and `bun install`) | 1434 MiB | 32 s | 2.5 min |
| `approve` and `build` (one round, five checks) | 1290 MiB | 1114 s | 15 min |
| `pr`, `close`, a read of the task files | 87–164 MiB | 1–3 s | 1–1.5 min |

`clusters/tenyard/cluster/limitrange.yaml` gives a container that names no resources, such as a pod made by
hand, 250m CPU and 1536Mi RAM, without a CPU limit too.

### A check run: `run/check-run.yaml`

A check run is one Job of the box image for one pushed sha: `run/check-run.sh` (the ConfigMap
`check-run-script` of namespace `tenbox`) clones the repository at the sha through the egress
proxy with the run placeholder, runs the `setup` and each check of the full tier, builds the
Dockerfile of the clone's root with `buildctl` and pushes
`registry.registry.svc.cluster.local:5000/<project>:<sha>` when the request wants the image, sends
`check.finished` to Tenport and runs `tenbox next`. A failed clone, setup, check or build is a red
`check.finished` with the reason in `summary`; the Job still ends green. Tenport fills the
`__X__` fields (`__SHA__`, `__SETUP__`, `__CHECKS__` with one `name=command` per line,
`__BUILD_IMAGE__` as `yes` or `no`, and those of `job.yaml`). The pod reads the run token from the Secret
`check-run-<name>-<run>-token`, key `token` (Tenport writes it), and `TENBOX_CLONE_TOKEN` (the read-only
clone placeholder, as in the try agent) from the Secret `check-run-<name>-<run>-placeholder`. `GITHUB_TOKEN` is the write
placeholder of the worker agent only. `tools/check-check-run.sh` runs the script against stubs.

A worker agent Job reads four Secrets of the namespace. The first Secret is in
`secrets/tenbox/`, applied by Flux. Tenport writes the other three: the run placeholder, the run
token, and the login of the run's agent, which the login sync sends. The ConfigMap `injector-ca`
(`ca.crt`) is the injector's CA, from `apps/egress/injector-ca.crt`:

| Secret | Key | What |
|---|---|---|
| `ghcr` | `.dockerconfigjson` | pull secret of the private image (a GitHub token with `read:packages`) |
| `task-<name>-<run>-placeholder` | `placeholder` | the run placeholder, `tbxph_` and an HMAC of the Job's uid: the injector writes the run's GitHub token in its place, a GitHub App token for the repository of the Job's project only (contents, pull requests and issues write; checks and commit statuses read), one hour long. Empty when the App is not installed there, and the box then stops at start. The pod waits until Tenport writes it; the Job owns it, so it goes with the Job. The Job carries the label `project-id` for it |
| `agent-<agent id>` | `credentials.json` | the claude.ai login of the run's agent, `~/.claude/.credentials.json`: the run's agent is the one `POST /runs` names, else the user's default agent. Tenport writes it (`PUT /agents/{agent}/login`) |
| `task-<name>-<run>-token` | `token` | the run token (`tbxr_`), `TENPORT_TOKEN`: the run's calls to Tenport, for its own task, while its Job runs. Tenport writes it; the Job owns it |

`run/worker-agent.sh` says what the box does with them.

### Try on the cluster: `run/project-runtime.yaml` and `run/try-agent.yaml`

Try runs the project of a PR in one pod and the agent that calls it in another. Tenport fills the
`__X__` fields of both templates, as for `job.yaml`.

The project runtime is one Pod, a Service and a NetworkPolicy, `project-runtime-<name>-<run>`, with the
labels `kind: project-runtime` and `task`. The pod holds no Secret (it runs the code of the PR; only the
`ghcr` pull secret of the kubelet is named). Its containers are the project (`__IMAGE__`), the
try sidecar (`__SIDECAR_IMAGE__`, port 7700 for the proxy to the project's port `__PROJECT_PORT__` and 7701 for
the sidecar) and the backing services of `compose.yaml`, which Tenport appends to `initContainers` as
sidecars (`restartPolicy: Always`, the healthcheck as startup probe). The Service opens only 7700 and 7701.
The Service and the NetworkPolicy select by `kind`, `task` and `project-id`, because two projects can
have the same task id. The NetworkPolicy lets the pod of `kind: try-agent` of the same task and project
reach these two ports and lets the pod reach DNS, nothing else.

The try agent is a Job, `try-agent-<name>-<run>`, with the labels `kind: try-agent` and `box: "true"`, and
`run/try-agent.sh` (the ConfigMap `try-agent-script`). It logs in with the claude.ai login of
`agent-<agent id>`, clones the repository at `__SHA__` with the read-only token (`TENBOX_CLONE_TOKEN`) that the injector puts in place of the placeholder in the Secret
`try-agent-<name>-<run>-placeholder` (key `placeholder`, as the check run), runs
`claude --agent tenbox:try` with `__PROMPT__` in an empty directory, and then runs `tenbox next` in the
clone. Its environment has `TENBOX_ADDRESS` and `TENBOX_SIDECAR`, the project and sidecar addresses
of the runtime Service. Its NetworkPolicy lets it reach DNS, the egress proxy, Tenport and the two
ports of the runtime of its task and project. Github and Anthropic go through the proxy, which lets every host
out today (#90).

`box-egress` selects only the pods whose `kind` is not `project-runtime` or `try-agent`, so the two pods above have no other
way out than their own policy. `tools/check-try.sh` checks both templates and runs the script
against stubs.

### Process metrics

cAdvisor sees a box as one cgroup: claude, the tests, `tsc` and the installs are one number.
To see which of them uses the CPU and the RAM, every box pod has a second native sidecar,
`processes`: procs, a small Rust program in enojen/tenport, `crates/tenport-procs` (one static binary on
scratch, image `ghcr.io/enojen/tenport-procs`), on port 9256. The pod
shares one process namespace (`shareProcessNamespace`), so the sidecar sees the box's processes.
VictoriaMetrics scrapes it every 10 s (`docs/operations.md`, "Metrics").

It reads `/proc` every 100 ms and counts each process's own CPU (utime + stime) and the growth of
its cutime + cstime: the kernel adds a child's whole CPU to its parent when the parent reaps it,
so a process that starts and ends between two reads is not lost. A vanished process hands what
was already counted of it to its nearest live ancestor, so only its unseen tail is added, once.
Its counters run from the pod's start, and the sidecar stays 15 s after the box ends
(`preStop`), so the last scrape reads the end. process-exporter, which counts only the processes
alive at a scrape, saw 19 % of a box's CPU on a check run of tenbox (2026-11-06).

Memory is each process's anonymous resident memory, its heap and stacks: resident less shared in
`/proc/<pid>/statm`, the `RssAnon` of `status`. Its sum over a group is what the group's own
cgroup counts as `anon`. Resident memory (RSS) would count a shared page of a file, the bun binary
and its libraries, once in every process: on a `bun test` run the RSS sum was 2.6 times the
group's real memory. The file cache is not in any group; cAdvisor has it for the pod.

`crates/tenport-procs/groups.conf` of tenport, inside the image, puts each process into the first group whose rule matches
its command line. Below a sticky group every descendant stays in it (a whole test run is `test`,
also the git it calls); below an open group a descendant that matches a rule takes that group,
and one that matches none stays in its parent's group:

| group | kind | what |
|---|---|---|
| `claude` | open | claude and the tool commands it runs that match no other group |
| `tenbox` | open | the tenbox CLI |
| `test` | sticky | `bun test`, vitest, jest, mocha, playwright, `npm`/`pnpm`/`yarn`/`bun` `test` |
| `tsc` | sticky | `tsc`, `tsgo`, `vue-tsc` |
| `lint` | sticky | biome, eslint, oxlint, prettier, knip |
| `install` | sticky | `bun`, `npm`, `pnpm`, `yarn` `install`, `ci`, `i`, `add` |
| `git` | sticky | git and its helpers |
| `procs` | open | procs itself, in its own sidecar |
| `service` | sticky | postgres, redis-server and mysqld |
| `other` | open | the `bash -c` around the tenbox command, sudo, tee, the poll of the sessions (`claude agents`), the pause process |

The series are `tenyard_procs_cpu_seconds_total`, `tenyard_procs_anon_bytes`,
`tenyard_procs_anon_peak_bytes` (the highest group sum at any read) and
`tenyard_procs_processes`, per `group`, with the pod labels `task`, `project`, `command` and
`class`.

How exact it is, measured on a computer: a systemd scope with one child cgroup per group gives
each group's exact CPU, while procs runs on the same processes with its rules (`bun test
cli/commands` of tenbox, `tsgo` three times, a git loop and a claude-like loop with tool
commands, 85-123 s of CPU). Four runs, 2026-11-06:

| | 250 ms | 100 ms |
|---|---|---|
| all groups | 99.8 % | 99.8 % |
| test, tsc | 99.7-100 % | 99.7-100 % |
| git (3-5 s) | 86-117 % | 93-98 % |
| claude (2-3 s) | 67-126 % | 103-114 % |

The small groups trade a few tenths of a second: a git call of claude that lives less than one
read counts as claude, the group of its parent.

Memory on the same runs, with the memory controller on each child cgroup: its `anon` read every
50 or 200 ms next to procs at 100 ms, compared at the same instant (the area: the sum over all
reads) and at the highest read. Four runs, 2026-11-06:

| | area | peak | peak of the RSS sum |
|---|---|---|---|
| all groups (607-625 MiB) | 99.0-100.1 % | 99.6-101.5 % | 162-173 % |
| test (377-423 MiB) | 99.8-101.0 % | 88.3-100.2 % | 260 % |
| tsc (539-549 MiB) | 95.3-100.3 % | 99.5-101.5 % | 106 % |
| git, claude (about 1 MiB) | 107-154 % | 97-142 % | 900-1600 % |

The 88.3 % is a run that read procs every 200 ms and so skipped half of its reads at the test
run's short top. procs's own `tenyard_procs_anon_peak_bytes`, which keeps the top of every read,
against the truth read every 50 ms: test 420 of 423 MiB, tsc 542 of 543 MiB. The small groups
are off by less than 1 MiB.

On the cluster, a box that ran tenbox's checks three times and its e2e tests (2026-11-06): the
groups summed to 108.48 s, cAdvisor's CPU of the pod to 108.54 s (99.9 %): test 87.3, tsc 12.5,
lint 4.3, other 2.2, install 1.5, git 0.4, tenbox 0.2. procs itself used 0.9 s of CPU in the 2.6
minutes and 1 MiB.

The sidecar is not a way into the box. It runs as user 65534 with no capabilities, no privilege
escalation and a read-only root file system, so it reads the `stat`, `statm` and `cmdline` of the
box's processes but not their `environ`, `io` or files (`/proc/<pid>/root`); a root sidecar in
the same pod reads the env of the box's boot process, which holds the tokens (tested 2026-11-06).
It exports group names only, never a command line. It asks for 10m CPU and 8Mi, limit 32Mi, on
top of the class of the box; it holds about 2 MB. A broken groups file never stops the box: every
process is then `other`.

Known limits:

- A process reaped by a parent that is not in the pod, or that ignores its children, loses the
  CPU it had after its last read.
- Memory is anonymous only: the file cache, the kernel's own memory of the pod (page tables,
  sockets) and shared memory (`/dev/shm`, a database's shared buffers) are in no group. cAdvisor
  counts the pod's cgroup, which holds them all.
- A peak shorter than one read (100 ms) is missed.
- The planner, worker and reviewer subagents share one `claude` process and are not split.
- PID 1 of the pod is the pause process, not the box's script. So the script ends at once on the
  `SIGTERM` of a deleted pod; boot.sh, as PID 1, ignored the signal and ran on until it ended by
  itself or the 60 s grace ran out (a deleted `status` run, 2026-11-06: gone after 2 s, before after 31 s).

## Tools

`tools/install.sh` downloads every tool into `.tools/bin`, each pinned by version and sha256:
kustomize, kubeconform, kube-linter, shellcheck, sops, tofu, flux and promtool. It also points git at
`.githooks/`.

| Script | Does |
|---|---|
| `check-manifests.sh` | builds the four Flux layers and Flux itself, validates every object against the API of the cluster's version (kubeconform, strict) and lints it (kube-linter); an object that breaks a check on purpose says why in an `ignore-check.kube-linter.io/<check>` annotation |
| `check-scripts.sh` | shellcheck on every script and git hook |
| `check-secrets.sh` | fails on a file in `secrets/` that sops did not encrypt and on a Secret with values in a layer; `--staged` is the pre-commit hook |
| `check-hetzner.sh` | `tofu fmt` and `validate` of `hetzner/`, with no token and no state |
| `check-alerts.sh` | runs the Grafana alert against fake series with promtool |
| `check-registry.sh` | runs the zot config in a throwaway container and calls it with both users |
| `check-buildkit.sh` | builds and pushes an image with zot, the registry proxy and buildkitd in containers |
| `check-check-run.sh` | runs `run/check-run.sh` against stubs |
| `check-worker-agent.sh` | runs `run/worker-agent.sh` against stubs |
| `check-try.sh` | checks the templates of Try and runs `run/try-agent.sh` against stubs |
| `check-box.sh` | builds the box image and checks it; needs docker and `TENBOX_REF` |
| `check-cluster.sh` | a pod on a new volume and a new worker (`docs/operations.md`, "Check") |
| `apply-secrets.sh --diff` | what the Secrets in git would change on the cluster, values hidden |
| `check-backup.sh [<day>]` | downloads a day's backups and checks that they open, decrypted in RAM in a container with no network |

The first ten are the checks of `tenbox.yaml` and of CI on every PR
(`.github/workflows/checks.yml`). The workflow `box` runs `check-box.sh`.
