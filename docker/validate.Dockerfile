# Clean consumer environment for validating a built package: musl's headers and
# dynamic loader plus test tooling. The startup objects and libc.a come from the
# package, and musl-dev's own GCC-built archives are there to prove the package's
# are the ones linked. Deliberately no compiler, linker, libstdc++, or libgcc, so
# nothing can silently fall back to the host. Alpine 3.24 carries musl 1.2.6, the
# release the bundled static libc is built from.
FROM oci.17166969.xyz/fleet/alpine@sha256:2d75a80170d9754876d0afe00242df944d95f78d69098c39b1651fcb5aa789c4
ADD --checksum=sha256:720a05ea4b6dbac75d19bb8fd9540e5083a429f0023aeb2bb08f19f97a1eb8dd https://mirror.17166969.xyz/current/alpine/keys/stuff-078fd572.rsa.pub /etc/apk/keys/stuff-078fd572.rsa.pub

RUN apk add --no-cache --repository=https://mirror.17166969.xyz/current/alpine/v3.24/main --repository=https://mirror.17166969.xyz/current/alpine/v3.24/community \
    bash=5.3.9-r1 \
    musl-dev=1.2.6-r3 \
    tar=1.35-r5 \
    xz=5.8.4-r0
