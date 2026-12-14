# Try guide of Tenyard

Tenyard has no service to start. Its Try reads the live cluster and shows what a PR would change
there. It changes nothing and does not pause Flux.

## Rules

- Run only these `kubectl` verbs: `diff`, `get`, `api-resources`, and `apply` with
  `--dry-run=server`. Never run `apply` without `--dry-run=server`, and never run `delete`, `patch`,
  `scale`, `annotate`, `label`, `edit`, `replace`, `create` or `rollout`.
- Never run `flux suspend`, `flux resume` or `flux reconcile`.
- Never print a Secret. `kubectl get secret` is not allowed, and a Secret in a diff stays unread.
- When `kubectl` does not answer (a timeout or a refused connection), `kubectl` reaches the API only
  from the allowed IP. Stop the Try with that reason: call `tenbox try done` with
  `--error "kubectl does not reach the cluster"`. Do not report a pass.

## Commands

Run them in the task worktree that the prompt names. The tools are in `.tools/bin`.

Build the objects of a layer as `tools/check-manifests.sh` does:

    .tools/bin/kustomize build clusters/tenyard/apps > /tmp/apps.yaml

The layers are `clusters/tenyard/cluster`, `clusters/tenyard/infrastructure` and
`clusters/tenyard/apps`. Build the layer that holds the changed file (`git diff --name-only
origin/main`).

What would change. Flux owns the fields, so a diff with no `--force-conflicts` stops with a
conflict; the flag only changes the diff, not the cluster. The diff also shows the lines where
the live cluster is behind `main` (`generation`, an image that a merged PR changed): read only the
lines of the PR. Exit code 1 means a difference, not an error; an exit code above 1 is an error:

    kubectl diff --server-side --force-conflicts -f /tmp/apps.yaml

Whether the API server takes the objects:

    kubectl apply --dry-run=server -f /tmp/apps.yaml 2>&1 | cut -c1-300

A refusal prints the whole object; `cut` keeps the first 300 characters of each line, enough to read
`Error from server (Invalid)`.

What Flux would prune: an object that the base of the PR has and the PR does not build. Build the
layer on the base (`git archive origin/main clusters | tar -x -C /tmp/base`, then `kustomize build` in it), list the kind, namespace and
name that only the base has, then read each live:

    kubectl get <kind> <name> -n <namespace>

## Trial change

A scenario that needs a change the PR does not have makes it in a copy, never in the worktree:
`git archive HEAD clusters | tar -x -C /tmp/trial`, edit the copy, then build and run the commands
on it. Use the same way for a base copy (`git archive origin/main`).

## Scenarios

A scenario names the change that the output must show, for example: "the diff shows the
Deployment tenport gets the env TENPORT_TASK_ARCHIVE_BUCKET", "kubectl get finds the ConfigMap
that the PR removes", "the dry run refuses the field `spec.bogus` of a Deployment". A scenario
passes when the expected line is in the output.
