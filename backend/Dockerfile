# syntax=docker/dockerfile:1.7

FROM --platform=$BUILDPLATFORM golang:1.25-bookworm AS builder
WORKDIR /src
COPY go.mod go.sum ./
# The cache mounts keep Go's modules and build cache in BuildKit between
# builds (on our CI server's BuildKit, see publish-backend-ghcr.yml); they
# never end up in the image.
RUN --mount=type=cache,target=/go/pkg/mod,id=hopp-go-mod \
    go mod download
COPY . .
ARG TARGETOS
ARG TARGETARCH
RUN --mount=type=cache,target=/go/pkg/mod,id=hopp-go-mod \
    --mount=type=cache,target=/root/.cache/go-build,id=hopp-go-build \
    CGO_ENABLED=0 GOOS=$TARGETOS GOARCH=$TARGETARCH \
    go build -ldflags="-s -w" -o /out/server ./main.go

FROM gcr.io/distroless/static-debian12
WORKDIR /app
COPY --from=builder /out/server .
COPY web ./web
ENV USE_TLS=false
EXPOSE 1926
CMD ["./server"]
