(module
  (import "wasi_snapshot_preview1" "random_get" (func (param i32 i64) (result i32)))
  (func (export "_initialize")))
