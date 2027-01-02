#!/bin/sh
# Builds .build/duckdb/libduckdb.dylib from pinned source releases, only with what Niu uses: one architecture
# (ARCH=arm64 or x86_64, this Mac's own when unset; another Mac's goes to .build/duckdb-<arch>), DuckDB's core with the core_functions, parquet, json and httpfs extensions built in (httpfs reads https://,
# s3:// and other remote URLs through libcurl and OpenSSL, both compiled here and linked statically), no loading or
# installing of other extensions (DUCKDB_DISABLE_EXTENSION_LOAD), and only the C functions NiuDuck binds exported, so
# the linker drops the rest. About 30 MB instead of the 107 MB of the official universal library, which also had to
# download httpfs at run time. No CMake: DuckDB's own package_build.py lists the sources (as its language packages
# do) and clang compiles them. Rebuilt only when this script, the bound functions (Sources/NiuDuck/load.c) or the
# compiler change; a build takes about five minutes.
set -eu
cd "$(dirname "$0")/.."
version=1.5.3
commit=14eca11bd9  # v1.5.3 (14eca11bd9d4a0de2ea0f078be588a9c1c5b279c), shortened as DuckDB's own builds show it
duckdb_sha=f22a7cfb3e72be3010f4a7f2fbdd8de7d62fa036b838543acb663a722a7a71df
# The httpfs commit DuckDB 1.5.3 builds (.github/config/extensions/httpfs.cmake in its source).
httpfs=52afb4204a3238d6ee132e83340f8d68c40ee91c
httpfs_sha=370bd3fc3c7783753a9fce1fd74f5b60c0aa66f69c7f0d4beb4e9a86af16c8a9
openssl=3.5.10  # LTS
openssl_sha=809c73022dfbda5dc7c6c6908cb838d59cbbace61c02f4e6b5cbf0b3c456ca03
curl=8.24.0
curl_sha=fc2186817a3966cc99567da5d7284bcd5ed0538d654a634f666ebeeeebe4b174
extensions="core_functions parquet json httpfs"
host=$(uname -m)
ARCH="${ARCH:-$host}"
case "$ARCH" in arm64|x86_64) ;; *) echo "duckdb.sh: ARCH must be arm64 or x86_64, not '$ARCH'" >&2; exit 1 ;; esac
dir=.build/duckdb      # the downloads, for both architectures
lib="$dir"
cross=""
if [ "$ARCH" != "$host" ]; then lib=".build/duckdb-$ARCH"; cross="--host=$ARCH-apple-darwin"; fi
out="$lib/libduckdb.dylib"
stamp=$( (cat "$0" Sources/NiuDuck/load.c; xcrun clang++ --version) | shasum -a 256 | cut -c1-16)
if test -f "$out" && test "$(cat "$lib/stamp" 2>/dev/null)" = "$stamp"; then exit 0; fi

# fetch <file> <sha256> <url>: downloads into $dir unless a file with that checksum is already there.
mkdir -p "$dir" "$lib"
fetch() {
    if ! test -f "$dir/$1" || ! echo "$2  $dir/$1" | shasum -a 256 -c - >/dev/null 2>&1; then
        curl -fsSL --retry 2 "$3" -o "$dir/$1"
        echo "$2  $dir/$1" | shasum -a 256 -c - >/dev/null
    fi
}
fetch "duckdb-$version.tar.gz" "$duckdb_sha" "https://github.com/duckdb/duckdb/archive/refs/tags/v$version.tar.gz"
fetch "duckdb-httpfs-$httpfs.tar.gz" "$httpfs_sha" "https://github.com/duckdb/duckdb-httpfs/archive/$httpfs.tar.gz"
fetch "openssl-$openssl.tar.gz" "$openssl_sha" \
    "https://github.com/openssl/openssl/releases/download/openssl-$openssl/openssl-$openssl.tar.gz"
fetch "curl-$curl.tar.xz" "$curl_sha" \
    "https://github.com/curl/curl/releases/download/curl-$(echo "$curl" | tr . _)/curl-$curl.tar.xz"

echo "duckdb.sh: building DuckDB $version ($ARCH, $extensions) with OpenSSL $openssl and curl $curl"
work="$PWD/$lib/work"
rm -rf "$work"
mkdir -p "$work/obj" "$work/deps"
deps="$work/deps"
jobs=$(sysctl -n hw.ncpu)
cflags="-Os -arch $ARCH -mmacosx-version-min=26.0 -ffunction-sections -fdata-sections"

# OpenSSL and curl as static libraries in $deps: only what HTTPS needs. curl verifies servers against the system's
# /etc/ssl/cert.pem (httpfs picks the same file).
tar xzf "$dir/openssl-$openssl.tar.gz" -C "$work"
(cd "$work/openssl-$openssl" &&
    ./Configure "darwin64-$ARCH-cc" no-shared no-tests no-apps no-docs no-module no-legacy no-engine no-dso \
        no-ui-console $(echo "$cflags" | sed "s/-arch $ARCH //") --prefix="$deps" --libdir=lib >/dev/null &&
    make -j"$jobs" build_libs >/dev/null 2>&1 && make install_dev >/dev/null)
