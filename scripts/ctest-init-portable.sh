#!/usr/bin/env bash
# Cross-distro init-container test: build ai-agent-init once on an old-glibc base
# (debian:bullseye, glibc 2.31 — druntime/phobos static, glibc dynamic), then run
# the real binary against a throwaway origin repo on each glibc distro used as a
# Kubernetes base image. Alpine is musl, so it builds + tests natively instead of
# reusing the staged binary. CI (init-container.yml) calls this same script.
#
#   TARGETS="debian:bookworm-slim" ./scripts/ctest-init-portable.sh    # a subset
#   TARGETS="alpine:3.20" ./scripts/ctest-init-portable.sh             # musl only
#   BUILD_ONLY=1 STAGE_DIR=stage ./scripts/ctest-init-portable.sh     # stage the binary, skip tests
#   SKIP_BUILD=1 STAGE_DIR=stage ./scripts/ctest-init-portable.sh     # test a prebuilt binary
#   CONTAINER_ENGINE=podman ./scripts/ctest-init-portable.sh
#   CTEST_CODEX=1 TARGETS="ubuntu:24.04" ./scripts/ctest-init-portable.sh  # also install the default Codex CLI and a chosen one
set -euo pipefail

repo="$(cd "$(dirname "$0")/.." && pwd)"
cd "$repo"

engine="${CONTAINER_ENGINE:-docker}"
builder="${BUILDER_IMAGE:-debian:bullseye}"
targets="${TARGETS:-debian:bookworm-slim ubuntu:24.04 rockylinux:9 amazonlinux:2023 alpine:3.20}"
codex_version="$(sed -n 's/^enum codexCliVersion = "\(.*\)";/\1/p' packages/agentcore/source/agentcore/vendors/codex/setup.d)"
# The limits a kind pod on containerd 2.x gets: an open-file limit of 2^31-64, and the
# init container's 2Gi memory cap. Without the init lowering its own limit, druntime sizes
# a buffer from it in every forked child and the first spawn is OOM-killed (exit -9).
pod_limits=(--ulimit nofile=2147483584:2147483584 -m 2g --memory-swap 2g)
codex_env=(-e "CTEST_CODEX=${CTEST_CODEX:-0}" -e "CTEST_CODEX_VERSION=$codex_version"
	-e "CTEST_CODEX_CHOSEN_VERSION=${CTEST_CODEX_CHOSEN_VERSION:-0.142.5}")

work="$(mktemp -d)"
trap 'rm -rf "$work" 2>/dev/null || true' EXIT

if [ -n "${STAGE_DIR:-}" ]; then
	mkdir -p "$STAGE_DIR"
	stage="$(cd "$STAGE_DIR" && pwd)"
else
	stage="$work/stage"
	mkdir -p "$stage"
fi

glibc_targets=""
musl_targets=""
for img in $targets; do
	case "$img" in
	alpine*) musl_targets="$musl_targets $img" ;;
	*) glibc_targets="$glibc_targets $img" ;;
	esac
done

