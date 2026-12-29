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
reject attempt 'attempt must return an error union with the original success type' <<'ZIG'
fn read(_: void) u8 { return 1; }
fn classify(_: void, _: anyerror) u16 { return 2; }
test { _ = N.attempt({}, read, classify).run(); }
ZIG
reject attemptPayload 'attempt must return an error union with the original success type' <<'ZIG'
fn read(_: void) error{Missing}!u16 { return 1; }
fn classify(_: void, _: error{Missing}) u16 { return 2; }
test { _ = N.attempt({}, read, classify).run(); }
ZIG
reject attemptMapper 'attempt mapper must return the declared failure type' <<'ZIG'
fn read(_: void) error{Missing}!u8 { return error.Missing; }
fn classify(_: void, _: error{Missing}) u8 { return 2; }
test { _ = N.attempt({}, read, classify).run(); }
ZIG
reject tapError 'use mapError to give both effects the same failure type' <<'ZIG'
fn other(_: void, _: u16) fx.Effect(void, u8) { return fx.Effect(void, u8).fail(1); }
test { _ = N.fail(2).tapError({}, other).run(); }
ZIG
reject catchIfPredicate 'catchIf predicate must return bool' <<'ZIG'
fn bad(_: void, e: u16) u16 { return e; }
fn handle(_: void, _: u16) N { return N.succeed(0); }
test { _ = N.fail(1).catchIf({}, bad, handle).run(); }
ZIG
reject catchIfHandler 'catchIf handler must preserve both channel types' <<'ZIG'
fn accept(_: void, _: u16) bool { return true; }
fn other(_: void, _: u16) fx.Effect(u8, u8) { return fx.Effect(u8, u8).fail(1); }
test { _ = N.fail(1).catchIf({}, accept, other).run(); }
ZIG
reject serviceValue 'a service must be a borrowed *T or *const T' <<'ZIG'
const Key = struct { pub const Service = u8; };
test { _ = fx.service(Key, u16).run(); }
ZIG
reject serviceConst "cast discards const qualifier" <<'ZIG'
const Key = struct { pub const Service = *u8; };
test { const n: u8 = 1; _ = N.succeed(0).provideService(Key, &n).run(); }
ZIG
reject wrongService "expected type '*const u16'" <<'ZIG'
const Key = struct { pub const Service = *const u16; };
test { const n: u8 = 1; _ = N.succeed(0).provideService(Key, &n).run(); }
ZIG
reject groupInput 'all expects a tuple or struct of plans' <<'ZIG'
test { _ = fx.all(u16, [_]N{N.succeed(0)}).run(); }
ZIG
reject groupField 'all expects a plan in field count' <<'ZIG'
test { _ = fx.all(u16, .{ .count = @as(u8, 0) }).run(); }
ZIG
reject groupFailure 'use mapError to give all plans the same failure type' <<'ZIG'
test { _ = fx.all(u16, .{ N.succeed(0), fx.Effect(u8, u32).succeed(1) }).run(); }
ZIG
reject hostCode "type 'u8' cannot represent integer value '256'" <<'ZIG'
test { _ = fx.ErrorStatus{ .code = 256 }; }
ZIG
reject release-value 'acquireRelease requires a *T or *const T resource' <<'ZIG'
fn release(_: void, _: u8, _: fx.ScopeExit) void {}
test { _ = fx.scoped(1, N.succeed(1).acquireRelease({}, release)).run(); }
ZIG
reject release-slice 'acquireRelease requires a *T or *const T resource' <<'ZIG'
fn release(_: void, _: []const u8, _: fx.ScopeExit) void {}
test { _ = fx.Effect([]const u8, u16).succeed("value").acquireRelease({}, release).run(); }
ZIG
reject fallible-finalizer 'cleanup callbacks must return void' <<'ZIG'
fn cleanup(_: void, _: fx.ScopeExit) error{Bad}!void {}
test { _ = fx.addFinalizer(u16, {}, cleanup).run(); }
ZIG
reject fallible-release 'cleanup callbacks must return void' <<'ZIG'
fn cleanup(_: void, _: *const u8, _: fx.ScopeExit) bool { return false; }
test { const n: u8 = 0; _ = fx.Effect(*const u8, u16).succeed(&n).acquireRelease({}, cleanup).run(); }
ZIG
