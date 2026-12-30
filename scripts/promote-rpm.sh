#!/usr/bin/env bash
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# =============================================================================
# promote-rpm.sh — promote an RPM packaging repo to a new upstream
# version.
# =============================================================================
# Given a package `.spec` and its dist-git `sources` file, this rewrites the
# packaging to a new upstream tag:
#   1. Bumps `Version:` to the normalized tag and resets `Release:` to 1
#      (e.g. ".qli%{?dist}").
#   2. Prepends a `%changelog` entry authored by the promotion bot.
#   3. For every `SourceN:` whose URL moves with the version bump, downloads the
#      new tarball from the spec's own URL, verifies it is fetchable, and
#      rewrites the matching line in `sources` with the freshly computed SHA512.
#      Version-independent sources are left untouched.
#
# A spec has a single `Version:`, so all `%{version}`-bearing sources track the
# same version; this detects them by re-expanding the sources before and after
# the bump. The spec's `SourceN:` is the single source of truth for where each
# tarball comes from (GitHub, qartifactory, ...), exactly as resolve-sources.sh
# uses it on a cache miss. At least one source must track `%{version}`.
#
# Usage:
#   promote-rpm.sh --spec <file> --sources <file> --upstream-tag <tag> \
#                  --changelog-name <name> --changelog-email <email> \
#                  [--summary <text>]
#
# Options:
#   --spec <file>            Path to the package `.spec` (required).
#   --sources <file>         Path to the dist-git `sources` file (required).
#   --upstream-tag <tag>     Upstream tag to promote to, e.g. v1.3.0 or 1.3.0
#                            (required).
#   --changelog-name <name>  Author name for the new %changelog entry (required).
#   --changelog-email <mail> Author email for the new %changelog entry (required).
#   --summary <text>         %changelog body line (default:
#                            "New upstream release <tag>").
#   -h, --help               Show this help.
#
# Outputs:
#   pkg-name=<name>
#   version=<new version>
#   previous-version=<old version>
#   tarball=<new tarball filename>
# =============================================================================
set -euo pipefail

SPEC_FILE=""
SOURCES_FILE=""
UPSTREAM_TAG=""
CHANGELOG_NAME=""
CHANGELOG_EMAIL=""
SUMMARY=""

usage() {
    grep '^#' "$0" | sed 's/^# \?//' | sed -n '/^Usage:/,/^====/p' | head -n -1
    exit 0
}

die() { echo "❌ $*" >&2; exit 1; }

while [[ $# -gt 0 ]]; do
    case "$1" in
        --spec)            SPEC_FILE="$2";       shift 2 ;;
        --sources)         SOURCES_FILE="$2";    shift 2 ;;
        --upstream-tag)    UPSTREAM_TAG="$2";    shift 2 ;;
        --changelog-name)  CHANGELOG_NAME="$2";  shift 2 ;;
        --changelog-email) CHANGELOG_EMAIL="$2"; shift 2 ;;
        --summary)         SUMMARY="$2";         shift 2 ;;
        -h|--help)         usage ;;
        *) die "Unknown option: $1" ;;
    esac
done

[[ -n "${SPEC_FILE}" ]]        || die "--spec is required."
[[ -f "${SPEC_FILE}" ]]        || die "spec file not found: ${SPEC_FILE}"
[[ -n "${SOURCES_FILE}" ]]     || die "--sources is required."
[[ -f "${SOURCES_FILE}" ]]     || die "sources file not found: ${SOURCES_FILE}"
[[ -n "${UPSTREAM_TAG}" ]]     || die "--upstream-tag is required."
[[ -n "${CHANGELOG_NAME}" ]]   || die "--changelog-name is required."
[[ -n "${CHANGELOG_EMAIL}" ]]  || die "--changelog-email is required."
command -v rpmspec >/dev/null 2>&1 || die "rpmspec not found (install rpm-build / rpmdevtools)."
command -v sha512sum >/dev/null 2>&1 || die "sha512sum not found."


# Print every SourceN: entry of a spec (macros expanded) as "url<TAB>filename",
# one per line in spec order. The dist-git "<url>#/<filename>" fragment, if
# present, sets the on-disk filename; otherwise it is the URL basename.
list_sources() {
    local spec="$1" line url filename
    rpmspec -P "${spec}" 2>/dev/null \
        | grep -iE '^[[:space:]]*Source[0-9]*:' \
        | sed -E 's/^[[:space:]]*[Ss]ource[0-9]*:[[:space:]]*//' \
        | while IFS= read -r line; do
            [[ -z "${line}" ]] && continue
            url="${line%%#*}"
            if [[ "${line}" == *"#/"* ]]; then
                filename="${line##*#/}"
            else
                filename="$(basename "${url}")"
            fi
            printf '%s\t%s\n' "${url}" "${filename}"
          done
}

