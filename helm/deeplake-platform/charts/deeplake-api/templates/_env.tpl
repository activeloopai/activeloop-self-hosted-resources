{{- define "deeplake-api.env" -}}
{{- $g := .Values.global -}}
{{- $v := .Values -}}
- name: ENVIRONMENT
  value: production
- name: PORT
  value: "8080"
- name: TRUSTED_PROXY_HOPS
  value: {{ include "deeplake-api.trustedProxyHops" . | quote }}
- name: LOG_LEVEL
  value: {{ $v.logLevel | quote }}
- name: LOG_FORMAT
  value: {{ $v.logFormat | quote }}
{{- with $v.quietProbes.token }}
- name: AUDIT_QUIET_PROBE_TOKEN
  valueFrom:
    secretKeyRef:
      name: {{ include "deeplake-api.quietProbeSecret" $ }}
      key: token
{{- end }}

# --- Control-plane database ---
- name: DB_HOST
  value: {{ required "global.database.host is required" $g.database.host | quote }}
- name: DB_PORT
  value: {{ $g.database.port | quote }}
- name: DB_NAME
  value: {{ $g.database.name | quote }}
- name: DB_USER
  value: {{ $g.database.user | quote }}
- name: DB_SSLMODE
  value: {{ $g.database.sslMode | quote }}

# --- pg-deeplake data plane (reached through pg-proxy) ---
- name: SHARED_DLPG_HOST
  value: {{ printf "%s-pg-proxy.%s.svc.cluster.local" (include "deeplake.fullname" .) .Release.Namespace | quote }}
- name: SHARED_DLPG_PORT
  value: "5432"
- name: SHARED_DLPG_USER
  value: "postgres"
# Same secret the pool uses, so the two can never drift apart.
- name: SHARED_DLPG_PASSWORD
  valueFrom:
    secretKeyRef:
      name: {{ required "global.secrets.dlpg is required" $g.secrets.dlpg }}
      key: password
# Required by deeplake-api. Explicit here,
# although envFrom also loads the secret, so a missing key stops the pod with
# CreateContainerConfigError instead of a crash loop.
- name: ORG_DB_ROLE_SECRET
  valueFrom:
    secretKeyRef:
      name: {{ required "global.secrets.api is required" $g.secrets.api }}
      key: ORG_DB_ROLE_SECRET
- name: SHARED_DLPG_SSLMODE
  value: {{ ternary "require" "disable" $g.dlpg.tls.enabled | quote }}

# --- Object storage ---
- name: DEEPLAKE_ROOT_PATH
  value: {{ $g.storage.rootPath | quote }}
- name: DEEPLAKE_ROOT_DIR
  value: {{ $g.storage.rootPath | quote }}
{{- include "deeplake.s3ApiEnv" . }}

# --- OIDC ---
- name: OIDC_ISSUER
  value: {{ include "deeplake.issuerUrl" . | quote }}
- name: OIDC_AUDIENCE
  value: {{ $g.auth.audience | quote }}
- name: OIDC_CLI_CLIENT_ID
  value: {{ $g.auth.cliClientId | quote }}
- name: JWT_DECODE_LEEWAY
  value: "30"
{{- if $g.auth.disableDiscovery }}
# Air-gapped: never call the discovery endpoint. Every endpoint below must be
# supplied explicitly or startup fails.
- name: OIDC_DISABLE_DISCOVERY
  value: "true"
- name: OIDC_JWKS_URL
  value: {{ required "global.auth.jwksUrl is required when discovery is disabled" $g.auth.jwksUrl | quote }}
- name: OIDC_DEVICE_AUTH_URL
  value: {{ required "global.auth.deviceAuthUrl is required when discovery is disabled" $g.auth.deviceAuthUrl | quote }}
- name: OIDC_TOKEN_URL
  value: {{ required "global.auth.tokenUrl is required when discovery is disabled" $g.auth.tokenUrl | quote }}
{{- end }}

# --- Authorization ---
- name: FGA_API_URL
  value: {{ include "deeplake.openfgaUrl" . | quote }}
- name: FGA_AUTHN_METHOD
  value: {{ ternary "api_token" "none" (ne $g.openfga.tokenSecret "") | quote }}
{{- with $g.openfga.tokenSecret }}
- name: FGA_API_TOKEN
  valueFrom:
    secretKeyRef:
      name: {{ . }}
      key: token
{{- end }}


- name: APP_BASE_URL
  value: {{ printf "http%s://%s" (ternary "s" "" $g.ingress.tls.enabled) $g.domain | quote }}
- name: CORS_ALLOW_ORIGINS
  value: {{ printf "http%s://%s" (ternary "s" "" $g.ingress.tls.enabled) $g.domain | quote }}

# --- Billing ---
- name: BILLING_ENABLED
  value: {{ $v.features.billing.enabled | quote }}

