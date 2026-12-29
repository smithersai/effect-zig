import assert from 'node:assert/strict'
import { execFileSync } from 'node:child_process'
import { Context, Effect as E, Exit, Option, Runtime, Cause } from 'effect'

const executable = process.argv[2]
assert(executable, 'Expected a path to the native comparison executable')

function status(exit) {
  if (exit._tag === 'Success') return 'success'
  assert.equal(exit.cause.reasons.length, 1)
  const reason = exit.cause.reasons[0]
  const tag = { Fail: 'failure', Die: 'defect', Interrupt: 'interrupted' }[reason._tag]
  assert(tag, 'Unexpected cause ' + reason._tag)
  return tag
}

function outcome(mode, n) {
  switch (mode) {
    case 'success': return E.succeed(n * 2)
    case 'failure': return E.fail(n * 3)
    case 'defect': return E.die('stop')
    case 'interrupted': return E.interrupt
    default: throw Error('Unknown mode')
  }
}

const Limit = Context.Service('Limit')
const Unrelated = Context.Service('Unrelated')

function pipeline(item, record) {
  if (item.kind === 'scope' || item.kind === 'nested') {
    const cleanup = name => exit => E.sync(() => record(name + '.' + status(exit)))
    const prepare = E.andThen(E.addFinalizer(cleanup('acquiring')), E.suspend(() => {
      record('open')
      return outcome(item.acquire, item.seed)
    }))
    const lease = E.acquireRelease(prepare, (n, exit) => {
      assert.equal(n, item.seed * 2)
      return cleanup('release')(exit)
    })
    const use = E.andThen(E.addFinalizer(cleanup('using')), E.suspend(() => {
      record('use')
      return outcome(item.mode, item.seed)
    }))
    const work = E.andThen(lease, use)
    const body = item.kind === 'nested' ? E.scoped(work) : work
    const handled = item.recover ? E.catch(body, n => {
      record('recover')
      return E.succeed(n + 42)
    }) : body
    return E.scoped(E.andThen(E.addFinalizer(cleanup('before')), handled))
  }

  if (item.kind === 'tuple' || item.kind === 'record') {
    const part = index => E.suspend(() => {
      record('abc'[index])
      return outcome(index === item.at ? item.mode : 'success', item.seed + index)
    })
    const checksum = (x, y, z) => x + 2 * y + 3 * z
    if (item.kind === 'tuple') {
      return E.map(E.all([part(0), part(1), part(2)]), ([x, y, z]) => checksum(x, y, z))
    }
    return E.map(E.all({ z: part(0), a: part(1), m: part(2) }), row => checksum(row.z, row.a, row.m))
  }
  if (item.kind === 'service') {
    const body = E.flatMap(E.service(Limit), n => {
      assert.equal(n, item.seed)
      record('inner')
      return outcome(item.mode, n)
    })
    const readOuter = E.map(E.serviceOption(Limit), value => {
      record(Option.isSome(value) ? 'present' : 'absent')
      return Option.getOrElse(value, () => -1)
    })
    const first = E.provideService(body, Limit, item.seed)
    const plan = E.catch(E.andThen(first, readOuter), n => {
      assert.equal(n, item.seed * 3)
      record('recover')
      return readOuter
    })
    const outer = E.provideService(plan, Unrelated, 17)
    return item.bound ? E.provideService(outer, Limit, item.seed + 1) : outer
  }
  if (item.kind === 'attempt') {
    const operation = E.try({
      try: () => {
        record('attempt')
        if (item.mode === 'failure') throw new Error('Unavailable')
        return item.seed * 2
      },
      catch: err => {
        assert.equal(err.message, 'Unavailable')
        record('classify')
        return item.seed * 3
      }
    })
    if (!item.recover) return operation
    return E.catch(operation, n => {
      record('recover')
      return E.succeed(n + 42)
    })
  }
  if (item.kind === 'sequence') {
    const first = E.asVoid(outcome(item.acquire, item.seed))
    return E.andThen(first, E.suspend(() => {
      record('second')
      return outcome(item.mode, item.seed)
    }))
  }
  if (item.kind === 'collect' || item.kind === 'discard') {
    const n = item.seed
    const inputs = [n, n + 1, n - 2, n + 3].slice(0, item.length)
    const batch = E.forEach(inputs, (value, index) => {
      record('abcd'[index])
      return outcome(index === item.at ? item.mode : 'success', value)
    }, { discard: item.kind === 'discard', concurrency: 1 })
    if (item.kind === 'discard') return E.as(batch, item.seed)
    return E.map(batch, values => {
      record('checksum')
      return values.reduce((sum, value, i) => sum + (i + 1) * value, 0)
    })
  }
  if (['resource', 'tap', 'tap_error', 'catch_if'].includes(item.kind)) {
    const acquire = outcome(item.acquire, item.seed)
    const use = n => {
      record('use')
      return outcome(item.mode, n)
    }
    if (item.kind === 'tap_error') return E.tapError(acquire, n => E.asVoid(use(n)))
    if (item.kind === 'catch_if') return E.catchIf(acquire, n => {
      assert.equal(n, item.seed * 3)
      record('predicate')
      return item.recover
    }, use)
    if (item.kind === 'tap') return E.tap(acquire, n => E.asVoid(use(n)))
    return E.acquireUseRelease(acquire, use, (n, exit) => E.sync(() => {
      assert.equal(n, item.seed * 2)
      record('release.' + status(exit))
    }))
  }

  const sequence = E.suspend(() => {
    record('start')
    return E.sync(() => {
      record('read')
      return item.seed
    })
  }).pipe(
    E.map(n => { record('map'); return n + 2 }),
    E.flatMap(n => {
      record('bind')
      return outcome(item.mode, n)
    }),
    E.map(n => { record('after'); return n + 1 }),
    E.mapError(e => { record('mapError'); return e - 7 }),
    E.onError(() => E.sync(() => record('cleanup'))),
    E.onExit(x => E.sync(() => record('finish.' + status(x))))
  )
  if (!item.recover) return sequence
  return E.catch(sequence, e => {
    record('recover')
    return E.succeed(e + 42)
  })
}

