#!/usr/bin/env bash
set -euo pipefail

HELMRELEASE_PATH="$1"
PR_NUMBER="${PR_NUMBER:-}"
if [[ -z "$PR_NUMBER" ]]; then
  echo "PR_NUMBER not set" >&2
  exit 1
fi

BASE_REF="${GITHUB_BASE_REF:-master}"

# 1. Extract the base and head HelmRelease state independently. Rendering both
# charts with the head values would hide values-only changes such as image tags.
BASE_HELMRELEASE=$(git show "origin/${BASE_REF}:$HELMRELEASE_PATH")
CHART_NAME=$(yq -r '.spec.chart.spec.chart' "$HELMRELEASE_PATH")
CHART_PATH="${CHART_NAME#./}"
SOURCE_KIND=$(yq -r '.spec.chart.spec.sourceRef.kind' "$HELMRELEASE_PATH")
SOURCE_NAME=$(yq -r '.spec.chart.spec.sourceRef.name' "$HELMRELEASE_PATH")

WORK_DIR=$(mktemp -d)
trap 'rm -rf -- "$WORK_DIR"' EXIT

find_source_file() {
  local source_kind="$1"
  local source_name="$2"

  {
    find infrastructure/ apps/ -name "*.yaml" \
      -not -path "*/templates/*" \
      -not -path "*/charts/*" \
      -print0 \
      | SOURCE_KIND="$source_kind" SOURCE_NAME="$source_name" \
        xargs -0 -r yq e \
          'select(.kind == strenv(SOURCE_KIND) and .metadata.name == strenv(SOURCE_NAME)) | filename' \
      | head -n 1
  } || true
}

pull_chart() {
  local chart_ref="$1"
  local chart_version="$2"
  local destination="$3"
  local -a pull_args=(pull "$chart_ref" --untar --untardir "$destination")

  if [[ -n "$chart_version" ]]; then
    pull_args+=(--version "$chart_version")
  fi

  helm "${pull_args[@]}"
}

find_pulled_chart() {
  local destination="$1"
  local chart_file

  chart_file=$(find "$destination" -mindepth 2 -maxdepth 2 -type f -name Chart.yaml -print -quit)
  if [[ -z "$chart_file" ]]; then
    echo "ERROR: Helm did not extract a chart under '$destination'" >&2
    exit 1
  fi

  dirname "$chart_file"
}

prepare_chart_dependencies() {
  local chart_path="$1"

  if [[ "$(yq -r '.dependencies | length' "$chart_path/Chart.yaml")" -gt 0 ]]; then
    helm dependency build "$chart_path"
  fi
}

