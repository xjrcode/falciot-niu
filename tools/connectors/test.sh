#!/bin/sh
set -eu
cd "$(dirname "$0")"
export PATH="$PWD/bin:$PATH"
export NIU_TEST_PAWRLY="$PWD/pawrly.yaml"
export NIU_TEST_ODATA=http://127.0.0.1:28080/odata
export NIU_TEST_GRAPHQL=http://127.0.0.1:28081/graphql
export NIU_TEST_DUCKDB="$PWD/out"
export NIU_TEST_STEAMPIPE_PASSWORD="${NIU_TEST_STEAMPIPE_PASSWORD:-niu-demo-only}"
cd ../..
export DYLD_FRAMEWORK_PATH="$PWD/.build/debug"
NIU_SELFTEST_ONLY=bc .build/debug/Niu --selftest
