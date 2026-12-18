(module
  (import "wasi_snapshot_preview1" "args_get" (func $args (param i32 i32) (result i32)))
  (import "wasi_snapshot_preview1" "args_sizes_get" (func $args_sizes (param i32 i32) (result i32)))
  (import "wasi_snapshot_preview1" "environ_get" (func $env (param i32 i32) (result i32)))
  (import "wasi_snapshot_preview1" "environ_sizes_get" (func $env_sizes (param i32 i32) (result i32)))
  (import "wasi_snapshot_preview1" "clock_time_get" (func $clock (param i32 i64 i32) (result i32)))
  (import "wasi_snapshot_preview1" "random_get" (func $random (param i32 i32) (result i32)))
  (import "wasi_snapshot_preview1" "sched_yield" (func $yield (result i32)))
  (import "wasi_snapshot_preview1" "fd_write" (func $write (param i32 i32 i32 i32) (result i32)))
  (import "wasi_snapshot_preview1" "poll_oneoff" (func $poll (param i32 i32 i32 i32) (result i32)))
  (import "wasi_snapshot_preview1" "proc_exit" (func $exit (param i32)))
  (memory (export "memory") 1)
  (global $initialized (mut i32) (i32.const 0))
  (func $initialize (export "_initialize") (export "init-alias")
    global.get $initialized
    i32.const 1
    i32.add
    global.set $initialized)
  (export "init\00alias" (func $initialize))
  (func (export "init-ref") (result funcref) ref.func $initialize)
  (func (export "initialized") (result i32) global.get $initialized)
  (func (export "configuration") (result i32 i32 i32 i32 i32 i32 i32)
    i32.const 0
    i64.const -1
    i64.store
    i32.const 8
    i64.const -1
    i64.store
    i32.const 0 i32.const 4 call $args_sizes
    i32.const 8 i32.const 12 call $env_sizes
    i32.const 0 i32.const 0 call $args
    i32.const 0 i32.const 0 call $env
    call $yield
    i32.const 0 i64.load i64.eqz i32.eqz
    i32.const 8 i64.load i64.eqz i32.eqz)
  (func (export "clock") (param i32) (result i32 i64)
    local.get 0 i64.const 0 i32.const 0 call $clock
    i32.const 0 i64.load)
  (func (export "bad-clock-pointer") (result i32)
    i32.const 1 i64.const 0 i32.const 65529 call $clock)
  (func (export "random") (param i32 i32) (result i32)
    local.get 0 local.get 1 call $random)
  (func (export "random-blocks") (result i32 i32 i32)
    (local $index i32) (local $difference i64)
    i32.const 0 i32.const 0 i32.const 64 memory.fill
    i32.const 0 i32.const 32 call $random
    i32.const 32 i32.const 32 call $random
    (loop $compare
      local.get $difference
      local.get $index i64.load
      local.get $index i64.load offset=32
      i64.xor i64.or local.set $difference
      local.get $index i32.const 8 i32.add local.tee $index
      i32.const 32 i32.lt_u br_if $compare)
    local.get $difference i64.eqz i32.eqz)
  (func (export "random-to-limit") (local $remaining i32)
    i32.const 154 local.set $remaining
    (loop $again
      i32.const 0 i32.const 65536 call $random drop
      local.get $remaining i32.const 1 i32.sub
      local.tee $remaining br_if $again))
  (func (export "write") (result i32)
    i32.const 1 i32.const -1 i32.const -1 i32.const -1 call $write)
  (func (export "poll") (result i32)
    i32.const 8 i32.const 0 i32.store8
    i32.const 16 i32.const 1 i32.store
    i32.const 24 i64.const 86400000000000 i64.store
    i32.const 0 i32.const 64 i32.const 1 i32.const 96 call $poll)
  (func (export "exit") i32.const 42 call $exit))
