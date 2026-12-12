# deeplake-platform

Helm chart for self-hosted Deep Lake. Installs the control-plane API, the web
UI, and the pg-deeplake data plane into a customer's own Kubernetes cluster.

Azure/AKS is the primary target; AWS/EKS and GCP/GKE share the same chart via
`global.cloud`. `global.cloud: s3` targets any other cluster whose object
storage is an S3-compatible endpoint with a static key (Ceph RGW, MinIO, NRP
Nautilus); see `values-s3.yaml`.

## Layout

```
deeplake-platform/
├── Chart.yaml              # chart version IS the platform release
├── values.yaml             # the customer-facing contract (everything is under `global`)
├── values-azure.yaml       # per-cloud overlays
├── values-aws.yaml
├── values-gcp.yaml
├── values-s3.yaml          # S3-compatible endpoint + static key (Ceph, MinIO, NRP)
├── docs/install.md         # setup guide: prerequisites, install, verify
└── charts/
    ├── deeplake-common/    # library chart — shared helpers, renders nothing
    ├── deeplake-api/       # api-server, api-worker, migration hook
    ├── deeplake-ui/        # Next.js UI + runtime config
    └── dlpg/               # pg-proxy, stateless pool, indexer
```

## What gets deployed

Names below assume release name `dl` (`<release>-<component>`). Everything is
`ClusterIP`; traffic enters only through the Ingress, plus `pg-proxy` if you
set `dlpg.proxy.service.type: LoadBalancer`.

### Always installed

| Workload | Kind | Image | Replicas | Service | Storage |
| --- | --- | --- | --- | --- | --- |
| `dl-ui` | Deployment | `activeloopai/deeplake-ui` | 2 | `dl-ui:80` | - |
| `dl-api-server` | Deployment | `activeloopai/deeplake-api` (`server-*`) | 2 | `dl-api-server:80` | `emptyDir` /tmp |
| `dl-api-worker` | Deployment | `activeloopai/deeplake-api` (`worker-*`) | 1 | - | `emptyDir` /tmp |
| `dl-pg-proxy` | Deployment | `activeloopai/pg-proxy` | 2 | `dl-pg-proxy:5432,8080` | - |
| `dl-pool` | Deployment | `activeloopai/pg-deeplake-stateless` | managed by `pg-proxy` | - (pods addressed directly) | `emptyDir` pgdata |
| `dl-indexer` | Deployment | `activeloopai/pg-deeplake-stateless` | 1 | - | `emptyDir` pgdata |
| `dl-migrate` | Job (hook) | `activeloopai/deeplake-api` (`setup-*`) | - | - | - |
| `dl-fga-bootstrap` | Job (hook) | `curl/curl` | - | - | writes `deeplake-openfga-ids` Secret |

Supporting objects: Ingress `dl` (`<domain>` → `dl-ui`, `api.<domain>` →
`dl-api-server`, `kc.<domain>` → `dl-keycloak` when bundled), ServiceAccount
`dl-workload` (workload identity, shared by API and dlpg pods), ServiceAccount
+ Role `dl-pg-proxy` (patch pods/deployments, leases for leader election),
ServiceAccount + Role `dl-fga-bootstrap` (get/create/patch Secrets, patch the
two API Deployments), ConfigMap `dl-keycloak-realm` (when
`global.auth.provider: oidc`).

`dl-migrate` runs `pre-install,pre-upgrade` against an external database, and
`post-install,post-upgrade` when the bundled Postgres is enabled (it cannot
exist before the release). `dl-fga-bootstrap` runs `post-install,pre-upgrade`.

### Optional, off by default

