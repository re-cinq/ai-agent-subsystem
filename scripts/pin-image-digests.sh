#!/usr/bin/env bash
# Pin deploy/ to immutable image digests for a published ref (default: latest).
#
# A digest (sha256:...) names an exact image; a tag is mutable. Pinning makes
# `kubectl apply -k deploy` deploy a reproducible, tamper-evident image set — the
# same digests cosign signs in .github/workflows/images.yml.
#
# Rewrites, in place:
#   - deploy/kustomization.yaml                 images[ai-agent-controller]  newTag/digest -> digest
#   - deploy/controller.yaml                    controller image             tag/@digest    -> @digest
#   - deploy/controller.yaml                    env AGENT_IMAGE              tag/@digest    -> @digest
#   - deploy/helm/.../values.yaml               controller.image.digest      digest         -> digest
#   - deploy/helm/.../values.yaml               agentImage                   tag/@digest    -> @digest
#   - deploy/helm/.../Chart.yaml                version, appVersion          version        -> REF sans v
#   - deploy/versions.yaml, deploy/controller.yaml  release version          version        -> REF sans v
#   - deploy/helm/.../values.yaml cli.*, deploy/versions.yaml *-cli          version        -> D pins
#   - website/.../setup/install.md              cosign verify <controller>@  @digest        -> @digest
#   - website/.../setup/{install,uninstall}.md  releases/download/<tag>/     tag            -> REF
#   - website/.../setup/install.md, README.md   TAG=<tag> build example      tag            -> REF
#   - website/.../setup/install.md              helm --version, chart :<ver> version        -> REF sans v
#   - website/.../tasks/choose-cli-versions.md  helm --version               version        -> REF sans v
#   - website/.../{setup/install,tasks/batch-runs,tasks/realtime-sessions,reference/rbac-and-network}.md
#                                               //deploy...?ref=<tag> URLs   tag            -> REF
#
# Resolving a digest from a tag reads the registry; both images are public, so this
# works unauthenticated. In CI the build already emitted the digests, so pass them
# in and no registry read happens at all:
#   CONTROLLER_DIGEST=sha256:... AGENT_DIGEST=sha256:... scripts/pin-image-digests.sh vX.Y.Z
#
#   usage: scripts/pin-image-digests.sh [REF]      # REF defaults to "latest"
set -euo pipefail

ref="${1:-latest}"
repo="$(cd "$(dirname "$0")/.." && pwd)"
chart="$repo/deploy/helm/ai-agent-subsystem"
controller="ghcr.io/re-cinq/ai-agent-controller"
agent="ghcr.io/re-cinq/ai-agent"

digest() { # digest <image> -> sha256:...
	docker buildx imagetools inspect "$1:$ref" --format '{{.Manifest.Digest}}'
}

controller_digest="${CONTROLLER_DIGEST:-$(digest "$controller")}"
agent_digest="${AGENT_DIGEST:-$(digest "$agent")}"

# Controller: replace the image's `newTag:`/`digest:` line with the digest.
python3 - "$repo/deploy/kustomization.yaml" "$controller" "$controller_digest" <<'PY'
import re, sys
path, name, digest = sys.argv[1:4]
text = open(path).read()
pat = re.compile(r"(- name: " + re.escape(name) + r"\n(\s+))(newTag|digest): .*")
new, n = pat.subn(lambda m: m.group(1) + "digest: " + digest, text)
if n != 1:
    sys.exit(f"expected one images entry for {name}, patched {n}")
open(path, "w").write(new)
PY

# Controller: pinned inline in the Deployment too (not only via the kustomize
# `images:` overlay) so a raw `kubectl apply -f deploy/controller.yaml` is safe.
# The `-controller` suffix keeps this distinct from the ai-agent (agent) name.
python3 - "$repo/deploy/controller.yaml" "$controller" "$controller_digest" <<'PY'
import re, sys
path, name, digest = sys.argv[1:4]
text = open(path).read()
new, n = re.subn(re.escape(name) + r"(?:@sha256:[0-9a-f]+|:[^\s\"']+)", name + "@" + digest, text)
if n < 1:
    sys.exit(f"controller image reference {name} not found in {path}")
open(path, "w").write(new)
PY

