# objc

Objective-C interop handles, `MainThread` / main-queue dispatch helpers, and the compiler-emitted `blood_objc_try` exception guards for Darwin (macOS and Apple app targets including iOS; `Foundation`).

## Files

- `objc.blood`, `retained.blood`, `block.blood` — Objective-C handles, retention, and blocks
- `cg.blood` — CoreGraphics 64-bit Darwin geometry types (`CgPoint`, `CgSize`, `CgRect`)
- `class_builder.blood` — runtime class registration
- `main_thread.blood` — main-thread affinity and `libdispatch` main-queue helpers (`dispatch_get_main_queue`, `dispatch_async_f`, `dispatch_async_main_f`)
- `try.blood` — `NSException` guard bridge over compiler-emitted `blood_objc_try`
- `weak.blood` — address-stable zeroing weak references (`Weak<T>`, `WeakSys`, `weak_new`, `weak_upgrade`, `weak_drop`)

## Block example

A minimal macOS package that captures a value in a repeatable block, runs it on an `NSOperationQueue` worker thread, and releases both the block and the queue (`ObjcBlock` and `Retained` are `linear`).

`package.blood` (for a local workspace member, such as `apps/demo/package.blood`):

```blood
Package {
    name: "demo"
    entry: "demo.main"
    deps: [Dep { name: "objc", allow_ffi: true }]
    ffi: Ffi {
        symbols: [
            "objc_msgSend",
            "pthread_main_np",
            "demo_block_work",
        ]
    }
}
```

`main.blood`:

```blood
namespace demo

priv extern service Queue {
    @c_symbol("demo_block_work")
    fn work_cb() -> std.ffi.CFn<fn(std.ffi.Ptr<u8>) -> ()>
    fn new(cls: objc.ObjcClass, sel: objc.ObjcSel) -> objc.Retained<objc.AnyObj> = "objc_msgSend"
    fn add(
        q: objc.Id<objc.AnyObj>,
        sel: objc.ObjcSel,
        b: objc.ObjcBlock<fn() -> ()>,
    ) = "objc_msgSend"
    fn wait(q: objc.Id<objc.AnyObj>, sel: objc.ObjcSel) = "objc_msgSend"
    fn on_main() -> i32 = "pthread_main_np"
}

@c_fn("demo_block_work")
pub fn block_work(blk: std.ffi.Ptr<u8>) {
    provide { std.Unsafe, Queue, std.sys.SystemStdio } {
        let base = objc.block_ctx(blk)
        std.sys.Stdio.eprintln("block: ${base + 1}, main: ${Queue.on_main()}")
    }
}

pub fn main() {
    if false { block_work(std.ffi.Ptr.null<u8>()) }
    provide {
        std.Unsafe,
        Queue,
        objc.BlockSys,
        objc.DarwinBlockRuntime,
        objc.Runtime,
        objc.TryRuntime,
        objc.ArcRuntime,
        objc.DarwinArc,
    } {
        let maybe_b: Option<objc.ObjcBlock<fn() -> ()>> = objc.block_new(
            Queue.work_cb(),
            41,
            .None,
            std.ffi.cstr_static("v8@?0"),
        )
        let b = match move maybe_b {
            .Some(blk) => blk
            .None => return
        }
        defer objc.block_release(move b)

        let .Some(cls) = objc.Runtime.get_class(std.ffi.cstr_static("NSOperationQueue")) else {
            return
        }
        let q = Queue.new(cls, objc.Runtime.sel_register(std.ffi.cstr_static("new")))
        defer objc.release(move q)

        let add_sel = objc.Runtime.sel_register(std.ffi.cstr_static("addOperationWithBlock:"))
        let wait_sel = objc.Runtime.sel_register(
            std.ffi.cstr_static("waitUntilAllOperationsAreFinished"),
        )
        objc.with_id(q) { id =>
            Queue.add(id, add_sel, b)
            Queue.wait(id, wait_sel)
        }
    }
}
```

Run from the workspace root:

```sh
blood check apps/demo/
blood build demo.main -o demo && ./demo
# block: 42, main: 0
```

- `objc` already links `Foundation` on macOS, so `demo` only lists `objc_msgSend`,
  `pthread_main_np`, and its own `@c_fn` symbol.
- `objc.block_new` returns `Option<ObjcBlock<Sig>>` (`None` on a null `invoke`, size overflow,
  allocation or `_Block_copy` failure, or off Darwin). It copies the `CStr` signature into a
  48-byte heap descriptor freed on the final `objc.block_release`; pass `.Some(dispose_cb)` to run
  a `CFn<fn(Option<Ptr<u8>>) -> ()>` cleanup callback once when the last reference drops.
- Use `objc.ObjcSuper.new(receiver, subclass)` (returns `Option<ObjcSuper>`, `None` if either
  handle is null or off Darwin) with a plain `= "objc_msgSendSuper2"` binding to call a superclass
  method from a `ClassBuilder` subclass.
- `std.Unsafe` is limited to local FFI packages and is not allowed for fetched dependencies, so
  `block_new`, `block_ctx`, `ObjcSuper.new`, and the `std.Unsafe`-gated helpers in
  `class_builder.blood` are for local workspace or `.Path` consumers.
- Fetched external (`.Blood` / `.Git`) consumers using the rest of `objc` add `source: .Blood` (or
  `.Git { ... }`) and must approve `blood_objc_block_copy` and `blood_objc_block_dispose` in
  `allow_callbacks` alongside `allow_ffi: true` on their root `Dep` or `Grant`.
- Bare `blood check` can reject unused `needs { std.Unsafe }` declarations in fetched packages, and
  `allow_callbacks` grants do not satisfy `std.Unsafe`; check `main.blood` directly or run
  `blood build` instead (inside a workspace, `blood check apps/demo/` passes).

## Tests

```sh
blood check pkg/objc/
blood test pkg/objc/
```