# 2. Resolve the old and new chart directories according to the Flux source
# kind. GitRepository charts are paths inside a Git artifact; chart versions
# only apply to HelmRepository sources.
case "$SOURCE_KIND" in
  HelmRepository)
    SOURCE_FILE=$(find_source_file "$SOURCE_KIND" "$SOURCE_NAME")
    if [[ -z "$SOURCE_FILE" ]]; then
      echo "ERROR: Could not find $SOURCE_KIND '$SOURCE_NAME' under infrastructure/ or apps/" >&2
      exit 1
    fi

    OLD_VERSION=$(printf '%s\n' "$BASE_HELMRELEASE" | yq -r '.spec.chart.spec.version // ""')
    NEW_VERSION=$(yq -r '.spec.chart.spec.version // ""' "$HELMRELEASE_PATH")
    REPO_URL=$(yq -r '.spec.url' "$SOURCE_FILE")
    REPO_TYPE=$(yq -r '.spec.type // "default"' "$SOURCE_FILE")
    OLD_CHART_DIR="$WORK_DIR/old-chart"
    NEW_CHART_DIR="$WORK_DIR/new-chart"
    mkdir -p "$OLD_CHART_DIR" "$NEW_CHART_DIR"

    if [[ "${REPO_TYPE,,}" == "oci" ]]; then
      CHART_REF="${REPO_URL%/}/${CHART_NAME}"
      echo "Pulling OCI chart: $CHART_REF"
    elif [[ "$REPO_TYPE" == "default" || -z "$REPO_TYPE" ]]; then
      helm repo add "$SOURCE_NAME" "$REPO_URL" --force-update
      CHART_REF="$SOURCE_NAME/$CHART_NAME"
    else
      echo "ERROR: Unsupported HelmRepository type '$REPO_TYPE' for '$SOURCE_NAME'" >&2
      exit 1
    fi

    pull_chart "$CHART_REF" "$OLD_VERSION" "$OLD_CHART_DIR"
    pull_chart "$CHART_REF" "$NEW_VERSION" "$NEW_CHART_DIR"
    OLD_CHART_PATH=$(find_pulled_chart "$OLD_CHART_DIR")
    NEW_CHART_PATH=$(find_pulled_chart "$NEW_CHART_DIR")
    ;;

  GitRepository)
    SOURCE_FILE=$(find_source_file "$SOURCE_KIND" "$SOURCE_NAME")
    if [[ -z "$SOURCE_FILE" ]]; then
      echo "ERROR: Could not find $SOURCE_KIND '$SOURCE_NAME' under infrastructure/ or apps/" >&2
      exit 1
    fi

    BASE_CHART_TREE="$WORK_DIR/base-tree"
    HEAD_CHART_TREE="$WORK_DIR/head-tree"
    mkdir -p "$BASE_CHART_TREE" "$HEAD_CHART_TREE"

    # A chart present in this checkout belongs to this repository. Preserve the
    # base and PR chart revisions so chart-template changes are also previewed.
    if [[ -f "$CHART_PATH/Chart.yaml" ]] \
      && git cat-file -e "origin/${BASE_REF}:$CHART_PATH/Chart.yaml" 2>/dev/null; then
      git archive "origin/${BASE_REF}" "$CHART_PATH" | tar -x -C "$BASE_CHART_TREE"
      git archive HEAD "$CHART_PATH" | tar -x -C "$HEAD_CHART_TREE"
      OLD_CHART_PATH="$BASE_CHART_TREE/$CHART_PATH"
      NEW_CHART_PATH="$HEAD_CHART_TREE/$CHART_PATH"
    else
      GIT_URL=$(yq -r '.spec.url' "$SOURCE_FILE")
      GIT_BRANCH=$(yq -r '.spec.ref.branch // ""' "$SOURCE_FILE")
      GIT_TAG=$(yq -r '.spec.ref.tag // ""' "$SOURCE_FILE")
      GIT_COMMIT=$(yq -r '.spec.ref.commit // ""' "$SOURCE_FILE")
      GIT_SEMVER=$(yq -r '.spec.ref.semver // ""' "$SOURCE_FILE")
      GIT_SOURCE_DIR="$WORK_DIR/git-source"

      if [[ -n "$GIT_SEMVER" ]]; then
        echo "ERROR: GitRepository semver refs are not supported for '$SOURCE_NAME'" >&2
        exit 1
      elif [[ -n "$GIT_COMMIT" ]]; then
        git clone --filter=blob:none --no-checkout "$GIT_URL" "$GIT_SOURCE_DIR"
        git -C "$GIT_SOURCE_DIR" fetch --depth 1 origin "$GIT_COMMIT"
        git -C "$GIT_SOURCE_DIR" checkout --detach FETCH_HEAD
      elif [[ -n "$GIT_TAG" ]]; then
        git clone --depth 1 --branch "$GIT_TAG" "$GIT_URL" "$GIT_SOURCE_DIR"
      elif [[ -n "$GIT_BRANCH" ]]; then
        git clone --depth 1 --branch "$GIT_BRANCH" "$GIT_URL" "$GIT_SOURCE_DIR"
      else
        git clone --depth 1 "$GIT_URL" "$GIT_SOURCE_DIR"
      fi

      OLD_CHART_PATH="$GIT_SOURCE_DIR/$CHART_PATH"
      NEW_CHART_PATH="$GIT_SOURCE_DIR/$CHART_PATH"
    fi

    if [[ ! -f "$OLD_CHART_PATH/Chart.yaml" || ! -f "$NEW_CHART_PATH/Chart.yaml" ]]; then
      echo "ERROR: Chart path '$CHART_PATH' was not found in GitRepository '$SOURCE_NAME'" >&2
      exit 1
    fi

    prepare_chart_dependencies "$OLD_CHART_PATH"
    if [[ "$NEW_CHART_PATH" != "$OLD_CHART_PATH" ]]; then
      prepare_chart_dependencies "$NEW_CHART_PATH"
    fi
    ;;

  *)
    echo "ERROR: Unsupported HelmRelease source kind '$SOURCE_KIND' for '$SOURCE_NAME'" >&2
    exit 1
    ;;