| Toggle | Adds |
| --- | --- |
| `global.postgres.enabled` | Deployment + Service `dl-postgres` (`postgres:18`), PVC `dl-postgres` (32Gi), ConfigMap `dl-postgres-init` (creates `deeplake`, `keycloak`, `openfga` DBs) |
| `global.keycloak.enabled` | Deployment + Service `dl-keycloak` (`keycloak:26.7.0`, 1 replica), Ingress rule for `kc.<domain>` |
| `global.openfga.enabled` | Deployment + Service `dl-openfga` (`openfga:v1.8.5`, `migrate` init container) |
| `ingress-nginx.enabled` | the `ingress-nginx` 4.12.1 subchart |
| `dlpg.pool.canary.enabled` | Deployment `dl-pool-canary` (Activeloop-internal) |
| `dlpg.pgPilot.enabled` | Role/RoleBinding `pg-pilot` for in-place pod resize (K8s ≥ 1.33) |
| `*.serviceMonitor` / `dlpg.metrics.podMonitor` | Prometheus Operator `ServiceMonitor` / `PodMonitor` |
| `deeplake-api.quietProbes.token` | Secret `dl-api-quiet-probe`; kubelet probes and the API `ServiceMonitor` send the token, so their `/health`, `/ready`, `/metrics` requests are not written to the API audit/access logs (16+ chars, e.g. `openssl rand -hex 24`) |

### Not managed by the chart

You provide these; the chart only references them:

- Object storage bucket/container at `global.storage.rootPath`, and the cloud
  identity (or static S3 key) that can read and write it.
- Secrets `global.secrets.api`, `global.secrets.dlpg`, Keycloak admin, OpenFGA
  token, image pull secret, TLS secret.
- Control-plane Postgres, OIDC provider and OpenFGA when the bundled ones are off.
- DNS records and the ingress controller / cert-manager.

### Resource diagram

```mermaid
flowchart LR
  subgraph ns["Namespace (release: dl)"]
    ing["Ingress dl"]

    subgraph ui["deeplake-ui"]
      uiD["Deployment dl-ui"] --- uiS["Service dl-ui"]
    end

    subgraph api["deeplake-api"]
      apiD["Deployment dl-api-server"] --- apiS["Service dl-api-server"]
      wrkD["Deployment dl-api-worker"]
      migJ["Job dl-migrate (hook)"]
    end

    subgraph dlpg["dlpg"]
      pxD["Deployment dl-pg-proxy"] --- pxS["Service dl-pg-proxy"]
      pxSA["SA + Role dl-pg-proxy"] -.-> pxD
      poolD["Deployment dl-pool"]
      idxD["Deployment dl-indexer"]
    end

    subgraph opt["Optional (global.*.enabled)"]
      kcD["Deployment dl-keycloak"] --- kcS["Service dl-keycloak"]
      fgaD["Deployment dl-openfga"] --- fgaS["Service dl-openfga"]
      pgD["Deployment dl-postgres"] --- pgS["Service dl-postgres"]
      pgD --- pvc[("PVC dl-postgres")]
    end

    fgaJ["Job dl-fga-bootstrap (hook)"] -->|writes| fgaSec[/"Secret deeplake-openfga-ids"/]
    realm[/"ConfigMap dl-keycloak-realm"/] -.-> kcD
    wsa["SA dl-workload"] -.-> apiD & wrkD & poolD & idxD

    ing --> uiS & apiS & kcS
    pxD -->|scales| poolD
    fgaJ -->|restarts| apiD & wrkD
    fgaSec -.-> apiD & wrkD
  end
```

### Platform diagram

```mermaid
flowchart LR
  user(["Browser"])
  sdk(["SDK / psql client"])

  subgraph k8s["Kubernetes cluster"]
    ing["Ingress"]
    ui["deeplake-ui"]
    api["api-server"]
    worker["api-worker"]
    proxy["pg-proxy"]
    pool["pool<br/>pg-deeplake-stateless × N"]
    idx["indexer"]
    kc["Keycloak*"]
    fga["OpenFGA*"]
    pg[("Postgres*<br/>deeplake / keycloak / openfga")]
  end

  obj[("Object storage<br/>Azure Blob / S3 / GCS / S3-compatible")]
  idp(["External OIDC provider<br/>(when Keycloak is off)"])

  user -->|HTTPS| ing
  ing -->|"domain"| ui
  ing -->|"api.domain"| api
  ing -->|"kc.domain"| kc
  user -. OIDC login .-> kc
  user -. OIDC login .-> idp

  api & worker -->|metadata| pg
  api & worker -->|authz checks| fga
  api -->|validate JWT| kc
  api & worker -->|SQL| proxy
  sdk -->|"Postgres wire<br/>(LoadBalancer, optional)"| proxy
  proxy -->|"one pod per org"| pool
  pool & idx -->|callback| api
  pool & idx & api -->|datasets| obj
  kc --> pg
  fga --> pg
```

