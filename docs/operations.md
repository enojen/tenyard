# Operations

One Hetzner server runs k3s with the control plane and a worker on the same node. The
first cluster lives on `tenbox-ci` (cx33, 4 vCPU, 8 GB, Ubuntu 24.04), next to the GitHub
Actions runners and Docker that were already there. k3s reserves one core and 1.5 GiB for
them, so pods see 3 cores and about 6 GB.

## The cluster in git: Flux

Every object of the cluster that lives in git has one kustomization per component:
`clusters/tenyard/cluster` (every namespace, the LimitRange and the box egress policy); under
`infrastructure/`: `ccm`, `csi` and `autoscaler`; under `apps/`: `monitoring` (with VictoriaLogs,
Grafana and its tailnet node), `egress`, `tetragon`, `tenbox-server`, `tenport`, `registry`,
`buildkit` and `backup`; and `run/`, the templates of a run. An upstream file (the
CSI driver, the CCM, Tetragon's chart output) is kept as its release ships it, and every change to it is a patch next to
it.

Flux applies them from `main` (`clusters/tenyard/`): its source, kustomize and notification controllers run on
the control-plane server, read this repo every minute over HTTPS (it is public: no deploy key)
and apply four layers in order (`layers.yaml`): `cluster`, then `secrets` (decrypted in the
cluster with the age key), then `infrastructure` (the CCM, the CSI driver and the autoscaler,
ready before the next one), then `apps`. Flux deletes an object that leaves git (prune), but
never a namespace (annotation `kustomize.toolkit.fluxcd.io/prune: disabled`), and puts back a
field changed by hand at its next run, every 10 minutes. So a change goes through a PR: merge,
and it is on the cluster within minutes.

```
flux get kustomizations              # the four layers and the revision of main they applied
flux reconcile source git tenyard    # read main now, not in a minute
flux diff kustomization apps --path clusters/tenyard/apps   # what a change on this branch would do
```

`flux` is in `.tools/bin` (`tools/install.sh`), with `KUBECONFIG` set.

Without `kubectl`, GitHub shows it: Flux's notification controller sets a commit status on each
commit of `main` for each layer, `kustomization/<layer>/...`, next to the CI checks: success when
the layer applied that commit, failure when it did not (`clusters/tenyard/flux-system/notifications.yaml`,
as the GitHub App `tenyard-flux`, key in `flux-system/github-status`, `docs/tokens.md`).

Flux on a new cluster, once (after `kubectl` works; the age key is its one Secret by hand):

```
kubectl apply -k clusters/tenyard/flux-system     # its CRDs; the GitRepository and the Kustomization fail: no CRD yet
kubectl -n flux-system create secret generic sops-age --from-file=age.agekey=$HOME/.config/tenyard/age.key
kubectl apply -k clusters/tenyard/flux-system     # now they are made, and Flux starts the layers
```

On the cluster on 2026-11-07 the four layers were applied 1.5 minutes after the second apply
(`docs/numbers.md`).

Never `kubectl rollout restart` a Deployment of Flux's: Flux removes the annotation it writes and
the pods restart once more. Delete the pod instead (`kubectl delete pod -l app=<name>`).

The first layer applied on a cluster that has the objects already takes them over and changes
nothing in them. Flux is pinned to one version (`flux_version` in `tools/install.sh`); an update
writes `gotk-components.yaml` again with the command named in its kustomization.

The steps below are how the cluster was first built, before Flux; each one applies its own
component.

## Hetzner resources: `hetzner/`

OpenTofu with the hcloud provider holds the Hetzner side of the cluster: the network
`tenyard-net` and its subnet, the control-plane server and its address there, the firewall of the
control plane (SSH, and the Kubernetes API from your computer) and the empty firewall of the
workers. The Hetzner project holds other servers too; `hetzner/` owns only these. It never owns an
SSH key, a volume (the CSI driver makes them), a worker (the autoscaler makes them) or a
snapshot. The control-plane server has `prevent_destroy`, and a change to its image, SSH keys or
cloud-init never touches the running one: GitHub runners of other projects share it.

The state and the values stay outside this public repo, in `~/.config/tenyard/tofu/`:
`terraform.tfstate`, and `tenyard.tfvars` with `admin_ips` (your computer, for 6443) and
`ssh_keys` (names, for a new server). The token is `HCLOUD_TOKEN`.

```
cd hetzner
tofu init -backend-config=path=$HOME/.config/tenyard/tofu/terraform.tfstate
tofu plan -var-file=$HOME/.config/tenyard/tofu/tenyard.tfvars    # read only
tofu apply -var-file=$HOME/.config/tenyard/tofu/tenyard.tfvars
```

The resources were made by hand (steps 1, 7 and 9 below) and imported into the state once, with
an `imports.tf` that is in git history. A plan that wants to destroy or replace anything is not
applied. When your IP changes, change `admin_ips` and apply.

`hetzner/control-plane.yaml` is the cloud-init of a new control-plane server: k3s with the flags
of steps 2 and 11. It has not run on a fresh server yet. The worker cloud-init and the
autoscaler's pool config still come from `infrastructure/autoscaler/autoscaler.sh`.

## Secrets

The Secrets live in `secrets/<namespace>/<name>.sops.yaml`, encrypted with SOPS to the age key
of Tenyard; only `data` and `stringData` are encrypted (`.sops.yaml`). `docs/tokens.md` lists
every token, and which ones stay out of git. The key is `~/.config/tenyard/age.key` on the
computer, with a copy in a password manager; without it nothing in `secrets/` can be read again.
It is not the key of any other project.

```
export SOPS_AGE_KEY_FILE=~/.config/tenyard/age.key
.tools/bin/sops secrets/<namespace>/<name>.sops.yaml   # make or change one in $EDITOR
tools/apply-secrets.sh --diff                          # what would change, values hidden
```

Flux applies them (layer `secrets`): a changed file is on the cluster within minutes of its
merge.

A Secret that is already on the cluster goes to git with:

```
kubectl -n <namespace> get secret <name> -o json \
  | jq '{apiVersion, kind, type, data, metadata: {name: .metadata.name, namespace: .metadata.namespace}}' \
  | .tools/bin/sops --encrypt --input-type json --output-type yaml \
      --filename-override secrets/<namespace>/<name>.sops.yaml /dev/stdin \
  > secrets/<namespace>/<name>.sops.yaml
```

`.gitignore` keeps any other file in `secrets/` out of git, and `tools/check-secrets.sh` fails on
a file there that sops did not encrypt and on a Secret with values in `clusters/tenyard`. It runs
before each commit too (`.githooks/pre-commit`, set by `tools/install.sh`), on the files as the
commit holds them: in a public repo, a check after the push is too late.

## Steps

All commands run on the server as root, except where noted.

1. Snapshot the server first, for a rollback (from your computer):

   ```
   hcloud server create-image --type snapshot --description "before k3s" <server>
   ```

2. Install k3s. `--tls-san` adds the public IP to the API certificate so `kubectl` works
   from your computer; traefik is off because the ingress comes later with its own
   controller; `system-reserved` keeps the share of the other services on the node:

   ```
   curl -sfL https://get.k3s.io | INSTALL_K3S_EXEC="server \
     --tls-san <public ip> \
     --disable traefik \
     --secrets-encryption \
     --kubelet-arg=system-reserved=cpu=1,memory=1.5Gi" sh -
   ```

   `k3s kubectl get nodes` shows the node Ready after about 20 seconds.

3. The Hetzner CSI driver (step 8) makes a PersistentVolumeClaim a Hetzner volume. It needs a
   Hetzner API token in a Secret; pipe it in, do not put it on the command line:

   ```
   cat hcloud-token | k3s kubectl -n kube-system create secret generic hcloud --from-file=token=/dev/stdin
   ```

4. Take the default StorageClass away from `local-path`, so `hcloud-volumes` of the CSI driver
   is the only default:

   ```
   k3s kubectl patch storageclass local-path -p '{"metadata":{"annotations":{"storageclass.kubernetes.io/is-default-class":"false"}}}'
   ```

5. Create the namespace the agents run in (`clusters/tenyard/cluster` has it too, so step 8 keeps it):

   ```
   k3s kubectl create namespace tenbox
   ```

6. Copy the kubeconfig to your computer and point it at the public IP:

   ```
   ssh root@<server> cat /etc/rancher/k3s/k3s.yaml \
     | sed 's|https://127.0.0.1:6443|https://<public ip>:6443|' > ~/.kube/tenyard.yaml
   chmod 600 ~/.kube/tenyard.yaml
   KUBECONFIG=~/.kube/tenyard.yaml kubectl get nodes
   ```

7. Open the API port on the server's Hetzner firewall, only to your own IP. k3s listens
   on 6443; the Hetzner firewall drops it until a rule allows it:

   ```
   hcloud firewall add-rule <firewall id> --direction in --protocol tcp --port 6443 \
     --source-ips <your ip>/32 --description "kubernetes api from the computer"
   ```

   When your IP changes, change the rule. `kubectl` on the computer: download the
   binary of the cluster's version from `https://dl.k8s.io/release/<version>/bin/<os>/<arch>/kubectl`
   into `~/.local/bin`.

8. From your computer: the namespace and a LimitRange that gives a container without resources
   the `plan` class (`run/classes.yaml`), then the CSI driver v2.24.0:

   ```
   export KUBECONFIG=~/.kube/tenyard.yaml
   kubectl apply -k clusters/tenyard/cluster
   kubectl apply -k infrastructure/csi
   ```

## Workers

Boxes run on workers that the cluster autoscaler adds and removes; the server keeps the
control plane, the CCM, the CSI controller and the autoscaler, and gets a taint so no box runs
there. Three things make the Hetzner autoscaler work with k3s, all found in a rehearsal on a
throwaway server before tenbox-ci (2026-10-26):

- The autoscaler finds a node's server by `spec.providerID` = `hcloud://<server id>`. k3s
  writes `k3s://<node name>`, and the autoscaler then deletes every new worker after 15 minutes
  as unregistered. The Hetzner cloud-controller-manager (CCM) writes the right one; k3s runs
  with `--disable-cloud-controller` and the kubelet with `cloud-provider=external`.
- The nodes talk over the private network `tenyard-net`, so a worker needs no open port and the
  API stays closed to the internet. k3s cannot change the IP of a running node: the node is
  deleted and registers again, which is also the only way to change its `providerID`.
- A new worker carries the CCM's `uninitialized` taint for a few seconds; the autoscaler must
  know it as a startup taint, or it adds a second worker.

From your computer, once, on a server set up with the steps above:

9. Make the network and the worker firewall (no inbound rule: the private network is not
   filtered, and a worker needs nothing from the internet):

   ```
   hcloud network create --name tenyard-net --ip-range 10.1.0.0/16 --label app=tenyard
   hcloud network add-subnet tenyard-net --network-zone eu-central --type cloud --ip-range 10.1.0.0/24
   hcloud server attach-to-network <server> --network tenyard-net --ip 10.1.0.2
   hcloud firewall create --name tenyard-worker --label app=tenyard
   ```

   `hc-utils` on the Hetzner Ubuntu image brings the new interface up after about 20
   seconds (`ip -br addr`: `enp7s0` with `10.1.0.2/32`).

10. Snapshot the server, keep the task volumes whatever happens, and let the CSI controller
    run on the tainted server:

    ```
    hcloud server create-image --type snapshot --description "before workers" <server>
    for pv in $(kubectl get pv -o name); do
      kubectl patch "$pv" -p '{"spec":{"persistentVolumeReclaimPolicy":"Retain"}}'
    done
    kubectl apply -k infrastructure/csi   # controller.patch.yaml: the CSI controller tolerates the control plane
    ```

11. With no box running, on the server: add the network name to the `hcloud` Secret, write
    the new flags, delete the node and start k3s again. The node registers with its private IP,
    no `providerID` and the `uninitialized` taint; Secrets, volumes and the namespace stay:

    ```
    k3s kubectl -n kube-system patch secret hcloud -p '{"stringData":{"network":"tenyard-net"}}'
    curl -sfL https://get.k3s.io | INSTALL_K3S_VERSION=v1.36.5+k3s1 INSTALL_K3S_SKIP_START=true \
      INSTALL_K3S_EXEC="server --tls-san <public ip> --disable traefik --secrets-encryption \
        --kubelet-arg=system-reserved=cpu=1,memory=1.5Gi \
        --node-ip 10.1.0.2 --advertise-address 10.1.0.2 --flannel-iface enp7s0 \
        --disable-cloud-controller --kubelet-arg=cloud-provider=external" sh -
    k3s kubectl delete node <server>
    systemctl restart k3s
    ```

    If `k3s kubectl get nodes` stays empty for 30 seconds, the old kubelet registered before
    the delete ended: run `systemctl restart k3s` once more.

12. From your computer: the CCM, then the taint. The CCM sets `hcloud://<id>`, the private
    `InternalIP` and the public `ExternalIP`, and removes the `uninitialized` taint:

    ```
    kubectl apply -k infrastructure/ccm
    kubectl get nodes -o custom-columns=NAME:.metadata.name,ID:.spec.providerID
    kubectl taint node <server> node-role.kubernetes.io/control-plane:NoSchedule
    ```

13. The autoscaler (`infrastructure/autoscaler/`): three pools in hel1, from 0, in the order cx43,
    cpx32, cpx42; a worker goes after 50 minutes unneeded:

    ```
    infrastructure/autoscaler/autoscaler.sh <server public ip> 10.1.0.2
    ```

    The worker joins with a bootstrap token (`k3s token create`), which can join workers only;
    it is in the Secret `tenyard-autoscaler` and in each worker's cloud-init.

    The kubelet of a worker keeps 1 GiB and 250m out of the boxes (`system-reserved`
    768Mi, eviction under 256Mi free): a cx43 or cpx42 holds 7 `build` boxes, a cpx32 3. With
    no reserve, boxes that fill their requests take the whole RAM: on a cpx42 with 6 `build` and
    2 `plan` boxes at their limit, the kernel killed the CSI node plugin and a `plan` box under
    its limit (2026-11-05). After a change of the cloud-init, run `autoscaler.sh` again; only new
    workers get it.

## Metrics

VictoriaMetrics single node keeps the cluster's metrics for a year, on the server next to the
control plane (`apps/monitoring/monitoring.yaml`). It scrapes every 30 s:

- kube-state-metrics: what exists. Workers with their server type (`kube_node_labels`, label
  `node.kubernetes.io/instance-type`) and creation time, box pods with their `task`,
  `project`, `class` and `command` labels (two projects can have the same task id), their requests,
  start and end. The cost report counts paid and busy worker hours from these.
- cAdvisor of every kubelet, through the API server proxy: what a pod uses. CPU, working set
  and RSS memory, CPU throttling, OOM events and the time its processes waited for CPU, memory
  or IO (pressure stall information: `container_pressure_*_seconds_total`); nothing else, as
  cAdvisor has hundreds more.
- the tenbox server's `/metrics`: `tenbox_node_price_eur_hourly{node, server_type, location}`, the
  hourly list price of each server of the cluster that is up, the control plane too, from its
  `node.added` (enojen/tenbox#198). The exact paid euros stay in the server's cost report, which
  counts started hours.
- the `processes` sidecar of each running box pod, every 10 s, from the pod IP: CPU, anonymous
  memory and process count per process group inside the box, with the pod's `task`, `project`,
  `command` and `class` (README, "Process metrics"). A Role in namespace `tenbox` lets
  VictoriaMetrics list the pods there; it reads no other namespace's pods.

```
kubectl apply -f apps/monitoring/monitoring.yaml
kubectl patch pv "$(kubectl -n monitoring get pvc victoria-metrics -o jsonpath='{.spec.volumeName}')" \
  -p '{"spec":{"persistentVolumeReclaimPolicy":"Retain"}}'
kubectl -n monitoring port-forward svc/victoria-metrics 8428   # then http://localhost:8428/vmui
```

The data lives on its own 10 GB Hetzner volume, kept with `Retain`, so it outlives the pod and
the claim. Together the two pods ask for 150m and 320Mi of the server.

### Grafana

Grafana shows one dashboard, Tenyard, over VictoriaMetrics (`apps/monitoring/grafana/`):

- **In numbers**: the whole cluster in the time range as plain numbers: tasks, projects, machine
  runs, agent hours (from the process groups), machine hours, the most runs at once, workers
  opened, machine cost and cost per task, OOM kills, CPU hours, and the share of worker time with
  no run on it.
- **Workers**: the machines that were up with their server type, their hourly list price, and
  per machine its CPU and memory used and the memory the running boxes reserved, in % of it.
- **Box runs**: a table with one row per run (task, command, project, class, machine, start, run
  time, memory peak and its share of the class limit, CPU seconds, OOM kills), then the memory,
  CPU and CPU waiting of each run over time.
- **Inside the runs**: CPU and anon memory per process group (README, "Process metrics"), and the
  CPU seconds and memory peak per group over the time range.

The variables `machine`, `project`, `task` and `command` filter the rows below the numbers; a
worker links to its runs, and a task in the table to the process groups of that run, in its own
time range. The dashboard is `tenyard.json` in git, applied as a ConfigMap:
change the JSON (or export it from the UI) and apply again; Grafana reads it within a minute. The
UI cannot save over it. Grafana keeps no other state: its database is an emptyDir, so a restart
loses only logins. It asks for 50m and 256Mi on the server (about 260 MiB used with the
dashboard open); it downloads no plugins.

Grafana has one alert (`alerting.yaml`): a box pod that is `Running` while its `box-processes`
scrape has no sample or fails for 5 minutes. The alert names the pod and goes by webhook to the
ntfy topic of Secret `ntfy` (key `url`, in `monitoring`; `docs/tokens.md`), with
`?template=grafana`. Grafana does not start until that Secret exists. `tools/check-alerts.sh`
runs the expression with promtool against fake series. Grafana reads the file at start, so a
change needs `kubectl -n monitoring delete pod -l app=grafana`.

```
P=$(openssl rand -base64 18); echo "$P"; kubectl -n monitoring create secret generic grafana-admin --from-literal=password="$P"
kubectl apply -k apps/monitoring/grafana
kubectl -n monitoring port-forward svc/grafana 3000   # then http://localhost:3000, user admin
```

On the tailnet (#59) Grafana is `https://grafana.<tailnet>.ts.net`, from any device of the
tailnet and from nowhere else: `apps/monitoring/tailnet.yaml` runs one Tailscale node
`grafana` in userspace mode (no privilege) that serves HTTPS to the Grafana Service. Once, in the
Tailscale admin console: turn on MagicDNS and HTTPS certificates (DNS), add
`"tagOwners": { "tag:k8s": ["autogroup:admin"] }` to the access controls, and make an auth key
(not reusable, not ephemeral, tag `tag:k8s`). Then, in your own terminal so the key stays out of
any log:

```
read -rs K; kubectl -n monitoring create secret generic tailscale-auth --from-literal=TS_AUTHKEY="$K"; unset K
kubectl apply -f apps/monitoring/tailnet.yaml
```

The key is used once: the node key then lives in Secret `tailscale-grafana`, and a tagged node
does not expire. Delete `tailscale-auth` after the first start if you like.

## Logs and the egress proxy

VictoriaLogs single node keeps the request lines of the egress proxy for a year, at most 8 GiB, on
its own 10 GB volume next to VictoriaMetrics (`apps/monitoring/logs.yaml`). The proxy
(`apps/egress`) runs on the control-plane server, so it never keeps a worker up: two copies of
one pod, each with the injector (a native sidecar, "The injector"), Squid, and Fluent Bit that
takes Squid's lines over TCP on the pod's loopback and posts them to VictoriaLogs. All run as
non-root users with a read-only root file system; a PodDisruptionBudget keeps one copy up. A
changed `squid.conf` gets a new ConfigMap name, so the pods are replaced: a new one starts first,
and an old one leaves the Service 10 s before Squid stops, which gives open requests 30 s more (0
failed requests of 311 during a restart, 75 of 271 without the wait; with the injector, 0 of 441
through a rollout and a deleted pod). Squid holds 8192 open files, about 4000 tunnels,
in 13 MiB.

```
kubectl patch pv "$(kubectl -n monitoring get pvc victoria-logs -o jsonpath='{.spec.volumeName}')" \
  -p '{"spec":{"persistentVolumeReclaimPolicy":"Retain"}}'
kubectl -n monitoring port-forward svc/victoria-logs 9428   # then http://localhost:9428/select/vmui
```

LogsQL in the UI: `stream:egress | stats by (host) count()` lists every host the boxes used,
`stream:egress client:<pod IP>` one box's requests (`kubectl -n tenbox get pod -o wide` or
`kube_pod_info` in VictoriaMetrics maps a pod IP to its task).

## The injector

The injector is the first container of the proxy pod (`apps/egress/proxy.yaml`), a native
sidecar: Squid starts once the injector listens, and reaches it on `127.0.0.1:3129`; the injector
stops after Squid. It runs as a non-root user with a read-only root file system;
`docs/reference.md` says what it does. Its CA
certificate is `apps/egress/injector-ca.crt` (public, in git); the CA key and the injector's
token for Tenport are the Secret `egress/injector`, the token the same as the `injector-token` of
`tenport/run-credentials`. The injector asks Tenport since tenyard #131, so a Job of
`tenbox machine run`, whose placeholder the tenbox server writes, has no GitHub until the CLI
starts its runs through Tenport (enojen/tenport, `docs/capabilities.md`, section 9, step 6). A new CA, valid 5 years, for the four credential
hosts:

```
cat > ca.cnf << 'EOF'
[req]
distinguished_name = dn
prompt = no
[dn]
CN = tenyard injector CA
[v3_ca]
basicConstraints = critical, CA:TRUE, pathlen:0
keyUsage = critical, keyCertSign, cRLSign
subjectKeyIdentifier = hash
nameConstraints = critical, permitted;DNS:github.com, permitted;DNS:api.github.com, permitted;DNS:api.linear.app, permitted;DNS:api.clickup.com
EOF
openssl genpkey -algorithm EC -pkeyopt ec_paramgen_curve:P-256 -out ca.key
openssl req -x509 -new -key ca.key -days 1826 -out apps/egress/injector-ca.crt -config ca.cnf -extensions v3_ca
```

Then `ca.key` goes into `secrets/egress/injector.sops.yaml` ("Secrets") and is deleted. The
certificate and the key change in one commit. A new credential host is a `--host` of the
injector, a name in the `credential` acl of `squid.conf` and a name in the CA's constraints.

## Audit: Tetragon

Tetragon (`apps/tetragon`) records from the kernel of each worker, outside the box, what the
processes of a box do: every exec and exit (binary, arguments, parent, uid, time), every outgoing
TCP connection (policy `box-connect`), every open of a login file (`.claude/.credentials.json`,
`.config/gh/hosts.yml`, `tenbox.local.yaml`) and every write under `/etc`, `/usr` or `/opt`
(`box-files`). The policies are `TracingPolicyNamespaced` objects of namespace `tenbox` for pods
labeled `box=true`; they record and never block. A process in a box cannot stop the agent or
change what it wrote.

The agent runs on the workers only (the control-plane taint keeps it off) and writes the events
of namespace `tenbox` to a file on the node; Fluent Bit in the same pod reads that file and posts
each line to VictoriaLogs (`stream:tetragon`) at once. An event carries the pod's name and labels,
so `task`, `command` and `job-name` (the run) find it.

The runtime hook (`tetragon-rthooks`, through the NRI of k3s's containerd, which is on) tells the
agent about a container before it starts. Without it a namespaced policy missed the first 22–45 ms
of each container (`docs/numbers.md`). When the hook cannot reach the agent it lets the container
start (`failAllowNamespaces`: `tenbox` and the system namespaces): a box that starts while the
agent restarts runs without a record instead of failing, as a Job never retries.

The chart has no plain YAML release: `tetragon.yaml` is `helm template` of the chart with
`values.yaml`, unchanged. A new version, then the image digests in `values.yaml`:

```
docker run --rm -v "$PWD":/w -w /w alpine/helm:3.19.0 pull tetragon --repo https://helm.cilium.io --version <v> --untar
docker run --rm -v "$PWD":/w -w /w alpine/helm:3.19.0 template tetragon ./tetragon --namespace tetragon \
  -f apps/tetragon/values.yaml > apps/tetragon/tetragon.yaml
```

LogsQL (port-forward as above): every command of a task in order,

```
stream:tetragon "process_exec.process.pod.pod_labels.task":"<id>" | sort by (_time)
  | fields _time, process_exec.process.binary, process_exec.process.arguments, process_exec.parent.binary
```

`"process_kprobe.function_name":"tcp_connect"` the connections (`| unpack_json from
process_kprobe.args` for the address) and `"process_kprobe.function_name":"security_file_open"`
the login files. Under gVisor the host kernel would see only `runsc`, not the box's processes.

## Server

The tenbox server (`server/` of enojen/tenbox, image `ghcr.io/enojen/tenbox-server`, private)
runs in namespace `tenbox-server` on the server, next to the control plane
(`apps/tenbox-server/server.yaml`):

- Its SQLite file is `/data/server.db` on a 10 GB Hetzner volume kept with `Retain`.
- The CronJob `backup` writes `/data/backups/server-<date>.db` at 03:00 UTC with
  `tenbox-server backup` (read-only, no migration) and deletes copies older than 7 days. The
  copies sit on the same volume: they cover a broken database, not a lost volume. The CronJob
  `offsite-backup` copies the newest one off the host ("Backups").
- The Service `tenbox-server:4300` answers inside the cluster only; tokens travel over plain
  HTTP until TLS.
- Its account reads nodes, and pods, their logs and Jobs of namespace `tenbox`, to record
  workers and machine runs: the box's last log line counts the processes killed by OOM inside a
  container that lived on. It reads no Secret and deletes nothing; it creates the run
  placeholder Secret of each open Job (`task-<name>-<run>-placeholder`). A task has no volume since
  enojen/tenbox#313, so the server watches none (enojen/tenbox#314).
- `TENBOX_SERVER_RUN_CREDENTIAL_KEY_FILE` and `TENBOX_SERVER_INJECTOR_TOKEN_FILE` from the
  Secret `run-credentials` (keys `key` and `injector-token`): the key of the run placeholders and
  the injector's token. With the GitHub App set, the server does not start without them.
- `enableServiceLinks: false`: else Kubernetes sets `TENBOX_SERVER_PORT=tcp://...` for the
  Service of the same name and the server reads it as its port.
- `HCLOUD_TOKEN` from the Secret `hcloud`: a **read-only** Hetzner API token of the project.
  The server asks Hetzner for the type, location and hourly price of each new worker. In the
  cluster it does not start without it. Make a new token for it, not the CSI one (that one
  can write).

```
cat hcloud-readonly-token | kubectl -n tenbox-server create secret generic hcloud --from-file=token=/dev/stdin
read -rs U; kubectl -n tenbox-server create secret generic ntfy --from-literal=url="$U"; unset U
kubectl apply -f apps/tenbox-server/server.yaml
kubectl -n tenbox get secret ghcr -o json \
  | jq '{apiVersion, kind, type, data, metadata: {name: .metadata.name, namespace: "tenbox-server"}}' \
  | kubectl apply -f -
kubectl patch pv "$(kubectl -n tenbox-server get pvc tenbox-server -o jsonpath='{.spec.volumeName}')" \
  -p '{"spec":{"persistentVolumeReclaimPolicy":"Retain"}}'
kubectl get --raw /api/v1/namespaces/tenbox-server/services/tenbox-server:4300/proxy/health
```

Both images (the Deployment and the `backup` CronJob) name one commit of enojen/tenbox and its
digest, so a restart never pulls another server and a rollback is one revert. A new server is a
commit here that changes both lines; tenbox's `server.yml` pushes every commit of `main` with its
sha as the tag, and the digest of a tag is listed by

```
gh api /user/packages/container/tenbox-server/versions -q '.[] | "\(.name) \(.metadata.container.tags)"'
```

Then `kubectl apply -f apps/tenbox-server/server.yaml`.

## Tenport

Tenport (enojen/tenport, image `ghcr.io/enojen/tenport-server`, public) takes over from the
tenbox server step by step (enojen/tenport, `docs/capabilities.md`, section 9). It runs in
namespace `tenport` on the server, next to the control plane (`apps/tenport/`):

- Its SQLite file is `/data/tenport.db` on a 10 GB Hetzner volume kept with `Retain`. It has no
  backup yet: the `backup` command comes in a later step, and today it holds only accounts.
- The Service `tenport:8080` answers inside the cluster only. People reach Tenport at
  `https://tenport.<tailnet>.ts.net`, from the devices of the tailnet only: a Tailscale node
  `tenport` like Grafana's (`apps/tenport/tailnet.yaml`).
- It runs as user 65534 with a read-only root file system. Its Role in namespace `tenbox`
  starts the Jobs and writes their Secrets.
- It does not start without its keys, each a Secret of `secrets/tenport/` mounted as a file:
  the task archive bucket (`task-archive-bucket`), the key of the run placeholders and the
  injector token (`run-credentials`), and the GitHub App key (`github-app`, the key of
  `tenbox-server/github-app`). `docs/tokens.md` says what each can do.
- GitHub sends the App's webhooks to `https://tenport-webhook.<tailnet>.ts.net/github/webhook`:
  a second Tailscale node `tenport-webhook` (`apps/tenport/tailnet.yaml`) with Tailscale
  Funnel, so the internet reaches it. It serves this one path and answers 404 on any other, so
  the rest of Tenport stays on the tailnet. Tenport checks the signature of each delivery with
  the Secret `github-webhook` (`secrets/tenport/`).

Once: make a Tailscale auth key (not reusable, not ephemeral, tag `tag:k8s`) as for Grafana, then
in your own terminal, so the key stays out of any log:

```
read -rs K; kubectl -n tenport create secret generic tailscale-auth --from-literal=TS_AUTHKEY="$K"; unset K
kubectl -n tenport delete pod -l app=tailscale-tenport
kubectl patch pv "$(kubectl -n tenport get pvc tenport -o jsonpath='{.spec.volumeName}')" \
  -p '{"spec":{"persistentVolumeReclaimPolicy":"Retain"}}'
```

Once, for the webhooks, in this order:

1. In the Tailscale admin console, access controls: let the nodes of `tag:k8s` use Funnel. Add
   `"nodeAttrs": [{ "target": ["tag:k8s"], "attr": ["funnel"] }]`, or add `tag:k8s` to the
   `target` of a `funnel` entry that is there already.
2. Make a second auth key (not reusable, not ephemeral, tag `tag:k8s`). `tenport` keeps its node
   key in `tailscale-tenport` and no longer reads `tailscale-auth`, so the new key takes the
   place of the used one:

   ```
   read -rs K; kubectl -n tenport create secret generic tailscale-auth --from-literal=TS_AUTHKEY="$K" \
     --dry-run=client -o yaml | kubectl apply -f -; unset K
   kubectl -n tenport delete pod -l app=tailscale-tenport-webhook
   ```

3. In GitHub, Settings, Developer settings, GitHub Apps, `tenbox-enojen`, General, Webhook:
   active; URL `https://tenport-webhook.<tailnet>.ts.net/github/webhook`; SSL verification on;
   the secret is the value of `github-webhook`, printed in your own terminal with:

   ```
   SOPS_AGE_KEY_FILE=~/.config/tenyard/age.key .tools/bin/sops -d --extract '["stringData"]["secret"]' secrets/tenport/github-webhook.sops.yaml
   ```

   Then, in Permissions & events, Subscribe to events: Pull request, Check run, Check suite,
   Status and Push. No new permission. The content type is `application/json`; an App sends no
   other.
4. Check: Advanced, Recent Deliveries shows the `ping` answered with 204, and
   `curl -s -o /dev/null -w '%{http_code}\n' https://tenport-webhook.<tailnet>.ts.net/me` prints
   404 from any computer.

The first admin, in the pod; the token shows only here, once, so keep it in a password manager
and use it as `TENPORT_TOKEN`:

```
kubectl -n tenport exec deploy/tenport -- /tenport user add --name <name> --github <login> --org <org> --role admin
curl -s https://tenport.<tailnet>.ts.net/me -H "authorization: Bearer $TENPORT_TOKEN"
```

The image names one commit of enojen/tenport and its digest. A new Tenport is a commit here that
changes that line; Tenport's `server.yml` pushes every commit with its sha as the tag, and
`docker buildx imagetools inspect ghcr.io/enojen/tenport-server:<sha>` prints the digest.

## Registry

zot (`apps/registry/`) keeps the project images: the check runtime pushes `<project>:<sha>`,
the project runtime and every node pull it. One replica on the server next to the control plane,
its images on a 20 GiB `hcloud-volumes` volume and not in the bucket, so a push and a pull stay on
the cluster's network; git builds the images again, so they are not in the backup. The Service
is `registry.registry.svc.cluster.local:5000` (plain HTTP, inside the cluster only): an image is
`registry.registry.svc.cluster.local:5000/<project>:<sha>`, and pods reach it through the cluster
DNS. It has a fixed ClusterIP too, as the containerd of a node does not read the cluster DNS: the
`registries.yaml` of each node maps the name to it. Its network policy admits the node subnet (10.1.0.0/24) and the pod range (10.42.0.0/16), as a pull from a remote node arrives from a flannel address in the pod range: any pod can reach it, and the logins and the egress policy of the boxes protect it (the comment of `registry.yaml`). The
users and what they may do are in `config.json`: `buildkit` reads, pushes and overwrites a tag,
`node` only reads, nobody else gets in. A tag that was neither pushed nor pulled in 7 days goes,
untagged manifests after 24 hours.

Each node pulls from it with the k3s file `/etc/rancher/k3s/registries.yaml`
(`apps/registry/registries.yaml`, with the `node` password). `autoscaler.sh` writes it into the
cloud-init of each new worker. On the control-plane server, once and after each change of the
`node` password (it restarts k3s, only when the file changed):

```
apps/registry/server-registries.sh <server ssh host>
```

`tools/check-registry.sh` runs the config in a throwaway zot container and calls it with both
users. The first image to try: push with the `buildkit` password from `secrets/registry/`, then
run a pod with `image: registry.registry.svc.cluster.local:5000/<name>:<tag>` on a new worker.

## BuildKit

One BuildKit daemon (`apps/buildkit/`) builds the project images of the check runs and keeps
its cache on its own volume: 50 GiB of `hcloud-volumes`, which outlives the pod and the node, so
every build is warm and no cache goes to or comes from a registry. The StatefulSet `buildkitd` in
namespace `buildkit` has no `replicas` field, so Flux does not own it and keeps the value in the
cluster. Tenport sets 1 when a check run needs it and 0 after an idle time, and the autoscaler
removes the empty node. A new cluster starts with 1 replica until Tenport sets 0. The garbage collection keeps the cache under
40 GB (`buildkitd.toml`).

- It runs rootless, as in the trial: `--oci-worker-no-process-sandbox`, `seccompProfile` and
  `appArmorProfile` `Unconfined`, user 1000. Only this pod has these settings. The known risk: a
  build step can signal other processes of the daemon, so one build can stop another. All projects
  have one owner today; a daemon per owner is a later change.
- It listens on `buildkitd.buildkit.svc.cluster.local:1234` with mutual TLS. The Secret
  `buildkit/tls` holds the CA and the server certificate, the Secret `tenbox/buildkit-client` the
  CA and the client certificate. A Job in `tenbox` mounts the second and runs
  `buildctl --addr tcp://buildkitd.buildkit.svc.cluster.local:1234 --tlscacert ... --tlscert ...
  --tlskey ... build ... --output type=image,name=registry.registry.svc.cluster.local:5000/<project>:<sha>,push=true,registry.insecure=true`.
  The Job sets `NO_PROXY` to `buildkitd.buildkit.svc.cluster.local` besides its own list, or
  `buildctl` goes to the egress proxy. The build steps run in the pod of the daemon, so a check
  runtime passes the build args `HTTPS_PROXY` and `HTTP_PROXY`, each also in lowercase
  (`--opt build-arg:HTTPS_PROXY=http://proxy.egress.svc.cluster.local:3130` and so on), to
  `buildctl`. Port 3130 of the proxy (named `buildkit`) never goes to the injector: `github.com`
  is reached direct, with GitHub's own certificate, which a clean build container trusts. A box
  keeps port 3128, so it cannot skip the injector. The daemon uses port 3130 too, for the image
  pulls of the base images.
- buildkitd cannot hold a registry login: `buildctl` sends the login of its own docker config. To
  keep the password out of the Job, the pod has a second container, `registry-proxy` (nginx), that
  adds the `buildkit` login: `hostAliases` map the registry name to 127.0.0.1 in the pod, and the
  proxy there forwards to the registry (its name with a trailing dot, which skips `/etc/hosts`). The
  login is the Secret `buildkit/registry-login`, the nginx line `proxy_set_header Authorization
  "Basic <base64 of buildkit:password>";` in the key `authorization.conf`. Make it with the key,
  without printing the password:

```
export SOPS_AGE_KEY_FILE=~/.config/tenyard/age.key
{ printf 'apiVersion: v1\nkind: Secret\nmetadata:\n  name: registry-login\n  namespace: buildkit\nstringData:\n  authorization.conf: |\n    proxy_set_header Authorization "Basic '
  printf 'buildkit:%s' "$(.tools/bin/sops decrypt --extract '["data"]["password"]' secrets/registry/buildkit.sops.yaml | base64 -d)" | base64 -w0
  printf '";\n'; } \
  | .tools/bin/sops encrypt --filename-override secrets/buildkit/registry-login.sops.yaml \
      --input-type yaml --output-type yaml /dev/stdin > secrets/buildkit/registry-login.sops.yaml
```

  Run it again after a new `buildkit` password of the registry.
- The network policy of the namespace admits `tenbox` only, and lets the pod reach DNS, the
  registry and the egress proxy. The policy `box-egress` of `tenbox` lets a box reach this port,
  and the policy of the egress proxy admits the namespace `buildkit` to port 3130 only.
- The certificates are valid for 10 years. To make them again: a CA, a server certificate and a
  client certificate with the name `buildkitd.buildkit.svc.cluster.local` in the subject
  alternative name (`openssl req -x509`, `openssl x509 -req -extfile`), and encrypt both Secrets
  as in "Secrets". The CA key is not kept.

`tools/check-buildkit.sh` starts zot, the proxy and buildkitd in containers (the daemon as root,
as the host may refuse user namespaces to a container), builds an image with `buildctl` that has no
registry password, and checks that the image is in the registry and that a client of another CA or
with no certificate is refused.

Not measured yet (they need the cluster after the merge): the time from 0 to 1 replica until the
daemon answers, whether the daemon fits next to a worker agent on one `box-cpx32`, the Tenport
build on `box-cpx32` and on `box-cx43`, and the warm build after a scale to 0 and back.

## Box image

`box/Dockerfile` builds `ghcr.io/enojen/tenbox-box`, the image of every run on the cluster: the
worker agent, the check runtime and the try agent. It holds Ubuntu 24.04, Node 24 with corepack,
bun, claude (the version is pinned, no self-update), `buildctl` copied from the same
`moby/buildkit` tag and digest as `apps/buildkit/`, and Tenbox at `/opt/tenbox` from the
build arg `TENBOX_REF` (a full sha) with its Claude Code plugin installed for the user `tenbox`
(uid 1000, the only user). It has no `gh`, no `sudo` and no boot script: each Job template gives
its own command. `/etc/tenbox-image.json` holds the Tenbox ref and the versions of bun, node,
claude and buildctl.

The workflow `box` builds the image on each PR that changes it, with no push, and on `main` pushes
`ghcr.io/enojen/tenbox-box:<sha of the Tenyard commit>`; there is no `latest`. To move to another
Tenbox commit, change `TENBOX_REF` in `.github/workflows/box.yml`. `tools/check-box.sh` (it needs
docker and `TENBOX_REF`) builds the image and checks it. Size of the first build: 2.31 GB on disk,
605 MB compressed. Not measured yet (it needs the cluster after the merge): the pull time on a
new node, and a pod in `tenbox` that runs `tenbox help`, `claude plugin list` and
`buildctl debug workers`.

## Backups

The CronJob `offsite-backup` (`apps/backup/`) runs at 03:30 UTC on the control-plane server
and puts two files in the bucket `tenyard-backups` of Hetzner Object Storage (hel1), both
encrypted with age to the key of Tenyard:

- `k3s/k3s-<day>.tar.gz.age`: the k3s datastore, an online SQLite backup of
  `/var/lib/rancher/k3s/server/db/state.db`, the server token next to it, which decrypts
  the bootstrap data in the datastore, and `encryption-config.json`, the key of the Secrets in
  the datastore ("Secrets encryption"). Without that key no Secret of the copy can be read.
- `server/server-<day>.db.gz.age`: that day's copy of the tenbox server's database, from the
  CronJob `backup` at 03:00.

The bucket deletes a file after 30 days. A failed run sends one ntfy notice. The bucket keys are
the Secret `tenbox-server/backup-bucket` (`secrets/`); they are the S3 keys of the Hetzner project.
The bucket was made once, private, with its expiry rule (S3 `PUT /tenyard-backups` and
`PUT /tenyard-backups?lifecycle`, a rule `Expiration: Days 30`).

`tools/check-backup.sh [<day>]` downloads the files of a day and decrypts them in RAM, in a
container with no network: it prints the integrity check of both databases and a few counts.
The first run, 2026-11-07: `k3s 726 KB, server 61 KB`, both `ok`.

## Secrets encryption

k3s writes each Secret to its datastore encrypted with AES-CBC (`--secrets-encryption`). The
key is `/var/lib/rancher/k3s/server/cred/encryption-config.json` on the control-plane server;
the daily backup keeps it next to the datastore ("Backups").

What it protects: a copy of `state.db` alone, such as a stray backup or a debug copy, shows no
Secret. What it does not protect: root on the server reads the key as well, and a snapshot of
the server's disk holds both. Step 4 of Tenport's move puts the tracker keys of the projects in
Secrets; this keeps them out of a copy of the datastore.

`tools/check-backup.sh` prints `k3s secrets encrypted: <n> of <all>`, read from a day's backup.

A new server gets the flag at install (`hetzner/control-plane.yaml`, steps 2 and 11). The server
of 2026-11 was installed without it and gets it once, on the server, by the steps of the k3s
docs for one server (`k3s secrets-encrypt`, k3s v1.35.3 and later). The API answers nothing
during the two restarts, a few seconds each; pods keep running.

1. A snapshot of the server, for a rollback (from your computer):

   ```
   hcloud server create-image --type snapshot --description "before secrets encryption" <server>
   ```

2. On the server:

   ```
   k3s secrets-encrypt status      # Encryption Status: Disabled, no configuration file found
   k3s secrets-encrypt enable
   echo 'secrets-encryption: true' >> /etc/rancher/k3s/config.yaml
   systemctl restart k3s
   k3s secrets-encrypt status      # Disabled, Current Rotation Stage: start
   k3s secrets-encrypt rotate-keys
   systemctl restart k3s
   k3s secrets-encrypt status      # Enabled, Current Rotation Stage: reencrypt_finished
   ```

3. Merge the backup change, so the next backup takes the key, and run it once at once
   (`kubectl -n tenbox-server create job --from=cronjob/offsite-backup backup-now`). Then
   `tools/check-backup.sh` shows every Secret encrypted.

Changing the key later is `k3s secrets-encrypt rotate-keys` and one restart; not planned now.

## Rebuild

Two cases, both tried in the rehearsal of 2026-11-07 (`docs/numbers.md`, #69).

**The control-plane server is lost, the project is not** (the workers, the volumes and the
network are still there). A new server from `hetzner/` (`tofu apply` makes it again, at
10.1.0.2), then the k3s datastore of the newest backup in place of the empty one, before k3s
has written much:

```
systemctl stop k3s && /usr/local/bin/k3s-killall.sh
mv /var/lib/rancher/k3s/server /root/server-empty
mkdir -p /var/lib/rancher/k3s/server/db && chmod 700 /var/lib/rancher/k3s/server
# from your computer, with the k3s file of a day from the bucket (as tools/check-backup.sh
# downloads it) and the image tools/check-backup.sh builds:
#   docker run --rm -i --network none -v ~/.config/tenyard/age.key:/key:ro tenyard-backup-check \
#     age -d -i /key < k3s-<day>.tar.gz.age \
#     | ssh root@<server> 'mkdir -p /root/restore && tar -xz -C /root/restore'
cp /root/restore/state.db /var/lib/rancher/k3s/server/db/ && cp /root/restore/token /var/lib/rancher/k3s/server/
mkdir -p /var/lib/rancher/k3s/server/cred && cp /root/restore/encryption-config.json /var/lib/rancher/k3s/server/cred/
systemctl start k3s
```

k3s logs `Reconciling bootstrap data between datastore and disk`: the token of the backup
decrypts the certificates in the datastore, so the workers and kubectl trust the new server.
The cluster is as it was at 03:30 of that day. In the rehearsal it came up in 10 s with every
Secret, Deployment and volume claim. It ran there with `--disable-agent`, as its Secrets hold
the token of this project: never start a copy of the datastore in another project with an
agent, or its autoscaler and CSI driver act on this project.

**The project is lost**: a new Hetzner project, built from git, the age key and the backups.
13 minutes in the rehearsal, which ran before Flux: steps 4 and 5 then were `kubectl apply -k`
and `tools/apply-secrets.sh`.

1. In the Hetzner console: the project, a read and write API token, and the SSH keys `tenzel`
   (for `hetzner/`) and `main` (the autoscaler gives it to each worker, `HCLOUD_SSH_KEY`).
2. `hetzner/`: a new state file and `tofu apply`. `location` picks another place when `hel1`
   has no cx33 (`resource_unavailable`; in the rehearsal, hel1 and fsn1 had none, nbg1 did).
   k3s is ready about 1 minute after the server.
3. The kubeconfig: `/etc/rancher/k3s/k3s.yaml` of the server, with its public IP.
4. The Secrets: `secrets/kube-system/hcloud.sops.yaml` and `secrets/tenbox-server/hcloud.sops.yaml`
   hold the token of the old project; put the new one in both with `sops` and merge it first.
5. Flux ("The cluster in git: Flux"): it applies the layers; the CCM initializes the node and
   the CSI driver makes the volumes. The layer `infrastructure` waits for the autoscaler, which
   waits for its Secret: the next step.
6. `infrastructure/autoscaler/autoscaler.sh <server> 10.1.0.2`, once Flux has made its Deployment.
7. `tools/restore-server.sh <day>`: the server's database from the backup.
8. `tools/check-cluster.sh`: the autoscaler starts a worker for it (2 minutes).
9. The login sync of tenbox sends the login again
   (`systemctl --user start tenbox-login-sync.service`), and Tenport writes
   `agent-<agent id>`; then a task Job.

On the server, the volume and node watches see the volumes and nodes of the old cluster gone
and record `volume.removed` and `node.removed` for each, at the start.

## Check

`tools/check-cluster.sh` runs a pod that writes a file to a new volume, reads it back, reaches
the internet and prints its cores, then deletes the pod and the volume. Run it from your
computer with `KUBECONFIG` set. The volume costs money while it exists; the script
removes it.

## Rollback

Hetzner console or CLI: rebuild the server from the snapshot taken in step 1. Everything
k3s wrote is gone; the runners and Docker are as before.

```
hcloud server rebuild --image <snapshot id> <server>
```

## Versions

| | |
|---|---|
| k3s | v1.36.5+k3s1 (stable channel, 2026-10-21) |
| Hetzner CSI driver | v2.24.0, `infrastructure/csi/hcloud-csi.yaml` |
| Hetzner cloud-controller-manager | v1.39.2, `infrastructure/ccm/ccm-networks.yaml` |
| cluster-autoscaler | v1.36.1 |
| VictoriaMetrics single node | v1.154.1 |
| VictoriaLogs single node | v1.53.0 |
| Squid (egress proxy) | 6.14, image `ubuntu/squid:6.6-24.04_edge` |
| Fluent Bit (egress proxy, Tetragon) | 5.1.5 |
| Tetragon | chart and agent 1.8.0, runtime hook v0.9, `apps/tetragon/values.yaml` |
| kube-state-metrics | v2.20.0 |
| procs (box sidecar) | enojen/tenport commit and digest, `run/job.yaml` |
| tenbox server | enojen/tenbox commit and digest, `apps/tenbox-server/server.yaml` |
| zot (registry) | v2.1.24, `apps/registry/registry.yaml` |
| BuildKit | v0.35.1 rootless, `apps/buildkit/buildkit.yaml` |
| nginx (registry proxy of BuildKit) | 1.28 unprivileged, `apps/buildkit/buildkit.yaml` |
| kubectl on the computer | v1.36.5 |