esac

# 3. Resolve the values each side is actually rendered with. Flux merges every
# .spec.valuesFrom entry in order (later entries overwrite earlier ones) and
# then overlays the inline .spec.values, so the resolved files are handed to
# `helm -f` in exactly that order.
#
# SOPS-encrypted sources are never decrypted here: this workflow runs on a
# public repository and publishes its output as a PR comment, so decrypting
# would print real credentials. Encrypted entries are skipped and reported in
# the comment instead. Because the same ciphertext applies to both sides, the
# old->new comparison stays correct as long as the ciphertext is unchanged;
# a changed ciphertext is reported explicitly.
VALUES_SOURCES=()
VALUES_NOTES=()
declare -A ENCRYPTED_DIGESTS=()

# A valuesFrom referent must be in the HelmRelease's namespace. Each app gets
# its namespace from the Flux Kustomization covering its directory, so search
# the HelmRelease's own directory first, then its top-level tree
# (apps/<app>, infrastructure/<area>), and never the whole repository: generic
# names such as `helm-values` would otherwise match another app's object.
HR_DIR=$(dirname "$HELMRELEASE_PATH")
APP_DIR=$(printf '%s\n' "$HELMRELEASE_PATH" | cut -d/ -f1-2)
LOOKUP_SCOPES=("$HR_DIR")
[[ "$APP_DIR" != "$HR_DIR" ]] && LOOKUP_SCOPES+=("$APP_DIR")

values_source() {
  local entry="$1" existing
  for existing in "${VALUES_SOURCES[@]:-}"; do
    [[ "$existing" == "$entry" ]] && return 0
  done
  VALUES_SOURCES+=("$entry")
}

values_note() {
  local entry="$1" existing
  for existing in "${VALUES_NOTES[@]:-}"; do
    [[ "$existing" == "$entry" ]] && return 0
  done
  VALUES_NOTES+=("$entry")
  echo "NOTE: $entry" >&2
}

all_yaml_at_ref() {
  git ls-tree -r --name-only "$1" -- "$2" 2>/dev/null \
    | grep -E '\.ya?ml$' \
    | grep -vE '(^|/)(templates|charts)/' || true
}

all_kustomizations_at_ref() {
  git ls-tree -r --name-only "$1" -- "$2" 2>/dev/null \
    | grep -iE '(^|/)kustomization\.ya?ml$' || true
}

# candidate_files_at_ref <ref> <fixed-string> <pathspec>
# A values referent is always named in the file that references or defines it,
# so one git grep is enough to narrow the search; parsing every manifest in the
# scope per valuesFrom entry would be needlessly slow.
candidate_files_at_ref() {
  local ref="$1" pattern="$2" pathspec="$3"
  git grep -l -F "$pattern" "$ref" -- "$pathspec" 2>/dev/null \
    | sed 's/^[^:]*://' \
    | grep -E '\.ya?ml$' \
    | grep -vE '(^|/)(templates|charts)/' || true
}

is_sops_encrypted() {
  local file="$1"
  # A whole-file SOPS payload is a single ENC[...] scalar; a partially
  # encrypted file carries a top-level `sops:` metadata block.
  grep -qE '^ENC\[AES256_GCM,|^sops:$' "$file" 2>/dev/null
}

