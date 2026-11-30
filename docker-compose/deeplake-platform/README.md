# Deep Lake self-hosted stack

Single-host Docker Compose deployment of [Deeplake](http://deeplake.ai/) with:
  - [Keycloak](https://www.keycloak.org/) as identity provider, or an external
    OIDC provider of your own (`OIDC_PROVIDER=external`, see
    [External OIDC provider](#external-oidc-provider))
  - [OpenFGA](https://openfga.dev/) for authorization
  - Postgres for dependency services
  - pluggable object storage, selected with `STORAGE_TYPE`: an in-stack
    S3-compatible store ([Alarik](https://alarik.io/) or
    [Garage](https://garagehq.deuxfleurs.fr/)), or external storage on Amazon
    S3, Azure Blob Storage, or any S3-compatible endpoint
  - [Caddy](https://caddyserver.com/docs/) as the TLS-terminating reverse proxy.

`dl-stack.sh` is the installer: it generates all secrets, merges the shared
`compose/compose-base.yaml` with the overlay for the selected storage type into
`~/.local/deeplake/compose.yaml`, bootstraps the OpenFGA store and
authorization model, and then starts the stack.

First pull the `dl-stack.sh`:

```bash
curl -fsSL https://raw.githubusercontent.com/activeloopai/activeloop-self-hosted-resources/refs/heads/main/docker-compose/deeplake-platform/dl-stack.sh -o dl-stack.sh && chmod +x dl-stack.sh
```

## What gets deployed

| Service | Container | Public URL |
| --- | --- | --- |
| Deep Lake UI | `dl-deeplake-ui` | `https://app.$BASE_HOST` |
| Deep Lake API | `dl-deeplake-api` | `https://api.$BASE_HOST` |
| Deep Lake worker / setup / indexer | `dl-deeplake-*` | internal |
| Deep Lake stateless nodes | `dl-deeplake-stateless-1` … `-N` | internal |
| Keycloak (not with `OIDC_PROVIDER=external`) | `dl-keycloak` | `https://kc.$BASE_HOST` |
| OpenFGA | `dl-openfga` | `https://openfga.$BASE_HOST` |
| Object storage API (`alarik`, `garage`) | `dl-storage-api` | `https://storage-api.$BASE_HOST` |
| Object storage console (`alarik` only) | `dl-storage-ui` | `https://storage.$BASE_HOST` |
| Postgres (shared) | `dl-postgres` | internal, plus `127.0.0.1:5432` on the host |
| pg-proxy (Deep Lake PG endpoint) | `dl-pg-proxy` | internal |
| Caddy | `dl-caddy` | `:80`, `:443` |

One-shot containers: `deeplake-setup` (API database migrations) and
`migrate_openfga` (OpenFGA schema) run to completion before their dependents
start.

### Platform diagram

```mermaid
flowchart LR
  user(["Browser / SDK"])

  subgraph host["Docker host (project: dl)"]
    caddy["caddy<br/>:80 / :443"]
    ui["deeplake-ui"]
    api["deeplake-api"]
    worker["deeplake-worker"]
    setup["deeplake-setup<br/>(one-shot)"]
    kc["keycloak"]
    fga["openfga"]
    fgamig["migrate_openfga<br/>(one-shot)"]
    pg[("postgres<br/>deeplake / keycloak / openfga")]
    proxy["pg-proxy"]
    sl["deeplake-stateless-1 … N"]
    idx["deeplake-indexer"]
    s3["storage-api / storage-ui<br/>(alarik, garage only)"]
  end

  ext[("External storage<br/>S3 / Azure Blob / S3-compatible<br/>(aws, azure, external-s3)")]

  user -->|HTTPS| caddy
  caddy -->|app.| ui
  caddy -->|api.| api
  caddy -->|kc.| kc
  caddy -->|openfga.| fga
  caddy -->|"storage-api. / storage."| s3

  setup --> pg
  fgamig --> pg
  kc --> pg
  fga --> pg
  api & worker -->|metadata| pg
  api & worker -->|authz| fga
  api -->|validate JWT| kc
  api & worker -->|SQL| proxy
  proxy -->|"LOCAL_PODS, one node per org"| sl
  sl & idx -->|callback| api
  api & sl & idx -->|datasets| s3
  api & sl & idx -.->|datasets| ext
```

### Resource diagram

```mermaid
flowchart TB
  subgraph net["Compose project dl (default network)"]
    caddy["dl-caddy"] --- vcaddy[("dl_deeplake_caddy")]
    pg["dl-postgres<br/>127.0.0.1:5432"] --- vpg[("dl_deeplake_postgres")]
    idx["dl-deeplake-indexer"] --- vidx[("dl_deeplake_indexer")]
    sl1["dl-deeplake-stateless-1"] --- vsl1[("dl_deeplake_stateless")]
    sln["dl-deeplake-stateless-N"] --- vsln[("dl_deeplake_stateless_N")]
    proxy["dl-pg-proxy"]
    ui["dl-deeplake-ui"]
    api["dl-deeplake-api"]
    worker["dl-deeplake-worker"]
    setup["dl-deeplake-setup"]
    kc["dl-keycloak"]
    fga["dl-openfga"]
    fgamig["dl-migrate-openfga"]
    subgraph alarik["STORAGE_TYPE=alarik"]
      sa1["dl-storage-api"] --- va[("dl_deeplake_storage")]
      sui["dl-storage-ui"]
    end
    subgraph garage["STORAGE_TYPE=garage"]
      sa2["dl-storage-api"] --- vgm[("dl_deeplake_storage_meta")]
      sa2 --- vgd[("dl_deeplake_storage_data")]
    end
  end

  setup -->|completed| api & worker
  fgamig -->|completed| fga
  pg -->|healthy| setup & kc & fgamig
  kc -->|healthy| api & ui
  sl1 -->|healthy| proxy
```

Arrows in the resource diagram are `depends_on` ordering, not traffic.

Caddy publishes **only** 80 and 443. Postgres is additionally bound to the host
loopback (`127.0.0.1:5432`) for local `psql` access - it is not reachable off
the host. This is the shared control-plane database (Keycloak users, OpenFGA
tuples, Deep Lake metadata); do not widen that binding to `0.0.0.0`.

Data lives in named Docker volumes: `dl_deeplake_postgres`,
`dl_deeplake_indexer`, `dl_deeplake_caddy`, one per stateless node
(`dl_deeplake_stateless`, then `dl_deeplake_stateless_2` and up), plus the
object storage volumes of the selected backend - `dl_deeplake_storage` for
`alarik`, `dl_deeplake_storage_meta` and `dl_deeplake_storage_data` for
`garage`, none for the external backends.

## Storage backends

`STORAGE_TYPE` picks where Deep Lake keeps its data, and with it which overlay
in `compose/` gets applied. The stack itself lives once in
`compose/compose-base.yaml`; each backend adds a small `storage-<type>.yaml`
carrying only what is particular to it - the storage settings for the Deep Lake
containers, plus any storage service, volume and Caddy vhost of its own.
`dl-stack.sh` fetches those two files and merges them with `docker compose
config`, so a checkout is not needed - only the script itself.

Compose merges the overlay's `environment` entries into the services the base
defines. YAML anchors do not cross files, so each overlay declares its own
`x-storage-api-env` / `x-storage-env` anchors rather than reusing the base's.

### In-stack backends

`alarik` and `garage` run an S3-compatible store as part of the stack: they
publish the same S3 API at `https://storage-api.$BASE_HOST`, serve the
`deeplake-storage` bucket path-style, and are addressed with the generated
`STORAGE_ACCESS_KEY` / `STORAGE_SECRET_KEY` pair. Nothing to supply - `setup`
generates the credentials and prints them once.

| | `alarik` | `garage` |
| --- | --- | --- |
| Overlay | `compose/storage-alarik.yaml` | `compose/storage-garage.yaml` |
| Image | `ghcr.io/achtungsoftware/alarik` | `dxflrs/garage:v2.3.0` |
| Web console | yes, at `https://storage.$BASE_HOST` | none |
| Extra DNS records | `storage`, `storage-api` | `storage-api` |
| Volumes | `dl_deeplake_storage` | `dl_deeplake_storage_meta`, `dl_deeplake_storage_data` |

`garage` runs as a single node (`--single-node`, `replication_factor = 1`,
sqlite metadata engine) and creates the bucket and access key on first boot from
`GARAGE_DEFAULT_*`; restarts reuse them. Its `root_domain` is deliberately left
unset, so buckets are only reachable path-style - vhost-style addressing would
put them on `<bucket>.storage-api.$BASE_HOST`, which neither a `*.$BASE_HOST`
record nor an `http01` certificate covers.

### External backends

`aws`, `azure` and `external-s3` run no storage service at all - Deep Lake
talks to a bucket or container you already own. They need no `storage` or
`storage-api` DNS record, create no storage volumes, and `setup` only collects
the settings that reach the storage.

| | `aws` | `azure` | `external-s3` |
| --- | --- | --- | --- |
| Overlay | `compose/storage-aws.yaml` | `compose/storage-azure.yaml` | `compose/storage-external-s3.yaml` |
| Storage | an Amazon S3 bucket | an Azure Blob Storage container | any S3-compatible endpoint (MinIO, Ceph, Wasabi, ...) |
| Console | the AWS console | the Azure portal | whatever the endpoint provides |
| You must supply | `DEEPLAKE_ROOT_PATH`, `AWS_REGION`, and `AWS_ACCESS_KEY_ID` / `AWS_SECRET_ACCESS_KEY` unless the host already has S3 access | `DEEPLAKE_ROOT_PATH`, `AZURE_TENANT_ID`, `AZURE_CLIENT_ID`, `AZURE_CLIENT_SECRET` | `DEEPLAKE_ROOT_PATH`, `S3_ENDPOINT_URL`, `S3_REGION`, `S3_ACCESS_KEY`, `S3_SECRET_KEY` |

All three need storage that already exists, plus a way to reach it: an IAM
access key for `aws`, a service principal for `azure`, an access key/secret
pair for `external-s3`. `DEEPLAKE_ROOT_PATH` is the storage root in
the form the Helm chart uses, and `setup` rejects a root path whose scheme does
not match the backend:

| `STORAGE_TYPE` | `DEEPLAKE_ROOT_PATH` |
| --- | --- |
| `aws` | `s3://<bucket>/<prefix>` |
| `azure` | `az://<account>/<container>/<prefix>` |
| `external-s3` | `s3://<bucket>/<prefix>` |

For `aws` the key pair is optional. If the host is already authorized to reach
S3 - an EC2 instance profile, for instance - leave `AWS_ACCESS_KEY_ID` unset and
press enter at its prompt, and `setup` removes `AWS_ACCESS_KEY_ID` and
`AWS_SECRET_ACCESS_KEY` from the rendered compose file entirely rather than
writing them as empty strings, which would otherwise stop the AWS SDK from
looking for credentials on its own. Give the access key and the secret becomes
required. `AWS_REGION` and `DEEPLAKE_ROOT_PATH` are always required.

`external-s3` differs from `aws` only in that the endpoint is yours rather than
Amazon's, so it fills the same two environment blocks the in-stack backends
fill: `deeplake-api` reads the `S3_*` names, the `pg-deeplake` containers read
the `AWS_*` ones, and the storage root appears as both `DEEPLAKE_ROOT_PATH` and
`DEEPLAKE_ROOT_DIR`. Each pair must hold the same value - otherwise
`deeplake-api` and `pg-deeplake` would read and write different buckets - so
you give each setting once, under the name on the left, and its twin is derived
from your answer:

| you set | it fills |
| --- | --- |
| `DEEPLAKE_ROOT_PATH` | `DEEPLAKE_ROOT_PATH`, `DEEPLAKE_ROOT_DIR` |
| `S3_ENDPOINT_URL` | `S3_ENDPOINT_URL`, `AWS_ENDPOINT_URL` |
| `S3_REGION` | `S3_REGION`, `AWS_REGION` |
| `S3_ACCESS_KEY` | `S3_ACCESS_KEY_ID`, `AWS_ACCESS_KEY_ID` |
| `S3_SECRET_KEY` | `S3_SECRET_ACCESS_KEY`, `AWS_SECRET_ACCESS_KEY` |

Setting a name in the right-hand column has no effect: it is overwritten. Note
that this backend reads **no** `AWS_*` variable from your environment - the
credentials it asks for are `S3_ACCESS_KEY` and `S3_SECRET_KEY`, names nothing
else uses - so an unrelated AWS login in your shell cannot end up pointed at a
storage endpoint that is not Amazon's.

Supply the rest in `.env` or let `setup` prompt for them; the secret of each set
(`AWS_SECRET_ACCESS_KEY`, `AZURE_CLIENT_SECRET`, `S3_SECRET_KEY`) is read
without echo, and none of them are printed back at the end of `setup`. Note that
for `STORAGE_TYPE=aws` the variables are the ordinary `AWS_*` ones: if your
shell already exports them, `setup` uses those without asking. Deep Lake data
lives in your bucket or container, and `./dl-stack.sh destroy` does not touch
it - unlike `alarik` and `garage`, whose volumes it wipes.

The backend cannot be switched in place: the rendered compose file and the
object storage volumes belong to the type chosen at `setup` time.

## Stateless node count

`pg-deeplake-stateless` runs as several independent nodes, one per CPU core
less one - two cores give one node, four give three - leaving a core for
everything else on the host. `setup` detects this with `nproc` and prints the
number it settled on. Set `DEEPLAKE_STATELESS_COUNT` to override it.

A node serves one organization at a time: `pg-proxy` hands an organization a
whole node on its first connection and frees it after 15 minutes without
connections. With one node, a second organization gets "service temporarily
under high load" until the first one has been idle that long. Run one node per
organization you expect to be active at the same time. `MAX_PODS_PER_ORG=1` in
the `pg-proxy` service keeps a busy organization from taking more than one.

Each node is a service of its own (`deeplake-stateless-1`, `-2`, …) rather than
`deploy: replicas`, because each needs a stable hostname, container name and
volume of its own: `pg-proxy` addresses them individually through `LOCAL_PODS`,
which `setup` fills in as `deeplake-stateless-1:5432,deeplake-stateless-2:5432,…`.
`pg-proxy` waits only on the first node being healthy; the rest join as they
come up. Node 1 keeps the volume name `dl_deeplake_stateless` it has always
had, so an existing install does not orphan its data when it grows extra nodes.

The count is fixed into the rendered compose file at `setup` time, but
`scale` changes it afterwards without touching any other setting:

```sh
./dl-stack.sh scale 2
```

It rewrites `~/.local/deeplake/compose.yaml` - adding or removing the service
and volume blocks and updating `LOCAL_PODS` - validates the result before
replacing anything, and applies it right away if the stack is running,
recreating `pg-proxy` so it picks up the new node list. If the stack is down,
the change takes effect on the next `start`.

**Scaling down deletes the data volumes of the nodes it removes** - once their
containers are gone, `dl_deeplake_stateless_2` and up are removed with
`docker volume rm`, and scaling back up starts those nodes empty. Only volumes
the compose file listed for a node above the new count are touched, so node 1
and its `dl_deeplake_stateless` volume are never affected. A volume that is
still in use is reported and left alone rather than failing the scale.

## Startup ordering

Postgres, OpenFGA, Keycloak, `deeplake-indexer` and the `deeplake-stateless`
nodes
define healthchecks, and dependents wait on `condition: service_healthy` rather
than merely `service_started` - `deeplake-api` waits on both `deeplake-setup`
completing and `keycloak` being healthy, since it validates OIDC tokens against
the realm and is useless before Keycloak answers. The Postgres probe
deliberately connects over TCP (`pg_isready -h 127.0.0.1`): during first boot
the entrypoint runs a temporary socket-only server while `provision.sql`
creates the `deeplake` / `keycloak` / `openfga` roles and databases, so a
socket probe would report healthy before those exist. Nothing dependent starts
until that initialization has finished.

## Prerequisites

* Linux host with Docker Engine and the Compose v2 plugin, **v2.24 or newer**
  (the compose file uses inline `configs:` `content:`)
  ([engine](https://docs.docker.com/engine/install/),
  [compose](https://docs.docker.com/compose/install/linux/))
* `envsubst` (`gettext` package), `curl`, `bash` 4+, `sed`
* Ports **80** and **443** free on the host
* A domain you control (`BASE_HOST`) with DNS records pointing at this host for:
  `app`, `api`, `kc`, `openfga`, plus `storage-api` (`alarik`, `garage`) and
  `storage` (`alarik`) - see [Storage backends](#storage-backends)
* For `STORAGE_TYPE=aws`, `azure` or `external-s3`: an existing
  bucket/container and credentials that can read and write it
  - a wildcard `*.$BASE_HOST` A record is easiest
* TLS, one of:
  * **`http01`** - port 80 reachable from the internet; Caddy issues and renews
    certificates automatically via Let's Encrypt
  * **`from_file`** - you supply a certificate and key valid for `*.$BASE_HOST`
* **Pull credentials for `quay.io/activeloopai`** - see below

Most images are public, but the Deep Lake images are hosted in private Quay
repositories and will not pull without authentication:

| Repository | Services it backs |
| --- | --- |
| `quay.io/activeloopai/deeplake-ui` | `deeplake-ui` |
| `quay.io/activeloopai/deeplake-api` | `deeplake-api`, `deeplake-worker`, `deeplake-setup` |

Request credentials from Activeloop before you begin - installation cannot
proceed without them.

## Install

### 1. Authenticate to the registry

```sh
docker login quay.io
```

Do this first. Stack uses the private `deeplake-api` and `deeplake-ui` images, so
without a valid login it will fail.

The login is stored per-user in `~/.docker/config.json`. Run it as the **same
user that runs `dl-stack.sh`** - a login as your own account does not help if
the stack is later started by `root` or by a systemd unit.

### 2. Configure

Edit `.env` (it is `export`-prefixed, so it must be *sourced*, not passed as a
Compose env file):

```sh
export BASE_HOST=example.com
export STORAGE_TYPE=alarik    # storage backend: alarik | garage | aws | azure | external-s3
export DEEPLAKE_STATELESS_COUNT=  # stateless nodes; default: cpu cores - 1

# required when STORAGE_TYPE=aws, ignored otherwise
export DEEPLAKE_ROOT_PATH=    # s3://<bucket>/<prefix>
export AWS_REGION=
# leave the key pair empty when the host itself can already reach S3
export AWS_ACCESS_KEY_ID=
export AWS_SECRET_ACCESS_KEY=

# required when STORAGE_TYPE=azure, ignored otherwise
export DEEPLAKE_ROOT_PATH=    # az://<account>/<container>/<prefix>
export AZURE_TENANT_ID=
export AZURE_CLIENT_ID=
export AZURE_CLIENT_SECRET=

# required when STORAGE_TYPE=external-s3, ignored otherwise
export DEEPLAKE_ROOT_PATH=    # s3://<bucket>/<prefix>
export S3_ENDPOINT_URL=       # https://<host>
export S3_REGION=
export S3_ACCESS_KEY=
export S3_SECRET_KEY=

# identity provider: keycloak (default, bundled) | external
export OIDC_PROVIDER=keycloak
# required when OIDC_PROVIDER=external, ignored otherwise
export OIDC_ISSUER=           # exactly the iss claim of the provider's access tokens
export OIDC_UI_CLIENT_ID=     # public client for the ui
# optional when OIDC_PROVIDER=external, see External OIDC provider
export OIDC_AUDIENCE=         # default: https://api.$BASE_HOST
export OIDC_CLI_CLIENT_ID=    # empty: no cli login
export OIDC_RESOURCE=
export OIDC_SCOPE=
export OIDC_REQUIRE_EMAIL=    # true | false
export OIDC_ALLOWED_CLIENTS=  # comma separated, ui and cli clients are added

export TLS_METHOD=http01      # or: from_file
export TLS_CERT_PATH=         # required when TLS_METHOD=from_file
export TLS_KEY_PATH=          # required when TLS_METHOD=from_file

# optional, passed to deeplake-api for the 'query with AI' ui feature
export OPENAI_API_KEY=
```

Any variable you leave empty is prompted for interactively during `setup`;
`STORAGE_TYPE` is offered as a numbered menu (see
[Storage backends](#storage-backends)). An unsupported `STORAGE_TYPE`, or
no selection at all when there is no TTY, aborts `setup`.

`OPENAI_API_KEY` is optional and only reaches `deeplake-api`, where it powers
the **query with AI** feature of the UI. When it is set, `setup` asks whether to
use it; when it is not, `setup` asks whether you want to enter one. Without a
TTY a key from the environment is used as is and a missing one is skipped.

> **Do not run `docker compose` against the files in the `compose/`
> directory.** They are templates, and neither half is a usable file on its own. Compose would auto-load `.env` and fill in
> `BASE_HOST`, but every generated secret resolves to an **empty string** and the
> OpenFGA store/model placeholders stay unsubstituted - bringing up a Postgres
> with blank passwords. Only `dl-stack.sh` renders it correctly, and the rendered
> copy at `~/.local/deeplake/compose.yaml` is the one to point `docker compose`
> at.

### 3. Run setup

```sh
source .env
./dl-stack.sh setup
```

`setup` will:

1. verify prerequisites;
2. resolve the storage type from `STORAGE_TYPE`, or prompt for it;
3. generate every password, access key and signing key (20–64 random chars),
   including the ones specific to the selected storage type, and prompt for any
   storage settings it expects you to provide (`aws`, `azure`, `external-s3`);
   resolve the identity provider from `OIDC_PROVIDER` (asks when unset and a
   TTY is attached, otherwise `keycloak`) and, for `external`, take the
   `OIDC_*` settings from the environment or prompt for them;
4. merge `compose/compose-base.yaml` with `compose/storage-$STORAGE_TYPE.yaml`
   → `~/.local/deeplake/compose.yaml` with all values substituted, adjusting
   the Caddy TLS config for the chosen `TLS_METHOD`. With
   `OIDC_PROVIDER=external` the Keycloak service, its database, its Caddy
   route and every dependency on it are left out;
5. start OpenFGA and Caddy, wait up to 5 minutes for
   `https://openfga.$BASE_HOST/healthz`;
6. create the `deeplake` OpenFGA store and push the authorization model, writing
   both IDs back into the rendered compose file;
7. run `deeplake-setup` (database migrations), then bring the stack down;
8. print the storage and Keycloak admin credentials (with an external
   provider: the issuer, client ids and the redirect URI to register).

`./dl-stack.sh creds` prints them again at any time, reading them back from
`~/.local/deeplake/compose.yaml`.

If store or model creation fails, `setup` runs `destroy --force` (no prompt) and
exits - fix DNS/TLS and start over.

`setup` refuses to run if `~/.local/deeplake/compose.yaml` already exists; see
[Upgrading and re-running setup](#upgrading-and-re-running-setup).

### 4. Start

```sh
./dl-stack.sh start
```

Then open `https://app.$BASE_HOST`. Self-registration is enabled on the
`deeplake` Keycloak realm, so the first user can sign up from the login page.
To create users from the command line instead, see [Adding users](#adding-users).
With an external provider, users sign in with whatever accounts the provider
allows.

> **Security note.** Emails are not verified by default. Anyone who can reach
> `https://kc.$BASE_HOST` can sign up with any unused email address, and a
> pending invite is granted to the first account that signs in with the invited
> address, up to organization admin. If the host is reachable by people you do
> not trust:
>
> * turn self-registration off after you create the first user: admin console at
>   `https://kc.$BASE_HOST/admin` -> realm `deeplake` -> Realm settings ->
>   Login -> User registration; or restrict network access to the host;
> * or create the user before inviting them, which is what `add-user --org` does.
>
> Turning it off does not remove accounts that already registered: review
> users, members and pending invites.

### External OIDC provider

`OIDC_PROVIDER=external` runs the stack without Keycloak and validates tokens
issued by your own OIDC provider (WorkOS, Okta, Entra ID, Auth0, an existing
Keycloak, ...). The choice is made once, at `setup`; switching later means
`destroy` and a new `setup`.

Register at the provider before running `setup`:

- a **public** client for the UI: authorization code with PKCE, redirect URI
  `https://app.$BASE_HOST/auth/callback`, post-logout redirect URI
  `https://app.$BASE_HOST`, web origin `https://app.$BASE_HOST`;
- optionally a client for `deeplake` CLI login with the device authorization
  grant (`OIDC_CLI_CLIENT_ID`);
- access tokens that are JWTs signed with a key from the issuer's JWKS, with
  `iss` equal to `OIDC_ISSUER`, `aud` containing `OIDC_AUDIENCE`, and an
  `email` claim.

| Variable | Required | Effect |
| --- | --- | --- |
| `OIDC_ISSUER` | yes | Issuer URL; discovery is read from `$OIDC_ISSUER/.well-known/openid-configuration` |
| `OIDC_UI_CLIENT_ID` | yes | UI client id (`OIDC_CLIENT_ID` of `deeplake-ui`) |
| `OIDC_AUDIENCE` | no | Audience `deeplake-api` requires, default `https://api.$BASE_HOST` |
| `OIDC_CLI_CLIENT_ID` | no | CLI client id; empty turns CLI login off |
| `OIDC_RESOURCE` | no | RFC 8707 `resource` the UI sends on authorize, token and refresh requests. WorkOS AuthKit only sets `aud` when asked this way: set it to the audience |
| `OIDC_SCOPE` | no | UI scopes, default `openid profile email` |
| `OIDC_REQUIRE_EMAIL` | no | `true` rejects tokens without an `email` claim (401 `TOKEN_EMAIL_MISSING`) instead of registering a synthetic address |
| `OIDC_ALLOWED_CLIENTS` | no | Accept tokens only from these clients (`azp`, or `client_id`). The UI and CLI client ids are always added. Set it when the provider issues tokens with the same issuer and audience to other apps, e.g. WorkOS with dynamic client registration on |

Each value is read from the environment when set and asked for otherwise; with
no TTY a missing `OIDC_ISSUER` or `OIDC_UI_CLIENT_ID`, or any value that fails
validation, aborts `setup`.
`keycloak-reconcile` and `add-user` refuse to run on such a stack: users and
clients are managed at the provider.

WorkOS AuthKit specifics: its access tokens carry no `aud` unless the UI sends
`OIDC_RESOURCE`, and no `email` unless a WorkOS JWT template adds `email` and
`email_verified` (hence `OIDC_REQUIRE_EMAIL=true`, so a missing template fails
loudly). With dynamic client registration on, any registered client can obtain
tokens with the same issuer and audience, so either turn it off or set
`OIDC_ALLOWED_CLIENTS`. Check one real access token before going live: `iss`
equals `OIDC_ISSUER`, `aud` contains `OIDC_AUDIENCE`, `email` is present, and
the client id is in `azp` or `client_id`. CLI device login against WorkOS is
untested.

```sh
# WorkOS AuthKit example
export OIDC_PROVIDER=external
export OIDC_ISSUER=https://<subdomain>.authkit.app
export OIDC_UI_CLIENT_ID=client_...
export OIDC_RESOURCE=https://api.$BASE_HOST
export OIDC_REQUIRE_EMAIL=true
export OIDC_ALLOWED_CLIENTS=client_...
./dl-stack.sh setup
```

## Commands

| Command | Effect |
| --- | --- |
| `./dl-stack.sh setup` | Generate config and initialize OpenFGA + databases |
| `./dl-stack.sh start [SERVICE...]` | Start the stack (runs `setup` first if not configured). With service names, `compose up -d` only those services and their dependencies |
| `./dl-stack.sh stop [SERVICE...]` | Stop the stack (`compose down`, volumes kept). With service names, `compose stop` only those containers; the rest of the stack keeps running |
| `./dl-stack.sh restart [SERVICE...]` | `stop` then `start`: recreates the containers, so edits to the rendered compose file and freshly pulled images take effect. With service names, only those services are bounced, e.g. `./dl-stack.sh restart deeplake-api` |
| `./dl-stack.sh status [SERVICE...]` | One line per service with its container state, health and uptime. Services with no container show as `absent`. Exits 1 unless every service is running and healthy (or a one-shot job that exited 0), so it works as a readiness probe |
| `./dl-stack.sh creds` | Print the credentials and endpoints `setup` printed at the end (Keycloak admin or external issuer, storage, OpenAI key status), read back from the rendered compose file. Works whether or not the stack is running |
| `./dl-stack.sh add-user --email EMAIL [OPTIONS]` | Create a login in the `deeplake` Keycloak realm and optionally invite it to an organization. Keycloak must be running; bundled Keycloak only. See [Adding users](#adding-users) |
| `./dl-stack.sh scale N` | Run N `deeplake-stateless` nodes; applies immediately if the stack is up. Scaling **down deletes** the removed nodes' volumes |
| `./dl-stack.sh set-tag SERVICE TAG` | Point one service at a different image tag in the rendered compose file, e.g. `./dl-stack.sh set-tag pg-proxy 1.2.3`. If the service is running it is recreated on the new image right away (pulled if needed), otherwise the tag applies on the next `start`. Naming any `deeplake-stateless-N` or `deeplake-indexer` retags all of them together, since they must run the same image |
| `./dl-stack.sh upgrade-fga` | Write the OpenFGA authorization model this script ships to the existing store, replace the model id in the rendered compose file and recreate the running services that read it (`deeplake-api`, `deeplake-worker`). Idempotent: does nothing when the model is already current. `start` runs it automatically when the model is stale |
| `./dl-stack.sh keycloak-reconcile` | Apply the Keycloak realm settings this script ships to the running realm, which the realm import skips once the realm exists. Today: the `identity-provider` claim mapper. Bundled Keycloak only. Idempotent: creates what is missing, replaces what differs, otherwise changes nothing. `start` runs it too. See [SSO users and the identity_provider claim](#sso-users-and-the-identity_provider-claim) |
| `./dl-stack.sh destroy` | `compose down -v` - **deletes all data** - and removes the rendered config. Prompts for confirmation |
| `./dl-stack.sh pull` | Pull the images the stack runs. Recreating the containers on them is `start`'s job |
| `./dl-stack.sh destroy --force` | Same, without the prompt. For CI/automation |
| `./dl-stack.sh completion bash\|zsh` | Print a completion script for that shell to stdout. Nothing is installed; see below |

With no TTY (CI, systemd, piped stdin) a bare `destroy` declines and exits
without removing anything; use `--force` when you mean it.

### Shell completion

`completion` only prints the script, so you choose where it goes. It completes
the commands, the service names for `start`/`stop`/`restart`/`status`/`set-tag` (read from the
rendered compose file, no docker call), the options of `add-user` and the
values of its `--role`, `--force` for `destroy` and the shell for `completion`.

```bash
# bash: load it in the current shell, or add the same line to ~/.bashrc
source <(./dl-stack.sh completion bash)
# bash: or let bash-completion load it on demand
./dl-stack.sh completion bash > ~/.local/share/bash-completion/completions/dl-stack.sh

# zsh: load it in the current shell, or add the same line to ~/.zshrc after compinit
source <(./dl-stack.sh completion zsh)
# zsh: or install it as a function file on $fpath, the file name must be _dl_stack
./dl-stack.sh completion zsh > ~/.zsh/completions/_dl_stack
```

The completion is registered for `dl-stack.sh` and `dl-stack`, which both
shells also apply when the script is invoked by path (`./dl-stack.sh`,
`/opt/deeplake/dl-stack.sh`).

### Adding users

`add-user` creates a user in the stack's Keycloak realm with Keycloak's admin
CLI (`kcadm.sh` inside `dl-keycloak`), signed in as the bootstrap admin from the
rendered compose file. No SMTP is needed and no Keycloak setting is changed.

```sh
# a login only; prints a generated password that must be changed on first login
./dl-stack.sh add-user --email jane@example.com --first-name Jane --last-name Doe

# a login plus organization access
export DEEPLAKE_API_TOKEN=...   # an org admin's token, from Settings -> API tokens in the UI
./dl-stack.sh add-user --email jane@example.com --first-name Jane --last-name Doe \
  --org 3f1c0d9e-0000-0000-0000-000000000000 --role writer \
  --workspace analytics --workspace ml:viewer
```

| Option | Meaning |
| --- | --- |
| `--email EMAIL` | Required. Stored lowercased and marked verified |
| `--username NAME` | Login name, defaults to the email |
| `--first-name NAME`, `--last-name NAME` | The realm requires both, so without them Keycloak asks for them on the first login |
| `--password PASSWORD` | Omit it to get a random 20 character password, printed once. A value given here is visible in the host's process list |
| `--temporary` / `--no-temporary` | Whether the password must be changed on the first login. `--temporary` is the default |
| `--org ORG_ID` | Invite the user to this organization (its UUID) |
| `--role viewer\|writer\|admin` | The organization role, default `viewer` |
| `--workspace ID[:viewer\|writer\|admin]` | Repeatable. A workspace role, defaulting to `--role` |
| `--token TOKEN` | An organization admin's API token. `DEEPLAKE_API_TOKEN` works too and keeps the token out of the process list |

Step by step, it:

1. validates every option before touching anything;
2. reads the realm (from `OIDC_ISSUER`), the base host, the API URL and the
   Keycloak admin password from `~/.local/deeplake/compose.yaml`;
3. fails if a user with that username or email already exists - nothing is
   updated;
4. creates the user, enabled, with the email verified and the password set.
   The Keycloak admin password and the user's password are passed through the
   environment and stdin, never on a command line;
5. with `--org`, calls `POST https://api.$BASE_HOST/organizations/<org>/members/invite`
   with the token. If the invite fails the Keycloak user is kept, the command
   prints the `curl` call to retry the invite and exits 1;
6. prints the login URL, the username, the generated password (if any) and the
   organization and workspace grants.

Limitations:

* Deeplake only learns about the user on their first sign-in, which is also
  when the invite is applied - until then they do not show up as a member.
* The invite always grants an organization role, so a user added with `--org`
  is at least an organization viewer. "Workspace only" access can be set in the
  UI after their first sign-in.
* A workspace `admin` grant makes the user an organization admin, since the
  authorization model has no admin role on a single workspace.

## Where state lives

* `~/.local/deeplake/compose.yaml` - the rendered compose file. **This is the
  only copy of your generated secrets and of the OpenFGA store/model IDs.**
  `setup` creates it `chmod 600`. Back it up; treat it as a secret.
* Docker volumes listed above hold Postgres, object storage and Deep Lake state.
  Nothing in this repo backs them up - if the host is lost, so are all users,
  authorization tuples and datasets. Snapshot them yourself.

## Upgrading and re-running setup

`setup` refuses to run when `~/.local/deeplake/compose.yaml` already exists,
exiting with a warning rather than touching it. To genuinely reinitialize, run
`./dl-stack.sh destroy` first - which wipes all data - and then `setup` again.
To change a setting without losing data, edit the rendered file (`~/.local/deeplake/compose.yaml`) directly and
`./dl-stack.sh start`.

To pick up new image tags without losing data:

```sh
docker login quay.io   # if the cached credentials have expired
./dl-stack.sh pull
./dl-stack.sh start
```

**The authorization model must be upgraded before a `deeplake-api` that needs a
newer one** (per-workspace roles need the `workspace` relations `admin`,
`writer` and `viewer`); the new API fails every workspace request against the
old model. A newer `dl-stack.sh` carries the newer model, so after downloading
it, in this order:

```sh
./dl-stack.sh upgrade-fga   # model first: new model version in the store, id swapped in compose.yaml
./dl-stack.sh pull
./dl-stack.sh start         # then the new API
```

`upgrade-fga` only adds a model version: existing tuples stay valid and the old
API keeps working on it, so it is safe to run first. `start` also runs it when
it finds the model stale, so `pull` + `start` with a new script is enough;
run `upgrade-fga` explicitly to control the timing. The "already current" check
uses `~/.local/deeplake/.openfga-model`.

**Keycloak realm settings are applied by `start`.** Keycloak imports the realm
only when it does not exist yet, so settings added to the realm after your
`setup` never reach it through the import. `start` (with no service names, or
with `keycloak`) runs `keycloak-reconcile` after the containers are up and
brings them in; see
[SSO users and the identity_provider claim](#sso-users-and-the-identity_provider-claim).

To move a single service to a specific tag:

```sh
./dl-stack.sh set-tag pg-proxy 1.2.3
```

## SSO users and the identity_provider claim

The UI tells users who signed in through an identity provider (Google, a
corporate SSO brokered by Keycloak) from password users by the
`identity_provider` claim, and shows "Change password" only to password users.
The realm emits the claim from a User Session Note mapper named
`identity-provider` on the `deeplake-ui` and `deeplake-cli` clients; Keycloak
sets the note on brokered logins only. Stacks set up before the mapper was added
do not have it, so every user looks like a password user.

**Existing stacks**: download the new `dl-stack.sh`, then

```sh
./dl-stack.sh start                # or: ./dl-stack.sh keycloak-reconcile, with keycloak running
```

Expect `[INFO] keycloak: deeplake-ui: created mapper identity-provider` and the
same for `deeplake-cli`; later runs print `up to date`. Users get the claim at
their next login. The rendered `~/.local/deeplake/compose.yaml` keeps the old
realm JSON; that is fine, since Keycloak no longer reads it once the realm
exists.

`keycloak-reconcile` signs in as the bootstrap admin `admin` with
`KC_BOOTSTRAP_ADMIN_PASSWORD` from the rendered compose file, and waits up to 3
minutes for Keycloak. When it cannot apply the mapper (Keycloak too slow, the
admin removed or its password changed) `start` prints an `[ERROR]` but still
completes, since the stack itself is up.

**By hand**, in the admin console at `https://kc.$BASE_HOST/admin`: realm
`deeplake` → Clients → `deeplake-ui` → Client scopes → `deeplake-ui-dedicated`
→ Add mapper → By configuration → User Session Note. Name `identity-provider`,
User Session Note `identity_provider`, Token Claim Name `identity_provider`,
Claim JSON Type `String`, ID token, access token, userinfo and introspection on.
Repeat for `deeplake-cli`. Or from the host, with an admin's password:

```sh
docker exec -i -e KC_CLI_PASSWORD dl-keycloak bash -c '
K=/opt/keycloak/bin/kcadm.sh; C="--config /tmp/kcadm.config"
$K config credentials $C --server http://localhost:8080 --realm master --user admin
for CLIENT in deeplake-ui deeplake-cli; do
  ID=$($K get clients $C -r deeplake -q clientId=$CLIENT --fields id --format csv --noquotes)
  $K create clients/$ID/protocol-mappers/models $C -r deeplake \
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

with `KC_CLI_PASSWORD` exported in your shell (`read -rs KC_CLI_PASSWORD;
export KC_CLI_PASSWORD`; `./dl-stack.sh creds` shows it), so the password is on
no command line.

**Limitation: Keycloak still lets an SSO user set a local password.** The claim
only drives the UI. The account console (`https://kc.$BASE_HOST/realms/deeplake/account`)
and `kc_action=UPDATE_PASSWORD` stay open to every user, and a password set
there signs in without the identity provider, bypassing its MFA and
offboarding. Keycloak 26.7 has no setting that forbids local credentials for
brokered users: disabling the Update Password required action removes it for
password users too, and no built-in flow condition detects an identity-provider
link. Where this matters, one approach (test it against your own flows): give
every identity provider a Hardcoded Role mapper (say `sso-only`), and add a
conditional sub-flow to the browser and direct grant flows, after the password
step, that denies access with `Condition - user role` = `sso-only` →
`Deny access`. Also disable the user in Keycloak, not only in the identity
provider, when offboarding.

## Troubleshooting

* **`unauthorized`, `access to the requested resource is not authorized`, or
  `manifest unknown` when pulling** - you are not logged in to `quay.io`, the
  credentials have expired, or they lack access to the private Deep Lake
  repositories. Re-run `docker login quay.io` as the user that runs the stack
  and verify with
  `docker pull quay.io/activeloopai/deeplake-api:setup-self-hosted`.
* **`openfga not ready after 5m`** - DNS for `openfga.$BASE_HOST` doesn't resolve
  to this host, port 80/443 is blocked, or ACME issuance failed. Check
  `docker logs dl-caddy`.
* **Certificate errors with `TLS_METHOD=from_file`** - the certificate must cover
  every subdomain (`*.$BASE_HOST`); the paths are mounted into Caddy as
  `/certs/fullchain.pem` and `/certs/privkey.pem`.
* **A service is stuck starting** - `./dl-stack.sh status` shows the state and
  health of every service. Anything still `starting` well past its
  `start_period`, or flipping to `unhealthy`, is blocking everything that
  depends on it; `docker inspect --format '{{json .State.Health}}' <container>`
  shows the last probe output.
* **`start` prints `the keycloak realm settings were not applied`** - Keycloak was
  not ready within 3 minutes, or rejected the admin login. The stack still runs;
  check `./dl-stack.sh status keycloak`, then run `./dl-stack.sh keycloak-reconcile`,
  or apply the mapper by hand (see
  [SSO users and the identity_provider claim](#sso-users-and-the-identity_provider-claim)).
* **Logs** - `docker compose -f ~/.local/deeplake/compose.yaml logs -f <service>`.
* **Login works but the API rejects tokens** - confirm `BASE_HOST` matches the
  hostname you're actually browsing; the realm's audience mapper and redirect
  URIs are baked in at setup time from `BASE_HOST`.

