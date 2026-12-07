FROM debian:bookworm-slim AS build
RUN apt-get update && apt-get install -y --no-install-recommends \
    cmake g++ libssl-dev ninja-build && rm -rf /var/lib/apt/lists/*
WORKDIR /src
COPY CMakeLists.txt .
COPY include/ include/
COPY src/ src/
COPY test/ test/
RUN test "$(getconf GNU_LIBC_VERSION)" = "glibc 2.36" && \
    cmake -S . -B /build -G Ninja -DBUILD_TESTING=ON -DCMAKE_BUILD_TYPE=Release && \
    cmake --build /build && ctest --test-dir /build --output-on-failure

FROM scratch
COPY --from=build /build/libmssql_tls.so /libmssql_tls.so
