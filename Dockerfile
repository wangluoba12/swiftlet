FROM ubuntu:24.04
ENV DEBIAN_FRONTEND=noninteractive
RUN apt-get update -qq && \
    (apt-get install -y -qq --no-install-recommends clang lld libc++-dev libc++abi-dev make git curl perl python3 zip dpkg fakeroot ca-certificates xz-utils || \
     (sleep 5 && apt-get update -qq && apt-get install -y -qq --fix-missing --no-install-recommends clang lld libc++-dev libc++abi-dev make git curl perl python3 zip dpkg fakeroot ca-certificates xz-utils)) && \
    rm -rf /var/lib/apt/lists/*
RUN curl -L -o /tmp/sdk.tar.xz https://github.com/theos/sdks/releases/download/master-146e41f/iPhoneOS14.5.sdk.tar.xz \
    && mkdir -p /opt/theos/sdks && tar -xJf /tmp/sdk.tar.xz -C /opt/theos/sdks && rm /tmp/sdk.tar.xz \
    && ls /opt/theos/sdks
RUN git clone --recursive --depth 1 https://github.com/theos/theos.git /opt/theos2 \
    && cp -r /opt/theos2/* /opt/theos/ 2>/dev/null || true
RUN curl -L -o /usr/local/bin/dm.pl https://raw.githubusercontent.com/theos/dm.pl/master/dm.pl && chmod +x /usr/local/bin/dm.pl
RUN curl -sL https://github.com/ProcursusTeam/ldid/releases/latest/download/ldid_linux_x86_64 -o /usr/local/bin/ldid || \
    curl -sL https://github.com/theos/ldid/releases/latest/download/ldid_linux_x86_64 -o /usr/local/bin/ldid; \
    chmod +x /usr/local/bin/ldid; ldid --version 2>&1 | head -2 || true
ENV THEOS=/opt/theos
WORKDIR /src
COPY . .
RUN mkdir -p /opt/theos/toolchain/linux/iphone/bin && \
    ln -sf /usr/bin/clang /opt/theos/toolchain/linux/iphone/bin/clang && \
    printf '#!/bin/sh\nexec /usr/bin/clang++ -fuse-ld=lld "$@"\n' > /opt/theos/toolchain/linux/iphone/bin/clang++ && chmod +x /opt/theos/toolchain/linux/iphone/bin/clang++ && \
    make package
