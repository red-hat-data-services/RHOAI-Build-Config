#!/usr/bin/env bash
set -euo pipefail

# Nightly bundle builds record their image in schedule/catalog-github-trigger.txt.
# Both FBC publishers render the bundle pinned in catalog/catalog-patch.yaml.
# Advance that shared pin only when the triggered bundle commit already contains
# the pinned commit. A nightly bundle that is behind or diverged must not replace
# the pin: that is what rolled component images back on 27 November 2026.
bundle_git_commit() {
    local image=$1
    skopeo inspect --no-tags --override-arch amd64 --override-os linux "docker://${image#docker://}" \
        | jq -r '.Labels["git.commit"] // empty'
}

github_compare() {
    local base=$1
    local head=$2
    local token=${RHOAI_GITHUB_TOKEN:-${GITHUB_TOKEN:-}}
    if [[ -z "$token" || -z "${GITHUB_REPOSITORY:-}" ]]; then
        echo "error: RHOAI_GITHUB_TOKEN and GITHUB_REPOSITORY are required to compare bundle commits" >&2
        return 1
    fi
    curl -fsSL \
        -H "Authorization: Bearer ${token}" \
        -H "Accept: application/vnd.github+json" \
        "https://api.github.com/repos/${GITHUB_REPOSITORY}/compare/${base}...${head}"
}

pin_action_for_compare() {
    local status=$1
    local behind_by=$2
    if [[ "$status" == "identical" || ( "$status" == "ahead" && "$behind_by" == "0" ) ]]; then
        echo adopt
    else
        echo keep
    fi
}

advance_catalog_pin_to_nightly_bundle() {
    local trigger_file="${BRANCH}/schedule/catalog-github-trigger.txt"
    local patch_file="${BRANCH}/catalog/catalog-patch.yaml"
    local trigger_image pinned_image trigger_commit pinned_commit compare_json status behind_by action

    if [[ ! -f "$trigger_file" ]]; then
        echo "error: missing nightly bundle trigger ${trigger_file}" >&2
        return 1
    fi
    trigger_image=$(awk 'NF { gsub(/[[:space:]]/, ""); print; exit }' "$trigger_file")
    pinned_image=$(yq -e '.patch["olm.bundle"][0]' "$patch_file")
    if [[ ! "$trigger_image" =~ ^quay\.io/rhoai/odh-operator-bundle@sha256:[0-9a-f]{64}$ ]]; then
        echo "error: nightly bundle trigger is not a pinned bundle digest: ${trigger_image}" >&2
        return 1
    fi
    if [[ "$trigger_image" == "$pinned_image" ]]; then
        echo "Catalog pin already matches the nightly bundle trigger"
        return 0
    fi

    trigger_commit=$(bundle_git_commit "$trigger_image")
    pinned_commit=$(bundle_git_commit "$pinned_image")
    if [[ -z "$trigger_commit" || -z "$pinned_commit" ]]; then
        echo "error: bundle image is missing a git.commit label (trigger=${trigger_commit:-<empty>}, pin=${pinned_commit:-<empty>})" >&2
        return 1
    fi
    compare_json=$(github_compare "$pinned_commit" "$trigger_commit")
    status=$(jq -er '.status' <<< "$compare_json")
    behind_by=$(jq -er '.behind_by' <<< "$compare_json")
    action=$(pin_action_for_compare "$status" "$behind_by")
    if [[ "$action" == "adopt" ]]; then
        echo "Advancing catalog pin from ${pinned_image} (${pinned_commit}) to ${trigger_image} (${trigger_commit})"
        TRIGGER_IMAGE="$trigger_image" yq e -i '.patch["olm.bundle"][0] = strenv(TRIGGER_IMAGE)' "$patch_file"
        return 0
    fi
    echo "Keeping catalog pin ${pinned_image} (${pinned_commit})."
    echo "Nightly bundle ${trigger_image} (${trigger_commit}) does not contain that commit (status=${status}, behind_by=${behind_by})."
}

publish_mode=

