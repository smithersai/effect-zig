#!/usr/bin/env bash
# Verify the compile-time contract without writing files into the checkout.
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
work="$(mktemp -d)"
trap 'rm -rf -- "$work"' EXIT
cd "$work"

reject() {
  local label="$1" expected="$2"
  {
     echo 'const fx = @import("effect");'
     echo 'const N = fx.Effect(u8, u16);'
     cat
  } >invalid.zig
  if zig test -fno-emit-bin --dep effect -Mroot=invalid.zig "-Meffect=$root/src/root.zig" >diag 2>&1; then
    echo "invalid case accepted: $label" >&2
    exit 1
  fi
  if ! grep -Fq -- "$expected" diag; then
    cat diag
    echo "wrong diagnostic: $label" >&2
    exit 1
  fi
  echo "$label rejected as expected"
}
reject context 'pass a borrowed *T, *const T, or {}' <<'ZIG'
fn read(value: u8) u8 { return value; }
test { _ = N.sync(@as(u8, 1), read).run(); }
ZIG
reject flatMap 'use mapError to give both effects the same failure type' <<'ZIG'
fn next(_: void, n: u8) fx.Effect(u8, u64) { return fx.Effect(u8, u64).succeed(n); }
test { _ = N.succeed(0).flatMap({}, next).run(); }
ZIG
reject recover 'recover must produce the original success type' <<'ZIG'
fn next(_: void, n: u16) fx.Effect(u16, u16) { return fx.Effect(u16, u16).fail(n); }
test { _ = N.fail(0).recover({}, next).run(); }
ZIG
reject onError 'cleanup callbacks must return void' <<'ZIG'
fn bad(_: void, _: fx.Exit(u8, u16)) error{Cleanup}!void { return error.Cleanup; }
test { _ = N.fail(0).onError({}, bad).run(); }
ZIG
reject release 'release must handle cleanup errors and return void' <<'ZIG'
fn use(_: void, n: u8) N { return N.succeed(n); }
fn bad(_: void, _: u8, _: fx.Exit(u8, u16)) error{Cleanup}!void { return error.Cleanup; }
test { _ = N.succeed(0).acquireUseRelease({}, use, bad).run(); }
ZIG
reject andThen 'use mapError to give both effects the same failure type' <<'ZIG'
test { _ = N.succeed(0).andThen(fx.Effect(void, u64).succeed({})).run(); }
ZIG