if [ -n "$glibc_targets" ] || [ "${BUILD_ONLY:-0}" = 1 ]; then
	if [ "${SKIP_BUILD:-0}" != 1 ]; then
		echo ">> building portable ai-agent-init on $builder"
		# bullseye is kept for its glibc 2.31 floor, but Debian has retired it: since
		# 2026-09 the bullseye-security index is frozen past its Valid-Until and its
		# pool is being deleted (glibc 2.31-13+deb11u14 answers 404). So main comes from
		# archive.debian.org, bullseye's permanent home, and only bullseye-security comes
		# from snapshot.debian.org, pinned to when it was whole — a handful of glibc and
		# kernel-header debs, because the snapshot service resets connections under load.
		# archive.debian.org has since lost debs too (libgphobos1 10.2.1-6 answers 404), so
		# the same snapshot also lists bullseye main: apt fetches a version from any source
		# that carries it, falling back to the snapshot when the archive 404s.
		# All indexes are past Valid-Until, so that check is off; signatures are still
		# verified. Plain http: the image has no CA certificates.
		# Linked with lld: bullseye's ld.bfd is binutils 2.35, which splits a retained
		# .tbss so thread-locals alias (see scripts/check-tbss.sh).
		"$engine" run --rm -v "$PWD:/src" -w /src -e DEBIAN_SNAPSHOT="${DEBIAN_SNAPSHOT:-20260830T000000Z}" "$builder" sh -euc '
			export DEBIAN_FRONTEND=noninteractive
			snap="http://snapshot.debian.org/archive"
			printf "%s\n" \
				"deb http://archive.debian.org/debian bullseye main" \
				"deb $snap/debian/$DEBIAN_SNAPSHOT bullseye main" \
				"deb $snap/debian-security/$DEBIAN_SNAPSHOT bullseye-security main" \
				>/etc/apt/sources.list
			rm -f /etc/apt/sources.list.d/*.list
			apt-get -o Acquire::Check-Valid-Until=false -o Acquire::Retries=10 update >/dev/null
			apt-get -o Acquire::Retries=10 install -y --no-install-recommends ldc dub gcc lld libc6-dev zlib1g-dev >/dev/null
			DFLAGS="-link-defaultlib-shared=false -L-lz --linker=lld" dub build :initializer --compiler=ldc2
			scripts/check-tbss.sh packages/initializer/ai-agent-init
		'
		cp packages/initializer/ai-agent-init "$stage/ai-agent-init"
	fi
	chmod +x "$stage/ai-agent-init" 2>/dev/null || true
fi

if [ "${BUILD_ONLY:-0}" = 1 ]; then
	echo ">> build-only: ai-agent-init staged in $stage"
	exit 0
fi

fail=0

if [ -n "$glibc_targets" ]; then
	origin="$work/origin"
	mkdir -p "$origin"
	git -C "$origin" init -q
	git -C "$origin" config user.email ctest@example.com
	git -C "$origin" config user.name ctest
	echo "hello" >"$origin/README.md"
	git -C "$origin" add README.md
	git -C "$origin" -c commit.gpgsign=false commit -qm init
	git -C "$origin" tag v1

	chmod +x scripts/container/run-init.sh 2>/dev/null || true
	for img in $glibc_targets; do
		echo ">> $img"
		"$engine" run --rm "${pod_limits[@]}" "${codex_env[@]}" \
			-v "$stage/ai-agent-init:/usr/local/bin/ai-agent-init:ro" \
			-v "$origin:/origin:ro" \
			-v "$PWD/scripts/container/run-init.sh:/run-init.sh:ro" \
			"$img" /run-init.sh || { echo "<<< $img FAILED >>>"; fail=1; }
	done
fi

for img in $musl_targets; do
	echo ">> $img (native musl build)"
	"$engine" run --rm "${codex_env[@]}" -v "$PWD:/src" -w /src "$img" sh -euc '
		apk add --no-cache ldc dub gcc musl-dev zlib-dev git >/dev/null
		DFLAGS="-link-defaultlib-shared=false -L-lz" dub build :initializer --compiler=ldc2
		scripts/check-tbss.sh packages/initializer/ai-agent-init
		install -m755 packages/initializer/ai-agent-init /usr/local/bin/ai-agent-init
		git config --global user.email ctest@example.com
		git config --global user.name ctest
		mkdir -p /origin && cd /origin && git init -q && echo hello > README.md \
			&& git add README.md && git -c commit.gpgsign=false commit -qm init && git tag v1
		apk del git >/dev/null
		cd /src && sh scripts/container/run-init.sh
	' || { echo "<<< $img FAILED >>>"; fail=1; }
done

[ "$fail" -eq 0 ] && echo "ALL DISTROS PASSED" || echo "SOME DISTROS FAILED"
exit "$fail"