# Agent: injected via the AGENT_IMAGE env, not a manifest image field, so pin it
# directly in the Deployment.
python3 - "$repo/deploy/controller.yaml" "$agent" "$agent_digest" <<'PY'
import re, sys
path, name, digest = sys.argv[1:4]
text = open(path).read()
new, n = re.subn(re.escape(name) + r"(?:@sha256:[0-9a-f]+|:[^\s\"']+)", name + "@" + digest, text)
if n < 1:
    sys.exit(f"AGENT_IMAGE reference {name} not found in {path}")
open(path, "w").write(new)
PY

# Helm chart: deploy/helm packages deploy/ (ADR-004), so its values pin the same two
# digests. The controller's repository and digest are separate keys there.
python3 - "$chart/values.yaml" "$controller_digest" "$agent" "$agent_digest" <<'PY'
import re, sys
path, controller_digest, agent, agent_digest = sys.argv[1:5]
text = open(path).read()
text, n = re.subn(r"(?m)^(\s+digest: )sha256:[0-9a-f]+$", r"\g<1>" + controller_digest, text)
if n != 1:
    sys.exit(f"expected one controller.image.digest in {path}, patched {n}")
text, n = re.subn(r"(?m)^(agentImage: )" + re.escape(agent) + r"(?:@sha256:[0-9a-f]+|:\S+)$",
                  r"\g<1>" + agent + "@" + agent_digest, text)
if n != 1:
    sys.exit(f"expected one agentImage in {path}, patched {n}")
open(path, "w").write(text)
PY

# CLI pins: the agent-subsystem-versions ConfigMap publishes the CLI each vendor's
# init installs, so the chart values and deploy/ follow the D pins
# (vendors/<vendor>/setup.d). OpenCode has no pin and stays "latest".
python3 - "$repo" "$chart/values.yaml" "$repo/deploy/versions.yaml" <<'PY'
import re, sys
repo, values, versions = sys.argv[1:4]
pins = {}
for vendor in ("claude", "codex", "gemini", "pi"):
    source = open(f"{repo}/packages/agentcore/source/agentcore/vendors/{vendor}/setup.d").read()
    match = re.search(r'enum ' + vendor + r'CliVersion = "([^"]+)";', source)
    if not match:
        sys.exit(f"no {vendor}CliVersion in vendors/{vendor}/setup.d")
    pins[vendor] = match.group(1)
for path, key in ((values, "  {}: "), (versions, "  {}-cli: ")):
    text = open(path).read()
    for vendor, version in pins.items():
        prefix = key.format(vendor)
        text, n = re.subn(r"(?m)^" + re.escape(prefix) + r".*$", prefix + f'"{version}"', text)
        if n != 1:
            sys.exit(f"expected one {prefix.strip()} in {path}, patched {n}")
    open(path, "w").write(text)
PY

# Docs: the install page shows `cosign verify <controller>@sha256:...` so readers
# verify the exact image this release pins. Keep that digest in lockstep too.
python3 - "$repo/website/src/content/docs/setup/install.md" "$controller" "$controller_digest" <<'PY'
import re, sys
path, name, digest = sys.argv[1:4]
text = open(path).read()
new, n = re.subn(re.escape(name) + r"@sha256:[0-9a-f]+", name + "@" + digest, text)
if n < 1:
    sys.exit(f"cosign verify reference {name} not found in {path}")
open(path, "w").write(new)
PY

# Docs: every "install/uninstall this exact release" example has to name a release
# that EXISTS, and the build examples should not advertise a tag three releases old.
# This job runs on the v* tag AFTER the release job published that install.yaml, so
# the ref written here is always a real download — which is why the version lives
# here and not in the website build, where the only versions available are the ones
# bumped at cut time, before the tag is pushed.
#
# Skipped unless REF is a release tag: "latest" is not a valid /releases/download/
# path (that form is /releases/latest/download/, which needs no pinning and is left
# alone by the pattern below).
case "$ref" in
v*)
	python3 - "$ref" \
		"$repo/website/src/content/docs/setup/install.md" \
		"$repo/website/src/content/docs/setup/uninstall.md" \
		"$repo/website/src/content/docs/tasks/batch-runs.md" \
		"$repo/website/src/content/docs/tasks/realtime-sessions.md" \
		"$repo/website/src/content/docs/reference/rbac-and-network.md" \
		"$repo/README.md" <<'PY'