generate_catalogs() {
    #Declare basic variables
    BUILD_CONFIG_PATH=${BRANCH}/config/build-config.yaml
    PREVIOUS_BUILD_CONFIG_PATH=${PREVIOUS_BRANCH}/config/build-config.yaml

    RHOAI_VERSION=v${BRANCH/rhoai-/}
    COMPONENT_SUFFIX=${RHOAI_VERSION//./-}

    PREVIOUS_RHOAI_VERSION=v${PREVIOUS_BRANCH/rhoai-/}
    PREVIOUS_COMPONENT_SUFFIX=${PREVIOUS_RHOAI_VERSION//./-}

    OPERATOR_BUNDLE_COMPONENT_NAME=odh-operator-bundle

    PATCH_YAML_PATH=${BRANCH}/catalog/catalog-patch.yaml
    PREVIOUS_PATCH_YAML_PATH=${PREVIOUS_BRANCH}/catalog/catalog-patch.yaml

    OC_TOKEN=$(echo $OC_TOKEN | awk '{$1=$1};1' | tr -d '\n')
    #Generate the catalog for the latest bundle
    #podman login quay.io -u ${RHOAI_QUAY_RO_USERNAME} -p ${RHOAI_QUAY_RO_TOKEN}
    BASE64_AUTH=$(echo -n "${RHOAI_QUAY_RO_USERNAME}:${RHOAI_QUAY_RO_TOKEN}" | base64 -w 0)
    mkdir -p "${HOME}/.docker"
    echo '{"auths":{"quay.io/rhoai/odh-operator-bundle":{"username":"'"${RHOAI_QUAY_RO_USERNAME}"'","password":"'"${RHOAI_QUAY_RO_TOKEN}"'","email":"","auth":"'"${BASE64_AUTH}"'"}}}' > ${HOME}/.docker/config.json
    APPLICATION_NAME=rhoai-${COMPONENT_SUFFIX}
    echo "APPLICATION_NAME = $APPLICATION_NAME"

    # Both workflows publish to the same branch. Render the bundle pinned in
    # its catalog patch and derive the build metadata from that same image.
    # Nightly runs first move that pin forward to the triggered bundle when
    # the triggered commit already contains the pinned commit.
    if [[ "$publish_mode" == "nightly" ]]; then
        advance_catalog_pin_to_nightly_bundle
    fi
    CATALOG_BUILD_ARGS_FILE_PATH=${BRANCH}/catalog/catalog_build_args.map
    BUNDLE_IMAGE=$(yq -e '.patch["olm.bundle"][0]' "$PATCH_YAML_PATH")
    echo "BUNDLE_IMAGE = $BUNDLE_IMAGE"
    python3 utils/utils/fbc-processor/fbc-processor.py \
        -op extract-snapshot-images -o utils/snapshot_images.json \
        -v "$BRANCH" -f "$OPERATOR_BUNDLE_COMPONENT_NAME" -b "$BUILD_CONFIG_PATH" \
        --catalog-build-args-file-path "$CATALOG_BUILD_ARGS_FILE_PATH" \
        --use-existing-digests -p "$PATCH_YAML_PATH"
    BUNDLE_IMAGE="$BUNDLE_IMAGE" yq e -i '.stable.bundles[0].image = strenv(BUNDLE_IMAGE)' utils/utils/fbc-processor/fbc-semver-template.yaml

    # Render the previous bundle declared alongside its channel entries.
    # Snapshot selection can return a different version and leave those entries unresolved.
    PREVIOUS_BUNDLE_IMAGE=$(yq -e '.patch["olm.bundle"][0]' "$PREVIOUS_PATCH_YAML_PATH")
    echo "PREVIOUS_BUNDLE_IMAGE = $PREVIOUS_BUNDLE_IMAGE"
    cp -f utils/utils/fbc-processor/fbc-semver-template.yaml utils/utils/fbc-processor/previous-fbc-semver-template.yaml
    PREVIOUS_BUNDLE_IMAGE="$PREVIOUS_BUNDLE_IMAGE" yq e -i '.stable.bundles[0].image = strenv(PREVIOUS_BUNDLE_IMAGE)' utils/utils/fbc-processor/previous-fbc-semver-template.yaml

    #Generate the single bundle catalog === sbc
    CSV_META_MIN_OCP_VERSION=417
    WORK_DIR=utils/utils/fbc
    mkdir -p ${WORK_DIR}
    BUNDLE_OBJECT_SINGLE_BUNDLE_PATH=${WORK_DIR}/bundle_object_sbc_semver.yaml
    CSV_META_SINGLE_BUNDLE_PATH=${WORK_DIR}/csv_meta_sbc_semver.yaml
    CSV_META_OPM_FLAG="--migrate-level=bundle-object-to-csv-metadata"

    DOCKER_CONFIG=${HOME}/.docker/ opm alpha render-template semver -o yaml utils/utils/fbc-processor/fbc-semver-template.yaml > ${BUNDLE_OBJECT_SINGLE_BUNDLE_PATH}
    DOCKER_CONFIG=${HOME}/.docker/ opm alpha render-template semver ${CSV_META_OPM_FLAG} -o yaml utils/utils/fbc-processor/fbc-semver-template.yaml > ${CSV_META_SINGLE_BUNDLE_PATH}



    #Previous Release - Generate the single bundle catalog === sbc
    PREVIOUS_BUNDLE_OBJECT_SINGLE_BUNDLE_PATH=${WORK_DIR}/previous_bundle_object_sbc_semver.yaml
    PREVIOUS_CSV_META_SINGLE_BUNDLE_PATH=${WORK_DIR}/previous_csv_meta_sbc_semver.yaml

    DOCKER_CONFIG=${HOME}/.docker/ opm alpha render-template semver -o yaml utils/utils/fbc-processor/previous-fbc-semver-template.yaml > ${PREVIOUS_BUNDLE_OBJECT_SINGLE_BUNDLE_PATH}
    DOCKER_CONFIG=${HOME}/.docker/ opm alpha render-template semver ${CSV_META_OPM_FLAG} -o yaml utils/utils/fbc-processor/previous-fbc-semver-template.yaml > ${PREVIOUS_CSV_META_SINGLE_BUNDLE_PATH}



    PCC_BUNDLE_OBJECT_CATALOG_YAML_PATH=main/pcc/bundle_object_catalog.yaml
    PCC_CSV_META_CATALOG_YAML_PATH=main/pcc/csv_meta_catalog.yaml

    PUSH_PIPELINE_PATH=${BRANCH}/.tekton/rhoai-fbc-fragment-${COMPONENT_SUFFIX}-push.yaml
    PREVIOUS_PUSH_PIPELINE_PATH=${PREVIOUS_BRANCH}/.tekton/rhoai-fbc-fragment-${PREVIOUS_COMPONENT_SUFFIX}-push.yaml

    while IFS= read -r value;
    do
        #Declare FBC processing variables
        OPENSHIFT_VERSION=$value
        # Encode both parts so v5.0 (500) also meets the 4.17 (417) threshold.
        IFS=. read -r OCP_MAJOR OCP_MINOR <<< "${OPENSHIFT_VERSION#v}"
        NUMERIC_OCP_VERSION=$((OCP_MAJOR * 100 + OCP_MINOR))
        echo "OPENSHIFT_VERSION=$OPENSHIFT_VERSION"
        OUTPUT_CATALOG_PATH=${BRANCH}/catalog/${OPENSHIFT_VERSION}/rhods-operator/catalog.yaml

        PCC_CATALOG_YAML_PATH=main/pcc/catalog-${OPENSHIFT_VERSION}.yaml
        SINGLE_BUNDLE_PATH=${BUNDLE_OBJECT_SINGLE_BUNDLE_PATH}
        if [[ $NUMERIC_OCP_VERSION -ge $CSV_META_MIN_OCP_VERSION ]]; then SINGLE_BUNDLE_PATH=${CSV_META_SINGLE_BUNDLE_PATH}; fi
        python3 utils/utils/fbc-processor/fbc-processor.py -op catalog-patch -b ${BUILD_CONFIG_PATH} -c ${PCC_CATALOG_YAML_PATH} -p ${PATCH_YAML_PATH} -s ${SINGLE_BUNDLE_PATH} -o ${OUTPUT_CATALOG_PATH} --push-pipeline-yaml-path ${PUSH_PIPELINE_PATH} --push-pipeline-operation "$push_pipeline_operation"

        PREVIOUS_SINGLE_BUNDLE_PATH=${PREVIOUS_BUNDLE_OBJECT_SINGLE_BUNDLE_PATH}
        if [[ $NUMERIC_OCP_VERSION -ge $CSV_META_MIN_OCP_VERSION ]]; then PREVIOUS_SINGLE_BUNDLE_PATH=${PREVIOUS_CSV_META_SINGLE_BUNDLE_PATH}; fi
        python3 utils/utils/fbc-processor/fbc-processor.py -op catalog-patch -b ${PREVIOUS_BUILD_CONFIG_PATH} -c ${OUTPUT_CATALOG_PATH} -p ${PREVIOUS_PATCH_YAML_PATH} -s ${PREVIOUS_SINGLE_BUNDLE_PATH} -o ${OUTPUT_CATALOG_PATH} --push-pipeline-yaml-path ${PREVIOUS_PUSH_PIPELINE_PATH} --push-pipeline-operation "$push_pipeline_operation"


        #cat ${OUTPUT_CATALOG_PATH}
    done < <(yq eval '.config.supported-ocp-versions.build[].name' $BUILD_CONFIG_PATH)
}

validate_catalogs() {
    BUILD_CONFIG_PATH=${BRANCH}/config/build-config.yaml
    SHIPPED_RHOAI_VERSIONS_PATH=main/pcc/released_rhoai_versions.txt
    CATALOG_FOLDER_PATH=${BRANCH}/catalog
    GLOBAL_CONFIG_PATH=main/config/new-config.yaml

    PYTHONPATH=utils/utils/processors python3 -m validator.catalog_validator \
      -op validate-catalogs \
      --build-config-path ${BUILD_CONFIG_PATH} \
      --catalog-folder-path ${CATALOG_FOLDER_PATH} \
      --shipped-rhoai-versions-path ${SHIPPED_RHOAI_VERSIONS_PATH} \
      --global-config-path ${GLOBAL_CONFIG_PATH}
}

main() {
    publish_mode=${1:-}
    push_pipeline_operation=enable
    if [[ "$publish_mode" == "nightly" ]]; then
        push_pipeline_operation=disable
    fi

    git -C "$BRANCH" config user.name "Openshift-AI DevOps"
    git -C "$BRANCH" config user.email "openshift-ai-devops@redhat.com"

    local attempt push_output
    for attempt in 1 2 3; do
        generate_catalogs
        validate_catalogs

        if [[ "$publish_mode" == "nightly" ]]; then
            # PaC starts the scheduled PipelineRun from the validated catalog commit.
            date +'%d-%m-%Y %H:%M:%S:%3N' > "$BRANCH/schedule/catalog-tekton-trigger.txt"
        fi
        git -C "$BRANCH" add -A
        if git -C "$BRANCH" diff --staged --quiet; then
            exit 0
        fi
        git -C "$BRANCH" commit -m "Updating the catalog.yaml with latest images and patches"
        if push_output=$(LC_ALL=C git -C "$BRANCH" push --porcelain origin "HEAD:refs/heads/$BRANCH" 2>&1); then
            printf '%s\n' "$push_output"
            exit 0
        fi
        printf '%s\n' "$push_output" >&2
        if [[ $attempt == 3 ]] || ! grep -Eq '^!.*\[rejected\] \((fetch first|non-fast-forward)\)$' <<< "$push_output"; then
            exit 1
        fi

        echo "Release branch advanced during attempt $attempt. Regenerating from its latest tip."
        git -C "$BRANCH" fetch --depth=1 origin "refs/heads/$BRANCH"
        git -C "$BRANCH" reset --hard FETCH_HEAD
        git -C "$PREVIOUS_BRANCH" restore -- .
        git -C utils restore -- .
    done
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    main "$@"
fi
