#!/usr/bin/env bash
# Write Markdown to stdout. Only the release runner adds it to the chart package.
set -euo pipefail

chart=charts/hoverfly/Chart.yaml

# The annotation is a YAML list stored as a single string in Chart.yaml.
yq -er '
  .annotations."artifacthub.io/changes" | from_yaml |
  group_by(.kind)[] |
  "## " + (.[0].kind | upcase) + "\n\n" +
  (map(
    "- " + .description +
    ((.links // []) | map("\n  - [" + .name + "](" + .url + ")") | join(""))
  ) | join("\n")) + "\n"
' "$chart"

yq -er '"**Hoverfly:** " + .appVersion' "$chart"
