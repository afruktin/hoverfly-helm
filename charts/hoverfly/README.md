# hoverfly

Hoverfly API simulator, with optional persistence of simulations across Pod restarts

**Homepage:** <https://hoverfly.io>

## TL;DR

```console
helm repo add hoverfly https://afruktin.github.io/hoverfly-helm
helm repo update
helm install my-hoverfly hoverfly/hoverfly
```

## Introduction

[Hoverfly](https://hoverfly.io) is an API simulator: it stands in for a slow, rate-limited or
not-yet-built dependency, either replaying simulations you supply through its admin API or
recording real traffic itself. Recording needs a forward proxy, so it is off on the default
values -- see [Choosing a mode](#choosing-a-mode).

Hoverfly keeps simulations **in memory** and never writes them to disk on its own, so a Pod
restart normally throws away everything recorded. This chart can persist them: a `preStop`
hook dumps `/api/v2/simulation` onto a volume and the next start imports the file back.
An optional sidecar snapshots the simulation periodically, covering an `OOMKill` where
`preStop` never runs.

This chart is community-maintained and not affiliated with SpectoLabs, the authors of
Hoverfly. It runs the upstream `spectolabs/hoverfly` image unmodified.

## Prerequisites

- Kubernetes 1.23+ (1.29+ if you enable `snapshot.nativeSidecar`)
- Helm 3.8+
- A StorageClass that supports dynamic provisioning, if you enable persistence

## Installing the chart

```console
helm install my-hoverfly hoverfly/hoverfly
```

Verify the release:

```console
helm test my-hoverfly
```

## Uninstalling the chart

```console
helm uninstall my-hoverfly
```

The PVC is deleted with the release unless you set `persistence.retain=true`.

## Scenarios

Five shapes cover nearly everything this chart gets installed for. Each says what you get,
what you still have to do after `helm install`, and what tends to go wrong.

### A throwaway mock you fill at runtime

The default values, nothing to configure.

```console
helm install my-hoverfly hoverfly/hoverfly
```

You get a Deployment, a Service and a ServiceAccount -- no PVC, no sidecar, no ConfigMap,
no Secret, and no shell wrapper around the binary. Hoverfly starts **empty**: until a
simulation is loaded, every request to the proxy port answers with an error rather than a
mocked response.

```console
kubectl port-forward svc/my-hoverfly 8888:8888 8500:8500

curl -X PUT -H 'Content-Type: application/json' \
  --data-binary @simulation.json \
  http://127.0.0.1:8888/api/v2/simulation

curl http://127.0.0.1:8500/greeting
```

**Watch out:** what you post lives in the Pod's memory and nowhere else. A restart, a
rollout, a node drain or an OOMKill takes it with them. If that matters, use the next one.

### A shared mock that outlives the Pod

A team posts simulations through the admin API and expects them to still be there
tomorrow. This is what the persistence machinery exists for.

```yaml
persistence:
  enabled: true
  retain: true      # otherwise `helm uninstall` deletes the simulations with the PVC

snapshot:
  enabled: true     # covers OOMKill, where preStop never runs
  intervalSeconds: 300
```

[Persisting simulations across restarts](#persisting-simulations-across-restarts) covers how
the three moments -- startup import, periodic snapshot, preStop dump -- fit together.

**Watch out:** persistence supports at most one replica, even on a shared volume.
The *mode* is not part of a snapshot: if someone switches the running instance through
the admin API, the Pod comes back in whatever `hoverfly.mode` says.

### A mock defined in Git

Simulations belong to the release rather than to whoever posted last. Reviewable,
reproducible, and the only shape that scales past one replica.

```yaml
simulations:
  inline:
    catalogue.json: |
      {"data": {"pairs": []}, "meta": {"schemaVersion": "v5.2"}}

replicaCount: 3
```

Editing a simulation rolls the Pods, because the ConfigMap checksum is a Pod annotation. For
larger sets, point `simulations.existingConfigMap` at a ConfigMap you build elsewhere. See
[Supplying simulations declaratively](#supplying-simulations-declaratively).

**Watch out:** combining this with persistence is legal but rarely what people mean. The
persisted snapshot is imported *last* and therefore wins over the ConfigMap, so a stale
runtime dump can quietly shadow the simulation you just committed.

### Recording real traffic

Hoverfly sits in front of a real dependency as a forward proxy and writes down what passes
through it. See [Choosing a mode](#choosing-a-mode) for the neighbouring modes.

```yaml
hoverfly:
  webserver: false            # capture needs a proxy, not a webserver
  mode: capture
  extraArgs:
    - -dest=api.example.com   # repeatable; without it everything is recorded

persistence:
  enabled: true
  retain: true

snapshot:
  enabled: true
```

Point the client at the Service:

```console
export HTTP_PROXY=http://my-hoverfly:8500
export HTTPS_PROXY=http://my-hoverfly:8500
```

**Watch out, and this one is a security decision.** Intercepting HTTPS means Hoverfly signs
certificates on the fly, and the CA it signs with is compiled into the upstream binary --
**its private key is published in the Hoverfly source**. Trusting that CA on a machine lets
anyone holding the same well-known key impersonate any site to it. Trust it only inside a
disposable test client, never on a workstation or a shared base image. `-generate-ca-cert` is
not a way out either: it writes the pair into the working directory, which this chart mounts
read-only, so the Pod exits at startup instead.

### Partial mocking against a real backend

Known requests are answered from the simulation, everything else reaches the real service --
and is recorded on the way through.

```yaml
hoverfly:
  webserver: false
  mode: spy
  captureOnMiss: true

persistence:
  enabled: true
```

Useful when only part of a dependency needs faking, or to grow a simulation by using the
system normally. The HTTPS caveat above applies unchanged.

## Choosing a mode

`hoverfly.mode` decides what Hoverfly does with the traffic it receives.

| `hoverfly.mode` | Flag | What it does | Also needs |
|---|---|---|---|
| `simulate` (default) | none | Replays the simulation, errors on a miss | |
| `capture` | `-capture` | Records traffic passing through the proxy into the simulation | `webserver: false` |
| `spy` | `-spy` | Replays what it has, calls the real server on a miss | `webserver: false` |
| `diff` | `-diff` | Calls the real server and reports differences against the simulation | `webserver: false` |
| `synthesize` | `-synthesize` | Generates every response with middleware | `webserver: false`, `hoverfly.middleware` |
| `modify` | `-modify` | Runs middleware over traffic in both directions | `webserver: false`, `hoverfly.middleware` |

Two things about modes that reliably cost people an afternoon.

**`webserver: true` pins the mode to `simulate`.** Hoverfly picks the startup mode with
`if webserver { return simulate }`, *before* it looks at any mode flag -- so a mode set
alongside it is ignored with no warning and no error. This chart refuses the combination
instead. Webserver mode also rejects switching to `capture` or `modify` at runtime:
`PUT /api/v2/hoverfly/mode` answers with an error.

**The mode is not part of a snapshot.** What gets dumped is `data` (pairs, delays, literals,
variables) plus `meta` -- no mode. A mode set at runtime through the admin API is therefore
gone after a restart, and the Pod comes back in whatever `hoverfly.mode` says. If you record
with `capture`, set it here rather than switching through the API, or the Pod quietly returns
in `simulate` and stops recording.

Flags the chart does not model go in `hoverfly.extraArgs` -- except mode flags. `-capture`,
`-spy`, `-diff`, `-synthesize`, `-modify` and `-webserver` are rejected there, because Hoverfly
exits with `Two or more modes supplied` the moment it sees two of them, and because a mode
smuggled in that way is invisible to the checks above.

## Persisting simulations across restarts

```yaml
persistence:
  enabled: true
  size: 1Gi
  retain: true      # keep the PVC when the release is removed

snapshot:
  enabled: true     # off by default; covers OOMKill, at the cost of one more container
  intervalSeconds: 600
```

How it works:

| Moment | What happens |
|--------|--------------|
| Startup | The state file on the volume is imported with `-import`, if it exists and is non-empty |
| Every `snapshot.intervalSeconds` | The sidecar dumps `/api/v2/simulation` to the volume, if `snapshot.enabled` |
| Graceful shutdown | The `preStop` hook takes a final dump before the container exits |

- With persistence enabled, use `replicaCount: 1` (or 0 to scale down). Even on
  `ReadWriteMany`, each Pod has its own in-memory simulation but writes to the same file.
  The chart forces `Recreate` so the old Pod stops before its replacement starts during
  a rollout. This means downtime. Do not share the snapshot path across releases.
- Allow time for authentication, export and shutdown in `terminationGracePeriodSeconds`.
  Its default of 30 seconds equals the idle timeout of a single request. A failed
  `preStop` export returns a hook error; it does not prevent Pod termination.
- `persistence.exportTimeoutSeconds` limits idle time, not total transfer time.
  The sidecar logs failed exports. An abrupt stop can lose all changes since the
  last successful snapshot, not just one interval.

Set `snapshot.nativeSidecar=true` on Kubernetes 1.29+ to run the snapshotter as a native
sidecar, which Kubernetes stops after the main container.
Older clusters silently ignore `restartPolicy` on an init container, which would leave the
snapshot loop running as an ordinary init container that never exits -- so the chart refuses
to render below 1.29 rather than let you find out through a Pod that never starts.

## Supplying simulations declaratively

Simulations can be baked into the release instead of recorded at runtime:

```yaml
simulations:
  inline:
    greeting.json: |
      {
        "data": {
          "pairs": [
            {
              "request": {"path": [{"matcher": "exact", "value": "/greeting"}]},
              "response": {"status": 200, "body": "hello", "encodedBody": false}
            }
          ]
        },
        "meta": {"schemaVersion": "v5.2"}
      }
```

Changing them rolls the Pod, because the ConfigMap checksum is part of the Pod annotations.

To reuse a ConfigMap you manage elsewhere, set `simulations.existingConfigMap` together with
`simulations.existingConfigMapFiles` (the keys to import). It is mutually exclusive with
`simulations.inline` — both mount at `simulations.mountPath`.

`-import` is repeatable, and the chart orders the sources so that **runtime state wins**:
ConfigMap simulations first, then `simulations.extraImports`, then the persisted snapshot.

## Protecting the admin API

```yaml
auth:
  enabled: true
  existingSecret: hoverfly-admin
```

Use an existing Secret with the keys specified by `auth.usernameKey` and `auth.passwordKey`.
Alternatively, the chart creates a Secret if you supply `auth.password` instead.

The password is never written into the Deployment manifest — it reaches the container through
`secretKeyRef`, and the snapshot helper exchanges it for a token at `/api/token-auth`.
`/api/health` stays public under `-auth`, so probes and `helm test` keep working.

## Exposing admin and proxy on one hostname

**Check access before publishing.** Enabling the default Ingress exposes admin paths.
`NodePort` and `LoadBalancer` publish both ports, even with no Ingress. Authentication is
off by default. Restrict access and enable authentication before exposing admin endpoints.
The default split does not route `/api/token-auth` to admin; use a local port-forward
for token requests.

The admin API and the proxy listen on different ports. `ingress.hosts[].paths[].servicePortName`
routes each path to the right one:

```yaml
ingress:
  enabled: true
  className: nginx
  hosts:
    - host: hoverfly.example.com
      paths:
        - {path: /api/v2,     pathType: Prefix, servicePortName: admin}
        - {path: /api/health, pathType: Prefix, servicePortName: admin}
        - {path: /dashboard,  pathType: Prefix, servicePortName: admin}
        - {path: /,           pathType: Prefix, servicePortName: proxy}
```

## Gateway API

Use an [HTTPRoute](https://gateway-api.sigs.k8s.io/reference/api-types/httproute/)
to serve simulations through an existing Gateway. The cluster needs the HTTPRoute v1
CRD and a Gateway controller. The chart does not install either or create a Gateway.

```yaml
httpRoute:
  enabled: true
  parentRefs:
    - name: edge
      namespace: infra
      sectionName: https
  hostnames:
    - mock.example.org
```

Set `sectionName` to the listener name, not the protocol. Configure TLS on the
Gateway. For a Gateway in another namespace, its listener must [allow routes from
the release namespace](https://gateway-api.sigs.k8s.io/guides/multiple-ns/).
The chart requires explicit hostnames so enabling a route cannot accidentally
claim every host on a shared listener.

By default all paths go to `service.proxyPort` in webserver mode. For example, to
serve only requests under `/mock`, add this rule to the route:

```yaml
httpRoute:
  enabled: true
  parentRefs: [{name: edge, namespace: infra, sectionName: https}]
  hostnames: [mock.example.org]
  rules:
    - matches:
        - path: {type: PathPrefix, value: /mock}
```

Paths are forwarded unchanged unless rewritten. Rules accept Gateway API matches
and optional `RequestHeaderModifier`, `ResponseHeaderModifier` or `URLRewrite` filters
where supported by the controller. The chart sets `backendRefs` for every rule.
The webserver route never targets admin and requires `hoverfly.webserver: true`.

Ingress and HTTPRoute are independent. During migration, check `Accepted=True` and
`ResolvedRefs=True` for the intended parent in `kubectl describe httproute <name>`,
then test a known simulation through the Gateway before removing the old Ingress.
An existing Ingress can still expose admin paths. If you restrict proxy traffic
with NetworkPolicy, allow the Gateway data plane in `networkPolicy.proxy.allowedFrom`.

### Dashboard and admin API

Enable `httpRoute.admin` separately to expose the admin port. This example uses a dedicated hostname.
It works even with `httpRoute.enabled: false` or in forward proxy mode. The admin
route never inherits the webserver's Gateway, hostnames, rules or annotations.

```yaml
auth:
  enabled: true
  existingSecret: hoverfly-admin
httpRoute:
  enabled: true
  parentRefs: [{name: edge, namespace: infra, sectionName: https}]
  hostnames: [mock.example.org]
  admin:
    enabled: true
    parentRefs: [{name: internal, namespace: infra, sectionName: https}]
    hostnames: [admin.example.org]
```

By default the second HTTPRoute (`<fullname>-admin`) sends all paths on its host to
`service.adminPort`, including `/dashboard`, `/api/v2` and `/api/token-auth`.
The same paths on the webserver host remain available for simulations. Use a
private HTTPS listener and protect admin access. Enabling a route does not
enable authentication. With NetworkPolicy enabled, allow the internal Gateway
data plane in `networkPolicy.admin.allowedFrom`; the Helm test exception alone
does not grant access to the Gateway.

### Share a hostname by path

On the same listener, keep the webserver's default `PathPrefix: /` and give admin
more specific matches. Do not leave both routes at their default `/` on that listener.

```yaml
auth:
  enabled: true
  existingSecret: hoverfly-admin
httpRoute:
  enabled: true
  parentRefs: [{name: edge, namespace: infra, sectionName: https}]
  hostnames: [hoverfly.example.org]
  admin:
    enabled: true
    parentRefs: [{name: edge, namespace: infra, sectionName: https}]
    hostnames: [hoverfly.example.org]
    rules:
      - matches:
          - path: {type: PathPrefix, value: /dashboard}
          - path: {type: PathPrefix, value: /api/v2}
          - path: {type: Exact, value: /api/token-auth}
          - path: {type: Exact, value: /api/health}
```

These paths go to admin, not to simulations. All other paths go to the
webserver. If you also need to simulate those paths, use separate hostnames
or separate Gateways instead.

## Network policy

The chart creates no NetworkPolicy by default. With `networkPolicy.enabled: true`, the
proxy accepts all sources and the admin port accepts only Pods in the release namespace
labelled `hoverfly.io/test-for: <release-name>` for `helm test`. The policy grants no
access to other ports (including sidecars) and does not change egress.

To also allow admin access from Pods labelled `role: runner` in the `qa` namespace:

```yaml
networkPolicy:
  enabled: true
  admin:
    allowedFrom:
      - namespaceSelector:
          matchLabels:
            kubernetes.io/metadata.name: qa
        podSelector:
          matchLabels:
            role: runner
```

Both selectors in one entry must match. Separate entries are alternatives. You can
also use an `ipBlock` with `cidr` and optional `except` in its own entry. An empty
list (`[]`) grants no additional access; an empty entry (`{}`) allows **all** sources.
If you use an Ingress, allow the controller Pods on the ports they need.

Use a CNI that enforces [NetworkPolicy](https://kubernetes.io/docs/concepts/services-networking/network-policies/).
Other policies can grant additional access. Keep admin authentication enabled:
Pod labels can be copied, and the test exception covers the whole admin port, not
just `/api/health`.

## Security context

The upstream image ships no `USER` directive and runs as root. Because the Hoverfly binary is
statically linked and writes nothing to the root filesystem under the chart's defaults, the
chart pins an unprivileged UID, drops all capabilities and mounts the root filesystem
read-only, with an `emptyDir` on `/tmp`. Relax `podSecurityContext` / `securityContext` if you
add middleware that needs to write.

## Upgrading

### Versioning

Until 1.0.0 the chart version follows the usual convention for a `0.x` line:

- **A patch release** (`0.2.0` → `0.2.1`) never needs action. It carries fixes and
  backward-compatible additions only, so a constraint such as `--version ~0.2` picks it up
  safely.
- **A minor release** (`0.2.x` → `0.3.0`) may need action, and every one is described below.

A change counts as breaking, and therefore waits for a minor release, if it renames or removes
a value, changes a default in a way that changes behaviour, changes resource names or selector
labels (immutable fields, so the release would have to be reinstalled), raises the minimum
Kubernetes version, or starts rejecting values that used to render.

Hoverfly patch updates ship in chart patch releases; a Hoverfly release that changes behaviour
waits for a chart minor release. Pin `image.tag` to stay on a specific Hoverfly version.

### 0.3.1 → 0.3.2

No action required. [Gateway API](#gateway-api) support is disabled by default.
Existing Ingress and NetworkPolicy settings are unchanged.

### 0.3.0 → 0.3.1

No action required. The new [network policy](#network-policy) is opt-in.

### 0.2.x → 0.3.0

- **Persistent deployments now reject multiple replicas, including on RWX.** If you run
  more than one, stop writes and back up each Pod's simulation before scaling down.
  Reconcile differences manually: the chart cannot merge snapshots. Set `replicaCount: 1`
  and plan for downtime during `Recreate` rollouts. Without persistence, the replica
  count and rollout strategy are unchanged.
- The default image moves from v1.12.16 to [v1.12.18](https://github.com/SpectoLabs/hoverfly/releases/tag/v1.12.18).
  Review the [v1.12.17 fixes](https://github.com/SpectoLabs/hoverfly/releases/tag/v1.12.17)
  if you use upstream client certificates or allowed origins for `bodyFile` URLs.

### 0.2.0 → 0.2.1

Nothing to do. The default image moves from Hoverfly v1.12.13 to v1.12.16, which updates the Go
runtime and dependencies and changes no flags. Exports from the admin API gained a timeout,
`persistence.exportTimeoutSeconds`.

### 0.1.0 → 0.2.0

- **A mode set through `hoverfly.extraArgs` is rejected.** The 0.1.0 values file suggested
  `extraArgs: ["-spy", ...]`; 0.2.0 refuses `-capture`, `-spy`, `-diff`, `-synthesize`,
  `-modify` and `-webserver` there. On the default values such a flag was ignored all along --
  Hoverfly runs in `simulate` mode whenever `-webserver` is set. Move the mode to
  `hoverfly.mode`, together with `hoverfly.webserver: false`, which every mode but `simulate`
  needs, and drop a `-webserver` entry outright:

  ```yaml
  hoverfly:
    webserver: false
    mode: spy
  ```

- `snapshot.nativeSidecar: true` fails to render below Kubernetes 1.29 instead of producing a
  Pod that never starts.
- An explicit `snapshot.image.tag` wins over a pinned `image.digest`, so the sidecar runs the
  image you named rather than the main one.

## Requirements

Kubernetes: `>=1.23.0-0`

## Values

The settings below cover the common cases. Every value the chart accepts is listed,
with comments, in [values.yaml](values.yaml) and validated by `values.schema.json`.

### Workload

| Key | Type | Default | Description |
|-----|------|---------|-------------|
| replicaCount | int | `1` | At most one replica with persistence. Otherwise each replica has independent in-memory simulations. |
| image.repository | string | `"spectolabs/hoverfly"` | Container image repository. |
| image.tag | string | `.Chart.AppVersion` | Container image tag. |
| resources | object | `{}` | Resource requests and limits for the hoverfly container. |

### Hoverfly

| Key | Type | Default | Description |
|-----|------|---------|-------------|
| hoverfly.logLevel | string | `"info"` | Log level (`-log-level`): panic, fatal, error, warn, info or debug. |
| hoverfly.webserver | bool | `true` | Run as a webserver in simulate mode instead of a forward proxy (`-webserver`). Pins the mode to `simulate`. |
| hoverfly.mode | string | `"simulate"` | Startup mode: `simulate`, `capture`, `spy`, `diff`, `synthesize` or `modify`. Not part of the persisted snapshot, so a mode set through the admin API is lost on restart. Anything but `simulate` requires `webserver: false`. |
| hoverfly.captureOnMiss | bool | `false` | Capture requests that miss the simulation (`-capture-on-miss`). Only valid with `mode: spy`. |
| hoverfly.upstreamProxy | string | `""` | Upstream proxy to route traffic through (`-upstream-proxy`). |
| hoverfly.middleware | string | `""` | Middleware to run, as `<binary> <script path>` (`-middleware`). |
| hoverfly.extraArgs | list | `[]` | Additional raw flags appended verbatim, for example `["-metrics", "-journal-size=5000"]`. Mode flags are rejected here; use `hoverfly.mode`. |

### Persistence

| Key | Type | Default | Description |
|-----|------|---------|-------------|
| persistence.enabled | bool | `false` | Persist simulations across Pod restarts on a PersistentVolumeClaim. This also installs the preStop hook that dumps the simulation to the volume on shutdown; there is no separate switch for it. |
| persistence.size | string | `"1Gi"` | Size of the PVC. |
| persistence.storageClass | string | `""` | StorageClass for the PVC. `""` uses the cluster default; `"-"` disables dynamic provisioning. |
| persistence.existingClaim | string | `""` | Use an existing PVC instead of creating one. |
| persistence.retain | bool | `false` | Keep the PVC on `helm uninstall` (`helm.sh/resource-policy: keep`). |
| persistence.exportTimeoutSeconds | int | `30` | Seconds the preStop hook and the snapshot sidecar wait on a silent admin API before giving up on an export (`wget -T`); the previous snapshot stays in place. |
| snapshot.enabled | bool | `false` | Periodically save simulations to the volume. Requires `persistence.enabled`. |
| snapshot.intervalSeconds | int | `600` | Seconds between snapshots. |
| snapshot.nativeSidecar | bool | `false` | Run as a native sidecar (init container with `restartPolicy: Always`) so it terminates after the main container. Requires Kubernetes >= 1.29. |

### Simulations

| Key | Type | Default | Description |
|-----|------|---------|-------------|
| simulations.inline | object | `{}` | Simulations rendered into a ConfigMap and imported on startup. Map of file name to simulation JSON, for example `{"basic.json": "{\"data\": {...}, \"meta\": {...}}"}`. |
| simulations.existingConfigMap | string | `""` | Import simulations from an existing ConfigMap instead. Mutually exclusive with `inline`. |
| simulations.extraImports | list | `[]` | Extra `-import` sources passed verbatim (URLs, or paths you mounted yourself). |

### Admin API auth

| Key | Type | Default | Description |
|-----|------|---------|-------------|
| auth.enabled | bool | `false` | Protect the admin API with a username and password (`-auth`). `/api/health` stays public, so probes keep working. |
| auth.username | string | `"hoverfly"` | Admin username. |
| auth.password | string | `""` | Admin password. Required unless `auth.existingSecret` is set. Avoid control characters: the value is sent as a JSON string by the snapshot helper. |
| auth.existingSecret | string | `""` | Use an existing Secret instead of creating one. |

### Networking

| Key | Type | Default | Description |
|-----|------|---------|-------------|
| service.type | string | `"ClusterIP"` | Service type. |
| httpRoute.enabled | bool | `false` | Create an HTTPRoute v1 for the webserver. |
| httpRoute.parentRefs | list | `[]` | Existing Gateway references. Required when enabled. |
| httpRoute.hostnames | list | `[]` | Explicit listener hostnames. Required when enabled. |
| httpRoute.rules | list | `[{"matches":[{"path":{"type":"PathPrefix","value":"/"}}]}]` | HTTP matches and optional filters. |
| httpRoute.labels | object | `{}` | Extra labels on the HTTPRoute. |
| httpRoute.annotations | object | `{}` | Annotations on the HTTPRoute. |
| httpRoute.admin.enabled | bool | `false` | Create a separate HTTPRoute for the dashboard and admin API. |
| httpRoute.admin.parentRefs | list | `[]` | Explicit Gateway references for admin. Required when enabled. |
| httpRoute.admin.hostnames | list | `[]` | Explicit admin hostnames. May overlap webserver hostnames. |
| httpRoute.admin.rules | list | `[{"matches":[{"path":{"type":"PathPrefix","value":"/"}}]}]` | Admin matches and optional filters. |
| httpRoute.admin.labels | object | `{}` | Extra labels on the admin HTTPRoute. |
| httpRoute.admin.annotations | object | `{}` | Annotations on the admin HTTPRoute. |
| networkPolicy.enabled | bool | `false` | Create an ingress-only NetworkPolicy for the Hoverfly Pod. |
| networkPolicy.admin.allowedFrom | list | `[]` | Admin sources in addition to the Helm test Pod. |
| networkPolicy.proxy.allowedFrom | list | `[{}]` | Proxy sources. Use `[]` to omit the proxy rule. |
| ingress.enabled | bool | `false` | Create an Ingress. |
| ingress.className | string | `""` | IngressClass name. |
| ingress.hosts | list | `[{"host":"hoverfly.local","paths":[{"path":"/api/v2","pathType":"Prefix","servicePortName":"admin"},{"path":"/api/health","pathType":"Prefix","servicePortName":"admin"},{"path":"/dashboard","pathType":"Prefix","servicePortName":"admin"},{"path":"/","pathType":"Prefix","servicePortName":"proxy"}]}]` | Host rules. Each path may target a named Service port through `servicePortName`, which is how the admin API and the proxy get split across one hostname. |

## Maintainers

| Name | Email | Url |
| ---- | ------ | --- |
| Artyom Fruktin | <68115238+afruktin@users.noreply.github.com> | <https://github.com/afruktin> |

## Source Code

* <https://github.com/afruktin/hoverfly-helm>
* <https://github.com/SpectoLabs/hoverfly>
