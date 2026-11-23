FROM ghcr.io/rknightion/cursor-cloud-base:1@sha256:81230268e0a44d5df3fe7115f42f121f4c856c2d039734561c21b2d8369c5562

USER root
# SwiftPM and the Swift linker need these libraries on Ubuntu 24.04.
RUN set -eu; \
    case "$(dpkg --print-architecture)" in \
        amd64) archive=https://archive.ubuntu.com/ubuntu/ ;; \
        arm64) archive=https://ports.ubuntu.com/ubuntu-ports/ ;; \
        *) exit 1 ;; \
    esac; \
    for suite in noble noble-updates noble-security; do \
        printf 'deb [signed-by=/usr/share/keyrings/ubuntu-archive-keyring.gpg] %s %s main\n' "$archive" "$suite"; \
    done > /tmp/cursor-swift.list; \
    set -- -o Dir::Etc::sourcelist=/tmp/cursor-swift.list -o Dir::Etc::sourceparts=-; \
    apt-get "$@" -o APT::Update::Error-Mode=any update; \
    DEBIAN_FRONTEND=noninteractive apt-get "$@" install -y --no-install-recommends libncurses6 libxml2; \
    rm -rf /var/lib/apt/lists/* /tmp/cursor-swift.list

USER ubuntu
