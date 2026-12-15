FROM cauan/theos:latest
WORKDIR /src
RUN ls -la /opt/theos/sdks/ 2>/dev/null | tee /sdks.txt || true
COPY . .
# 用镜像自带的最新 SDK 覆盖 Makefile 的目标版本
RUN SDK=$(ls /opt/theos/sdks/ 2>/dev/null | grep -oE 'iPhoneOS[0-9.]+sdk' | sed 's/iPhoneOS//;s/sdk//' | sort -V | tail -1); \
    echo "Detected SDK: $SDK"; \
    if [ -n "$SDK" ]; then sed -i "s/iphone:clang:[^:]*:/iphone:clang:$SDK:/" Makefile; fi; \
    cat Makefile; \
    make package
