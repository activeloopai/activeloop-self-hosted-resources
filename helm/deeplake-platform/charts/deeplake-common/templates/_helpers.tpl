
{{- define "deeplake.fullname" -}}
{{- if .Values.global.fullnameOverride -}}
{{- .Values.global.fullnameOverride | trunc 63 | trimSuffix "-" -}}
{{- else -}}
{{- .Release.Name | trunc 63 | trimSuffix "-" -}}
{{- end -}}
{{- end -}}

{{- define "deeplake.componentName" -}}
{{- printf "%s-%s" (include "deeplake.fullname" .ctx) .component | trunc 63 | trimSuffix "-" -}}
{{- end -}}

{{/* Common labels with an explicit version. Takes a dict of ctx / version. */}}
{{- define "deeplake.labelsWithVersion" -}}
helm.sh/chart: {{ printf "%s-%s" .ctx.Chart.Name .ctx.Chart.Version | replace "+" "_" | trunc 63 | trimSuffix "-" }}
app.kubernetes.io/name: deeplake
app.kubernetes.io/instance: {{ .ctx.Release.Name }}
app.kubernetes.io/version: {{ .version | quote }}
app.kubernetes.io/managed-by: {{ .ctx.Release.Service }}
app.kubernetes.io/part-of: deeplake-platform
{{- end -}}

{{/*
Labels for shared resources (Services, Ingress, RBAC, ConfigMaps, ...): the
version is the version of the chart that renders the object, as a valid label
value. Workloads use deeplake.workloadLabels instead.
*/}}
{{- define "deeplake.labels" -}}
{{- $version := .Values.global.chartVersion | default .Chart.Version | toString | replace "+" "_" | trunc 63 -}}
{{- $version = regexReplaceAll "^[^A-Za-z0-9]+|[^A-Za-z0-9]+$" (regexReplaceAll "[^A-Za-z0-9._-]" $version "-") "" -}}
{{- include "deeplake.labelsWithVersion" (dict "ctx" . "version" $version) -}}
{{- end -}}

{{/*
Product version of a workload as a valid label value, taken from the image
reference of its main container: the tag, or the first 12 hex of the digest
when the reference has no tag. At most 63 chars of [A-Za-z0-9._-], starting and
ending alphanumeric.
*/}}
{{- define "deeplake.imageVersion" -}}
{{- $ref := toString . -}}
{{- $digest := "" -}}
{{- if contains "@" $ref -}}
{{- $digest = splitList "@" $ref | last -}}
{{- $ref = splitList "@" $ref | first -}}
{{- end -}}
{{- /* A colon before the last slash is a registry port, not a tag. */ -}}
{{- $name := splitList "/" $ref | last -}}
{{- $version := "latest" -}}
{{- if contains ":" $name -}}
{{- $version = splitList ":" $name | last -}}
{{- else if $digest -}}
{{- $version = splitList ":" $digest | last | trunc 12 -}}
{{- end -}}
{{- $version = regexReplaceAll "[^A-Za-z0-9._-]" $version "-" | trunc 63 -}}
{{- regexReplaceAll "^[^A-Za-z0-9]+|[^A-Za-z0-9]+$" $version "" | default "unknown" -}}
{{- end -}}

{{/*
Labels for a workload object (Deployment, Job): the common labels, with the
version of the image it runs instead of the chart appVersion. Takes a dict of
ctx / image, where image is the main container's full image reference.
*/}}
{{- define "deeplake.workloadLabels" -}}
{{- include "deeplake.labelsWithVersion" (dict "ctx" .ctx "version" (include "deeplake.imageVersion" .image)) -}}
{{- end -}}

{{/*
Extra labels for a workload's pod template, next to deeplake.selectorLabels
(which must not change: selectors are immutable). No helm.sh/chart here, or
every chart release would roll every pod.
*/}}
{{- define "deeplake.podLabels" -}}
app.kubernetes.io/version: {{ include "deeplake.imageVersion" .image | quote }}
app.kubernetes.io/managed-by: {{ .ctx.Release.Service }}
app.kubernetes.io/part-of: deeplake-platform
{{- end -}}

{{- define "deeplake.selectorLabels" -}}
app.kubernetes.io/name: deeplake
app.kubernetes.io/instance: {{ .ctx.Release.Name }}
app.kubernetes.io/component: {{ .component }}
{{- end -}}

