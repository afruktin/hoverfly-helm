[![Artifact Hub](https://img.shields.io/endpoint?url=https://artifacthub.io/badge/repository/hoverfly)](https://artifacthub.io/packages/search?repo=hoverfly)
# Hoverfly Helm chart

Helm chart for the [Hoverfly](https://hoverfly.io) API simulator, with optional persistence
of simulations across Pod restarts. Packaged into a Helm repository hosted on
GitHub Pages.

## Usage

```console
helm repo add hoverfly https://afruktin.github.io/hoverfly-helm
helm repo update
helm install my-hoverfly hoverfly/hoverfly
```

Values reference, examples and upgrade notes live with the chart:
[charts/hoverfly/README.md](charts/hoverfly/README.md).

## Development

Requires [helm](https://helm.sh), the
[helm-unittest](https://github.com/helm-unittest/helm-unittest) plugin, and
[chart-testing](https://github.com/helm/chart-testing) for the full lint pass.

```console
helm plugin install https://github.com/helm-unittest/helm-unittest

helm lint charts/hoverfly --strict
helm unittest charts/hoverfly
ct lint --config .github/ct.yaml
```

On Helm 3, append `--version v1.0.3`. From v1.1.0 the plugin declares
`platformHooks` in its manifest, which only Helm 4 understands -- Helm 3 unpacks the
plugin and then refuses to load it. CI runs Helm 3 deliberately, so v1.0.3 is what the
suites are verified against.

CI runs the chart on a real cluster. A [kind](https://kind.sigs.k8s.io) node is created for
every pull request, and `ct install` installs the chart once per file in
[charts/hoverfly/ci/](charts/hoverfly/ci/) -- defaults, persistence, the snapshot sidecar in
both its plain and native form, `-auth`, declarative simulations and proxy mode -- waiting for
readiness and running the `helm test` hook each time. Each file says in its header what a green
run proves. For a patch release `ct install --upgrade` also installs the previous release from
`main` with the same file and upgrades it in place, so the promise that a patch release needs no
action is tested rather than assumed.

A second job, [.github/scripts/e2e-persistence.sh](.github/scripts/e2e-persistence.sh), covers
what an install alone cannot: it posts a simulation, replaces the Pod and checks the simulation
is still being served. It does that three times -- a graceful restart (only the `preStop` hook
can have written the file), a force-delete with grace period 0 (`preStop` is skipped, exactly as
in an OOMKill, so only the sidecar can have written it) and the same again behind `-auth`, which
additionally exercises the sidecar's `/api/token-auth` exchange.

Every values example in [charts/hoverfly/README.md](charts/hoverfly/README.md) is templated as
well, by [.github/scripts/render-doc-examples.py](.github/scripts/render-doc-examples.py), so a
renamed value or a new validation breaks the build rather than a reader's terminal.

CI checks the Kubernetes 1.23 floor by rendering only. It also renders Ingress and
[HTTPRoute](charts/hoverfly/README.md#gateway-api) without installing them: the kind
cluster has no Ingress controller or Gateway API installation.

`charts/hoverfly/README.md` is written by hand: it documents the common values, and
`charts/hoverfly/values.yaml` is the full reference. Keep both in step when adding a value.

## Releasing

Bump `version` in `charts/hoverfly/Chart.yaml` as the
[versioning policy](charts/hoverfly/README.md#versioning) says, list the changes in the
`artifacthub.io/changes` annotation, and merge the pull request to the default branch.
[chart-releaser](https://github.com/helm/chart-releaser-action) packages the chart,
creates a GitHub release and updates `index.yaml` on the `gh-pages` branch.

Preview the GitHub release notes with `bash .github/scripts/generate-release-notes.sh`
from the repository root (requires Mike Farah's yq v4). CI checks that the generated
`RELEASE_NOTES.md` is packaged. Do not commit the generated file.

Wait for PR checks before merging. The release workflow runs independently on a
push to `main` that changes chart files; it does not wait for chart-testing.

## License

[MIT](LICENSE). This covers the chart only — Hoverfly itself is distributed by
[SpectoLabs](https://github.com/SpectoLabs/hoverfly) under the Apache License 2.0. The chart is
community-maintained and not affiliated with SpectoLabs.