`*` bundled only when `global.<name>.enabled: true`; otherwise external.

## Install

Full walkthrough in [docs/install.md](docs/install.md) — object storage,
workload identity, secrets, DNS, and a verification checklist. Once the
prerequisites are in place:

```bash
helm install deeplake oci://quay.io/activeloopai/charts/deeplake-platform \
  --version 0.3.3 \
  --namespace deeplake --create-namespace \
  -f values-azure.yaml \
  -f my-values.yaml
```

The chart pulls anonymously. `deeplake-api` and `deeplake-ui` are private images, so you also
need a pull secret — `global.imagePullSecrets` — created from credentials we
issue you. Everything else (`deeplake-ui`, `pg-deeplake-stateless`, `pg-proxy`)
pulls anonymously too.

Workload identity is the step to get right: a missing or mismatched federated
credential makes `pg_deeplake` abort the Postgres backend on the first
storage-touching statement, rather than returning an error. With
`global.cloud: s3` there is no identity to federate: the pods read a static key
from the Secret named in `global.storage.s3.credentialsSecret`.

KeyCloak realm ConfigMap renders whether or not Keycloak is bundled, so a installation
running it's own Keycloak can import the same realm:

```bash
kubectl get cm <release>-keycloak-realm -o jsonpath='{.data.realm\.json}' > realm.json
# then: admin console -> Create realm -> Browse -> realm.json
```

Import happens once, at first startup, and skips a realm that already exists —
edit clients in the admin console after that, not by reinstalling. Settings the
platform depends on are the exception: with the bundled Keycloak, a
`post-install`/`post-upgrade` Job applies them to the live realm (see Notes).

**The chart never creates a secret.** You supply Secret names via
`global.secrets.*`. Generate them yourself or sync them with External Secrets
Operator from Key Vault / Secrets Manager.

## Notes

- **Client IPs in API logs depend on `deeplake-api.trustedProxyHops`.** It is
  the number of HTTP proxies in front of the API that append to
  `X-Forwarded-For`, counted as layers, not replicas. The default follows the
  ingress class: 2 for `gce`, 1 otherwise. Add 1 for each L7 proxy or CDN in
  front of the ingress. With an L4 load balancer in front of an in-cluster
  controller (ingress-nginx, AKS app routing), the controller sees the client
  IP only when its Service uses `externalTrafficPolicy: Local` or PROXY
  protocol; otherwise logs show node IPs.
