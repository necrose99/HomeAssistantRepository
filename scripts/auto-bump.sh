#!/usr/bin/env bash
set -euo pipefail

# 1. Create timestamped dev branch
BRANCH="dev-$(date +%Y%m%d-%H%M%S)"
git checkout main
git pull --ff-only
git checkout -b "${BRANCH}"

# 2. Generate bump-check.toml dynamically from overlay ebuilds
cat << 'EOF' > bump-check.toml
[__config__]
oldver = "old_ver.json"
newver = "new_ver.json"
EOF

python3 - << 'PY'
import glob, os, re

entries = []
old_vers = {}

for ebuild in sorted(glob.glob("*/*/*.ebuild")):
    parts = ebuild.split("/")
    cat, pkg, filename = parts[0], parts[1], parts[2]
    if cat in ("metadata", "profiles", "acct-user", "acct-group", "virtual"):
        continue
    # Strip -rX revision and .ebuild
    ver_match = re.match(rf"^{re.escape(pkg)}-([0-9][0-9a-zA-Z._-]*?)(?:-r[0-9]+)?\.ebuild$", filename)
    if not ver_match:
        continue
    ver = ver_match.group(1)
    if ver.startswith("9999"):
        continue

    atom = f"{cat}/{pkg}"
    # Keep highest version if multiple exist
    old_vers[atom] = ver

    with open(ebuild, "r", encoding="utf-8", errors="ignore") as f:
        content = f.read()

    if "pypi" in content:
        pypi_name = pkg
        m = re.search(r'^PYPI_PN="([^"]+)"', content, re.M)
        if m:
            pypi_name = m.group(1)
        entries.append(f'["{atom}"]\nsource = "pypi"\npypi = "{pypi_name}"\n')
    elif "github.com/" in content:
        m = re.search(r'github\.com/([^/]+/[^/"\'\s]+)', content)
        if m:
            repo = m.group(1).removesuffix(".git")
            entries.append(f'["{atom}"]\nsource = "github"\ngithub = "{repo}"\nuse_latest_release = true\nprefix = "v"\n')

with open("bump-check.toml", "a", encoding="utf-8") as f:
    f.write("\n" + "\n".join(entries))

import json
with open("old_ver.json", "w", encoding="utf-8") as f:
    json.dump(old_vers, f, indent=2, sort_keys=True)
PY

# 3. Run nvchecker to find upstream bumps
nvchecker -c bump-check.toml

# 4. Bump ebuilds, update Manifests, and test with ebuildtester
UPDATED=0
while IFS= read -r line; do
    # nvchecker outputs: [I ...] category/pkg updated to X.Y.Z
    if [[ "$line" =~ ([a-z0-9-]+/[a-zA-Z0-9_+-]+)\ updated\ to\ ([0-9a-zA-Z._-]+) ]]; then
        ATOM="${BASH_REMATCH[1]}"
        NEW_VER="${BASH_REMATCH[2]}"
        PKG="${ATOM#*/}"

        OLD_EBUILD=$(ls "${ATOM}/${PKG}"-*.ebuild | grep -v '9999' | sort -V | tail -n1)
        NEW_EBUILD="${ATOM}/${PKG}-${NEW_VER}.ebuild"

        if [[ -n "$OLD_EBUILD" && ! -f "$NEW_EBUILD" ]]; then
            cp "$OLD_EBUILD" "$NEW_EBUILD"
            pushd "$ATOM" >/dev/null
            pkgdev manifest
            popd >/dev/null

            # Optional: Test build in clean stage3 container via ebuildtester
            if command -v ebuildtester >/dev/null 2>&1; then
                ebuildtester --atom "=${ATOM}-${NEW_VER}" --python-targets python3_13 || {
                    echo "ebuildtester failed for ${ATOM}-${NEW_VER}, reverting..."
                    git checkout -- "$ATOM"
                    rm -f "$NEW_EBUILD"
                    continue
                }
            fi

            git add "$ATOM"
            git commit -m "${ATOM}: bump to ${NEW_VER}"
            UPDATED=1
        fi
    fi
done < <(nvchecker -c bump-check.toml 2>&1)

# 5. Commit bump-check.toml & push dev branch to trigger GitHub Actions QA
git add bump-check.toml
if ! git diff --cached --quiet; then
    git commit -m "chore: update bump-check.toml"
fi

if [[ "$UPDATED" -eq 1 ]]; then
    git push -u origin "${BRANCH}"
    echo "Pushed ${BRANCH}. GitHub Actions will run QA and open a PR if passing."
else
    echo "No package bumps found. Cleaning up ${BRANCH}."
    git checkout main
    git branch -D "${BRANCH}"
fi
