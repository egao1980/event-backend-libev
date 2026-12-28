# event-backend-libev

On Unix, loading libev registers `make-libev-backend` when no default exists.
Loading libuv takes precedence in either load order.
`run-promise` and `await` can then create a loop on demand. Explicit backend
choices and dynamic bindings still take priority.

MIT. **libev** backend for [`event-protocol`](https://github.com/egao1980/event-protocol) — Unix second backend (Woo-adjacent). **No Windows** (libev limitation): loading it there is an error that names libuv.

| | |
|--|--|
| Protocol | `egao1980/event-protocol` |
| Default / Windows | [`event-backend-libuv`](https://github.com/egao1980/event-backend-libuv) |
| Matrix | linux/amd64+arm64, darwin/arm64 |

## Load / test

```bash
export HOMEBREW_PREFIX=/opt/homebrew
ros -e '(asdf:load-asd "event-backend-libev.asd")' \
    -e '(asdf:test-system "event-backend-libev")' -q
```

`submit` with no `:executor` uses a per-loop [`cl-stack-executors`](https://github.com/egao1980/cl-stack-executors) thread pool. Pass a function of one thunk to override.

A default `run` waits for queued `wake-call`s and for `submit` tasks and their callbacks (0.2.8, [#45](https://github.com/egao1980/event-backend-libev/issues/45)). A thunk that never returns keeps it going; `stop` ends it.

`defer` runs callbacks in the order they were deferred, as asyncio `call_soon` does; one deferred from a callback runs on a later loop iteration (0.2.4, [#31](https://github.com/egao1980/event-backend-libev/issues/31)). One idle watcher per loop drains a FIFO.

`close-event-loop` works from any thread (0.3.0, [#35](https://github.com/egao1980/event-backend-libev/issues/35)). On a loop that is in `run`, that `run` ends and frees it, and the close waits for that; in a callback of the loop it returns at once. It does not wait for `submit` thunks still running: their results are dropped ([#54](https://github.com/egao1980/event-backend-libev/issues/54)). After it, `submit` signals `event-loop-error` too ([#53](https://github.com/egao1980/event-backend-libev/issues/53)).

An error in a callback is a warning and the loop goes on, as with libuv. Any other serious condition comes out of `run` (0.3.0, [#52](https://github.com/egao1980/event-backend-libev/issues/52)).

Since 0.4.0 `stop`, `wake`, `wake-call`, `close-event-loop` and the wake queue are event-protocol's (0.11.0), shared with libuv and nio, and so are their tests.

## Overlay

```bash
./scripts/build-libev.sh
./scripts/stage-grovel.sh event-backend-libev
```

Publish: Actions → **Publish OCI Package** (Unix matrix). Clean-container smoke:

```bash
./scripts/smoke-clean-container.sh 0.1.0
```

Tracking: [cl-stack#17](https://github.com/egao1980/cl-stack/issues/17).