- **`deeplake-api-secrets` needs `ORG_DB_ROLE_SECRET`** (32+ chars).
  Without it the API pods stay in `CreateContainerConfigError`. Add it
  before upgrading; see [docs/install.md](docs/install.md#3-secrets).
- **`deeplake-api-secrets` needs `INTERNAL_API_TOKEN`** (32+ chars) for the
  internal API between pg-deeplake and deeplake-api (port 8081,
  `global.internalApi.authRequired: true` by default). Without it the API and
  pg-deeplake pods stay in `CreateContainerConfigError`. Add it before
  upgrading; see [docs/install.md](docs/install.md#internal-api-token).
- **"Ask AI" query suggestion needs `OPENAI_API_KEY`.** Not set by the chart;
  the endpoint 404s without it. Billing endpoints 404 by design.
- **The OpenFGA model ships with the chart and is applied on every upgrade.**
  `deeplake-api` checks the `workspace` relations `admin`, `writer`, `viewer`
  and `blocked`; a store still on the older model fails every workspace request.
  The bootstrap Job runs as a `pre-upgrade` (and `post-install`) hook, so on
  `helm upgrade` the current model is written to the existing store and its id
  patched into the `global.openfga.bootstrap.secretName` Secret *before* new
  API pods start. Writing a model only adds to the store: existing tuples stay
  valid and the previous API keeps working on it. The Job skips the write when
  the Secret's `FGA_MODEL_SHA256` already matches the shipped model. Pods read
  the id at start, so when the Job writes a new model it also restarts the API
  server and worker Deployments (it patches a pod-template annotation; RBAC is
  limited to get/patch on those two Deployments). On an upgrade that also
  changes the API image this can roll the pods once before Helm rolls them again.
- **SSO users are told apart by the `identity_provider` claim.** The UI reads
  it (`global.auth.oidc.idpClaim`, passed as `OIDC_IDP_CLAIM`) to decide
  whether a user signed in with a password or through an identity provider,
  and shows "Change password" only to password users. The realm emits it from
  a User Session Note mapper (`identity-provider`) on the UI and CLI clients;
  Keycloak sets the note on brokered logins only. Realms imported by chart
  0.1.3 or older lack the mapper, so every user looks like a password user.
  - **Existing installs get it with `helm upgrade`.** Realm import skips an
    existing realm, so the `<release>-keycloak-reconcile` Job (a
    `post-install`/`post-upgrade` hook, on when `global.keycloak.enabled`,
    `importRealm` and `reconcileRealm` are all true) logs in as the admin from
    `global.keycloak.adminSecret` and creates the mapper on each client, or
    replaces it when it differs; reruns change nothing. It waits up to 10
    minutes for Keycloak, which restarts on this upgrade because the realm
    ConfigMap changed. If that admin no longer exists in Keycloak the Job fails
    and so does the upgrade: fix the Secret, or set
    `global.keycloak.reconcileRealm=false` and apply the mapper by hand.
  - **By hand** (own Keycloak, `importRealm: false`, or the Job disabled):
    admin console → realm → Clients → `deeplake-ui` → Client scopes →
    `deeplake-ui-dedicated` → Add mapper → By configuration → User Session
    Note. Name `identity-provider`, User Session Note `identity_provider`,
    Token Claim Name `identity_provider`, Claim JSON Type `String`, ID token,
    access token, userinfo and introspection on. Repeat for `deeplake-cli`. Or,
    against the bundled Keycloak:

    ```bash
    kubectl -n $NS exec -i deploy/$RELEASE-keycloak -- bash -c '
    K=/opt/keycloak/bin/kcadm.sh; C="--config /tmp/kcadm.config"; REALM=deeplake
    $K config credentials $C --server http://localhost:8080 --realm master \
      --user "$KC_BOOTSTRAP_ADMIN_USERNAME" --password "$KC_BOOTSTRAP_ADMIN_PASSWORD"
    for CLIENT in deeplake-ui deeplake-cli; do
      ID=$($K get clients $C -r $REALM -q clientId=$CLIENT --fields id --format csv --noquotes)
      $K create clients/$ID/protocol-mappers/models $C -r $REALM \
        -s name=identity-provider -s protocol=openid-connect \
        -s protocolMapper=oidc-usersessionmodel-note-mapper \
        -s "config.\"user.session.note\"=identity_provider" \
        -s "config.\"claim.name\"=identity_provider" \
        -s "config.\"jsonType.label\"=String" \
        -s "config.\"id.token.claim\"=true" \
        -s "config.\"access.token.claim\"=true" \
        -s "config.\"userinfo.token.claim\"=true" \
        -s "config.\"introspection.token.claim\"=true"
    done
    rm -f /tmp/kcadm.config'
    ```

    Change the realm and client names if yours differ. Users pick the claim up
    at their next login.
  - **Limitation: Keycloak still lets an SSO user set a local password.** The
    claim only drives the UI. The account console
    (`/realms/<realm>/account`) and `kc_action=UPDATE_PASSWORD` stay open to
    every user, and a password set there signs in without the identity
    provider, bypassing its MFA and offboarding. Keycloak 26.7 has no setting
    that forbids local credentials for brokered users: disabling the Update
    Password required action removes it for password users too, and no
    built-in flow condition detects an identity-provider link. Where this
    matters, one approach (test it against your own flows): give every
    identity provider a Hardcoded Role mapper (say
    `sso-only`), and add a conditional sub-flow to the browser and direct
    grant flows, after the password step, that denies access with
    `Condition - user role` = `sso-only` → `Deny access`. The chart does not
    do this because it does not own your identity providers or flows. Also
    disable the user in Keycloak, not only in the identity provider, when
    offboarding.
- **`dlpg.pgPilot` requires Kubernetes ≥ 1.33** with `InPlacePodVerticalScaling`
  for the `pods/resize` subresource. Off by default; verify before enabling.
- **The device grant always shows an approval page.** `consentRequired` is false
  on both clients, but Keycloak still renders a confirm step for the device flow
  — the user is approving the device, not the client's scopes. `hivemind` users
  see it after login. This is correct OAuth behaviour, not a misconfiguration.
- **Bundled Keycloak runs a single replica.** Clustering it means configuring
  jgroups discovery; `keycloak.replicas > 1` is not wired up.
- **Users need first and last name.** Keycloak forces an "Update Account
  Information" step otherwise, which stalls the device flow. Self-registration
  collects both; users created through the admin API must set them too.
- **Self-registration is on and emails are not verified by default.** With
  `registrationAllowed: true` and `forceEmailVerified: true`, anyone who can
  reach Keycloak can sign up with any unused email address, and a pending
  invite is granted to the first account that signs in with the invited
  address, up to organization admin. If Keycloak is reachable by people you do
  not trust:
  - set `global.keycloak.registrationAllowed: false` before the first install,
    or restrict network access to Keycloak;
  - or create the user in Keycloak before inviting them.

  On an existing install turn it off by hand: admin console -> realm ->
  Realm settings -> Login -> User registration. Realm import skips an existing
  realm, so changing the value has no effect there. This does not remove
  accounts that already registered: review users, members and pending invites.
  With your own identity provider, apply the same rule there.
- **Pool sizing needs review per customer.** Requests are 2Gi/0.5cpu but limits
  are 32Gi/8cpu, and the tail genuinely reaches it. Nodes must be able to
  schedule a pod at the limit.

- **Workloads are labelled with the version they run.** Every Deployment and
  Job, and its pod template, carries `app.kubernetes.io/version` taken from the
  image tag of its main container (`server-v0.57.0-0e69433`, `26.7.0`, ...;
  the first 12 hex of the digest when an image is referenced by digest only):
  `kubectl get deploy,pods -L app.kubernetes.io/version`. Services, Ingress,
  ServiceAccounts, RBAC, ConfigMaps and other shared objects carry the platform
  chart version instead (`global.chartVersion`, kept equal to `Chart.yaml` by
  the release workflow), in the subcharts too. Selectors are unchanged. Pod
  templates gained labels, so **the first upgrade to a chart version with this
  change rolls every pod once**, including the pg-deeplake pool; after that a
  pod only rolls when its own image or config changes.

The chart has no remote dependencies and renders with no network access.

## Releasing

Maintainers only. Releases are cut by the
[`release-deeplake-platform`](../../.github/workflows/release-deeplake-platform.yaml)
workflow, always from `main`. One run:

1. For each selected app, resolves the digest its moving tag points at right
   now, finds the version tag that carries the same digest, and writes
   repository, version tag and digest into the subchart `values.yaml`. The
   moving tag itself never reaches the chart. Which apps exist, their images,
   moving tags and version-tag patterns come from the
   [release config](#release-config).
2. Bumps `version` in `Chart.yaml` and `global.chartVersion` in `values.yaml`
   (`appVersion` is left alone), and the
   `--version` in the install snippets of this file and `docs/install.md`.
3. Fails if that chart version already exists on quay.io or as a git tag.
4. Lints and renders the chart (`test/example-values.yaml`, plus each
   `values-*.yaml` on top of it) and checks every pinned image renders by digest.
5. Commits to `main` and tags `deeplake-platform-<version>` in one atomic push.
6. Pushes the chart to `oci://quay.io/activeloopai/charts`. The component /
   moving tag / version tag / digest table goes to the job summary; the commit
   and the annotated tag message list the same pins.

### Inputs

| Input | Type | Default | Effect |
| --- | --- | --- | --- |
| `version-upgrade` | `major` \| `minor` \| `patch` | `patch` | Which part of the chart version to bump. |
| `update-deeplake-ui` | boolean | `false` | Pin `activeloopai/deeplake-ui` to the digest of `self-hosted`. |
| `update-deeplake-api` | boolean | `false` | Pin `activeloopai/deeplake-api` to the digests of `server-self-hosted`, `worker-self-hosted` and `setup-self-hosted`. |
| `update-pg-proxy` | boolean | `false` | Pin `activeloopai/pg-proxy` to the digest of `latest`. |
| `update-pg-deeplake` | boolean | `false` | Pin `activeloopai/pg-deeplake-stateless` to the digest of `18`. |
| `dry-run` | boolean | `false` | Stop after packaging: nothing is committed, tagged, pushed or released. See [Dry run](#dry-run). |

The images and tags in this table are the current contents of the release
config; the config is authoritative.

With no app selected the run is a version-bump-only release. An app that is
not selected keeps whatever pin it already has.

The digest is whatever the moving tag points at when the job runs, not when it
was queued.

The images carry no version labels, so the version is looked up in the
registry: the workflow lists the repository's tags, keeps those matching the
pin's `versionTagPattern`, and takes the one whose digest equals the moving
tag's (newest first, in parallel; under a minute for all four apps). If no
version tag has that digest the release fails: the build behind the moving tag
must also be pushed under a version tag. If several do, the highest by version
sort is used and the others are logged.

The three `deeplake-api` tags are resolved one after another, and with
`sameVersion: true` their versions must be identical. A release that runs
while a `deeplake-api` build is still publishing its tags fails with "moving
tags are from different builds" instead of shipping a mixed set; run it again
once the build is done.

Outputs (for callers): `version` (`0.1.5`) and `tag` (`deeplake-platform-0.1.5`).
In a dry run they are the planned values; the tag does not exist.

### Release config

[`.github/release/deeplake-platform.yaml`](../../.github/release/deeplake-platform.yaml)
is the source of truth for what the workflow releases. It sits outside the
chart directory, so it is not packaged.

```yaml
chart:
  path: helm/deeplake-platform               # chart directory
  ociRepository: quay.io/activeloopai/charts # where the chart is pushed
apps:
  deeplake-ui:
    input: update-deeplake-ui                # workflow input that selects the app
    registry: quay.io
    repository: activeloopai/deeplake-ui
    pins:                                    # one per image reference in the chart
      - tag: self-hosted                     # moving tag to resolve
        # which tags are version tags; the capture group is the version
        versionTagPattern: '^(v[0-9]+\.[0-9]+\.[0-9]+-[0-9a-f]+)$'
        values: charts/deeplake-ui/values.yaml   # relative to chart.path
        repositoryPath: .image.repository    # existing keys the workflow rewrites
        tagPath: .image.tag
        digestPath: .image.digest
```

`deeplake-api` has three pins (server, worker, setup), each with its own tag,
pattern and tag/digest keys, and `sameVersion: true` at app level: the version
captured for the three pins must be the same. An optional `name` per pin
labels its row in the job summary table.

To change a moving tag or an image repository, edit this file; the next
release that selects the app writes the new values into the chart. Rules the
workflow enforces on every run, whether or not an app is selected:

- Every workflow input is claimed by exactly one app, and an app cannot name
  an input the workflow does not have. Inputs are static, so a new app also
  needs a new input in the workflow file (both triggers) and in its
  `Load release config` step.
- `registry` must equal `global.imageRegistry` in the chart's `values.yaml`,
  and that must be the registry of `chart.ociRepository`. The chart has one
  registry for all images and the workflow logs in to one.
- `values` must exist and the three paths must be existing scalar keys in it.
  The workflow rewrites keys in place and never adds them.
- `versionTagPattern` is a bash extended regex, anchored with `^` and `$`, with
  exactly one capture group, and must not match the moving tag. Keep
  per-architecture tags (`server-amd64-v...`, `...-linux-amd64`) out of it:
  they have a different digest and would only slow the lookup down.

`docker-compose/` is not covered by this workflow or the config.

### Dry run

Set `dry-run` to run everything up to and including `helm package` — config
validation, the "already released" check, digest resolution, file edits, lint
and render — and then stop. Nothing is committed, tagged or pushed to
quay.io. The job summary is headed "DRY RUN" and shows the planned version,
the image pin table and the chart diff; the packaged chart and the diff are
attached to the run as an artifact (kept 7 days).

A dry run needs the same secrets as a release, because it pulls manifests from
quay.io and checks out with the GitHub App token.

A manual dry run may be started from any branch, and then tests that branch:
its workflow file, release config and chart. Use this to try a change to any
of them from a pull request:

```bash
gh workflow run release-deeplake-platform.yaml \
  --repo activeloopai/activeloop-self-hosted-resources --ref my-branch \
  -f dry-run=true -f update-deeplake-ui=true
```

GitHub only offers `workflow_dispatch` for workflows that exist on the default
branch, so this works once the workflow is on `main`. Real releases are refused
from any ref but `main`. Called from another repository, a dry run always uses
`main`.

### Run manually

Actions -> "Release deeplake-platform chart" -> Run workflow (branch `main`), or:

```bash
gh workflow run release-deeplake-platform.yaml \
  --repo activeloopai/activeloop-self-hosted-resources --ref main \
  -f version-upgrade=patch -f update-deeplake-api=true
```

### Call from another repository

```yaml
jobs:
  build:
    # ... builds and pushes deeplake-ui:self-hosted ...

  release-chart:
    needs: build
    uses: activeloopai/activeloop-self-hosted-resources/.github/workflows/release-deeplake-platform.yaml@main
    with:
      version-upgrade: patch
      update-deeplake-ui: true
      # Optional. Empty or omitted: the CICD_APP_CLIENT_ID variable is used.
      # app-client-id: ${{ vars.CICD_APP_CLIENT_ID }}
    secrets:
      OP_SERVICE_ACCOUNT_TOKEN: ${{ secrets.OP_SERVICE_ACCOUNT_TOKEN }}
      CICD_APP_PRIVATE_KEY: ${{ secrets.CICD_APP_PRIVATE_KEY }}
```

Pass the two secrets explicitly instead of `secrets: inherit`. `inherit` hands
this workflow every secret the calling repository can read; it needs two.

The calling job needs no extra `permissions:`; the default read-only
`GITHUB_TOKEN` is enough, because it is never used to write.

`CICD_APP_PRIVATE_KEY` is mandatory. In a called workflow `GITHUB_TOKEN`
belongs to the calling repository and cannot push to this one, so the workflow
mints a GitHub App installation token, scoped to this repository and to
`contents: write`, and checks out, commits and pushes with it.

The App's client ID is read from the `CICD_APP_CLIENT_ID` variable. A called
workflow may resolve `vars` in the calling repository's context, so do not
rely on a value set only on this repository: make it an organization variable
visible to the caller, or pass `app-client-id` explicitly. The input wins when
both are set.

Runs are queued per calling repository only. Two repositories releasing at the
same moment are not serialized: the slower one fails at the push (step 5,
nothing published yet) and has to be re-run.

### Required secrets and variables

| Name | Kind | Used for | Needed |
| --- | --- | --- | --- |
| `OP_SERVICE_ACCOUNT_TOKEN` | secret | 1Password service account that can read `op://GitHub Actions/registry-creds/quay/QUAY_USERNAME` and `.../QUAY_PASSWORD`. That quay.io account must be able to pull the four component images and push `activeloopai/charts/deeplake-platform`. | Always |
| `CICD_APP_PRIVATE_KEY` | secret | Private key of the CI/CD GitHub App. Its installation token checks out, commits, and pushes `main` and the tag. | Always, manual and dry runs included. There is no `GITHUB_TOKEN` fallback. |
| `CICD_APP_CLIENT_ID` | variable | Client ID of the same App (not a secret). | Always, unless a caller passes the `app-client-id` input. |

The two secrets and the variable must be visible to this repository (for
manual runs) and to every calling repository.

The GitHub App must be installed on this repository with the Repository
permission **Contents: read & write**. The workflow asks for a token limited to
this repository and to that permission, so other repositories or permissions
the App has are not exposed to the job. Commits are authored and pushed as the
App's bot user, `<app-slug>[bot]`.

If `main` becomes a protected branch (or gets a ruleset), add the App to the
bypass list, or the release push is rejected.

### Recovering a partial release

Everything up to the push in step 5 is local, so a failure before it publishes
nothing: fix the cause and run again.

After that push, the commit and tag are on `main`. If the chart push then
fails, do **not** re-run the workflow — it would cut the
next version. Finish the release from the tag instead, with the same Helm
major version the workflow pins (`HELM_VERSION`):

```bash
TAG=deeplake-platform-0.1.5   # the tag from the failed run

git fetch origin --tags && git checkout "$TAG"
helm registry login quay.io
helm package helm/deeplake-platform --destination /tmp/chart
helm push "/tmp/chart/$TAG.tgz" oci://quay.io/activeloopai/charts
```

`helm push` of an existing version overwrites the tag on quay.io, so check
first that it is really missing
(`skopeo list-tags docker://quay.io/activeloopai/charts/deeplake-platform`).
