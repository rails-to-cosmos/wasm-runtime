(module
  (memory (export "memory") 17)
  (func (export "og_alloc") (param i32) (result i32) i32.const 0)
  (func (export "og_free") (param i32 i32))
  (func (export "length") (param i32 i32) (result i32) local.get 1)
  (func (export "last")
    (param i32 i32 i32 i32 i32 i32 i32 i32 i32 i32 i32 i32 i32 i32 i32 i32 i32)
    (result i32) local.get 16)
  (func (export "pair") (result i32 i32) i32.const 0 i32.const 1))