# --- Email ---
{{- if $v.features.email.enabled }}
- name: EMAIL_FROM_ADDRESS
  value: {{ $v.features.email.fromAddress | quote }}
{{- end }}

# --- Telemetry ---
- name: OTEL_ENABLED
  value: {{ $v.features.telemetry.enabled | quote }}
{{- if $v.features.telemetry.enabled }}
- name: OTEL_SERVICE_NAME
  value: "deeplake-api"
- name: OTEL_EXPORTER_TYPE
  value: "otlp"
- name: OTEL_EXPORTER_ENDPOINT
  value: {{ required "telemetry.endpoint is required when telemetry is enabled" $v.features.telemetry.endpoint | quote }}
- name: OTEL_SAMPLE_RATE
  value: {{ $v.features.telemetry.sampleRate | quote }}
{{- end }}

# --- Embedding ---
{{- if $v.embedding.url }}
- name: EMBEDDING_PROVIDER
  value: {{ $v.embedding.provider | quote }}
- name: EMBEDDING_HTTP_URL
  value: {{ $v.embedding.url | quote }}
- name: EMBEDDING_MODEL
  value: {{ $v.embedding.model | quote }}
- name: EMBEDDING_TIMEOUT
  value: {{ $v.embedding.timeout | quote }}
{{- end }}

# --- Vision / OCR ---
{{- if $v.vision.enabled }}
- name: VISION_PROVIDER
  value: {{ $v.vision.provider | quote }}
{{- with $v.vision.model }}
- name: VISION_MODEL
  value: {{ . | quote }}
{{- end }}
{{- with $v.vision.baseUrl }}
- name: VISION_BASE_URL
  value: {{ . | quote }}
{{- end }}
- name: VISION_TIMEOUT
  value: {{ $v.vision.timeout | quote }}
{{- end }}

# --- Public tables (optional read-only showcase workspace) ---
{{- if $v.publicTables.enabled }}
- name: PUBLIC_TABLES_ORG_ID
  value: {{ required "publicTables.orgId is required when public tables are enabled" $v.publicTables.orgId | quote }}
- name: PUBLIC_TABLES_WORKSPACE_ID
  value: {{ $v.publicTables.workspaceId | quote }}
- name: PUBLIC_TABLES_RATE_LIMIT_RPM
  value: {{ $v.publicTables.rateLimitRPM | quote }}
- name: PUBLIC_TABLES_QUERY_TIMEOUT
  value: {{ $v.publicTables.queryTimeout | quote }}
{{- end }}

{{- with $v.extraEnv }}
{{ toYaml . }}
{{- end }}
{{- end -}}

{{- define "deeplake-api.internalApiEnv" -}}
{{- $ia := .Values.global.internalApi -}}
# Internal API listener (pg-deeplake). See global.internalApi.
- name: INTERNAL_LISTEN_ADDR
  value: {{ printf ":%s" (include "deeplake.internalApiPort" .) | quote }}
- name: INTERNAL_API_TOKEN
  {{- include "deeplake.internalApiTokenRef" . | nindent 2 }}
- name: INTERNAL_AUTH_REQUIRED
  value: {{ $ia.authRequired | quote }}
- name: INTERNAL_ROUTES_ON_PUBLIC_PORT
  value: {{ $ia.routesOnPublicPort | default false | quote }}
{{- end -}}

{{- define "deeplake-api.fgaEnv" -}}
{{- $g := .Values.global -}}
{{- if $g.openfga.bootstrap.enabled }}
- name: FGA_STORE_ID
  valueFrom:
    secretKeyRef:
      name: {{ $g.openfga.bootstrap.secretName }}
      key: FGA_STORE_ID
- name: FGA_AUTHORIZATION_MODEL_ID
  valueFrom:
    secretKeyRef:
      name: {{ $g.openfga.bootstrap.secretName }}
      key: FGA_AUTHORIZATION_MODEL_ID
{{- end }}
{{- end -}}

{{- define "deeplake-api.trustedProxyHops" -}}
{{- $hops := toString .Values.trustedProxyHops -}}
{{- if $hops -}}
{{- if not (regexMatch "^[0-9]+$" $hops) -}}
{{- fail (printf "deeplake-api.trustedProxyHops must be a non-negative integer, got %q" $hops) -}}
{{- end -}}
{{- $hops -}}
{{- else if eq (include "deeplake.ingressClassName" .) "gce" -}}
2
{{- else -}}
1
{{- end -}}
{{- end -}}

{{/* Secret holding quietProbes.token; fails on a token under 16 chars. */}}
{{- define "deeplake-api.quietProbeSecret" -}}
{{- if lt (len .Values.quietProbes.token) 16 -}}
{{- fail "deeplake-api.quietProbes.token must be at least 16 characters" -}}
{{- end -}}
{{- include "deeplake.componentName" (dict "ctx" . "component" "api-quiet-probe") -}}
{{- end -}}