NEW_VERSION="${UPSTREAM_TAG#v}"
[[ -n "${NEW_VERSION}" ]] || die "could not derive a version from tag '${UPSTREAM_TAG}'."
echo "ℹ️ Upstream tag '${UPSTREAM_TAG}' -> version '${NEW_VERSION}'"

PKG_NAME="$(rpmspec -q --srpm --qf '%{name}\n' "${SPEC_FILE}" 2>/dev/null | head -n1 || true)"
OLD_VERSION="$(rpmspec -q --srpm --qf '%{version}\n' "${SPEC_FILE}" 2>/dev/null | head -n1 || true)"
[[ -n "${PKG_NAME}" ]]    || die "could not resolve package Name from ${SPEC_FILE}."
[[ -n "${OLD_VERSION}" ]] || die "could not resolve current Version from ${SPEC_FILE}."
echo "ℹ️ Package '${PKG_NAME}' current version '${OLD_VERSION}'"

# Snapshot the sources as expanded at the CURRENT version (before we edit the
# spec) so we can tell which ones move with the version bump.
mapfile -t OLD_SOURCES < <(list_sources "${SPEC_FILE}")
[[ "${#OLD_SOURCES[@]}" -gt 0 ]] || die "no Source: directive found in ${SPEC_FILE}."

if [[ "${NEW_VERSION}" == "${OLD_VERSION}" ]]; then
    die "package is already at version '${OLD_VERSION}'; nothing to promote."
fi
GREATEST="$(printf '%s\n%s\n' "${OLD_VERSION}" "${NEW_VERSION}" | sort -V | tail -n1)"
if [[ "${GREATEST}" != "${NEW_VERSION}" ]]; then
    die "refusing to promote: '${NEW_VERSION}' is older than current '${OLD_VERSION}'."
fi

# ── Rewrite Version: and reset Release: ──────────────
sed -E -i "s/^([[:space:]]*[Vv]ersion:[[:space:]]*).*/\1${NEW_VERSION}/" "${SPEC_FILE}"
# Reset the leading integer of Release to 1, keep everything after it
# (e.g. "1.qli%{?dist}" -> "1.qli%{?dist}", "2%{?dist}" -> "1%{?dist}").
sed -E -i "s/^([[:space:]]*[Rr]elease:[[:space:]]*)[0-9]+(.*)$/\11\2/" "${SPEC_FILE}"

# Assert the Version edit took.
EDITED_VERSION="$(rpmspec -q --srpm --qf '%{version}\n' "${SPEC_FILE}" 2>/dev/null | head -n1 || true)"
[[ "${EDITED_VERSION}" == "${NEW_VERSION}" ]] \
    || die "Version rewrite failed (spec reports '${EDITED_VERSION}', expected '${NEW_VERSION}')."

# Release string as written in the spec, with the dist macro stripped, for the
# changelog's "version-release" token (e.g. "1.2.9-1.qli").
REL_VALUE="$(grep -iE '^[[:space:]]*Release:' "${SPEC_FILE}" | head -n1 \
    | sed -E 's/^[[:space:]]*[Rr]elease:[[:space:]]*//')"
REL_NODIST="$(printf '%s' "${REL_VALUE}" | sed -E 's/%\{\??dist\}//g')"
CHANGELOG_EVR="${NEW_VERSION}-${REL_NODIST}"
[[ -n "${SUMMARY}" ]] || SUMMARY="New upstream release ${UPSTREAM_TAG}"

# ── Prepend a %changelog entry ──────
CHANGELOG_DATE="$(LC_ALL=C date '+%a %b %d %Y')"
grep -qiE '^%changelog[[:space:]]*$' "${SPEC_FILE}" \
    || die "no %changelog section found in ${SPEC_FILE}."

ENTRY_HEADER="* ${CHANGELOG_DATE} ${CHANGELOG_NAME} <${CHANGELOG_EMAIL}> - ${CHANGELOG_EVR}"
ENTRY_BODY="- ${SUMMARY}"
awk -v hdr="${ENTRY_HEADER}" -v body="${ENTRY_BODY}" '
    BEGIN { done = 0 }
    {
        print
        if (!done && $0 ~ /^%changelog[[:space:]]*$/) {
            print hdr
            print body
            print ""
            done = 1
        }
    }
