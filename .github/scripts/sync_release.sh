#!/usr/bin/env bash
# ---------------------------------------------------------------------------
# Copyright (C) 2026 HARGRIV KORP SYSTEMS (H-K-Systems/H-K-S/HKS) (XDA Senior Member). All rights reserved.
#
# This software and its source code are PROPRIETARY and CONFIDENTIAL.
# Unauthorized copying, modification, or distribution of this file,
# via any medium is strictly prohibited.
#
# Any use of this code in other projects, whether commercial or non-commercial,
# is allowed ONLY with the explicit written permission of the author.
# ---------------------------------------------------------------------------

set -euo pipefail
shopt -s nullglob

RELEASE_TAG="${RELEASE_TAG:-binaries}"
FORCE_REUPLOAD="${FORCE_REUPLOAD:-false}"

if [ -z "${GITHUB_REPOSITORY:-}" ]; then
    echo "[X] GITHUB_REPOSITORY is not set."
    exit 1
fi

TARGET_BASE_URL="https://github.com/${GITHUB_REPOSITORY}/releases/download/${RELEASE_TAG}/"

# Ensure target GitHub release exists
if ! gh api "repos/${GITHUB_REPOSITORY}/releases/tags/${RELEASE_TAG}" >/dev/null 2>&1; then
    echo "[*] Creating release '${RELEASE_TAG}'..."
    gh release create "${RELEASE_TAG}" \
        --title "H-K-S Binaries" \
        --notes "Automated rolling binary and OTA release synchronized from repository manifests."
fi

# Load existing release asset names and SHA-256 digests from GitHub API
declare -A remote_digests=()
while IFS=$'\t' read -r asset_name asset_digest; do
    asset_name="${asset_name%$'\r'}"
    asset_digest="${asset_digest%$'\r'}"
    if [ -n "${asset_name}" ]; then
        remote_digests["${asset_name}"]="${asset_digest}"
    fi
done < <(gh api "repos/${GITHUB_REPOSITORY}/releases/tags/${RELEASE_TAG}" --jq '.assets[] | "\(.name)\t\(.digest // "")"')

# Resolve a manifest entry to a physical file inside the repository
resolve_file() {
    local orig_url="$1"
    local folder="$2"
    local fname="$3"

    if [[ "${orig_url}" == *"/raw/main/"* ]]; then
        local subpath="${orig_url#*/raw/main/}"
        subpath="${subpath#/}"
        subpath="${subpath%/}"
        if [ -n "${subpath}" ] && [ -f "${subpath}/${fname}" ]; then
            printf '%s\n' "${subpath}/${fname}"
            return 0
        fi
    fi

    if [ -n "${folder}" ] && [ -f "${folder}/${fname}" ]; then
        printf '%s\n' "${folder}/${fname}"
        return 0
    fi

    local found
    found="$(find . -maxdepth 4 -not -path './.git/*' -not -path './.github/*' -type f -name "${fname}" -print -quit)"
    if [ -n "${found}" ]; then
        printf '%s\n' "${found#./}"
        return 0
    fi

    return 1
}

