# syntax=docker/dockerfile:1
FROM golang:1.27-alpine AS builder
WORKDIR /src
COPY go.mod go.sum ./
RUN go mod download
COPY . .
RUN CGO_ENABLED=0 GOOS=linux go build -trimpath -ldflags="-s -w" -o /out/purepaste-hub ./cmd/hub

FROM alpine:3.21
RUN adduser -D -H -u 10001 purepaste && mkdir -p /data && chown purepaste:purepaste /data
WORKDIR /app
COPY --from=builder /out/purepaste-hub /usr/local/bin/purepaste-hub
USER purepaste
VOLUME ["/data"]
EXPOSE 8787
ENTRYPOINT ["/usr/local/bin/purepaste-hub"]
