(module
  (func (export "go") (result i32)
    (block (i32.const 42) (br 1))
    unreachable)
  (func (export "maybe") (param i32) (result i32)
    (block
      (block
        (i32.const 42)
        (br_if 2 (local.get 0))
        drop))
    (i32.const 7)))