# extract_object_key <ref> <kind> <name> <key>
# Print the content of <key> from the ConfigMap/Secret <kind>/<name> as it
# exists at <ref>, looking only at the file list given on stdin. Returns 1 when
# the object or the key is absent.
extract_object_key() {
  local ref="$1" kind="$2" name="$3" key="$4"
  local file object value

  while IFS= read -r file; do
    [[ -z "$file" ]] && continue
    object=$(git show "$ref:$file" 2>/dev/null \
      | KIND="$kind" NAME="$name" yq eval-all \
        'select(.kind == strenv(KIND) and .metadata.name == strenv(NAME))' - 2>/dev/null) || continue
    [[ -z "$object" || "$object" == "null" ]] && continue

    value=$(printf '%s\n' "$object" | KEY="$key" yq -r '.stringData[strenv(KEY)] // ""' - 2>/dev/null) || value=""
    if [[ -n "$value" ]]; then
      printf '%s\n' "$value"
      return 0
    fi

    value=$(printf '%s\n' "$object" | KEY="$key" yq -r '.data[strenv(KEY)] // ""' - 2>/dev/null) || value=""
    if [[ -n "$value" ]]; then
      # A SOPS-encrypted .data value is not base64; pass it through unchanged
      # so the caller reports it as encrypted instead of "not found".
      if [[ "$kind" == "Secret" && "$value" != ENC\[* ]]; then
        printf '%s' "$value" | base64 -d 2>/dev/null || return 1
        printf '\n'
      else
        printf '%s\n' "$value"
      fi
      return 0
    fi
  done

  return 1
}

# read_object_key <ref> <kind> <name> <key>
# Resolve the referenced ConfigMap/Secret within LOOKUP_SCOPES, falling back to
# a full scan of each scope for manifests whose name is not written as a plain
# `name: <ref>` line.
read_object_key() {
  local ref="$1" kind="$2" name="$3" key="$4" scope

  for scope in "${LOOKUP_SCOPES[@]}"; do
    extract_object_key "$ref" "$kind" "$name" "$key" \
        < <(candidate_files_at_ref "$ref" "name: $name" "$scope") && return 0
    extract_object_key "$ref" "$kind" "$name" "$key" \
        < <(all_yaml_at_ref "$ref" "$scope") && return 0
  done
  return 1
}

# extract_generated_key <ref> <generator> <name> <key>
# Resolve a values key produced by a kustomize configMapGenerator or
# secretGenerator (`files` or `literals`) in the kustomization files given on
# stdin. Generated objects do not exist as files, so they must be resolved
# from their generator.
extract_generated_key() {
  local ref="$1" generator="$2" name="$3" key="$4"
  local kustomization dir object path literal

  while IFS= read -r kustomization; do
    [[ -z "$kustomization" ]] && continue
    dir=$(dirname "$kustomization")
    object=$(git show "$ref:$kustomization" 2>/dev/null \
      | NAME="$name" yq eval-all -o=json ".${generator}[]? | select((.name // .metadata.name) == strenv(NAME))" - 2>/dev/null) || continue
    [[ -z "$object" || "$object" == "null" ]] && continue
    object=$(printf '%s\n' "$object" | jq -c . 2>/dev/null) || continue

    path=$(printf '%s\n' "$object" | jq -r --arg k "$key" '
      [ ((.files // [])[]
          | if test("=") then {key: (split("=")[0]), path: (split("=")[1])}
            else {key: (split("/") | .[-1]), path: .} end) ]
      | map(select(.key == $k)) | .[0].path // empty')

    if [[ -n "$path" ]]; then
      [[ "$dir" == "." ]] && dir=""
      if git cat-file -e "$ref:${dir:+$dir/}$path" 2>/dev/null; then
        git show "$ref:${dir:+$dir/}$path"
        return 0
      fi
    fi

    literal=$(printf '%s\n' "$object" | jq -r --arg k "$key" '
      [ ((.literals // [])[]
          | select(test("="))
          | {key: (split("=")[0]), value: (split("=")[1:] | join("="))}) ]
      | map(select(.key == $k)) | .[0].value // empty')

    if [[ -n "$literal" ]]; then
      printf '%s\n' "$literal"
      return 0
    fi
  done

  return 1
}

read_generated_key() {
  local ref="$1" generator="$2" name="$3" key="$4" scope

  for scope in "${LOOKUP_SCOPES[@]}"; do
    extract_generated_key "$ref" "$generator" "$name" "$key" \
        < <(candidate_files_at_ref "$ref" "name: $name" "$scope/*kustomization.y*ml") && return 0
    extract_generated_key "$ref" "$generator" "$name" "$key" \
        < <(all_kustomizations_at_ref "$ref" "$scope") && return 0
  done
  return 1
}

# collect_values_files <ref> <side> <helmrelease-yaml> <values-dir> <array-name>
# Writes the inline values file plus one file per resolvable valuesFrom entry
# and fills the named array with those paths in Flux merge order.
collect_values_files() {
  local ref="$1" side="$2" helmrelease="$3" values_dir="$4" array_name="$5"
  local -n resolved_files="$array_name"
  local entries kind name key optional index=0 target digest

  mkdir -p "$values_dir"
  entries=$(printf '%s\n' "$helmrelease" \
    | yq -o json -I=0 '.spec.valuesFrom // []' - \
    | jq -r '.[] | [(.kind // ""), (.name // ""), (.valuesKey // "values.yaml"), (.optional // false | tostring)] | @tsv')

  while IFS=$'\t' read -r kind name key optional; do
    [[ -z "$kind" ]] && continue
    index=$((index + 1))
    target="$values_dir/values-from-$index.yaml"

    case "$kind" in
      ConfigMap|Secret) ;;
      *)
        values_note "$kind/$name: valuesFrom kind '$kind' is not supported (ConfigMap and Secret only)"
        continue
        ;;
    esac

    if read_object_key "$ref" "$kind" "$name" "$key" > "$target" 2>/dev/null; then
      :
    elif read_generated_key "$ref" \
        "$([[ "$kind" == "Secret" ]] && echo secretGenerator || echo configMapGenerator)" \
        "$name" "$key" > "$target" 2>/dev/null; then
      :
    else
      if [[ "$optional" == "true" ]]; then
        values_note "$kind/$name: valuesKey '$key' not found (optional, ignored as Flux would)"
      elif [[ "$side" == "head" ]]; then
        # Flux refuses to reconcile a HelmRelease whose required valuesFrom
        # source is missing, so a preview rendered without it would be wrong.
        echo "ERROR: $kind/$name: required valuesKey '$key' not found under ${LOOKUP_SCOPES[*]} at $ref; Flux would fail this HelmRelease" >&2
        exit 1
      else
        values_note "$kind/$name: required valuesKey '$key' not found on the base branch ($ref); the base side was rendered without it"
      fi
      continue
    fi

    if is_sops_encrypted "$target"; then
      digest=$(sha256sum "$target" | cut -d' ' -f1)
      ENCRYPTED_DIGESTS["$side|$kind/$name/$key"]="$digest"
      values_note "$kind/$name: valuesKey '$key' is SOPS-encrypted (never decrypted in CI) and was excluded from both renders; anything it sets is missing from this preview"
      continue
    fi

    values_source "$kind/$name: valuesKey '$key' resolved from the repository"
    resolved_files+=("$target")
  done <<< "$entries"

  local inline="$values_dir/inline-values.json"
  printf '%s\n' "$helmrelease" | yq -o json '.spec.values // {}' > "$inline"
  # Flux applies inline values last, so they must be merged last.
  resolved_files+=("$inline")
}

OLD_VALUES_FILES=()
NEW_VALUES_FILES=()
# Separate directories per side: the file names are positional
# (values-from-N.yaml, inline-values.json), so a shared directory would let
# the head side overwrite the base side and hide values-only changes.
collect_values_files "origin/${BASE_REF}" base "$BASE_HELMRELEASE" "$WORK_DIR/values-base" OLD_VALUES_FILES
collect_values_files HEAD head "$(cat "$HELMRELEASE_PATH")" "$WORK_DIR/values-head" NEW_VALUES_FILES

# A PR that only re-encrypts a values Secret produces identical plaintext
# renderings, which would otherwise look like "no changes".
for entry in "${!ENCRYPTED_DIGESTS[@]}"; do
  side=${entry%%|*}
  source_id=${entry#*|}
  if [[ "$side" == base ]]; then
    counterpart="head|$source_id"
    if [[ -z "${ENCRYPTED_DIGESTS[$counterpart]:-}" ]]; then
      values_note "$source_id: encrypted values exist on the base branch but not on this PR"
    elif [[ "${ENCRYPTED_DIGESTS[$counterpart]}" != "${ENCRYPTED_DIGESTS[$entry]}" ]]; then
      values_note "$source_id: encrypted values changed in this PR — that change is not visible in the diff below"
    fi
  elif [[ -z "${ENCRYPTED_DIGESTS[base|$source_id]:-}" ]]; then
    values_note "$source_id: encrypted values added in this PR — they are not visible in the diff below"
  fi
done

# Remove chart version labels that always change with the chart version
clean_manifest() {
  yq eval '
    del(.. | select(has("metadata")) .metadata.labels."helm.sh/chart") |
    del(.. | select(has("metadata")) .metadata.labels."chart") |
    del(.. | select(has("metadata")) .metadata.labels."app.kubernetes.io/version")
  ' -
}

# Render twice so fields generated randomly by a chart can be identified. A
# field is ignored only when it changes between identical renders on both the
# base and head sides; a generated-to-explicit value change remains visible.
render_manifest() {
  local chart_path="$1"
  local output_file="$2"
  shift 2
  local -a values_args=()
  local values_file note

  for values_file in "$@"; do
    values_args+=(-f "$values_file")
  done

  if ! helm template pr-preview "$chart_path" "${values_args[@]}" --namespace dummy \
      | clean_manifest > "$output_file"; then
    echo "ERROR: helm template failed for chart '$chart_path'" >&2
    for note in "${VALUES_NOTES[@]:-}"; do
      [[ -n "$note" ]] && printf '  skipped values source: %s\n' "$note" >&2
    done
    exit 1
  fi
}

find_nondeterministic_paths() {
  local old_first="$1"
  local old_second="$2"
  local new_first="$3"
  local new_second="$4"
  local output_file="$5"

  jq -n \
    --slurpfile old_first "$old_first" \
    --slurpfile old_second "$old_second" \
    --slurpfile new_first "$new_first" \
    --slurpfile new_second "$new_second" '
      def differing_paths($left; $right):
        (([$left | paths(scalars)] + [$right | paths(scalars)]) | unique) as $all_paths
        | [$all_paths[] as $path
            | select(($left | getpath($path)) != ($right | getpath($path)))
            | $path];

      differing_paths($old_first[0]; $old_second[0]) as $old_random
      | differing_paths($new_first[0]; $new_second[0]) as $new_random
      | [$old_random[] as $path
          | select(any($new_random[]; . == $path))
          | $path]
      | unique
    ' > "$output_file"
}

OLD_MANIFEST_FILE="$WORK_DIR/old-manifests.yaml"
OLD_CONTROL_FILE="$WORK_DIR/old-manifests-control.yaml"
NEW_MANIFEST_FILE="$WORK_DIR/new-manifests.yaml"
NEW_CONTROL_FILE="$WORK_DIR/new-manifests-control.yaml"
render_manifest "$OLD_CHART_PATH" "$OLD_MANIFEST_FILE" "${OLD_VALUES_FILES[@]}"
render_manifest "$OLD_CHART_PATH" "$OLD_CONTROL_FILE" "${OLD_VALUES_FILES[@]}"
render_manifest "$NEW_CHART_PATH" "$NEW_MANIFEST_FILE" "${NEW_VALUES_FILES[@]}"
render_manifest "$NEW_CHART_PATH" "$NEW_CONTROL_FILE" "${NEW_VALUES_FILES[@]}"

OLD_MANIFEST_JSON="$WORK_DIR/old-manifests.json"
OLD_CONTROL_JSON="$WORK_DIR/old-manifests-control.json"
NEW_MANIFEST_JSON="$WORK_DIR/new-manifests.json"
NEW_CONTROL_JSON="$WORK_DIR/new-manifests-control.json"
yq eval-all -o json -I=0 '[.]' "$OLD_MANIFEST_FILE" > "$OLD_MANIFEST_JSON"
yq eval-all -o json -I=0 '[.]' "$OLD_CONTROL_FILE" > "$OLD_CONTROL_JSON"
yq eval-all -o json -I=0 '[.]' "$NEW_MANIFEST_FILE" > "$NEW_MANIFEST_JSON"
yq eval-all -o json -I=0 '[.]' "$NEW_CONTROL_FILE" > "$NEW_CONTROL_JSON"

NONDETERMINISTIC_PATHS="$WORK_DIR/nondeterministic-paths.json"
find_nondeterministic_paths \
  "$OLD_MANIFEST_JSON" "$OLD_CONTROL_JSON" \
  "$NEW_MANIFEST_JSON" "$NEW_CONTROL_JSON" \
  "$NONDETERMINISTIC_PATHS"

if [[ "$(jq 'length' "$NONDETERMINISTIC_PATHS")" -gt 0 ]]; then
  OLD_NORMALIZED_JSON="$WORK_DIR/old-manifests-normalized.json"
  NEW_NORMALIZED_JSON="$WORK_DIR/new-manifests-normalized.json"
  jq --slurpfile paths "$NONDETERMINISTIC_PATHS" 'delpaths($paths[0])' \
    "$OLD_MANIFEST_JSON" > "$OLD_NORMALIZED_JSON"
  jq --slurpfile paths "$NONDETERMINISTIC_PATHS" 'delpaths($paths[0])' \
    "$NEW_MANIFEST_JSON" > "$NEW_NORMALIZED_JSON"
  yq -P '.[] | split_doc' "$OLD_NORMALIZED_JSON" > "$OLD_MANIFEST_FILE"
  yq -P '.[] | split_doc' "$NEW_NORMALIZED_JSON" > "$NEW_MANIFEST_FILE"
fi

diff_output=$(git diff --no-index -- "$OLD_MANIFEST_FILE" "$NEW_MANIFEST_FILE") || true

# 4. Post PR comment
MAX_COMMENT_SIZE=65536

values_section() {
  [[ ${#VALUES_SOURCES[@]} -eq 0 && ${#VALUES_NOTES[@]} -eq 0 ]] && return 0
  local entry
  printf '%s\n' ""
  printf '%s\n' "### Values used for this preview"
  for entry in "${VALUES_SOURCES[@]:-}"; do
    [[ -n "$entry" ]] && printf '%s\n' "- $entry"
  done
  for entry in "${VALUES_NOTES[@]:-}"; do
    [[ -n "$entry" ]] && printf '%s\n' "- ⚠️ $entry"
  done
}

if [[ -n "$diff_output" ]]; then
  # Add a diff header
  header="## :eyes: HelmRelease Diff for \`$HELMRELEASE_PATH\`"
  full_body="${header}"$'\n'$'```diff\n'"${diff_output}"$'\n''```'

  if [[ ${#full_body} -le $MAX_COMMENT_SIZE ]]; then
    { printf '%s\n' "$full_body"; values_section; } | gh pr comment "$PR_NUMBER" --body-file -
  else
    echo "Diff too large (${#full_body} chars) – creating Gist..."

    GIST_URL=$(GH_TOKEN="$GH_GIST_TOKEN" gh gist create \
      --public \
      --desc "Helm diff for ${HELMRELEASE_PATH} (PR #${PR_NUMBER})" \
      --filename "diff.md" \
      <<< "$full_body")

    comment_body="## :eyes: HelmRelease Diff for \`$HELMRELEASE_PATH\`"
    comment_body+=$'\n\n'"⚠️ The diff is too large to display inline."
    comment_body+=$'\n\n'"🔗 **[View full diff in Gist](${GIST_URL})**"

    { printf '%s\n' "$comment_body"; values_section; } | gh pr comment "$PR_NUMBER" --body-file -
  fi
else
  { echo "No changes detected."; values_section; } | gh pr comment "$PR_NUMBER" --body-file -
fi