function hostStatus(exit, disabled) {
  const codes = []
  Runtime.defaultTeardown(exit, code => codes.push(code))
  assert.equal(codes.length, 1)
  const report_error = Exit.isFailure(exit) && !Cause.hasInterruptsOnly(exit.cause) &&
    !disabled && Runtime.getErrorReported(Cause.squash(exit.cause))
  return { code: codes[0], report_error }
}

function reference(item) {
  const trace = []
  const op = pipeline(item, event => { trace.push(event) })
  assert.deepEqual(trace, [], 'Construction had side effects')
  return Array.from({length: 2}, (_, iteration) => {
    trace.length = 0
    const exit = E.runSyncExit(op)
    const tag = status(exit)
    const reason = exit.cause?.reasons[0]
    const value = tag === 'success' ? exit.value : tag === 'failure' ? reason.error : null
    const defect = tag === 'defect' ? reason.defect : null
    const host = hostStatus(exit, false)
    const classified = tag === 'failure' ? Exit.fail({
      [Runtime.errorExitCode]: value & 255,
      [Runtime.errorReported]: (value & 1) === 0
    }) : exit
    const custom = hostStatus(classified, iteration !== 0)
    return {tag, value, defect, host, custom, trace: [...trace]}
  })
}

const inputs = []
const modes = ['success', 'failure', 'defect', 'interrupted']
for (const seed of [-70001, -100, -3, -2, -1, 0, 1, 42, 12345]) {
  for (const mode of modes) {
    for (const kind of ['tuple', 'record']) {
      for (let at = 0; at < 3; at++) inputs.push({ kind, seed, mode, at })
    }
    for (const bound of [false, true]) inputs.push({kind: 'service', seed, mode, bound})
    for (const recover of [false, true]) inputs.push({ kind: 'chain', seed, mode, recover })
    for (const kind of ['collect', 'discard']) {
      for (let length = 0; length <= 4; ++length) {
        for (let at = 0; at < Math.max(1, length); ++at) {
          inputs.push({ kind, seed, mode, length, at })
        }
      }
    }
    for (const recover of [true, false]) {
      if (mode === 'success' || mode === 'failure') inputs.push({kind: 'attempt', seed, mode, recover})
      for (const kind of ['catch_if', 'scope', 'nested']) {
        for (const acquire of modes) inputs.push({kind, seed, mode, acquire, recover})
      }
    }
    for (const kind of ['resource', 'tap', 'tap_error', 'sequence']) {
      for (const acquire of modes) inputs.push({ kind, seed, mode, acquire })
    }
  }
}
const actual = JSON.parse(execFileSync(executable, {
  input: JSON.stringify(inputs), encoding: 'utf8', timeout: 30_000, maxBuffer: 4 << 20
}))
assert(Array.isArray(actual))
assert.equal(actual.length, inputs.length)
for (const [index, item] of inputs.entries()) {
  const expected = reference(item)
  assert.deepEqual(actual[index], expected, JSON.stringify({ item, expected, got: actual[index] }))
}
console.log('Matched', inputs.length * 2, 'runs against Effect 4.1.1')
