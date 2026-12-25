# CrowdSec rollout

The `namespaced-apps` ApplicationSet deploys this directory on merge to `main`.
Node agents process Envoy access logs
with `crowdsecurity/cri-logs` and `yanis-kouidri/envoy`. The Local API (LAPI)
stores decisions and configuration on Ceph and uses CrowdSec's community API
with the chart defaults. Both bouncers cache decisions for opted-in routes.
AppSec inspects request URLs and headers for every CrowdSec-protected host.
Only `preview.cguertin.dev` also forwards request bodies.

Both Helm charts use `valuesInline` in `kustomization.yaml`. KSOPS supplies the
LAPI secret, agent registration token and shared bouncer key. Keep these stable
across syncs. The ingress policies allow agents and bouncers to reach LAPI,
Envoy proxies to reach the bouncer, and Prometheus to scrape all five services.
After a node reboot, the agent init container retries LAPI registration until
LAPI is ready; check its logs if an agent remains in init.

## Grafana

The monitoring application provisions the [CrowdSec dashboard](https://monitoring.k8s.cguertin.dev/d/crowdsec/crowdsec).
Use the existing Grafana login. No CrowdSec Console enrollment key is needed.

Check parser throughput, active decisions, both bouncer connections and requests by action.
Use `cscli` for administration.

All panels use Prometheus through the existing ServiceMonitors. An active ban
is a decision, not necessarily a blocked request. Compare the bouncers' cache
sizes per replica rather than summing them. For individual IPs, expiration
times and event details, use `cscli decisions list` and `cscli alerts inspect
<alert-id>` on LAPI; these fields are not Prometheus labels.

### Threat intelligence

`resources/exporter.yml` runs one AMD64 [CrowdSec exporter](https://github.com/trensetim/prometheus-crowdsec-exporter).
Its init container registers the pod as a separate LAPI machine using the existing
registration token. Only the generated machine credentials are shared with the
exporter, in a memory-backed volume. Grafana continues to use Prometheus.

The three Prometheus replicas scrape cumulative counters, since per-event samples
are consumed by the first scrape. Exporter totals include retained alerts loaded
at startup and can change on restart. The map uses country centroids. Host and
path breakdowns use the first recorded event per alert, not every HTTP request.
Update `exporter-rules.yml` when adding hostnames; unlisted hosts and path
segments are grouped as `other`. Raw URLs, individual IPs and expiration times
are excluded. Check `crowdsec_up{service="crowdsec-exporter"}` on each replica
after sync; it should be 1 even when there are no alerts.

## Verify detection after sync

```sh
kubectl -n crowdsec get pods -o wide
kubectl -n crowdsec get pvc,svc,servicemonitor
kubectl -n envoy-gateway-system get pods -l app.kubernetes.io/component=proxy -o wide
kubectl -n crowdsec exec deploy/crowdsec-lapi -- cscli machines list
kubectl -n crowdsec exec deploy/crowdsec-lapi -- cscli bouncers list
kubectl -n crowdsec exec deploy/crowdsec-lapi -- cscli alerts list
kubectl -n crowdsec exec deploy/crowdsec-lapi -- cscli decisions list
```

For each node running an Envoy proxy, check the corresponding agent:

```sh
kubectl -n crowdsec exec <agent-pod> -- cscli metrics
```

Confirm acquisition and parser counters increase with traffic. Idle agents on
nodes without proxies are expected. Compare the parsed source IP with a known
external client's address. The Envoy parser uses `downstream_remote_address`.
Check that both bouncer pods sync successfully and all five ServiceMonitors
have healthy targets. Review alerts for false positives before expanding coverage.

The local `cguertin/jellyfin-primary-artwork-404` parser whitelist discards only
`GET`/`404` Envoy access-log events for `/Items/.../Images/Primary` on
`jellyfin.media.cguertin.dev` before log scenarios run. Other Jellyfin paths,
statuses, and hosts remain subject to normal detection; AppSec inspection is
unchanged. Keep the hostname in this exception aligned with the Jellyfin route
if it changes.

## IP enforcement

Ship the `crowdsec` ReferenceGrant update first. Wait for Argo CD to sync it
before shipping policies in other applications. Confirm the grant permits
`SecurityPolicy` references from each opted-in namespace to `crowdsec-envoy-bouncer`
only. Check each policy for `Accepted=True`:

```sh
kubectl -n crowdsec describe referencegrant
kubectl get securitypolicies.gateway.envoyproxy.io -A -o custom-columns='NAMESPACE:.metadata.namespace,POLICY:.metadata.name,REASON:.status.ancestors[*].conditions[*].reason'
```

`blog-crowdsec` covers `cguertin.dev` and `blog-preview-crowdsec` covers
`preview.cguertin.dev`. `educs-crowdsec` covers
`erabliereducoeursucre.com` (including `/api`) and `api.erabliereducoeursucre.com`.
The `www` route only redirects to the protected site.

| Namespace | Additional protected hosts | Separate auth routes |
| --- | --- | --- |
| argocd | `gitops.k8s.cguertin.dev` | — |
| home-assistant | `ha.cguertin.dev` | — |
| immich | `photos.cguertin.dev` | `immich-login` |
| kube-system | `auth.k8s.cguertin.dev` | — |
| mediaplatform | `jellyfin.media.cguertin.dev`, `wizarr.media.cguertin.dev` | `jellyfin-login`, `wizarr-login` |
| monitoring | `monitoring.k8s.cguertin.dev` | — |
| obsidianls | `obsidianls.cguertin.dev` | `obsidianls-auth` |
| paperless | `classeur.cguertin.dev` | `paperless-login` |

Check normal traffic, then use an approved short-lived decision for a dedicated
external test IP. Confirm each opted-in host denies that client and recovers after
expiry and cache refresh. `failOpen`
allows requests on authorization errors; it does not override explicit bans.

## AppSec WAF

Sync `crowdsec` first. The two AppSec pods register with LAPI and accept
inspection requests only from the Envoy bouncers on port 7422. The bouncers
use their existing API key. IP checks run first. An AppSec error or a 2s
timeout fails open for inspection.

One listener merges two configs. `crowdsecurity/appsec-default` runs the
virtual patches (`vpatch-*`) and the generic rules in-band: a match denies the
current request. `crowdsecurity/crs` runs the OWASP Core Rule Set out-of-band:
matches only raise alerts and never deny a request.

Only the `crowdsecurity/appsec-vpatch` scenario is enabled. It bans an IP
(through `progressive_ip_remediation`) when that IP trips two distinct in-band
rules within 60s; vpatch and generic rules both count. `appsec-native`,
`appsec-generic-test` and `crowdsec-appsec-outofband` stay disabled through
`DISABLE_SCENARIOS`, so CRS matches never create bans. The
`appsec_crs_observe_only` profile sits ahead of the other profiles and drops
alerts whose scenario starts with `crowdsecurity/crs`. If that name stops
matching, CRS alerts fall through to the 4h progressive ban. Existing
access-log detection can still produce shared IP bans.

`cscli hub list` reports the three AppSec collections as tainted because of the
disabled scenarios. This is expected; do not force-upgrade to clear it.

```sh
kubectl -n crowdsec get deploy crowdsec-appsec crowdsec-envoy-bouncer
kubectl -n crowdsec exec deploy/crowdsec-appsec -- cscli appsec-configs list
kubectl -n crowdsec exec deploy/crowdsec-appsec -- cscli appsec-rules list
kubectl -n crowdsec exec deploy/crowdsec-appsec -- cscli scenarios list | grep appsec
kubectl -n blog describe securitypolicy blog-preview-crowdsec
```

After `blog` syncs, verify both policies are accepted. The preview policy
forwards bodies up to 64 KiB. Envoy rejects larger bodies with HTTP 413 even
when `failOpen` is true. Production policies omit `bodyToExtAuth`: rules that
require body content, including most of CRS, cannot inspect it there. Verify
an Immich upload over 64 KiB, Jellyfin playback and Home Assistant WebSocket
connectivity after the rollout. Compare
`sum(cs_appsec_reqs_total{namespace="crowdsec"})` before and after normal
traffic and a scrape. Unmatched hosts can increment the bouncer's allow
counter without an inspection. Review the dashboard's AppSec panels, check
that `bouncer_waf_errors_total` stays flat, and keep AppSec pod memory below
its 1Gi limit: an OOMKill silently disables inspection.

Review CRS alerts with `cscli alerts list` on LAPI, grouped by rule and host,
before relying on them. Do not switch a host to blocking CRS
(`crowdsecurity/appsec-crs-inband`) without exclusions for Immich, Jellyfin
and Home Assistant.

To pause inspection for one host, remove it from `config.waf.routes` but keep
its IP policy. **An empty routes list inspects every host using the bouncer.**
To stop AppSec bans, add `crowdsecurity/appsec-vpatch` back to
`DISABLE_SCENARIOS`; existing decisions expire on their own or can be removed
with `cscli decisions delete --scenario crowdsecurity/appsec-vpatch`. To drop
CRS, remove `crowdsecurity/crs` from `appsec_configs`. To roll back entirely,
set `config.waf.enabled: false` and remove `bodyToExtAuth` from the preview
policy. Disable the AppSec deployment only after the bouncers stop sending
requests.

## Expand or roll back

Verify `blog-preview-cguertin-dev` is the only preview route before relying on
its policy. Check Argo CD login, Grafana login and the OAuth callback after sync.

The policy on `auth.k8s.cguertin.dev` covers the public OAuth endpoint. Calls
from other routes to the internal OAuth2 Proxy Service do not traverse that
HTTPRoute. Envoy Gateway 1.10.1 permits only one HTTP or gRPC `extAuth` backend
type per policy. A gateway policy is overridden by route policies by default;
merging does not chain the two checks. Keep those routes on fail-closed OAuth
until a separate authorization layer can enforce both checks. Test anonymous,
authenticated, banned and dependency-outage cases before migrating them.

To roll back, revert the route policy change first. Confirm traffic recovers
before removing unused grants. Detection can continue independently.

[CrowdSec Envoy guide](https://docs.crowdsec.net/u/bouncers/envoy/) ·
[Envoy parser](https://github.com/crowdsecurity/hub/blob/master/parsers/s01-parse/yanis-kouidri/envoy-logs.yaml)
