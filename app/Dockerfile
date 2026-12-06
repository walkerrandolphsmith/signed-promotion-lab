# syntax=docker/dockerfile:1

FROM golang:1.27-alpine AS build
ARG VERSION=dev
ARG REVISION=unknown
WORKDIR /src
COPY go.mod ./
COPY *.go ./
RUN CGO_ENABLED=0 go build -trimpath \
      -ldflags "-s -w -X main.version=${VERSION} -X main.revision=${REVISION}" \
      -o /out/hello .

FROM gcr.io/distroless/static-debian13:nonroot
ARG VERSION=dev
ARG REVISION=unknown
ARG CREATED=1970-01-01T00:00:00Z
ARG SOURCE=https://github.com/example-org/signed-promotion-poc
LABEL org.opencontainers.image.title="hello" \
      org.opencontainers.image.description="Hello-world payload for the signed promotion proof of concept" \
      org.opencontainers.image.version="${VERSION}" \
      org.opencontainers.image.revision="${REVISION}" \
      org.opencontainers.image.created="${CREATED}" \
      org.opencontainers.image.source="${SOURCE}"
COPY --from=build /out/hello /hello
EXPOSE 8080
# Numeric so Kubernetes can enforce runAsNonRoot (65532 is distroless "nonroot").
USER 65532:65532
ENTRYPOINT ["/hello"]
