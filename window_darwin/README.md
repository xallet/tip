# macOS selected-window adapter

The Ext package is `window_darwin` version `1.0.0`. It exposes
`ext.system.surface.session/v1` for an already-running window. The target app
uses its normal macOS build and runtime. This adapter validates native
permissions and window identity. The caller decides which window and operations
to approve, and owns audit and any viewer-facing protocol.

## Install and connect

Once the release index is published, install from that index.

```sh
ext source add window-darwin https://github.com/xallet/tip/releases/download/window_darwin-v1.0.0/index.json
ext package install --source window-darwin
```

For a local signed build, supply the archive and its reviewed SHA-256.

```sh
ext package install ./dist/window_darwin-1.0.0-darwin-arm64.zip --sha256 <reviewed-sha256>
```

Review the installed package, approve it, and start the session host.

```sh
ext package inspect window_darwin
ext package trust window_darwin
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
selected app to be frontmost. Keyboard events report `unsupported`. macOS routes
synthetic key events to the current responder, so it cannot guarantee delivery
to the selected window through this transport.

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
  Use these as availability observations. Each operation checks its own
  permission and target state.
- `geometry` is `{bounds,pixel_width,pixel_height}`. `image` carries `format`
  (`image/png`), `width`, `height`, and base64 `data`. `capture` issues a
  receipt for that geometry. The next successful capture replaces the
  receipt. A window move or resize invalidates the old geometry.
- `input.kind` supports `pointer-move`, `pointer-click`, `pointer-drag`, and
  `pointer-scroll`. Supply a window-local integer `point:{x,y}` in capture
  pixels. A drag also requires `end:{x,y}`. Clicks accept `button` (`left`,
  `right`, or `middle`) and default to left. Scrolling accepts `delta_x` and
  `delta_y`. The `keyboard-text` and `keyboard-key` kinds return
  `unsupported`.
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
  them. Ext's peer host caps each forwarded call at five seconds.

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

## Build and acceptance

Run this in `window_darwin` on macOS with Swift and Ext. Release builds use
the pinned `ext-macos-0.5.0` Swift SDK. The script applies hardened-runtime
signing, verifies the signature, and seals the signed executable as an Ext
package together with third-party license notices. Its output contains the
archive and the platform index for publication.

```sh
EXT_SIGN_IDENTITY='Developer ID Application: Example Team (TEAMID)' scripts/release.sh dist
```

The default build targets the host architecture. An Apple silicon Mac with
Rosetta can build both targets and write one index.

```sh
EXT_SIGN_IDENTITY='Developer ID Application: Example Team (TEAMID)' scripts/release.sh dist arm64 amd64
```

When building target archives on separate runners, place them in one directory
and run `ext package index dist/index.json dist/window_darwin-*.zip`.

Before public distribution, submit each final ZIP to Apple's notarization
service using a configured keychain profile.
[Apple's notarization workflow](https://developer.apple.com/documentation/security/customizing-the-notarization-workflow)

```sh
for archive in dist/window_darwin-*.zip; do
  xcrun notarytool submit "$archive" --keychain-profile "$NOTARY_PROFILE" --wait
done
```

Record an `Accepted` result and submission ID for each archive. Keep the same
ZIP bytes and publish them with the matching index on the versioned release.

Run the signed two-window acceptance with the archive and its SHA-256 from the
reviewed index. Use a logged-in macOS 14 or later session. Grant Screen Recording
and Accessibility to the process identity macOS associates with the adapter
host, keep the fixture visible, and let the harness manage focus. The command
creates a private Ext home, verifies the archive's executable signature, checks
the install and trust boundary, launches the signed fixture, and exercises
capture geometry, pointer delivery, control-window isolation, scoped AX writes,
stale captures and elements, and peer cleanup.

```sh
scripts/acceptance.py /path/to/window_darwin-1.0.0-darwin-arm64.zip <reviewed-sha256>
```

Use `--smoke` to check signing, sealing, trust, and persistent transport
without running the graphical fixture. The Ext executable must match the
archive's target architecture. For amd64 testing on Apple silicon, set `EXT`
to an x86_64 Ext executable and use x86_64 or universal native libraries.
Set `EXT_LEDGER_LIBRARY` when libledger is outside its bundled location.
When running the harness with an arm64 Python process and an x86_64 Ext
executable, use a universal libledger so both processes can load it.
For local development, `EXT_SIGN_IDENTITY=-` requests ad-hoc signing.
`EXT_DARWIN_SDK` can point to a staged standalone Swift SDK for that build.
