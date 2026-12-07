#!/usr/bin/env bash
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "${REPO_ROOT}"

DEFAULT_BRANCH="master"
NODE_EBUILDER_BIN="${NODE_EBUILDER_BIN:-node-ebuilder}"
# Falls back to /etc/node-ebuilder/config.json5 if no local config is present
NODE_EBUILDER_CFG="${NODE_EBUILDER_CFG:-/etc/node-ebuilder/config.json5}"

# 1. Create timestamped dev branch from master
BRANCH="dev-$(date +%Y%m%d-%H%M%S)"
git checkout "${DEFAULT_BRANCH}"
git pull --ff-only
git checkout -b "${BRANCH}"

# 2. Generate bump-check.toml & old_ver.json from existing overlay ebuilds
cat << 'EOF' > bump-check.toml
[__config__]
oldver = "old_ver.json"
newver = "new_ver.json"
EOF

python3 - << 'PY'
import glob, json, re

entries = []
old_vers = {}

for ebuild in sorted(glob.glob("*/*/*.ebuild")):
    cat, pkg, filename = ebuild.split("/")
    if cat in ("metadata", "profiles", "acct-user", "acct-group", "virtual", "scripts", "eclass"):
        continue

    ver_match = re.match(rf"^{re.escape(pkg)}-([0-9][0-9a-zA-Z._-]*?)(?:-r[0-9]+)?\.ebuild$", filename)
    if not ver_match:
        continue
    ver = ver_match.group(1)
    if ver.startswith("9999"):
        continue

    atom = f"{cat}/{pkg}"
    old_vers[atom] = ver

    with open(ebuild, "r", encoding="utf-8", errors="ignore") as f:
        content = f.read()

    if "npmv1" in content:
        npm_pkg = pkg
        m_pkg = re.search(r'^NPM_PKG_NAME="([^"]+)"', content, re.M)
        m_scope = re.search(r'^NPM_SCOPE="([^"]+)"', content, re.M)
        if m_pkg:
            npm_pkg = m_pkg.group(1)
        if m_scope:
            npm_pkg = f"@{m_scope.group(1)}/{npm_pkg}"
        entries.append(f'["{atom}"]\nsource = "npm"\nnpm = "{npm_pkg}"\n')

    elif "pypi" in content:
        pypi_name = pkg
        m = re.search(r'^PYPI_PN="([^"]+)"', content, re.M)
        if m:
            pypi_name = m.group(1)
        entries.append(f'["{atom}"]\nsource = "pypi"\npypi = "{pypi_name}"\n')

    elif "https://github.com" in content:
        m = re.search(r'github\.com/([^/]+/[^/"\'\s]+)', content)
        if m:
            repo = m.group(1).removesuffix(".git")
            entries.append(f'["{atom}"]\nsource = "github"\ngithub = "{repo}"\nuse_latest_release = true\nprefix = "v"\n')

with open("bump-check.toml", "a", encoding="utf-8") as f:
    f.write("\n" + "\n".join(entries))

with open("old_ver.json", "w", encoding="utf-8") as f:
    json.dump(old_vers, f, indent=2, sort_keys=True)
PY

# 3. Check upstream versions via nvchecker
NV_OUTPUT=$(nvchecker -c bump-check.toml 2>&1 || true)
echo "${NV_OUTPUT}"

# 4. Process bumps
UPDATED=0
while IFS= read -r line; do
    if [[ "$line" =~ ([a-z0-9-]+/[a-zA-Z0-9_+-]+)\ updated\ to\ ([0-9a-zA-Z._-]+) ]]; then
        ATOM="${BASH_REMATCH[1]}"
        NEW_VER="${BASH_REMATCH[2]}"
        CAT="${ATOM%/*}"
        PKG="${ATOM#*/}"

        OLD_EBUILD=$(ls "${ATOM}/${PKG}"-*.ebuild 2>/dev/null | grep -v '9999' | sort -V | tail -n1 || true)
        NEW_EBUILD="${ATOM}/${PKG}-${NEW_VER}.ebuild"

        [[ -z "$OLD_EBUILD" || -f "$NEW_EBUILD" ]] && continue

        if grep -q "npmv1" "$OLD_EBUILD"; then
            echo "==> Bumping Node.js/TS package ${ATOM} to ${NEW_VER} via node-ebuilder..."
            if ! command -v "${NODE_EBUILDER_BIN}" >/dev/null 2>&1; then
                echo "WARNING: ${NODE_EBUILDER_BIN} not found; emerge app-portage/node-ebuilder first."
                continue
            fi

            TMP_DIR=$(mktemp -d)
            NPM_PKG=$(grep -E '^NPM_PKG_NAME=' "$OLD_EBUILD" | cut -d'"' -f2 || echo "$PKG")
            NPM_SCOPE=$(grep -E '^NPM_SCOPE=' "$OLD_EBUILD" | cut -d'"' -f2 || true)
            [[ -n "$NPM_SCOPE" ]] && FULL_NPM="@${NPM_SCOPE}/${NPM_PKG}" || FULL_NPM="${NPM_PKG}"

            (
                cd "$TMP_DIR"
                npm pack "${FULL_NPM}@${NEW_VER}" --quiet
                tar -xzf ./*.tgz
            )

            CFG_ARG=()
            [[ -f "${NODE_EBUILDER_CFG}" ]] && CFG_ARG=(-c "${NODE_EBUILDER_CFG}")

            "${NODE_EBUILDER_BIN}" \
                "${CFG_ARG[@]}" \
                --target-dir "${REPO_ROOT}" \
                --category "${CAT}" \
                --dir "${TMP_DIR}/package"

            rm -rf "$TMP_DIR"
            pushd "$ATOM" >/dev/null
            pkgdev manifest
            popd >/dev/null
        else
            echo "==> Bumping standard/Python package ${ATOM} to ${NEW_VER}..."
            cp "$OLD_EBUILD" "$NEW_EBUILD"
            pushd "$ATOM" >/dev/null
            pkgdev manifest
            popd >/dev/null
        fi

        if command -v ebuildtester >/dev/null 2>&1; then
            if ! ebuildtester --atom "=${ATOM}-${NEW_VER}" --python-targets python3_13; then
                echo "ERROR: ebuildtester failed for ${ATOM}-${NEW_VER}; reverting..."
                git checkout -- "$ATOM"
                rm -f "$NEW_EBUILD"
                continue
            fi
        fi

        git add "$ATOM"
        git commit -m "${ATOM}: bump to ${NEW_VER}"
        UPDATED=1
    fi
done <<< "${NV_OUTPUT}"

# 5. Commit bump-check.toml & push dev branch to trigger GitHub Actions QA
git add bump-check.toml
if ! git diff --cached --quiet; then
    git commit -m "chore: update bump-check.toml"
fi

if [[ "$UPDATED" -eq 1 ]]; then
    git push -u origin "${BRANCH}"
    echo "Pushed ${BRANCH}. GitHub Actions QA will run and open a PR against ${DEFAULT_BRANCH}."
else
    echo "No package bumps applied. Cleaning up ${BRANCH}."
    git checkout "${DEFAULT_BRANCH}"
    git branch -D "${BRANCH}"
fi