import re, sys
ref, paths = sys.argv[1], sys.argv[2:]
patterns = [
    (re.compile(r"(/releases/download/)[^/]+(/install\.yaml)"), r"\g<1>" + ref + r"\g<2>"),
    (re.compile(r"(?m)^TAG=v\S+"), "TAG=" + ref),
    (re.compile(r"(ai-agent-subsystem//deploy\S*?\?ref=)v[0-9][0-9A-Za-z.+-]*"), r"\g<1>" + ref),
]
landed = 0
for path in paths:
    text = open(path).read()
    for pattern, replacement in patterns:
        text, n = pattern.subn(replacement, text)
        landed += n
    open(path, "w").write(text)
if landed == 0:
    sys.exit("expected version references in the docs, found none to pin")
PY
	grep -q "/releases/download/${ref}/install.yaml" \
		"$repo/website/src/content/docs/setup/install.md" \
		|| { echo "pin failed: ${ref} not written to setup/install.md" >&2; exit 1; }
	grep -q "/releases/download/${ref}/install.yaml" \
		"$repo/website/src/content/docs/setup/uninstall.md" \
		|| { echo "pin failed: ${ref} not written to setup/uninstall.md" >&2; exit 1; }

	# The chart is versioned as the release, in the semver form Helm requires (no v).
	python3 - "${ref#v}" "$chart/Chart.yaml" "$repo/website/src/content/docs/setup/install.md" \
		"$repo/website/src/content/docs/tasks/choose-cli-versions.md" <<'PY'
import re, sys
version, chart, docs, cli_docs = sys.argv[1:5]
text = open(chart).read()
text, n = re.subn(r"(?m)^version: .*$", "version: " + version, text)
text, m = re.subn(r"(?m)^appVersion: .*$", f'appVersion: "{version}"', text)
if n != 1 or m != 1:
    sys.exit(f"expected one version and one appVersion in {chart}, patched {n} and {m}")
open(chart, "w").write(text)
text = open(docs).read()
text, n = re.subn(r"(charts/ai-agent-subsystem --version )\S+", r"\g<1>" + version, text)
text, m = re.subn(r"(charts/ai-agent-subsystem:)\d\S*", r"\g<1>" + version, text)
if n < 1 or m < 1:
    sys.exit(f"expected helm --version and chart cosign references in {docs}, found {n} and {m}")
open(docs, "w").write(text)
text = open(cli_docs).read()
text, n = re.subn(r"(charts/ai-agent-subsystem --version )\S+", r"\g<1>" + version, text)
if n < 1:
    sys.exit(f"expected a helm --version reference in {cli_docs}")
open(cli_docs, "w").write(text)
PY

	# deploy/ carries the same release version the chart renders from appVersion.
	python3 - "${ref#v}" "$repo/deploy/versions.yaml" "$repo/deploy/controller.yaml" <<'PY'
import re, sys
version, versions, controller = sys.argv[1:4]
for path, pattern in ((versions, r"(?m)^(  version: ).*$"),
                      (controller, r"(?m)^(    app\.kubernetes\.io/version: ).*$")):
    text = open(path).read()
    text, n = re.subn(pattern, r'\g<1>"' + version + '"', text)
    if n != 1:
        sys.exit(f"expected one release version in {path}, patched {n}")
    open(path, "w").write(text)
PY
	;;
esac

# Fail loudly if any rewrite did not land a digest — a release must never ship a
# floating tag, and the docs must verify the image it actually pins.
grep -q "digest: ${controller_digest}" "$repo/deploy/kustomization.yaml" \
	|| { echo "pin failed: controller digest not written to deploy/kustomization.yaml" >&2; exit 1; }
grep -q "${controller}@${controller_digest}" "$repo/deploy/controller.yaml" \
	|| { echo "pin failed: controller digest not written to deploy/controller.yaml" >&2; exit 1; }
grep -q "@${agent_digest}" "$repo/deploy/controller.yaml" \
	|| { echo "pin failed: agent digest not written to deploy/controller.yaml" >&2; exit 1; }
grep -q "@${controller_digest}" "$repo/website/src/content/docs/setup/install.md" \
	|| { echo "pin failed: controller digest not written to setup/install.md" >&2; exit 1; }
grep -q "digest: ${controller_digest}" "$chart/values.yaml" \
	|| { echo "pin failed: controller digest not written to the chart's values.yaml" >&2; exit 1; }
grep -q "${agent}@${agent_digest}" "$chart/values.yaml" \
	|| { echo "pin failed: agent digest not written to the chart's values.yaml" >&2; exit 1; }

echo "pinned controller@${controller_digest}  agent@${agent_digest}  (ref=${ref})"
