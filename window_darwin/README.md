# macOS selected-window adapter

The Ext package is `window_darwin` version `1.0.0`. It exposes
`ext.system.surface.session/v1` for an already-running window. The target app
uses its normal macOS build and runtime. This adapter validates native
permissions and window identity. The caller decides which window and operations
to approve, and owns audit and any viewer-facing protocol.

## Build and install on this Mac

Use macOS 14 or later, Swift 5.10 or later, Python 3, and Ext 0.2.2 or
later with libledger. Run these commands from `window_darwin` in a checkout
of the adapter revision you reviewed. The build uses the
[Ext macOS 0.5.0 Swift SDK](https://github.com/webong/ext/releases/tag/ext-macos-v0.5.0).
It applies an ad hoc signature to the provider, verifies the signature,
and seals the provider and license notices as an Ext package.

```sh
ARCH=arm64  # Use amd64 on Intel.
EXT_DARWIN_SDK= EXT_SIGN_IDENTITY=- bash scripts/release.sh dist "$ARCH"
```

The output directory must be new. Review `dist/index.json` and use its archive
checksum to pin the install. Ext checks the checksum and requires an
explicit trust decision before serving the package.

```sh
archive="dist/window_darwin-1.0.0-darwin-$ARCH.zip"
REVIEWED_SHA256=$(/usr/bin/python3 -c '
import json, sys
print(json.load(sys.stdin)["packages"][sys.argv[1]]["sha256"])
' "darwin/$ARCH" < dist/index.json)
ext package install "$archive" --sha256 "$REVIEWED_SHA256"
ext package inspect window_darwin
ext package trust window_darwin
ext package verify window_darwin
```

## Connect to a window

```sh
ext package serve window_darwin ext.system.surface.session@v1
```

Use an Ext build with `ext package serve` and libledger's `peer_list`. The
provider runs as a persistent `ext.io.pc/v1` JSON-line guest over stdio. The
Ext host publishes its descriptor and Unix socket on the shared local ledger.
Use the registration's session ID in the `Ext-Peer-Session` header. Check
`POST /descriptor` against the approved package identity, then send
`ext.io.pc/v1` requests to `POST /call`. Both endpoints use HTTP over the
registered same-user Unix socket. Keep one provider process per selected-window
session. See [Ext same-machine peers](https://github.com/webong/ext/blob/main/docs/plugin-interoperability.md#same-machine-peers).

Call `discover` with the approved running application's process ID and pick
one returned window. Pass its `window` handle to `bind`, then reuse the bound
handle for the life of that provider process. The report's `id` identifies the
exact native window generation. Bounds use global macOS screen points with a
top-left origin. A new discovery replaces the previous unbound candidates.
`close` releases the selection and its handles. Stop the provider process to
withdraw the peer registration. The selected application keeps running.

Capture uses Screen Recording and requires macOS 14 or later. Accessibility
operations require macOS Accessibility access. Pointer operations also require
permission to post events and exact-window focus. Clicks and drags require the
selected app to be frontmost. The adapter refuses pointer moves and keyboard
input because AppKit can deliver a process-posted move to multiple windows
in that process and routes its key events to the current responder.

## Contract

Supply the fields shown in each JSON object. The Ext descriptor declares the
operation surface and the response carries a payload or an error object.

| Operation | Request | Response |
| --- | --- | --- |
| `discover` | `{pid,limit}` | `{windows:[{window,id,pid,bounds}]}` |
| `bind`, `describe` | `{window}` | `{window,id,pid,bounds,features}` |
| `capture` | `{window,max_pixels,max_bytes,timeout_ms}` | `{window,capture,geometry,image}` |
| `input` | `{window,capture,input,max_text_runes,timeout_ms}` | `{}` |
| `ax-observe` | `{window,max_elements,max_depth,include_text,timeout_ms}` | `{status,elements}` |
| `ax-read` | `{window,element,attribute}` | `{value}`, where the value may be null |
| `ax-set` | `{window,element,attribute,value}` | `{}` |
| `ax-perform` | `{window,element,action}` | `{}` |
| `close` | `{window}` | `{}` |

- `bounds` is `{x,y,width,height}`. `features` reports `capture`, `pointer`,
  `keyboard`, and `accessibility` as `available`, `denied`, or `unsupported`.
  The `pointer` field summarizes click, drag, and scroll availability. Both
  `pointer` and `accessibility` report `unsupported` when macOS lacks the
  Accessibility bridge used to identify the exact window. When the bridge is
  available, missing grants report `denied`. Capture reports macOS support
  and Screen Recording availability. Each operation checks its own
  permission and target state.
- `geometry` is `{bounds,pixel_width,pixel_height}`. `image` carries `format`
  (`image/png`), `width`, `height`, and base64 `data`. `capture` issues a
  receipt for that geometry. The next successful capture replaces the
  receipt. A window move or resize invalidates the old geometry.
- `input.kind` supports `pointer-click`, `pointer-drag`, and `pointer-scroll`.
  Supply a window-local integer `point:{x,y}` in capture pixels. A drag also
  requires `end:{x,y}`. Clicks accept `button` (`left`, `right`, or `middle`)
  and default to left. Scrolling accepts `delta_x` and `delta_y`. After
  target validation, `pointer-move`, `keyboard-text`, and `keyboard-key`
  return `unsupported`.
- The Accessibility observation `status` uses Ext surface collection status.
  Each element reports an `element` handle, `parent` when present,
  `attributes`, `writable_attributes`, and `actions`. A fresh observation
  replaces its element handles. Mutations revalidate the exact element
  inside the selected window before delivery.
- Accessibility values use `{kind,value}` for `string`, `boolean`, and
  `number`, `{kind,x,y}` for `point`, `{kind,width,height}` for `size`, or
  `{kind,location,length}` for `range`.
- Discovery accepts up to 256 windows. Accessibility observation accepts up
  to 512 elements and depth 64. Capture accepts up to 16 MiB of encoded PNG.
  Requested timeouts are 1 to 30,000 ms and the Ext call deadline can shorten
  them. Capture and Accessibility observation use one deadline across target
  validation, native work, and response encoding. A timed-out or canceled
  request does not publish a new capture or element handle. Ext's peer host
  caps each forwarded call at five seconds.

| Error code | Meaning |
| --- | --- |
| `invalid` | Malformed request, limit, or lifecycle transition. |
| `unsupported` | The requested operation or native delivery mechanism is unsupported. |
| `denied` | A required macOS permission is missing. |
| `stale` | The target, capture, or element handle expired or belongs to a different session. |
| `not_focused` | Native pointer delivery requires the selected window to have focus. |
| `limit` | Capture or Accessibility output exceeds the requested or wire budget. |
| `timeout`, `canceled` | The call reached its deadline or was canceled. |
| `unavailable` | The native operation failed. |

## Native acceptance

Use a logged-in desktop session with the macOS grants described above. Keep
the disposable fixture visible and let the harness manage its focus. Run
this from `window_darwin` with the archive and digest from the build above.

```sh
EXT_SIGN_IDENTITY=- /usr/bin/python3 scripts/acceptance.py "$archive" "$REVIEWED_SHA256"
```

The harness creates a fresh Ext home and verifies the archive signature,
install, and trust boundary. It drives the fixture through the installed
Ext package and checks capture geometry, native clicks, drags, and scrolls,
scoped Accessibility, focus isolation, stale and foreign handles, and window
replacement at identical bounds. It verifies that rejected keyboard and
pointer-move requests produce no native events, and that both fixture
windows survive session cleanup.

Use `--smoke` to check signing, sealing, trust, and persistent transport
without running the graphical fixture. The Ext executable must match the
archive's target architecture. Set `EXT` to select the Ext executable for
the build and harness. For amd64 testing on Apple silicon, use Rosetta and
an x86_64 Ext executable. Set `EXT_LEDGER_LIBRARY` when libledger is outside
its bundled location. When an arm64 Python process runs the harness with an
x86_64 Ext executable, use a universal libledger so both processes can load it.
