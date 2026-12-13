# syntax=docker/dockerfile:1
FROM --platform=$BUILDPLATFORM golang:1.27-alpine AS builder
ARG TARGETOS
ARG TARGETARCH
ARG BUILD_VERSION=""
ARG BUILD_COMMIT=""
ARG BUILD_TIME=""
WORKDIR /src
COPY go.mod go.sum ./
RUN go mod download
COPY . .
RUN VERSION_FLAG="" && \
    if [ -n "${BUILD_VERSION}" ]; then \
      VERSION_FLAG="-X purepaste.local/server/internal/hub.ServerVersion=${BUILD_VERSION}"; \
    fi && \
    CGO_ENABLED=0 GOOS=${TARGETOS:-linux} GOARCH=${TARGETARCH:-amd64} \
    go build -trimpath \
      -ldflags="-s -w ${VERSION_FLAG} -X purepaste.local/server/internal/hub.BuildCommit=${BUILD_COMMIT} -X purepaste.local/server/internal/hub.BuildTime=${BUILD_TIME}" \
      -o /out/purepaste-hub ./cmd/hub \
    && mkdir -p /out/data

FROM alpine:3.21
WORKDIR /app
COPY --from=builder /out/purepaste-hub /usr/local/bin/purepaste-hub
COPY --from=builder --chown=10001:10001 /out/data /data
USER 10001:10001
VOLUME ["/data"]
EXPOSE 8787
ENTRYPOINT ["/usr/local/bin/purepaste-hub"]
