# CrowdSec rollout

The `namespaced-apps` ApplicationSet deploys this directory on merge to `main`.
Node agents process Envoy access logs
with `crowdsecurity/cri-logs` and `yanis-kouidri/envoy`. The Local API (LAPI)
stores decisions and configuration on Ceph and uses CrowdSec's community API
with the chart defaults. Both bouncers cache decisions for opted-in routes.
AppSec is disabled.

Both Helm charts use `valuesInline` in `kustomization.yaml`. KSOPS supplies the
LAPI secret, agent registration token and shared bouncer key. Keep these stable
across syncs. The ingress policies allow agents and bouncers to reach LAPI,
Envoy proxies to reach the bouncer, and Prometheus to scrape all three services.

## Grafana

The monitoring application provisions the [CrowdSec dashboard](https://monitoring.k8s.cguertin.dev/d/crowdsec/crowdsec).
Use the existing Grafana login. No CrowdSec Console enrollment key is needed.

Check parser throughput, active decisions, both bouncer connections and requests by action.
Use `cscli` for administration.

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
Check that both bouncer pods sync successfully and all three ServiceMonitors
have healthy targets. Review alerts for false positives before expanding coverage.

## IP enforcement

Ship the `crowdsec` ReferenceGrant update first. Wait for Argo CD to sync it
before shipping policies in other applications. Confirm the grant permits
`SecurityPolicy` references from each opted-in namespace to `crowdsec-envoy-bouncer`
only. Check each policy for `Accepted=True`:

```sh
kubectl -n crowdsec describe referencegrant
kubectl get securitypolicies.gateway.envoyproxy.io -A -o custom-columns='NAMESPACE:.metadata.namespace,POLICY:.metadata.name,REASON:.status.ancestors[*].conditions[*].reason'
```

`blog-crowdsec` covers `cguertin.dev`. `educs-crowdsec` covers
`erabliereducoeursucre.com` (including `/api`) and `api.erabliereducoeursucre.com`.
The `www` route only redirects to the protected site.

| Namespace | Additional protected hosts | Separate auth routes |
| --- | --- | --- |
| home-assistant | `ha.cguertin.dev` | — |
| immich | `photos.cguertin.dev` | `immich-login` |
| mediaplatform | `jellyfin.media.cguertin.dev`, `wizarr.media.cguertin.dev` | `jellyfin-login`, `wizarr-login` |
| obsidianls | `obsidianls.cguertin.dev` | `obsidianls-auth` |
| paperless | `classeur.cguertin.dev` | `paperless-login` |

Check normal traffic, then use an approved short-lived decision for a dedicated
external test IP. Confirm each opted-in host denies that client and recovers after
expiry and cache refresh. `failOpen`
allows requests on authorization errors; it does not override explicit bans.

## Expand or roll back

Resolve `RouteRulesOverlap` between `blog-preview-cguertin-dev` and
`blog-preview-preview-cguertin-dev` before adding preview.
For other apps, grant the namespace first and opt in individual routes. Preserve
existing OAuth2 Proxy `extAuth` policies until authorization composition is tested.

To roll back, revert the route policy change first. Confirm traffic recovers
before removing unused grants. Detection can continue independently.

[CrowdSec Envoy guide](https://docs.crowdsec.net/u/bouncers/envoy/) ·
[Envoy parser](https://github.com/crowdsecurity/hub/blob/master/parsers/s01-parse/yanis-kouidri/envoy-logs.yaml)