manifests=(*_manifest.json)
if [ ${#manifests[@]} -eq 0 ]; then
    echo "[X] No *_manifest.json files found in repository root."
    exit 1
fi

declare -A upload_queue=()
missing_files=()
any_manifest_updated=false
skipped_count=0

for manifest in "${manifests[@]}"; do
    tmp_manifest="$(mktemp)"
    cp "${manifest}" "${tmp_manifest}"
    manifest_updated=false

    group_count="$(jq '.groups | length' "${tmp_manifest}")"
    for (( idx=0; idx<group_count; idx++ )); do
        folder="$(jq -r ".groups[${idx}].folder // \"\"" "${tmp_manifest}" | tr -d '\r')"
        orig_base_url="$(jq -r ".groups[${idx}].base_url // \"\"" "${tmp_manifest}" | tr -d '\r')"
        has_top_sha="$(jq -r ".groups[${idx}] | has(\"sha256\")" "${tmp_manifest}" | tr -d '\r')"
        mapfile -t group_files < <(jq -r ".groups[${idx}].files[]?" "${tmp_manifest}" | tr -d '\r')

        if [ "${orig_base_url}" != "${TARGET_BASE_URL}" ]; then
            echo "[URL] ${manifest} [group ${idx}]: ${orig_base_url:-none} -> ${TARGET_BASE_URL}"
            jq --tab --argjson idx "${idx}" --arg url "${TARGET_BASE_URL}" '.groups[$idx].base_url = $url' "${tmp_manifest}" > "${tmp_manifest}.next"
            mv "${tmp_manifest}.next" "${tmp_manifest}"
            manifest_updated=true
        fi

        new_hashes_json="{}"
        single_file_sha=""

        for fname in "${group_files[@]}"; do
            [ -z "${fname}" ] && continue

            if ! resolved="$(resolve_file "${orig_base_url}" "${folder}" "${fname}")"; then
                missing_files+=("${manifest}: ${fname}")
                continue
            fi

            local_sha="$(sha256sum "${resolved}" | awk '{print $1}')"
            single_file_sha="${local_sha}"
            manifest_sha="$(jq -r --arg f "${fname}" ".groups[${idx}].hashes[\$f] // \"\"" "${tmp_manifest}" | tr -d '\r')"
            remote_digest="${remote_digests[${fname}]:-}"

            new_hashes_json="$(jq -nc --argjson obj "${new_hashes_json}" --arg k "${fname}" --arg v "${local_sha}" '$obj + {($k): $v}')"

            if [ "${manifest_sha}" != "${local_sha}" ]; then
                echo "[HASH] ${manifest} -> ${fname}: ${manifest_sha:-none} -> ${local_sha:0:12}"
                manifest_updated=true
                upload_queue["${fname}"]="${resolved}"
            elif [ "${FORCE_REUPLOAD}" = "true" ] || [ "${remote_digest}" != "sha256:${local_sha}" ]; then
                upload_queue["${fname}"]="${resolved}"
            else
                echo "[OK] Unchanged: ${fname} (${local_sha:0:12})"
                skipped_count=$((skipped_count + 1))
            fi
        done

        old_hashes_json="$(jq -c ".groups[${idx}].hashes // {}" "${tmp_manifest}" | tr -d '\r')"
        if [ "${old_hashes_json}" != "${new_hashes_json}" ]; then
            jq --tab --argjson idx "${idx}" --argjson h "${new_hashes_json}" '.groups[$idx].hashes = $h' "${tmp_manifest}" > "${tmp_manifest}.next"
            mv "${tmp_manifest}.next" "${tmp_manifest}"
            manifest_updated=true
        fi

        if [ "${has_top_sha}" = "true" ] && [ ${#group_files[@]} -eq 1 ] && [ -n "${single_file_sha}" ]; then
            old_top_sha="$(jq -r ".groups[${idx}].sha256 // \"\"" "${tmp_manifest}" | tr -d '\r')"
            if [ "${old_top_sha}" != "${single_file_sha}" ]; then
                jq --tab --argjson idx "${idx}" --arg s "${single_file_sha}" '.groups[$idx].sha256 = $s' "${tmp_manifest}" > "${tmp_manifest}.next"
                mv "${tmp_manifest}.next" "${tmp_manifest}"
                manifest_updated=true
            fi
        fi
    done

    if [ "${manifest_updated}" = "true" ]; then
        jq --tab '.' "${tmp_manifest}" > "${manifest}"
        any_manifest_updated=true
    fi
    rm -f "${tmp_manifest}"

    final_manifest_sha="$(sha256sum "${manifest}" | awk '{print $1}')"
    remote_manifest_digest="${remote_digests[${manifest}]:-}"
    if [ "${manifest_updated}" = "true" ] || [ "${FORCE_REUPLOAD}" = "true" ] || [ "${remote_manifest_digest}" != "sha256:${final_manifest_sha}" ]; then
        upload_queue["${manifest}"]="${manifest}"
    fi
done

# Commit updated manifests back to repository without triggering a recursive workflow run
if [ "${any_manifest_updated}" = "true" ]; then
    git config user.name "github-actions[bot]"
    git config user.email "41898282+github-actions[bot]@users.noreply.github.com"
    git add -- *_manifest.json
    if ! git diff --cached --quiet; then
        echo "[GIT] Committing updated manifest URLs and SHA-256 hashes..."
        git commit -m "chore(manifest): sync release URLs and SHA-256 hashes [skip ci]"
        git push
    fi
fi

uploaded_count=0
if [ ${#upload_queue[@]} -gt 0 ]; then
    mapfile -t sorted_assets < <(printf '%s\n' "${!upload_queue[@]}" | sort)
    for asset_name in "${sorted_assets[@]}"; do
        local_path="${upload_queue[${asset_name}]}"
        echo "[UP] Uploading: ${asset_name}..."
        gh release upload "${RELEASE_TAG}" "${local_path}" --clobber
        uploaded_count=$((uploaded_count + 1))
    done
else
    echo "[OK] All manifest URLs, hashes, and release assets are up to date."
fi

echo ""
echo "=== Release Sync Summary (${RELEASE_TAG}) ==="
echo "Uploaded / Updated : ${uploaded_count}"
echo "Unchanged (Skipped): ${skipped_count}"
echo "Manifests Updated  : ${any_manifest_updated}"
echo "Force Re-upload    : ${FORCE_REUPLOAD}"

if [ ${#missing_files[@]} -gt 0 ]; then
    echo "Missing in repo    : ${#missing_files[@]}"
    for item in "${missing_files[@]}"; do
        echo "  - ${item}"
    done
fi
