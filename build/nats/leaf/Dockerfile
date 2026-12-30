# The leaf image for natsLeaf.auth=spiffe. Build it for both kinds of edge node with:
#   docker buildx build --platform linux/amd64,linux/arm64 -t <registry>/nats-leaf:<tag> --push build/nats/leaf
FROM --platform=$BUILDPLATFORM golang:1.27-alpine AS builder
ARG TARGETOS TARGETARCH
WORKDIR /src
COPY go.mod go.sum ./
RUN go mod download
COPY *.go ./
RUN CGO_ENABLED=0 GOOS=$TARGETOS GOARCH=$TARGETARCH go build -trimpath -ldflags "-s -w" -o /nats-leaf .

FROM alpine:3.23
COPY --from=builder /nats-leaf /usr/local/bin/nats-leaf
ENTRYPOINT ["nats-leaf"]
