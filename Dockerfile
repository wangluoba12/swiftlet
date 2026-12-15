FROM cauan/theos:latest
WORKDIR /src
COPY . .
RUN make package