' "${SPEC_FILE}" > "${SPEC_FILE}.tmp" && mv "${SPEC_FILE}.tmp" "${SPEC_FILE}"
echo "ℹ️ Added changelog entry: ${ENTRY_HEADER}"

# Re-expand the sources at the NEW version. All %{version}-bearing sources in a
# spec share the single Version: field, so each one whose expansion changed is
# version-dependent and must be re-fetched + re-hashed; sources that did not
# change (version-independent assets, or ones pinned to a different macro) are
# left untouched.
mapfile -t NEW_SOURCES < <(list_sources "${SPEC_FILE}")
[[ "${#NEW_SOURCES[@]}" -eq "${#OLD_SOURCES[@]}" ]] \
    || die "the source list changed shape after the version bump (old=${#OLD_SOURCES[@]}, new=${#NEW_SOURCES[@]})."

TMP_DIR="$(mktemp -d)"
cleanup() { rm -rf "${TMP_DIR}" 2>/dev/null || true; }
trap cleanup EXIT

UPDATED=0
PRIMARY_TARBALL=""
UPSTREAM_REPO=""
declare -a TARBALLS=()
for i in "${!OLD_SOURCES[@]}"; do
    # Unchanged across the bump -> not version-dependent -> leave it alone.
    [[ "${OLD_SOURCES[$i]}" == "${NEW_SOURCES[$i]}" ]] && continue

    IFS=$'\t' read -r _old_url old_filename <<< "${OLD_SOURCES[$i]}"
    IFS=$'\t' read -r new_url new_filename <<< "${NEW_SOURCES[$i]}"
    # Remember the upstream GitHub repo (owner/name) from the first github.com
    # source, so the workflow can fetch its release notes for the tag.
    if [[ -z "${UPSTREAM_REPO}" && "${new_url}" =~ ^https://github\.com/([^/]+)/([^/]+)(/|$) ]]; then
        UPSTREAM_REPO="${BASH_REMATCH[1]}/${BASH_REMATCH[2]}"
    fi
    case "${new_url}" in
        http://*|https://*|ftp://*) : ;;
        *) die "version-bearing Source is not a downloadable URL: ${new_url}" ;;
    esac

    echo "::group::Updating ${old_filename} -> ${new_filename}"
    echo "ℹ️ Fetching: ${new_url}"
    dest="${TMP_DIR}/${new_filename}"
    if ! curl -fsSL --retry 3 -o "${dest}" "${new_url}"; then
        die "failed to download '${new_filename}' from ${new_url}. Does the tag '${UPSTREAM_TAG}' exist upstream?"
    fi
    digest="$(sha512sum "${dest}" | awk '{print $1}')"
    [[ -n "${digest}" ]] || die "failed to compute SHA512 of ${new_filename}."
    echo "ℹ️ SHA512(${new_filename}) = ${digest}"

    grep -qF "(${old_filename})" "${SOURCES_FILE}" \
        || die "could not find the source line for '(${old_filename})' in ${SOURCES_FILE}."
    new_line="SHA512 (${new_filename}) = ${digest}"
    awk -v old="(${old_filename})" -v newline="${new_line}" '
        index($0, old) { print newline; next }
        { print }
    ' "${SOURCES_FILE}" > "${SOURCES_FILE}.tmp" && mv "${SOURCES_FILE}.tmp" "${SOURCES_FILE}"
    echo "ℹ️ Updated ${SOURCES_FILE}: ${new_line}"
    echo "::endgroup::"

    TARBALLS+=("${new_filename}")
    [[ -n "${PRIMARY_TARBALL}" ]] || PRIMARY_TARBALL="${new_filename}"
    UPDATED=$((UPDATED + 1))
done

[[ "${UPDATED}" -gt 0 ]] \
    || die "no %{version}-dependent Source found to update; 'sources' does not track the package version."
echo "ℹ️ Updated ${UPDATED} version-dependent source(s)."

{
    echo "pkg-name=${PKG_NAME}"
    echo "version=${NEW_VERSION}"
    echo "previous-version=${OLD_VERSION}"
    echo "tarball=${PRIMARY_TARBALL}"
    echo "tarballs=${TARBALLS[*]}"
    echo "updated-sources=${UPDATED}"
    echo "upstream-repo=${UPSTREAM_REPO}"
} >> "${GITHUB_OUTPUT:-/dev/stdout}"

echo "✅ Promoted ${PKG_NAME}: ${OLD_VERSION} -> ${NEW_VERSION}"
