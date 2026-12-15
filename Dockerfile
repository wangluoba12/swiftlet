FROM cauan/theos:latest
RUN rm -rf /opt/theos/sdks && \
    git clone --depth 1 https://github.com/theos/sdks.git /opt/theos/sdks && \
    ls /opt/theos/sdks
WORKDIR /src
COPY . .
RUN make package
