FROM ghcr.io/roothide/theos:latest
WORKDIR /src
COPY . .
RUN make package