tar xJf "$dir/curl-$curl.tar.xz" -C "$work"
(cd "$work/curl-$curl" &&
    CFLAGS="$cflags" ./configure $cross --prefix="$deps" --disable-shared --enable-static --with-openssl="$deps" \
        --with-ca-bundle=/etc/ssl/cert.pem --enable-http --disable-ftp --disable-file --disable-ldap --disable-ldaps \
        --disable-rtsp --disable-dict --disable-telnet --disable-tftp --disable-pop3 --disable-imap --disable-smtp \
        --disable-gopher --disable-mqtt --disable-ipfs --disable-websockets --disable-manual --disable-docs \
        --disable-kerberos-auth --without-libpsl --without-zlib --without-brotli --without-zstd --without-nghttp2 \
        --without-nghttp3 --without-ngtcp2 --without-libidn2 --without-libssh2 --without-gssapi >/dev/null &&
    make -j"$jobs" -C lib >/dev/null 2>&1 && make -C lib install >/dev/null && make -C include install >/dev/null)

tar xzf "$dir/duckdb-$version.tar.gz" -C "$work"
src="$work/duckdb-$version"
pkg="$work/pkg"
# httpfs as an extension of the tree, with the package_build.py description its repository lacks (its own
# httpfs_config.py predates the curl client): the sources its CMakeLists.txt compiles outside WebAssembly.
tar xzf "$dir/duckdb-httpfs-$httpfs.tar.gz" -C "$work"
mv "$work/duckdb-httpfs-$httpfs" "$src/extension/httpfs"
cat > "$src/extension/httpfs/httpfs_config.py" <<'EOF'
import os
include_directories = [os.path.join('extension', 'httpfs', 'src', 'include'), os.path.join('third_party', 'httplib')]
source_files = [os.path.join('extension', 'httpfs', 'src', f) for f in [
    'hffs.cpp', 's3fs.cpp', 'httpfs.cpp', 'http_state.cpp', 'crypto.cpp', 'hash_functions.cpp',
    'create_secret_functions.cpp', 'httpfs_extension.cpp', 's3_multi_part_upload.cpp', 'httpfs_httplib_client.cpp',
    'httpfs_connection_caching.cpp', 'httpfs_curl_client.cpp']]
EOF

# The sources, unity files and include folders of the core and the extensions, copied into $pkg/duckdb with the
# version and commit written in. A describe string with a commit makes package_build.py ask git nothing.
OVERRIDE_GIT_DESCRIBE="v$version-0-g$commit" python3 -I - "$src" "$pkg" $extensions <<'EOF'
import os, sys
src, pkg, extensions = sys.argv[1], sys.argv[2], sys.argv[3:]
sys.path.insert(0, os.path.join(src, 'scripts'))
import package_build
os.makedirs(pkg)
os.chdir(pkg)
sources, includes, _ = package_build.build_package(os.path.join(pkg, 'duckdb'), extensions)
with open('sources.txt', 'w') as f:
    f.write('\n'.join(s if os.path.isabs(s) else os.path.join(pkg, s) for s in sources) + '\n')
with open('includes.txt', 'w') as f:
    f.write('\n'.join(os.path.join(pkg, 'duckdb', i) for i in includes) + '\n')
EOF

linked=""
for e in $extensions; do linked="$linked -DDUCKDB_EXTENSION_$(echo "$e" | tr a-z A-Z)_LINKED=1"; done
# OVERRIDE_ENCRYPTION_UTILS: httpfs gives DuckDB OpenSSL's AES, as in DuckDB's own builds.
CXXFLAGS="-std=c++11 -DNDEBUG -DDUCKDB -DDUCKDB_MAIN_LIBRARY -DDUCKDB_BUILD_LIBRARY -DDUCKDB_DISABLE_EXTENSION_LOAD$linked"
CXXFLAGS="$CXXFLAGS -DOVERRIDE_ENCRYPTION_UTILS=1 $cflags -fPIC -w -I$deps/include"
CXXFLAGS="$CXXFLAGS $(sed 's/^/-I/' "$pkg/includes.txt" | tr '\n' ' ')"
OBJ="$work/obj"
export CXXFLAGS OBJ
xargs -P "$jobs" -n 1 sh -c '
    o="$OBJ/$(echo "$1" | shasum | cut -c1-16).o"
    xcrun clang++ $CXXFLAGS -c "$1" -o "$o" || { echo "duckdb.sh: failed to compile $1" >&2; exit 255; }
' sh < "$pkg/sources.txt"

# Exported: the duckdb_* functions load.c binds (BIND(name)), nothing else.
sed -n 's/^ *BIND(\([a-z_]*\)).*/_duckdb_\1/p' Sources/NiuDuck/load.c > "$work/exports.txt"
xcrun clang++ -dynamiclib -arch "$ARCH" -mmacosx-version-min=26.0 -Wl,-dead_strip \
    -Wl,-exported_symbols_list,"$work/exports.txt" -install_name @rpath/libduckdb.dylib \
    -o "$work/libduckdb.dylib" "$OBJ"/*.o "$deps/lib/libcurl.a" "$deps/lib/libssl.a" "$deps/lib/libcrypto.a" \
    -framework CoreFoundation -framework SystemConfiguration -framework Security
xcrun strip -x "$work/libduckdb.dylib"
mv -f "$work/libduckdb.dylib" "$out"
echo "$stamp" > "$lib/stamp"
rm -rf "$work"
echo "duckdb.sh: $out, $(du -h "$out" | cut -f1)"
