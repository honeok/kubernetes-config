#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
#
# Description: The script updates kubernetes core image versions and syncs newer images to alibaba cloud container registry.
# Copyright (c) 2026 honeok <i@honeok.com>

set -eEuo pipefail

export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:$PATH

: "${ALIYUN_REGISTRY:?missing ALIYUN_REGISTRY}"
: "${ALIYUN_NAMESPACE:?missing ALIYUN_NAMESPACE}"

# 获取最新三个版本分支的全部正式版本
mapfile -t VERSIONS < <(
    git ls-remote --tags --refs --sort=-v:refname https://github.com/kubernetes/kubernetes.git | cut -f2 | sed 's#refs/tags/##' |
        grep -E '^v[0-9]+\.[0-9]+\.[0-9]+$' | awk -F. '{k=$1"."$2; if (!(k in a)) a[k]=++n; if (a[k]<=3) print}'
)

_green() {
    printf "\033[32m%b\033[0m\n" "$*"
}

_yellow() {
    printf "\033[33m%b\033[0m\n" "$*"
}

_info() {
    printf "%s %s %s\n" "$(date "+%F %T")" "$(_green "INFO")" "$*"
}

_warn() {
    printf "%s %s %s\n" "$(date "+%F %T")" "$(_yellow "WARN")" "$*"
}

# 小写转换
to_lower() {
    tr '[:upper:]' '[:lower:]'
}

# 同步至阿里云镜像仓库
sync_images() {
    local image tag src_image dst_image src_digest dst_digest

    image="$1" tag="$2"

    src_image="$image:$tag"
    dst_image="$ALIYUN_REGISTRY/$ALIYUN_NAMESPACE/${image##*/}:$tag"

    # --format: 将输出格式化为 Go 模板
    # --no-tags: 跳过仓库中可用 Tag 的查询
    src_digest="$(skopeo inspect --format '{{.Digest}}' --no-tags --retry-times 3 "docker://$src_image")"
    dst_digest="$(skopeo inspect --format '{{.Digest}}' --no-tags --retry-times 3 "docker://$dst_image" 2> /dev/null || true)"

    if [ "$src_digest" != "$dst_digest" ]; then
        _info "Syncing $dst_image"
        # --all: 若源镜像为多架构镜像, 则复制所有架构的镜像
        # --preserve-digests: 复制镜像时保留源镜像的所有 Digest
        skopeo copy --all --preserve-digests --retry-times 3 "docker://$image@$src_digest" "docker://$dst_image"
    else
        _warn "$dst_image already up to date."
    fi
}

# 更新镜像版本
update_md() {
    local image tag

    image="$1" tag="$2"

    sed -i "s#^$image:.*#$image:$tag#" k8s-images.md
}

main() {
    local version image pid
    local -a images pids

    for version in "${VERSIONS[@]}"; do
        curl -L -O "https://dl.k8s.io/release/$version/bin/$(uname -s | to_lower)/$(dpkg --print-architecture | to_lower)/kubeadm"
        curl -L -O "https://dl.k8s.io/release/$version/bin/$(uname -s | to_lower)/$(dpkg --print-architecture | to_lower)/kubeadm.sha256"
        sha256sum -c <<< "$(< kubeadm.sha256) kubeadm" && chmod +x ./kubeadm
        mapfile -t images < <(./kubeadm config images list --kubernetes-version "$version")
        rm -f kubeadm kubeadm.sha256

        # 并发同步当前版本所需的全部镜像
        pids=()
        for image in "${images[@]}"; do
            sync_images "${image%:*}" "${image##*:}" &
            pids+=("$!")
        done

        # 等待镜像同步完成
        for pid in "${pids[@]}"; do
            wait "$pid" || return 1
        done

        # 更新最新版本的镜像信息
        if [ "$version" = "${VERSIONS[0]}" ]; then
            for image in "${images[@]}"; do
                update_md "${image%:*}" "${image##*:}"
            done
        fi
    done
}

# docker login "$ALIYUN_REGISTRY" -u "$ALIYUN_USERNAME" --password-stdin <<< "$ALIYUN_PASSWORD" 2> /dev/null

main
