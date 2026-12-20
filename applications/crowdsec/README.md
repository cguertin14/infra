# CrowdSec rollout

The `namespaced-apps` ApplicationSet deploys this directory on merge to `main`.
The first sync enables **detection only**. Node agents process Envoy access logs
with `crowdsecurity/cri-logs` and `yanis-kouidri/envoy`. The Local API (LAPI)
stores decisions and configuration on Ceph and uses CrowdSec's community API
with the chart defaults. Both bouncers cache decisions, but no route calls them.
AppSec is disabled.

Both Helm charts use `valuesInline` in `kustomization.yaml`. KSOPS supplies the
LAPI secret, agent registration token and shared bouncer key. Keep these stable
across syncs. The ingress policies allow agents and bouncers to reach LAPI,
Envoy proxies to reach the bouncer, and Prometheus to scrape all three services.

## Grafana

The monitoring application provisions the [CrowdSec dashboard](https://monitoring.k8s.cguertin.dev/d/crowdsec/crowdsec).
Use the existing Grafana login. No CrowdSec Console enrollment key is needed.

During observation, check parser throughput, active decisions and both bouncer
connections. Bouncer request activity starts only after a route opts in.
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
Check that both bouncer pods sync successfully (they share one LAPI identity)
and all three ServiceMonitors have healthy targets. Review alerts for false
positives for 3–7 days before enabling enforcement.

## Canary: preview.cguertin.dev

First inspect `kubectl -n blog describe httproute`. An earlier cluster check
reported `RouteRulesOverlap` between `blog-preview-cguertin-dev` and the untracked
`blog-preview-preview-cguertin-dev`. Establish ownership and resolve the overlap
before proceeding. Confirm the managed route serves preview requests.

In a separate Git change, replace the bouncer's `referenceGrant` values with:

```yaml
referenceGrant:
  create: true
  fromNamespaces:
  - blog
```

After Argo CD syncs the grant, add the following as
`applications/blog/resources/crowdsec-security-policy.yml` and list it under
`resources` in `applications/blog/kustomization.yaml`:

```yaml
apiVersion: gateway.envoyproxy.io/v1alpha1
kind: SecurityPolicy
metadata:
  name: blog-crowdsec
spec:
  targetRefs:
  - group: gateway.networking.k8s.io
    kind: HTTPRoute
    name: blog-preview-cguertin-dev
  extAuth:
    failOpen: true
    grpc:
      backendRefs:
      - group: ""
        kind: Service
        name: crowdsec-envoy-bouncer
        namespace: crowdsec
        port: 8080
```

Verify `kubectl -n blog describe securitypolicy blog-crowdsec` shows acceptance.
Check normal traffic, then use an approved short-lived decision for a dedicated
external test IP. Confirm preview denies requests from that client, production
still works, and preview recovers after expiry and cache refresh. `failOpen`
allows requests on authorization errors; it does not override explicit bans.

## Expand or roll back

Add `blog-active-cguertin-dev` to `targetRefs` only after the canary passes.
For other apps, grant the namespace first and opt in individual routes. Preserve
existing OAuth2 Proxy `extAuth` policies until authorization composition is tested.

To roll back, revert the route policy change first. Confirm traffic recovers
before removing unused grants. Detection can continue independently.

[CrowdSec Envoy guide](https://docs.crowdsec.net/u/bouncers/envoy/) ·
[Envoy parser](https://github.com/crowdsecurity/hub/blob/master/parsers/s01-parse/yanis-kouidri/envoy-logs.yaml)
