FROM ubuntu:24.04
ENV DEBIAN_FRONTEND=noninteractive
RUN apt-get update && apt-get install -y clang lld libc++-dev libc++abi-dev make git curl perl python3 zip dpkg fakeroot libssl-dev libxml2-dev && rm -rf /var/lib/apt/lists/*
RUN git clone --depth 1 https://github.com/theos/sdks.git /opt/sdks
RUN git clone --recursive --depth 1 https://github.com/theos/theos.git /opt/theos && \
    curl -L -o /usr/local/bin/dm.pl https://raw.githubusercontent.com/theos/dm.pl/master/dm.pl && \
    chmod +x /usr/local/bin/dm.pl && perl -c /usr/local/bin/dm.pl
ENV THEOS=/opt/theos
WORKDIR /src
COPY . .
RUN ln -s /opt/sdks/iPhoneOS14.5.sdk /opt/theos/sdks/iPhoneOS14.5.sdk 2>/dev/null || (mkdir -p /opt/theos/sdks && ln -s /opt/sdks/iPhoneOS14.5.sdk /opt/theos/sdks/iPhoneOS14.5.sdk)
RUN mkdir -p /opt/theos/toolchain/linux/iphone/bin && \
    ln -sf /usr/bin/clang /opt/theos/toolchain/linux/iphone/bin/clang && \
    ln -sf /usr/bin/clang++ /opt/theos/toolchain/linux/iphone/bin/clang++ && \
    printf '#!/bin/sh\nexec clang++ -fuse-ld=lld --ld-path=/usr/bin/ld64.lld "$@"\n' > /opt/theos/toolchain/linux/iphone/bin/clang++ && chmod +x /opt/theos/toolchain/linux/iphone/bin/clang++ && \
    make package
