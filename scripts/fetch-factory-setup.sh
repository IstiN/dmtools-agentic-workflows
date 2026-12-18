#!/usr/bin/env bash
# Extracted byte-for-byte from .github/workflows/factory-teammate.yml
# @ a4cd62f (step: Fetch factory-setup (dmtools-agents releases — no tree checkout)) — stage-2 de-bloat.
# Behavior contract: identical. Invoke with `bash -e` (the GH runner default
# shell for inline `run:`); env block stays on the workflow step.
  set -eu
  # Compat branch: mounted tree wins, untouched.
  if [ -d "${GITHUB_WORKSPACE}/factory-agents" ]; then
    echo "→ compat: factory-agents/ tree is mounted — it wins (FACTORY_ROOT=tree)"
    # Integrity guards (C) — same two checks as the zip path. A stale or
    # partial mounted tree must fail loudly HERE, not later at the
    # ${RUNNER_TEMP}/factory-setup/ literals (PR #107 evidence run failed
    # exactly there). Silent on pass, ::error + exit 1 on fail.
    [ -f "${GITHUB_WORKSPACE}/factory-agents/setup/cache.sh" ] || { echo "::error::compat tree incomplete (no setup/cache.sh) at ${GITHUB_WORKSPACE}/factory-agents"; exit 1; }
    [ -f "${GITHUB_WORKSPACE}/factory-agents/configs/pr_review.json" ] || { echo "::error::compat tree incomplete (no configs/pr_review.json) at ${GITHUB_WORKSPACE}/factory-agents"; exit 1; }
    echo "FACTORY_ROOT=${GITHUB_WORKSPACE}/factory-agents" >> "$GITHUB_ENV"
    # Backs the 12 ${RUNNER_TEMP}/factory-setup/ literals in factory-teammate.yml (L492–1062) — tree mode must expose the tree where zip mode unpacked.
    # Deterministic destination (B): drop any pre-existing real dir/symlink first —
    # bare ln -sfn would silently nest the link INSIDE a real directory (rc=0).
    rm -rf "${RUNNER_TEMP}/factory-setup"
    ln -sfn "${GITHUB_WORKSPACE}/factory-agents" "${RUNNER_TEMP}/factory-setup"
    exit 0
  fi
  # Sealed mode: a caller-supplied LOCAL factory-setup zip is unpacked
  # instead of downloading from IstiN/dmtools-agents — the "secure
  # deployment" shape (artifact + .sha256 sidecar committed in the consumer
  # repo; update = replace BOTH, nothing else touches the setup layer, and
  # a casual in-place edit is impossible by construction). Tree mode stays
  # FIRST: a mounted tree still wins over everything.
  # The .sha256 sidecar is checked when present (sha256sum-format "<hash>
  # <name>", only the hash is compared — the consumer may rename the zip).
  # sha256sum is a given on runners; shasum -a 256 is the macOS fallback so
  # local A/B runs exercise this branch too.
  if [ -n "${FACTORY_SETUP_ZIP:-}" ]; then
    [ -f "${FACTORY_SETUP_ZIP}" ] || { echo "::error::FACTORY_SETUP_ZIP set but not found: ${FACTORY_SETUP_ZIP}"; exit 1; }
    if [ -f "${FACTORY_SETUP_ZIP}.sha256" ]; then
      expected="$(cut -d' ' -f1 "${FACTORY_SETUP_ZIP}.sha256")"
      if command -v sha256sum >/dev/null 2>&1; then
        actual="$(sha256sum "${FACTORY_SETUP_ZIP}" | cut -d' ' -f1)"
      elif command -v shasum >/dev/null 2>&1; then
        actual="$(shasum -a 256 "${FACTORY_SETUP_ZIP}" | cut -d' ' -f1)"
      else
        echo "::error::no sha256 tool found — cannot verify ${FACTORY_SETUP_ZIP}.sha256"; exit 1
      fi
      [ -n "$expected" ] && [ "$expected" = "$actual" ] || { echo "::error::factory-setup zip sha256 mismatch: ${FACTORY_SETUP_ZIP}"; exit 1; }
    fi
    dir="${RUNNER_TEMP}/factory-setup"
    rm -rf "${dir}"
    mkdir -p "${dir}"
    unzip -q "${FACTORY_SETUP_ZIP}" -d "${dir}"
    [ -f "${dir}/setup/cache.sh" ] || { echo "::error::factory-setup incomplete (local zip, no setup/cache.sh)"; exit 1; }
    [ -f "${dir}/configs/pr_review.json" ] || { echo "::error::factory-setup incomplete (local zip, no configs/)"; exit 1; }
    echo "→ factory-setup from LOCAL zip ${FACTORY_SETUP_ZIP} (FACTORY_ROOT=${dir})"
    # NOTE: sealed mode sets NO RESOLVED_AGENTS_TAG — there is no release
    # tag to pin. Callers that ALSO consume runtime packs via
    # DMTOOLS_PACK_REGISTRY must pin the registry knob themselves
    # (AGENTS_KNOB / vars.AGENTS_VERSION); local-zip pack consumers
    # (resolver form 1) are unaffected.
    echo "FACTORY_ROOT=${dir}" >> "$GITHUB_ENV"
    exit 0
  fi
  # awf#25 pin parity: a pinned fleet must never float to newest
  # pack content through a floating registry base. AGENTS_KNOB
  # (concrete tag) wins; 'latest'/unset keeps the historical
  # PACK_TAG resolution below.
  if [ -n "${AGENTS_KNOB}" ] && [ "${AGENTS_KNOB}" != "latest" ]; then
    tag="${AGENTS_KNOB}"
  else
    tag="${PACK_TAG}"
  fi
  # DMTOOLS_PACK_REGISTRY is the dm.ai #579 RESOLVER format — a
  # releases BASE URL (…/releases/latest/download) or a tag URL;
  # only a bare tag can feed `gh release download` directly.
  case "${tag}" in
    http*)
      # …/releases/tag/<tag> pins exactly; anything else (/latest/,
      # /download/) resolves to the newest agents-rel-* tag.
      pinned="$(printf '%s' "${tag}" | sed -n 's#.*/releases/tag/\([A-Za-z0-9._-]\+\).*#\1#p')"
      if [ -n "${pinned}" ] && printf '%s' "${pinned}" | grep -q '^agents-rel-'; then
        tag="${pinned}"
      else
        tag=""
      fi
      ;;
  esac
  if [ -z "${tag}" ]; then
    tag="$(gh release list --repo IstiN/dmtools-agents --limit 10 --json tagName \
      --jq '[.[].tagName | select(startswith("agents-rel-"))] | .[0]')"
    [ -n "${tag}" ] || { echo "::error::no agents-rel-* release found in IstiN/dmtools-agents"; exit 1; }
    echo "::notice::factory-setup from newest release ${tag}"
  fi
  dir="${RUNNER_TEMP}/factory-setup"
  mkdir -p "${dir}"
  tmp="$(mktemp -d)"
  gh release download "${tag}" --repo IstiN/dmtools-agents \
    --pattern 'factory-setup-*.zip' --dir "${tmp}" --clobber
  # A release may carry MORE THAN ONE factory-setup-*.zip (the pack
  # publisher keeps the two latest versions per component — live:
  # agents-rel-20261028-213615 shipped 210111+213613). The glob then
  # expands to two files and unzip reads the second zip as a MEMBER of
  # the first — "caution: filename not matched" (all reviews went red,
  # 2026-10-28). Pick the newest archive deterministically.
  kit_zip="$(ls "${tmp}"/factory-setup-*.zip | sort | tail -1)"
  [ "$(ls "${tmp}"/factory-setup-*.zip | wc -l | tr -d ' ')" -gt 1 ] && \
    echo "::notice::multiple factory-setup zips in ${tag} — using $(basename "${kit_zip}")"
  unzip -q "${kit_zip}" -d "${dir}"
  [ -f "${dir}/setup/cache.sh" ] || { echo "::error::factory-setup incomplete at ${tag} (no setup/cache.sh)"; exit 1; }
  [ -f "${dir}/configs/pr_review.json" ] || { echo "::error::factory-setup incomplete at ${tag} (no configs/)"; exit 1; }
  echo "→ factory-setup from ${tag} (FACTORY_ROOT=${dir})"
  echo "FACTORY_ROOT=${dir}" >> "$GITHUB_ENV"
  # awf#25: the resolved tag feeds the runtime pack registry (see
  # the agent-run step) — setup content and pack content pin
  # together from this point on.
  echo "RESOLVED_AGENTS_TAG=${tag}" >> "$GITHUB_ENV"