{{/*
Image reference from a dict of registry / repository / tag / digest.
  no digest:     [registry/]repository:tag   (tag defaults to the chart appVersion)
  digest + tag:  [registry/]repository:tag@digest
  digest only:   [registry/]repository@digest
With a digest the runtime pulls by digest; the tag is informational only.
*/}}
{{- define "deeplake.image" -}}
{{- $registry := .image.registry | default .ctx.Values.global.imageRegistry -}}
{{- $repository := .image.repository -}}
{{- if $registry -}}
{{- $repository = printf "%s/%s" $registry .image.repository -}}
{{- end -}}
{{- $digest := .image.digest | default "" -}}
{{- if $digest -}}
{{- if not (regexMatch "^[a-z0-9]+:[a-f0-9]{32,}$" $digest) -}}
{{- fail (printf "image digest for %s must look like sha256:<hex>, got %q" $repository $digest) -}}
{{- end -}}
{{- if .image.tag -}}
{{- printf "%s:%s@%s" $repository .image.tag $digest -}}
{{- else -}}
{{- printf "%s@%s" $repository $digest -}}
{{- end -}}
{{- else -}}
{{- printf "%s:%s" $repository (.image.tag | default .ctx.Chart.AppVersion) -}}
{{- end -}}
{{- end -}}

{{- define "deeplake.imagePullSecrets" -}}
{{- $secrets := .Values.global.imagePullSecrets | default list -}}
{{- if $secrets }}
imagePullSecrets:
{{- range $secrets }}
  - name: {{ . }}
{{- end }}
{{- end }}
{{- end -}}

{{- define "deeplake.serviceAccountName" -}}
{{- .Values.global.serviceAccount.name | default (printf "%s-workload" (include "deeplake.fullname" .)) -}}
{{- end -}}

{{- define "deeplake.keycloakHost" -}}
{{- $kc := .Values.global.keycloak -}}
{{- $kc.hostname | default (printf "kc.%s" .Values.global.domain) -}}
{{- end -}}

{{/* Resolved OIDC issuer; an explicit value always wins. */}}
{{- define "deeplake.issuerUrl" -}}
{{- if .Values.global.auth.issuerUrl -}}
{{- .Values.global.auth.issuerUrl -}}
{{- else if .Values.global.keycloak.enabled -}}
{{- $scheme := ternary "https" "http" .Values.global.ingress.tls.enabled -}}
{{- printf "%s://%s/realms/%s" $scheme (include "deeplake.keycloakHost" .) .Values.global.keycloak.realm -}}
{{- else -}}
{{- fail "global.auth.issuerUrl is required (or set global.keycloak.enabled=true to bundle one)" -}}
{{- end -}}
{{- end -}}

{{- define "deeplake.openfgaUrl" -}}
{{- if .Values.global.openfga.url -}}
{{- .Values.global.openfga.url -}}
{{- else -}}
{{- printf "http://%s-openfga:8080" (include "deeplake.fullname" .) -}}
{{- end -}}
{{- end -}}

{{/*
Internal API (pg-deeplake -> deeplake-api). Context: a chart context (.).
*/}}
{{- define "deeplake.internalApiPort" -}}
{{- $p := toString .Values.global.internalApi.port -}}
{{- if not (regexMatch "^[0-9]+$" $p) -}}
{{- fail (printf "global.internalApi.port must be a port number, got %q" $p) -}}
{{- end -}}
{{- if has $p (list "8080" (toString .Values.global.api.servicePort)) -}}
{{- fail "global.internalApi.port must differ from the API HTTP port (8080) and global.api.servicePort" -}}
{{- end -}}
{{- $p -}}
{{- end -}}

{{- define "deeplake.internalApiUrl" -}}
{{- printf "http://%s.%s.svc.cluster.local:%s" (include "deeplake.componentName" (dict "ctx" . "component" "api-server")) .Release.Namespace (include "deeplake.internalApiPort" .) -}}
{{- end -}}

{{/*
secretKeyRef to INTERNAL_API_TOKEN in global.secrets.api. Optional unless
global.internalApi.authRequired.
*/}}
{{- define "deeplake.internalApiTokenRef" -}}
valueFrom:
  secretKeyRef:
    name: {{ required "global.secrets.api is required" .Values.global.secrets.api }}
    key: INTERNAL_API_TOKEN
    optional: {{ not .Values.global.internalApi.authRequired }}
{{- end -}}

{{/*
Checks INTERNAL_API_TOKEN when the Secret is readable at render time (helm
install/upgrade against a cluster). helm template and dry runs without a
cluster cannot read it and skip the check; the API then fails at startup.
*/}}
{{- define "deeplake.validateInternalApi" -}}
{{- $name := required "global.secrets.api is required" .Values.global.secrets.api -}}
{{- $secret := lookup "v1" "Secret" .Release.Namespace $name -}}
{{- if $secret -}}
{{- $raw := index ($secret.data | default dict) "INTERNAL_API_TOKEN" | default "" -}}
{{- if $raw -}}
{{- if lt (len (trim (b64dec $raw))) 32 -}}
{{- fail (printf "INTERNAL_API_TOKEN in Secret %s must be at least 32 characters" $name) -}}
{{- end -}}
{{- else if .Values.global.internalApi.authRequired -}}
{{- fail (printf "global.internalApi.authRequired is true, but Secret %s has no INTERNAL_API_TOKEN (32+ characters); see docs/install.md step 3" $name) -}}
{{- end -}}
{{- end -}}
{{- end -}}
